const std = @import("std");
const lib = @import("lib");
const abi = @import("abi");
const shared = @import("shared");
const Handle = abi.syscall.Handle;

const outb = shared.arch.outb;
const in = shared.arch.in;
const repInsw = shared.arch.repInsw;

pub const panic = std.debug.FullPanic(lib.panic);
pub const std_options: std.Options = .{
    .logFn = lib.log,
};

comptime {
    _ = lib;
}

pub fn main() !void {
    const initrd = blk: for (lib.binds) |bind| {
        const path = lib.strings[bind.path_offset..][0..bind.path_len];
        if (!std.mem.eql(u8, path, "/initrd")) continue;
        if (bind.file.kind != .vmo_backed) @panic("bad initrd");
        break :blk bind.file.data_handle;
    } else @panic("no initrd");

    const initrd_size = try lib.syscall.vmoGetSize(initrd);
    const initrd_map = try lib.syscall.vmarMap(lib.vmar, 0, initrd, 0, initrd_size, .{});

    const serial_spawn = try lib.spawn(.{
        .elf = (try shared.ustar.lookup(initrd_map, "serial")) orelse @panic("cant find serial driver"),
        .resources = &.{
            .{ .kind = .klog_backend_serial },
            .{ .kind = .x86_ioports, .base = 0x3f8, .len = 8 },
        },
    });
    lib.syscall.handleClose(serial_spawn.proc) catch unreachable;
    lib.syscall.handleClose(serial_spawn.vmar) catch unreachable;
    const serial_dir = serial_spawn.channel;
    _ = serial_dir;

    const pata_spawn = try lib.spawn(.{
        .elf = (try shared.ustar.lookup(initrd_map, "pata")) orelse @panic("cant find pata driver"),
        .resources = &.{
            .{ .kind = .x86_ioports, .base = 0x1f0, .len = 8 },
            .{ .kind = .x86_ioports, .base = 0x3f6, .len = 1 },
            .{ .kind = .x86_ioports, .base = 0x170, .len = 8 },
            .{ .kind = .x86_ioports, .base = 0x376, .len = 1 },
        },
    });
    lib.syscall.handleClose(pata_spawn.proc) catch unreachable;
    lib.syscall.handleClose(pata_spawn.vmar) catch unreachable;
    const pata_dir = pata_spawn.channel;

    {
        const dir: lib.File = .{ .kind = .dir, .control_channel = pata_dir };
        defer dir.close();

        var reader = try dir.dirRead();
        while (try reader.next()) |entry| {
            std.log.info("found file named '{s}' of type {}", .{ entry.name, entry.kind });

            const bd = try dir.dirTraverse(entry.name);
            defer bd.close();
        }
    }

    {
        const h0, const h1 = try lib.syscall.channelCreatePair();
        defer {
            lib.syscall.handleClose(h0) catch @panic("failed to close handle");
            lib.syscall.handleClose(h1) catch @panic("failed to close handle");
        }

        try lib.syscall.channelSend(h0, "msg from channel", &.{});

        var buffer: [128]u8 = undefined;
        var data_size: usize = undefined;
        var handle_count: usize = undefined;
        try lib.syscall.channelReceive(h1, &buffer, &.{}, &data_size, &handle_count);
        lib.syscall.klogWrite(lib.klog, buffer[0..data_size], .info) catch {};
    }

    {
        const h0, const h1 = try lib.syscall.socketCreatePair();
        defer {
            lib.syscall.handleClose(h0) catch @panic("failed to close handle");
            lib.syscall.handleClose(h1) catch @panic("failed to close handle");
        }

        var msg_to_send: []const u8 = "message from socket";
        while (msg_to_send.len != 0) {
            const sent = try lib.syscall.socketSend(h0, msg_to_send);
            msg_to_send = msg_to_send[sent..];
        }

        var buffer: [256]u8 = undefined;
        const read = try lib.syscall.socketReceive(h1, &buffer);
        lib.syscall.klogWrite(lib.klog, buffer[0..read], .info) catch {};
    }

    {
        const size = 64 * 1024;
        const vmo = try lib.syscall.vmoCreate(size);
        defer lib.syscall.handleClose(vmo) catch @panic("failed to close handle");

        const base = 4090;
        const msg = "message written to vmo";
        try lib.syscall.vmoWrite(vmo, base, "   " ++ msg);
        var buffer: [msg.len]u8 = undefined;
        try lib.syscall.vmoRead(vmo, base + 3, &buffer);
        std.log.info("data in vmo: '{s}'", .{&buffer});

        const map = try lib.syscall.vmarMap(lib.vmar, 0, vmo, 0, size, .{});
        defer lib.syscall.vmarUnmap(lib.vmar, map) catch unreachable;

        std.log.info("data from vmo map: '{s}'", .{map[base + 3 ..][0..msg.len]});
    }

    {
        const port = try lib.syscall.portCreate();
        defer lib.syscall.handleClose(port) catch unreachable;

        const h0, const h1 = try lib.syscall.socketCreatePair();
        defer {
            lib.syscall.handleClose(h0) catch unreachable;
            lib.syscall.handleClose(h1) catch unreachable;
        }

        _ = try lib.syscall.socketSend(h0, "hello world");
        try lib.syscall.objectWaitAsync(h1, port, .{ .readable = true }, 0);

        var packet: abi.syscall.PortPacket = undefined;
        try lib.syscall.portWait(port, .never, &packet);

        std.log.info("packet: {any}", .{packet});
    }

    {
        const thing2 = try lib.syscall.portCreate();
        defer lib.syscall.handleClose(thing2) catch unreachable;

        const thread = try lib.syscall.threadCreate(lib.proc);
        defer lib.syscall.handleClose(thread) catch unreachable;

        const stack = blk: {
            const vmo = try lib.syscall.vmoCreate(2 * 1024 * 1024);
            defer lib.syscall.handleClose(vmo) catch unreachable;
            break :blk try lib.syscall.vmarMap(lib.vmar, 0, vmo, 0, 2 * 1024 * 1024, .{ .perm = .rw });
        };

        try lib.syscall.threadStart(thread, &.{
            .ip = @intFromPtr(&thing),
            .sp = @intFromPtr(stack.ptr + stack.len - 8),
            .args = .{ @backingInt(thing2), 0, 0, 0, 0, 0 },
        });

        lib.syscall.sleepUntil(.after(100 * std.time.ns_per_ms));
    }
}

fn thing(x: lib.Handle) callconv(.{ .x86_64_sysv = .{} }) noreturn {
    const status, _ = lib.syscall.objectWait(x, .{ .readable = true }, .after(std.time.ns_per_s)) catch unreachable;
    std.log.info("object wait returned with {}", .{status});

    lib.syscall.threadExit();
}
