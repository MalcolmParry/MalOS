const std = @import("std");
const lib = @import("lib");
const shared = @import("shared");
const log = std.log.scoped(.pata);
const abi = lib.abi;
const outb = shared.arch.outb;
const in = shared.arch.in;
const repInsw = shared.arch.repInsw;
const assert = std.debug.assert;
const sector_size = 512;

pub const panic = std.debug.FullPanic(lib.panic);
pub const std_options: std.Options = .{
    .logFn = lib.log,
};

comptime {
    _ = lib;
}

var drives: [4]Drive = undefined;
var drive_available: std.bit_set.Static(4) = .empty;

pub fn main() !void {
    const channels = [_]Channel{
        .{ .cmd_base = 0x1f0, .ctrl_port = 0x3f6 },
        .{ .cmd_base = 0x170, .ctrl_port = 0x376 },
    };

    for (channels, 0..) |channel, i| {
        const command_ports = (lib.getResource(.x86_ioports, channel.cmd_base, 8) orelse {
            log.warn("need ioports 0x{x} - 0x{x}, skipping channel", .{ channel.cmd_base, channel.cmd_base + 7 });
            continue;
        }).handle;
        try lib.syscall.x86IoPortsAcquire(command_ports, channel.cmd_base, 8);

        const control_port = (lib.getResource(.x86_ioports, channel.ctrl_port, 1) orelse {
            log.warn("need ioport 0x{x}, skipping channel", .{channel.ctrl_port});
            continue;
        }).handle;
        try lib.syscall.x86IoPortsAcquire(control_port, channel.ctrl_port, 1);

        outb(channel.ctrl_port, 0x02);

        for (0..2) |j| {
            const id = i * 2 + j;
            const drive = &drives[id];
            drive.desc = .{ .channel = channel, .master = j == 0 };

            const available = initDrive(drive);
            if (!available) continue;

            drive_available.set(id);
            log.info("found {f}, {Bi}", .{ drive.desc, drive.sector_count * sector_size });
        }
    }

    const port = try lib.syscall.portCreate();
    try lib.syscall.objectWaitAsync(lib.parent_channel, port, .{ .peer_closed = true, .readable = true }, @bitCast(Key{ .handle = lib.parent_channel, .is_dir = true }));

    var open_channels: usize = 1;
    while (true) {
        if (open_channels == 0) {
            log.info("all channels have closed, exiting", .{});
            lib.syscall.threadExit();
        }

        var packet: abi.syscall.PortPacket = undefined;
        try lib.syscall.portWait(port, .never, &packet);
        const key: Key = @bitCast(packet.key);

        switch (packet.kind) {
            .signal => {
                const signal = &packet.payload.signal;
                if (signal.observed.peer_closed) {
                    lib.syscall.handleClose(key.handle) catch unreachable;
                    open_channels -= 1;
                    continue;
                }

                var msg_size: usize = undefined;
                var msg_handle_count: usize = undefined;
                var msg_buffer: [abi.syscall.max_channel_msg_bytes]u8 align(16) = undefined;
                lib.syscall.channelReceive(key.handle, &msg_buffer, &.{}, &msg_size, &msg_handle_count) catch {
                    lib.syscall.handleClose(key.handle) catch unreachable;
                    open_channels -= 1;
                    continue;
                };

                handleMessage(msg_buffer[0..msg_size], key) catch |err| switch (err) {
                    error.BadMessage, error.Failed => {
                        lib.syscall.handleClose(key.handle) catch unreachable;
                        open_channels -= 1;
                        continue;
                    },
                    else => |x| {
                        const reply: abi.fs.ReplyHeader = .{
                            .result = switch (x) {
                                error.NotSupported => .not_supported,
                            },
                        };

                        lib.syscall.channelSend(key.handle, std.mem.asBytes(&reply), &.{}) catch {
                            lib.syscall.handleClose(key.handle) catch unreachable;
                            open_channels -= 1;
                            continue;
                        };
                    },
                };

                lib.syscall.objectWaitAsync(key.handle, port, signal.trigger, @bitCast(key)) catch {
                    lib.syscall.handleClose(key.handle) catch unreachable;
                    open_channels -= 1;
                    continue;
                };
            },
            _ => unreachable,
        }
    }
}

