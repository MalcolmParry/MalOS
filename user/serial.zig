const std = @import("std");
const lib = @import("lib");
const shared = @import("shared");
const abi = lib.abi;

const outb = shared.arch.outb;
const in = shared.arch.in;

pub const panic = std.debug.FullPanic(lib.panic);
pub const std_options: std.Options = .{
    .logFn = lib.log,
};

comptime {
    _ = lib;
}

pub fn main(_: lib.Handle) !void {
    const serial_backend = (lib.getResource(.klog_backend_serial, 0, 0) orelse @panic("no klog serial backend resource")).handle;
    const ioports = lib.getResource(.x86_ioports, 0x3f8, 8) orelse @panic("no ioports resource");
    try lib.syscall.x86IoPortsAcquire(ioports.handle, 0x3f8, 8);

    const last_entry = try lib.syscall.klogDisableBackend(serial_backend);
    std.log.info("took over serial backend at entry {}", .{last_entry});

    while (true) {
        var read_buffer: [abi.syscall.max_klog_entry]u8 align(@alignOf(abi.syscall.KLogEntry)) = undefined;
        const header: *abi.syscall.KLogEntry = @ptrCast(&read_buffer);
        const len = lib.syscall.klogRead(lib.klog, &read_buffer) catch |err| return switch (err) {
            error.IsEmpty => {
                _ = try lib.syscall.objectWait(lib.klog, .{ .readable = true }, .never);
                continue;
            },
            else => |x| x,
        };

        if (header.id < last_entry) continue;
        try shared.log_format.print(.{
            .term = .{ .writer = &serial_writer, .mode = .escape_codes },
            .uptime_ns = header.uptime_ns,
            .scope = std.mem.sliceTo(@as([]const u8, &header.scope), 0),
            .pid = header.pid,
            .flags = header.flags,
            .msg0 = read_buffer[@sizeOf(abi.syscall.KLogEntry)..][0..len],
            .msg1 = &.{},
        });
    }
}

fn isTransmitEmpty() bool {
    return in(u8, 0x3f8 + 5) & 0x20 > 0;
}

pub fn writeByte(byte: u8) void {
    while (!isTransmitEmpty()) {
        std.atomic.spinLoopHint();
    }

    outb(0x3f8, byte);
}

pub fn writeStr(str: []const u8) void {
    for (str) |c| switch (c) {
        '\n' => write("\r\n"),
        else => writeByte(c),
    };
}

pub fn write(data: []const u8) void {
    for (data) |byte| writeByte(byte);
}

fn drain(this: *std.Io.Writer, data: []const []const u8, splat: usize) !usize {
    this.end = 0;
    var written: usize = 0;

    for (data[0 .. data.len - 1]) |x| {
        writeStr(x);
        written += x.len;
    }

    const pattern = data[data.len - 1];
    for (0..splat) |_| {
        writeStr(pattern);
        written += pattern.len;
    }

    return written;
}

var serial_writer: std.Io.Writer = .{ .vtable = &.{ .drain = &drain }, .buffer = &.{} };
