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

pub fn main() !void {
    const serial_backend = (lib.getResource(.klog_backend_serial, 0, 0) orelse @panic("no klog serial backend resource")).handle;
    const ioports = lib.getResource(.x86_ioports, 0x3f8, 8) orelse @panic("no ioports resource");
    try lib.syscall.x86IoPortsAcquire(ioports.handle, 0x3f8, 8);

    const last_entry = try lib.syscall.klogDisableBackend(serial_backend);
    std.log.info("took over serial backend at entry {}", .{last_entry});

    const port = try lib.syscall.portCreate();
    try lib.syscall.objectWaitAsync(lib.klog, port, .{ .readable = true }, 0);
    try lib.syscall.objectWaitAsync(lib.parent_channel, port, .{ .readable = true, .peer_closed = true }, 1);

    while (true) {
        var packet: abi.syscall.PortPacket = undefined;
        try lib.syscall.portWait(port, .never, &packet);

        switch (packet.key) {
            0 => {
                defer lib.syscall.objectWaitAsync(lib.klog, port, .{ .readable = true, .peer_closed = true }, 0) catch @panic("failed to async wait on klog");

                var read_buffer: [abi.syscall.max_klog_entry]u8 align(@alignOf(abi.syscall.KLogEntry)) = undefined;
                const header: *abi.syscall.KLogEntry = @ptrCast(&read_buffer);
                const len = lib.syscall.klogRead(lib.klog, &read_buffer) catch |err| switch (err) {
                    error.IsEmpty => continue,
                    else => |x| return x,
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
            },
            1 => {
                if (packet.payload.signal.observed.peer_closed) {
                    lib.syscall.handleClose(lib.parent_channel) catch unreachable;
                    continue;
                }

                var msg_buffer: [abi.syscall.max_channel_msg_bytes]u8 align(8) = undefined;
                var data_size: usize = undefined;
                var handle_count: usize = undefined;

                lib.syscall.channelReceive(lib.parent_channel, &msg_buffer, &.{}, &data_size, &handle_count) catch |err| switch (err) {
                    error.IsEmpty => {
                        lib.syscall.objectWaitAsync(lib.parent_channel, port, .{ .readable = true, .peer_closed = true }, 1) catch {
                            lib.syscall.handleClose(lib.parent_channel) catch unreachable;
                        };
                        continue;
                    },
                    error.TooBig => {
                        lib.syscall.handleClose(lib.parent_channel) catch unreachable;
                        continue;
                    },
                    else => |x| return x,
                };

                // TODO: make closing handles cancel waits
                lib.syscall.objectWaitAsync(lib.parent_channel, port, .{ .readable = true, .peer_closed = true }, 1) catch |err| {
                    std.log.err("{} while trying to wait on client handle, closing", .{err});
                    lib.syscall.handleClose(lib.parent_channel) catch unreachable;
                    continue;
                };

                const msg = msg_buffer[0..data_size];
                if (msg.len < @sizeOf(abi.fs.Request)) {
                    lib.syscall.handleClose(lib.parent_channel) catch unreachable;
                    continue;
                }

                const request_id: *abi.fs.Request = @ptrCast(msg.ptr);
                switch (request_id.*) {
                    .read_dir => {
                        var reply_buffer: [4096]u8 = undefined;
                        var writer: std.Io.Writer = .fixed(&reply_buffer);

                        writer.writeStruct(abi.fs.ReadDir.Reply{
                            .header = .{ .result = .success },
                            .next_key = abi.fs.ReadDir.end_key,
                        }, .native) catch unreachable;

                        const name = "com1";
                        writer.writeStruct(abi.fs.DirEntry{
                            .entry_len = @intCast(std.mem.Alignment.@"8".forward(@sizeOf(abi.fs.DirEntry) + name.len)),
                            .name_len = name.len,
                            .kind = .tty,
                        }, .native) catch unreachable;
                        writer.writeAll(name) catch unreachable;
                        {
                            const start = writer.end;
                            writer.end = std.mem.Alignment.@"8".forward(writer.end);
                            @memset(writer.buffer[start..writer.end], 0);
                        }

                        lib.syscall.channelSend(lib.parent_channel, writer.buffered(), &.{}) catch {
                            lib.syscall.handleClose(lib.parent_channel) catch unreachable;
                        };
                    },
                    else => {
                        const reply: abi.fs.ReplyHeader = .{ .result = .not_supported };
                        lib.syscall.channelSend(lib.parent_channel, std.mem.asBytes(&reply), &.{}) catch {
                            lib.syscall.handleClose(lib.parent_channel) catch unreachable;
                        };
                    },
                }
            },
            else => unreachable,
        }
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