fn handleMessage(msg: []align(16) const u8, key: Key) !void {
    if (msg.len < @sizeOf(abi.fs.Request)) return error.BadMessage;
    const request: *const abi.fs.Request = @ptrCast(msg.ptr);

    switch (request.*) {
        .dir_read => {
            if (msg.len < @sizeOf(abi.fs.DirRead)) return error.BadMessage;
            const read_dir: *const abi.fs.DirRead = @ptrCast(msg.ptr);

            var drive_mask = drive_available;
            if (read_dir.key > 3) {
                drive_mask = .empty;
            } else for (0..read_dir.key) |i| {
                drive_mask.unset(i);
            }

            var reply_buffer: [abi.syscall.max_channel_msg_bytes]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&reply_buffer);

            writer.writeStruct(abi.fs.DirRead.Reply{
                .header = .{ .result = .success },
                .next_key = abi.fs.DirRead.end_key,
            }, .native) catch unreachable;

            while (drive_mask.findFirstSet()) |i| {
                drive_mask.unset(i);

                const entry_align = std.mem.Alignment.@"8";
                assert(entry_align.check(writer.end));

                writer.writeStruct(abi.fs.DirEntry{
                    .entry_len = @intCast(entry_align.forward(@sizeOf(abi.fs.DirEntry) + 1)),
                    .name_len = 1,
                    .kind = .block_device,
                }, .native) catch unreachable;
                writer.writeByte('0' + @as(u8, @intCast(i))) catch unreachable;
                writer.splatByteAll(0, entry_align.forward(writer.end) - writer.end) catch unreachable;
            }

            lib.syscall.channelSend(key.handle, writer.buffered(), &.{}) catch return error.Failed;
        },
        else => return error.NotSupported,
    }
}

const Key = packed struct(u64) {
    handle: lib.Handle,
    unused: u31 = 0,
    is_dir: bool,
};

const Channel = struct {
    cmd_base: u16,
    ctrl_port: u16,
};

const DriveDesc = struct {
    channel: Channel,
    master: bool,

    pub fn format(desc: DriveDesc, w: *std.Io.Writer) !void {
        try w.print("{s} drive at 0x{x}", .{ if (desc.master) "master" else "slave", desc.channel.cmd_base });
    }
};

const Drive = struct {
    desc: DriveDesc,
    sector_count: u64,
};

const Status = packed struct(u8) {
    err: bool = false,
    idx: bool = false,
    corr: bool = false,
    drq: bool = false,
    srv: bool = false,
    df: bool = false,
    rdy: bool = false,
    bsy: bool = false,
};

fn initDrive(drive: *Drive) bool {
    const cmd_base = drive.desc.channel.cmd_base;
    const ctrl_port = drive.desc.channel.ctrl_port;

    outb(cmd_base + 6, if (drive.desc.master) 0xa0 else 0xb0);
    wait400Ns(ctrl_port);
    if (in(u8, cmd_base + 7) == 0xff) return false;

    _ = poll(cmd_base, .{ .bsy = true }, .{}, std.time.ns_per_s * 10) orelse {
        log.warn("{f} timed out after selection", .{drive.desc});
        return false;
    };

    outb(cmd_base + 2, 0);
    outb(cmd_base + 3, 0);
    outb(cmd_base + 4, 0);
    outb(cmd_base + 5, 0);

    outb(cmd_base + 7, 0xec);
    wait400Ns(ctrl_port);
    if (in(u8, cmd_base + 7) == 0) return false;

    _ = poll(cmd_base, .{ .bsy = true }, .{}, std.time.ns_per_s * 5) orelse {
        log.warn("{f} timed out on bsy after identity", .{drive.desc});
        return false;
    };

    if (in(u8, cmd_base + 4) != 0 or in(u8, cmd_base + 5) != 0) return false;

    {
        const status = poll(cmd_base, .{}, .{ .bsy = true, .err = true, .drq = true }, std.time.ns_per_s) orelse {
            log.warn("{f} timed out on drq after identity", .{drive.desc});
            return false;
        };

        if (status.bsy or status.err) return false;
    }

    var identity: [256]u16 = undefined;
    repInsw(cmd_base, &identity);

    if (identity[83] & (1 << 10) == 0) {
        log.err("{f} doesn't support lba48", .{drive.desc});
        return false;
    }

    {
        const w0: u64 = identity[100];
        const w1: u64 = identity[101];
        const w2: u64 = identity[102];
        const w3: u64 = identity[103];
        drive.sector_count = w0 | (w1 << 16) | (w2 << 32) | (w3 << 48);
    }

    return true;
}

fn wait400Ns(ctrl_port: u16) void {
    for (0..4) |_| _ = in(u8, ctrl_port);
}

fn poll(cmd_base: u16, clear: Status, set: Status, timeout_ns: u64) ?Status {
    const clear_i: u8 = @bitCast(clear);
    const set_i: u8 = @bitCast(set);

    const deadline = lib.syscall.getBootNs() + timeout_ns;
    while (true) {
        const status = in(u8, cmd_base + 7);
        if (status & clear_i == 0 and (set_i == 0 or status & set_i != 0)) return @bitCast(status);

        if (lib.syscall.getBootNs() > deadline) return null;
        lib.syscall.sleepUntil(.after(std.time.ns_per_ms));
    }
}
