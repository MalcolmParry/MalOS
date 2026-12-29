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

var fs_slots: [64]lib.FileServer.Slot = undefined;
var slots: [64]Slot = undefined;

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

    slots[0] = .dir;
    try lib.FileServer.host(.{
        .channel = lib.parent_channel,
        .slots = &fs_slots,
        .vtable = &.{
            .dir_traverse = &dirTraverse,
            .dir_read = &dirRead,
            .bd_read = &bdRead,
        },
    });

    log.info("all channels have closed, exiting", .{});
}

fn dirTraverse(_: *lib.FileServer, parent_slot: u32, child_slot: u32, path: []const u8) !abi.fs.FileKind {
    if (slots[parent_slot] != .dir) return error.WrongType;
    if (path.len != 1 or path[0] < '0') return error.NotFound;

    const id = path[0] - '0';
    if (id > 3 or !drive_available.isSet(id)) return error.NotFound;

    slots[child_slot] = .{ .bd = .{
        .id = @intCast(id),
        .first_sector = 0,
        .sector_count = drives[id].sector_count,
    } };

    return .block_device;
}

fn dirRead(_: *lib.FileServer, slot: u32, key: u64, name_buffer: []u8) !lib.FileServer.DirEntry {
    if (slots[slot] != .dir) return error.WrongType;
    if (key > 3) return error.End;
    if (name_buffer.len < 1) return error.TooBig;

    const id = blk: for (key..4) |i| {
        if (drive_available.isSet(i)) break :blk i;
    } else return error.End;

    name_buffer[0] = '0' + @as(u8, @intCast(id));
    return .{
        .next_key = if (id + 1 > 3) abi.fs.DirRead.end_key else id + 1,
        .name_len = 1,
        .kind = .block_device,
    };
}

fn bdRead(_: *lib.FileServer, slot: u32, vmo: lib.Handle, vmo_offset: u64, extents: []const abi.fs.BdRead.Extent) !void {
    if (slots[slot] != .bd) return error.WrongType;
    const bd = slots[slot].bd;

    if (!drive_available.isSet(bd.id)) return error.Io;
    const drive = drives[bd.id];
    const cmd_base = drive.desc.channel.cmd_base;
    const ctrl_port = drive.desc.channel.ctrl_port;

    var buffer: [256]u16 align(512) = undefined;
    var cur_vmo_offset: u64 = vmo_offset;

    // prefault the buffer bc if rep insw faults,
    // the read word will be discarded, and when
    // the fault returns, it will read the next word
    // so the first one is lost
    @as(*volatile u16, &buffer[0]).* = 0;

    outb(cmd_base + 6, if (drive.desc.master) 0x40 else 0x50);
    wait400Ns(ctrl_port);
    var observed = poll(cmd_base, .{ .bsy = true }, .{}, std.time.ns_per_s) orelse {
        drive_available.unset(bd.id);
        return error.Io;
    };

    if (observed.err or observed.df) {
        drive_available.unset(bd.id);
        return error.Io;
    }

    for (extents) |extent| {
        var first_sector = std.math.add(u64, bd.first_sector, extent.first_block) catch return error.OutOfRange;
        const last_sector = std.math.add(u64, first_sector, extent.block_count) catch return error.OutOfRange;
        if (last_sector > bd.first_sector + bd.sector_count) return error.OutOfRange;

        var remaining = extent.block_count;
        while (remaining != 0) {
            const sector_count: usize = @min(remaining, 1 << 16);
            const io_sector_count: u16 = if (sector_count == 1 << 16) 0 else @intCast(sector_count);

            outb(cmd_base + 2, @truncate(io_sector_count >> 8));
            outb(cmd_base + 3, @truncate(first_sector >> 24));
            outb(cmd_base + 4, @truncate(first_sector >> 32));
            outb(cmd_base + 5, @truncate(first_sector >> 40));

            outb(cmd_base + 2, @truncate(io_sector_count));
            outb(cmd_base + 3, @truncate(first_sector));
            outb(cmd_base + 4, @truncate(first_sector >> 8));
            outb(cmd_base + 5, @truncate(first_sector >> 16));

            outb(cmd_base + 7, 0x24);
            wait400Ns(ctrl_port);

            var maybe_err: ?error{ OutOfRange, NoResources, Unexpected, Io } = null;

            for (0..sector_count) |_| {
                observed = poll(cmd_base, .{ .bsy = true }, .{ .drq = true, .err = true }, std.time.ns_per_s) orelse {
                    drive_available.unset(bd.id);
                    return error.Io;
                };

                if (observed.err or observed.df) {
                    drive_available.unset(bd.id);
                    return error.Io;
                }

                repInsw(cmd_base, &buffer);

                if (maybe_err != null) continue;
                lib.syscall.vmoWrite(vmo, cur_vmo_offset, std.mem.asBytes(&buffer)) catch |err| switch (err) {
                    error.OutOfRange => maybe_err = error.OutOfRange,
                    error.OutOfMemory => maybe_err = error.NoResources,
                    error.Fault,
                    error.BadHandle,
                    error.BadHandleKind,
                    error.NoRight,
                    error.Unexpected,
                    => maybe_err = error.Unexpected,
                };

                cur_vmo_offset = std.math.add(u64, cur_vmo_offset, 512) catch {
                    maybe_err = error.OutOfRange;
                    continue;
                };
            }

            if (maybe_err) |err| return err;
            remaining -|= (1 << 16);
            first_sector += (1 << 16);
        }
    }
}

const Slot = union(enum) {
    dir,
    bd: Bd,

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

fn poll(cmd_base: u16, all_clear: Status, any_set: Status, timeout_ns: u64) ?Status {
    const clear_i: u8 = @bitCast(all_clear);
    const set_i: u8 = @bitCast(any_set);

    const deadline = lib.syscall.getBootNs() + timeout_ns;
    while (true) {
        const status = in(u8, cmd_base + 7);
        if (status & clear_i == 0 and (set_i == 0 or status & set_i != 0)) return @bitCast(status);

        if (lib.syscall.getBootNs() > deadline) return null;
        lib.syscall.sleepUntil(.after(std.time.ns_per_ms));
    }
}
