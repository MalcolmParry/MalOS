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

    const ioports = (lib.getResource(.x86_ioports, 0, 65536) orelse @panic("no ioports resource")).handle;
    try lib.syscall.x86IoPortsAcquire(ioports, 0x1f0, 8);

    const spawn_result = try lib.spawn(.{
        .elf = (try shared.ustar.lookup(initrd_map, "serial")) orelse @panic("cant find serial driver"),
        .resources = &.{
            .{ .kind = .klog_backend_serial },
            .{ .kind = .x86_ioports, .base = 0x3f8, .len = 8 },
        },
    });
    lib.syscall.handleClose(spawn_result.proc) catch unreachable;
    lib.syscall.handleClose(spawn_result.vmar) catch unreachable;
    const serial_dir = spawn_result.channel;

    {
        defer lib.syscall.handleClose(serial_dir) catch unreachable;

        const read_dir_msg: abi.fs.ReadDir = .{ .key = abi.fs.ReadDir.start_key };
        try lib.syscall.channelSend(serial_dir, std.mem.asBytes(&read_dir_msg), &.{});

        var reply_buffer: [abi.syscall.max_channel_msg_bytes]u8 align(8) = undefined;
        var data_size: usize = 0;
        while (true) {
            var handle_count: usize = 0;
            lib.syscall.channelReceive(serial_dir, &reply_buffer, &.{}, &data_size, &handle_count) catch |err| switch (err) {
                error.IsEmpty => {
                    _, const observed = try lib.syscall.objectWait(serial_dir, .{ .readable = true, .peer_closed = true }, .never);
                    if (observed.peer_closed) @panic("serial directory closed");
                    continue;
                },
                else => |x| return x,
            };
            break;
        }

        const reply = reply_buffer[0..data_size];
        if (reply.len < @sizeOf(abi.fs.ReplyHeader)) return error.BadMessage;
        const reply_header: *abi.fs.ReplyHeader = @ptrCast(reply.ptr);
        if (reply_header.result != .success) return error.Failed;

        if (reply.len < @sizeOf(abi.fs.ReadDir.Reply)) return error.BadMessage;
        const header: *abi.fs.ReadDir.Reply = @ptrCast(reply.ptr);
        _ = header;

        var offset: usize = @sizeOf(abi.fs.ReadDir.Reply);
        while (offset + @sizeOf(abi.fs.DirEntry) <= reply.len) {
            const start_offset = offset;
            if (offset % 8 != 0) return error.BadMessage;
            const dentry: *abi.fs.DirEntry = @ptrCast(@alignCast(reply.ptr + offset));
            if (dentry.entry_len == 0) return error.BadMessage;
            offset += dentry.entry_len;

            const remaining = reply[start_offset + @sizeOf(abi.fs.DirEntry) ..];
            if (remaining.len < dentry.name_len) return error.BadMessage;
            const name = remaining[0..dentry.name_len];

            std.log.info("found file named '{s}' of type {}", .{ name, dentry.kind });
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

    const disk = getDrive(.{
        .io_base = 0x1f0,
        .kind = .master,
    }) orelse return error.NoDisk;

    var sector: [sector_size * 2]u8 = undefined;
    try readSectors(disk, 1024 * 2 + 2, &sector);

    const bytes_per_group = 2;
    const groups_per_line = 8;
    const lines = (sector_size * 2) / bytes_per_group / groups_per_line;

    var buffer: [abi.syscall.max_klog_msg]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);

    var offset: usize = 0;
    for (0..lines) |_| {
        try writer.print("\n", .{});

        for (0..groups_per_line) |_| {
            for (0..bytes_per_group) |_| {
                try writer.print("{x:0>2}", .{sector[offset]});
                offset += 1;
            }

            try writer.print(" ", .{});
        }
    }

    std.log.info("ext2 superblock:{s}", .{writer.buffered()});
}

fn thing(x: lib.Handle) callconv(.{ .x86_64_sysv = .{} }) noreturn {
    const status, _ = lib.syscall.objectWait(x, .{ .readable = true }, .after(std.time.ns_per_s)) catch unreachable;
    std.log.info("object wait returned with {}", .{status});

    lib.syscall.threadExit();
}

const sector_size = 512;

pub const Drive = struct {
    io_base: u16,
    kind: Kind,

    pub const Kind = enum {
        master,
        slave,
    };

    pub const Desc = struct {
        io_base: u16,
        kind: Kind,
    };
};

const Status = packed struct(u8) {
    err: bool,
    idx: bool,
    corr: bool,
    drq: bool,
    srv: bool,
    df: bool,
    rdy: bool,
    bsy: bool,
};

pub fn getDrive(desc: Drive.Desc) ?Drive {
    const io_base = desc.io_base;
    const kind = desc.kind;

    outb(io_base + 6, switch (kind) {
        .master => 0xa0,
        .slave => 0xb0,
    });

    outb(io_base + 2, 0);
    outb(io_base + 3, 0);
    outb(io_base + 4, 0);
    outb(io_base + 5, 0);

    outb(io_base + 7, 0xec);
    if (in(u8, io_base + 7) == 0) return null;

    var timeout: u32 = 100_000;
    while (in(Status, io_base + 7).bsy) {
        timeout -= 1;
        if (timeout == 0) return null;
    }

    if (in(u8, io_base + 4) != 0 or in(u8, io_base + 5) != 0) return null;

    while (true) {
        const status = in(Status, io_base + 7);

        if (status.bsy) {
            std.log.err("drive busy", .{});
            return null;
        }

        if (status.err) {
            std.log.err("drive error", .{});
            return null;
        }

        if (status.drq) break;
    }

    var identity: [256]u16 = undefined;
    repInsw(io_base, &identity);

    if (identity[83] & (1 << 10) == 0) {
        std.log.err("drive doesn't support lba48", .{});
        return null;
    }

    const sector_count = blk: {
        const w0: u64 = identity[100];
        const w1: u64 = identity[101];
        const w2: u64 = identity[102];
        const w3: u64 = identity[103];
        break :blk w0 | (w1 << 16) | (w2 << 32) | (w3 << 48);
    };
    _ = sector_count;

    return .{
        .io_base = io_base,
        .kind = kind,
    };
}

fn readSectors(drive: Drive, first_sector: u64, buffer: []u8) !void {
    const sector_count = @divExact(buffer.len, sector_size);
    const io_base = drive.io_base;
    outb(io_base + 6, switch (drive.kind) {
        .master => 0x40,
        .slave => 0x50,
    });

    outb(io_base + 2, @truncate(sector_count >> 8));
    outb(io_base + 3, @truncate(first_sector >> 24));
    outb(io_base + 4, @truncate(first_sector >> 32));
    outb(io_base + 5, @truncate(first_sector >> 40));

    outb(io_base + 2, @truncate(sector_count));
    outb(io_base + 3, @truncate(first_sector));
    outb(io_base + 4, @truncate(first_sector >> 8));
    outb(io_base + 5, @truncate(first_sector >> 16));

    outb(io_base + 7, 0x24);

    for (0..sector_count) |i| {
        try poll(io_base);

        const word_ptr: [*]align(1) u16 = @ptrCast(buffer.ptr + i * sector_size);
        repInsw(io_base, word_ptr[0..256]);
    }
}

fn poll(io_base: u16) !void {
    while (true) {
        const status = in(Status, io_base + 7);
        if (status.bsy) continue;
        if (status.err or status.df) return error.Io;
        if (status.drq) return;
        return error.Io;
    }
}
