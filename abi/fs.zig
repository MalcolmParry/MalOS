const std = @import("std");
const syscall = @import("syscall.zig");

pub const max_path = 4096;

comptime {
    std.debug.assert(@sizeOf(DirTraverse) + max_path <= syscall.max_channel_msg_bytes);
}

pub const FileKind = enum(u8) {
    none,
    klog,
    vmo_backed,
    dir,
    tty,
    block_device,
    _,

    pub fn hasDataHandle(kind: FileKind) bool {
        return switch (kind) {
            .klog, .vmo_backed, .tty => true,
            else => false,
        };
    }
};

pub const Request = enum(u16) {
    dir_traverse,
    dir_read,

    bd_read,
    _,
};

pub const Result = enum(u16) {
    success,
    not_supported,
    not_found,
    wrong_type,
    no_resources,
    bad_message,
    out_of_range,
    io,
    unexpected,
    _,
};

pub const ReplyHeader = extern struct {
    result: Result,
    request: Request,
    reserved: [4]u8 = @splat(0),
};

pub const DirTraverse = extern struct {
    request: Request = .dir_traverse,

    pub const Reply = extern struct {
        header: ReplyHeader,
        kind: FileKind,
        reserved: [7]u8 = @splat(0),
    };
};

pub const DirRead = extern struct {
    request: Request = .dir_read,
    reserved: [6]u8 = @splat(0),
    key: u64,

    pub const start_key = 0;
    pub const end_key = std.math.maxInt(u64);
    pub const Reply = extern struct {
        header: ReplyHeader,
        next_key: u64,
    };

    pub const Entry = extern struct {
        entry_len: u16,
        name_len: u8,
        kind: FileKind,
    };
};

pub const BdRead = extern struct {
    request: Request = .bd_read,
    reserved: [6]u8 = @splat(0),
    vmo_offset: u64,

    pub const Extent = extern struct {
        first_block: u64,
        block_count: u64,
    };
};
