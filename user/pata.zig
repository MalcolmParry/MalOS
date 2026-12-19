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

var port: lib.Handle = undefined;
var used_slots: usize = 1;
var slots: [64]Slot = undefined;
var first_free_slot: ?u32 = 1;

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

    for (slots[1..], 2..) |*slot, next| {
        slot.* = .{
            .gen = 0,
            .handle = .invalid,
            .data = .{ .free = if (next < slots.len) @intCast(next) else null },
        };
    }

    slots[0] = .{
        .gen = 0,
        .handle = lib.parent_channel,
        .data = .dir,
    };

    port = try lib.syscall.portCreate();
    try lib.syscall.objectWaitAsync(lib.parent_channel, port, .{ .peer_closed = true, .readable = true }, @bitCast(Key{ .slot = 0, .gen = 0 }));

    while (true) {
        if (used_slots == 0) {
            log.info("all channels have closed, exiting", .{});
            lib.syscall.threadExit();
        }

        var packet: abi.syscall.PortPacket = undefined;
        try lib.syscall.portWait(port, .never, &packet);

        const key: Key = @bitCast(packet.key);
        const slot = key.getSlot() orelse continue;
        const handle = slot.handle;

        switch (packet.kind) {
            .signal => {
                const signal = &packet.payload.signal;

                var msg_size: usize = undefined;
                var msg_handle_count: usize = undefined;
                var msg_buffer: [abi.syscall.max_channel_msg_bytes]u8 align(16) = undefined;
                var msg_handle_buffer: [abi.syscall.max_channel_msg_handles]abi.syscall.HandleReceive = undefined;
                lib.syscall.channelReceive(handle, &msg_buffer, &msg_handle_buffer, &msg_size, &msg_handle_count) catch {
                    key.close();
                    continue;
                };

                const msg = msg_buffer[0..msg_size];
                const handles = msg_handle_buffer[0..msg_handle_count];
                defer for (handles) |recv| {
                    if (recv.handle == .invalid) continue;
                    lib.syscall.handleClose(recv.handle) catch unreachable;
                };

                if (msg.len < @sizeOf(abi.fs.Request)) {
                    key.close();
                    continue;
                }
                const request: *const abi.fs.Request = @ptrCast(msg.ptr);

                handleMessage(request.*, msg, handles, key) catch |err| switch (err) {
                    error.Silent => {},
                    error.CloseConnection,
                    => {
                        key.close();
                        continue;
                    },
                    else => |x| {
                        const reply: abi.fs.ReplyHeader = .{
                            .result = switch (x) {
                                error.NotSupported => .not_supported,
                                error.WrongType => .wrong_type,
                            },
                            .request = request.*,
                        };

                        lib.syscall.channelSend(handle, std.mem.asBytes(&reply), &.{}) catch {
                            key.close();
                            continue;
                        };
                    },
                };

                lib.syscall.objectWaitAsync(handle, port, signal.trigger, @bitCast(key)) catch {
                    key.close();
                    continue;
                };
            },
            _ => unreachable,
        }
    }
}

fn handleMessage(request: abi.fs.Request, msg: []align(16) const u8, handles: []abi.syscall.HandleReceive, key: Key) !void {
    const slot = key.getSlot().?;

    switch (request) {
        .dir_traverse => {
            if (msg.len < @sizeOf(abi.fs.DirTraverse)) return error.CloseConnection;
            const dir_traverse: *const abi.fs.DirTraverse = @ptrCast(msg.ptr);
            _ = dir_traverse;

            const path = msg[@sizeOf(abi.fs.DirTraverse)..];
            if (handles.len != 1) return error.CloseConnection;

            const receive = &handles[0];
            if (receive.kind != .channel or !receive.rights.hasAll(.{ .read = true, .write = true })) return error.CloseConnection;

            const child = receive.handle;
            receive.handle = .invalid;

            if (slot.data != .dir) return sendEpitaph(child, .{ .result = .wrong_type, .request = .dir_traverse });

            if (path.len != 1 or path[0] < '0' or path[0] - '0' > 3 or !drive_available.isSet(path[0] - '0'))
                return sendEpitaph(child, .{ .result = .not_found, .request = .dir_traverse });

            const new_slot, const new_key = allocSlot() catch return sendEpitaph(child, .{ .result = .no_resources, .request = .dir_traverse });

            const disk_id = path[0] - '0';
            new_slot.* = .{
                .gen = new_slot.gen,
                .handle = child,
                .data = .{ .bd = .{
                    .id = @intCast(disk_id),
                    .first_sector = 0,
                    .sector_count = drives[disk_id].sector_count,
                } },
            };

            const reply: abi.fs.DirTraverse.Reply = .{ .header = .{ .result = .success, .request = .dir_traverse }, .kind = .block_device };
            lib.syscall.channelSend(child, std.mem.asBytes(&reply), &.{}) catch {
                new_key.close();
                return;
            };

            lib.syscall.objectWaitAsync(child, port, .{ .readable = true, .peer_closed = true }, @bitCast(new_key)) catch {
                new_key.close();
                return;
            };
        },
        .dir_read => {
            if (slot.data != .dir) return error.WrongType;
            if (msg.len < @sizeOf(abi.fs.DirRead)) return error.CloseConnection;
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
                .header = .{ .result = .success, .request = request },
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

            lib.syscall.channelSend(slot.handle, writer.buffered(), &.{}) catch return error.CloseConnection;
        },
        else => return error.NotSupported,
    }
}

fn sendEpitaph(channel: lib.Handle, reply: abi.fs.ReplyHeader) error{Silent} {
    lib.syscall.channelSend(channel, std.mem.asBytes(&reply), &.{}) catch {};
    lib.syscall.handleClose(channel) catch unreachable;
    return error.Silent;
}

fn allocSlot() !struct { *Slot, Key } {
    const id = first_free_slot orelse return error.OutOfMemory;
    const slot = &slots[id];
    first_free_slot = slot.data.free;
    used_slots += 1;

    slot.handle = undefined;
    slot.data = undefined;
    return .{ slot, .{ .slot = id, .gen = slot.gen } };
}

const Key = packed struct(u64) {
    slot: u32,
    gen: u32,

    fn getSlot(key: Key) ?*Slot {
        const slot = &slots[key.slot];
        if (slot.gen != key.gen) return null;
        return slot;
    }

    fn close(key: Key) void {
        const slot = key.getSlot() orelse return;
        assert(slot.data != .free);
        lib.syscall.handleClose(slot.handle) catch unreachable;

        slot.* = .{
            .gen = slot.gen +% 1,
            .handle = .invalid,
            .data = .{ .free = first_free_slot },
        };

        first_free_slot = key.slot;
        used_slots -= 1;
    }
};

const Slot = struct {
    gen: u32,
    handle: lib.Handle,
    data: union(enum) {
        free: ?u32,
        dir,
        bd: Bd,
    },

    const Bd = struct {
        id: u2,
        first_sector: u64,
        sector_count: u64,
    };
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
