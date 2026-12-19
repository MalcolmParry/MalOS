const std = @import("std");
const syscall = @import("syscall.zig");
const abi = @import("abi");
const Handle = abi.syscall.Handle;
const File = @This();

kind: abi.fs.FileKind,
control_channel: Handle,
data_handle: Handle = .invalid,

pub fn close(file: File) void {
    syscall.handleClose(file.control_channel) catch unreachable;
    if (file.data_handle != .invalid) syscall.handleClose(file.data_handle) catch unreachable;
}

pub fn dirTraverse(file: File, path: []const u8) !File {
    if (file.kind != .dir) return error.WrongType;
    if (path.len > abi.fs.max_path) return error.TooLong;

    const h0, var h1 = try syscall.channelCreatePair();
    errdefer syscall.handleClose(h0) catch unreachable;
    errdefer if (h1 != .invalid) syscall.handleClose(h1) catch unreachable;

    var buffer: [@sizeOf(abi.fs.DirTraverse) + abi.fs.max_path]u8 align(@alignOf(abi.fs.DirTraverse)) = undefined;
    const dir_traverse: *abi.fs.DirTraverse = @ptrCast(&buffer);
    dir_traverse.* = .{};

    const path_buffer = buffer[@sizeOf(abi.fs.DirTraverse)..];
    @memcpy(path_buffer[0..path.len], path);

    const msg = buffer[0 .. @sizeOf(abi.fs.DirTraverse) + path.len];
    syscall.channelSend(file.control_channel, msg, &.{.{
        .handle = h1,
        .rights = .{ .same = true },
        .op = .transfer,
    }}) catch |err| return switch (err) {
        error.BadHandle, error.BadHandleKind, error.TooBig, error.Fault, error.NoRight => unreachable,
        error.OutOfMemory, error.PeerClosed, error.Unexpected => |x| x,
    };

    h1 = .invalid;
    _ = syscall.objectWait(h0, .{ .peer_closed = true, .readable = true }, .never) catch unreachable;

    var reply: abi.fs.DirTraverse.Reply = undefined;
    var reply_size: usize = undefined;
    var reply_handles: usize = undefined;
    syscall.channelReceive(h0, std.mem.asBytes(&reply), &.{}, &reply_size, &reply_handles) catch |err| return switch (err) {
        error.BadHandle, error.BadHandleKind, error.Fault, error.NoRight => unreachable,
        error.TooBig => error.BadMessage,
        // TODO: make this syscall return peer closed instead of translating here
        error.IsEmpty => error.PeerClosed,
        error.OutOfMemory, error.TooManyHandles, error.Unexpected => |x| x,
    };

    if (reply_size < @sizeOf(abi.fs.ReplyHeader)) return error.BadMessage;
    return switch (reply.header.result) {
        .success => {
            if (reply_size != @sizeOf(abi.fs.DirTraverse.Reply)) return error.BadMessage;

            return .{
                .kind = reply.kind,
                .control_channel = h0,
                .data_handle = .invalid,
            };
        },
        .not_supported => error.NotSupported,
        .not_found => error.NotFound,
        .wrong_type => error.WrongType,
        .no_resources => error.NoResources,
        _ => error.Unexpected,
    };
}

pub fn dirRead(file: File) !DirReader {
    if (file.kind != .dir) return error.WrongType;
    return .{ .channel = file.control_channel };
}

pub const DirReader = struct {
    buffer: [abi.syscall.max_channel_msg_bytes]u8 align(16) = undefined,
    channel: Handle,
    msg_size: usize = 0,
    offset: usize = undefined,

    pub const Entry = struct {
        kind: abi.fs.FileKind,
        name: []const u8,
    };

    pub fn next(r: *DirReader) !?Entry {
        if (r.msg_size == 0) try r.fillBuffer(abi.fs.DirRead.start_key);

        if (r.offset + @sizeOf(abi.fs.DirEntry) > r.msg_size) {
            const reply: *const abi.fs.DirRead.Reply = @ptrCast(&r.buffer);
            if (reply.next_key == abi.fs.DirRead.end_key) return null;
            try r.fillBuffer(reply.next_key);
        }

        if (r.offset + @sizeOf(abi.fs.DirEntry) > r.msg_size) return error.BadMessage;
        const entry: *const abi.fs.DirEntry = @ptrCast(@alignCast(&r.buffer[r.offset]));

        if (r.offset + entry.entry_len > r.msg_size) return error.BadMessage;
        if (@as(usize, entry.name_len) + @sizeOf(abi.fs.DirEntry) > entry.entry_len) return error.BadMessage;
        if (entry.entry_len % 8 != 0) return error.BadMessage;
        const name = r.buffer[r.offset + @sizeOf(abi.fs.DirEntry) ..][0..entry.name_len];

        r.offset += entry.entry_len;
        return .{ .kind = entry.kind, .name = name };
    }

    fn fillBuffer(r: *DirReader, key: u64) !void {
        const msg: abi.fs.DirRead = .{ .key = key };
        try syscall.channelSend(r.channel, std.mem.asBytes(&msg), &.{});
        _ = try syscall.objectWait(r.channel, .{ .peer_closed = true, .readable = true }, .never);

        var reply_handle_count: usize = undefined;
        try syscall.channelReceive(r.channel, &r.buffer, &.{}, &r.msg_size, &reply_handle_count);
        if (r.msg_size < @sizeOf(abi.fs.ReplyHeader)) return error.BadMessage;

        const header: *const abi.fs.ReplyHeader = @ptrCast(&r.buffer);
        return switch (header.result) {
            .success => {
                if (r.msg_size < @sizeOf(abi.fs.DirRead.Reply)) return error.BadMessage;
                r.offset = @sizeOf(abi.fs.DirRead.Reply);
            },
            .not_supported => error.NotSupported,
            else => error.Unexpected,
        };
    }
};
