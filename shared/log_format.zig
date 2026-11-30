const std = @import("std");
const abi = @import("abi");

pub const PrintInfo = struct {
    term: std.Io.Terminal,
    uptime_ns: u64,
    scope: []const u8,
    pid: abi.syscall.ObjectId,
    flags: abi.syscall.KLogEntry.Flags,

    msg0: []const u8,
    msg1: []const u8,
};

pub fn print(info: PrintInfo) !void {
    const t = info.term;

    const us = info.uptime_ns / std.time.ns_per_us % 1_000_000;
    const secs = info.uptime_ns / std.time.ns_per_s % 60;
    const mins = info.uptime_ns / std.time.ns_per_min % 60;
    const hours = info.uptime_ns / std.time.ns_per_hour;

    t.setColor(.reset) catch {};
    t.setColor(.dim) catch {};
    try t.writer.print("[", .{});

    t.setColor(.reset) catch {};
    if (info.uptime_ns != 0) {
        try t.writer.print("{:0>2}:{:0>2}:{:0>2}.{:0>6}", .{ hours, mins, secs, us });
    } else {
        try t.writer.print("--:--:--.------", .{});
    }

    t.setColor(.reset) catch {};
    t.setColor(.dim) catch {};
    try t.writer.print("][", .{});

    t.setColor(.reset) catch {};
    if (info.pid != .invalid) {
        const pid_i = @backingInt(info.pid);

        t.setColor(colorFromId(std.hash.Wyhash.hash(0, std.mem.asBytes(&pid_i)))) catch {};
        try t.writer.print("{: >6}", .{@backingInt(info.pid)});
    } else {
        t.setColor(.bright_blue) catch {};
        try t.writer.print("kernel", .{});
    }

    t.setColor(.reset) catch {};
    t.setColor(.dim) catch {};
    try t.writer.print("][", .{});

    t.setColor(.reset) catch {};
    if (info.scope.len == 0) {
        try t.writer.print("--------", .{});
    } else {
        const hash = std.hash.Wyhash.hash(0, info.scope);
        t.setColor(colorFromId(hash)) catch {};
        try t.writer.print("{s: <8}", .{info.scope});
    }

    t.setColor(.reset) catch {};
    t.setColor(.dim) catch {};
    try t.writer.print("][", .{});

    t.setColor(.reset) catch {};
    t.setColor(switch (info.flags.level) {
        .err => .red,
        .warn => .yellow,
        .info => .green,
        .debug => .magenta,
    }) catch {};

    try t.writer.writeAll(switch (info.flags.level) {
        .err => "err ",
        .warn => "warn",
        .info => "info",
        .debug => "dbg ",
    });

    t.setColor(.reset) catch {};
    t.setColor(.dim) catch {};
    try t.writer.print("]: ", .{});
    t.setColor(.reset) catch {};

    try t.writer.writeAll(info.msg0);
    try t.writer.writeAll(info.msg1);
    try t.writer.writeAll("\n");

    if (info.flags.truncated) {
        t.setColor(.reset) catch {};
        t.setColor(.dim) catch {};
        t.writer.print("(message truncated)\n", .{}) catch {};
    }
}

fn colorFromId(id: u64) std.Io.Terminal.Color {
    const colors = [_]std.Io.Terminal.Color{
        .red,
        .green,
        .yellow,
        .magenta,
        .cyan,
        .white,
    };

    return colors[id % colors.len];
}
