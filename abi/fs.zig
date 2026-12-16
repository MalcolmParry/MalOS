const std = @import("std");

pub const FileKind = enum(u8) {
    none,
    klog,
    vmo_backed,
    dir,
    tty,
    block_device,
    _,
};

pub const Request = enum(u16) {
    dir_read,
    _,
};

pub const Result = enum(u16) {
    success,
    not_supported,
    _,
};

pub const ReplyHeader = extern struct {
    result: Result,
};

pub const DirRead = extern struct {
    request: Request = .dir_read,
    reserved: [6]u8 = @splat(0),
    key: u64,

    pub const start_key = 0;
    pub const end_key = std.math.maxInt(u64);
    pub const Reply = extern struct {
        header: ReplyHeader,
        reserved: [6]u8 = @splat(0),
        next_key: u64,
    };
};

pub const DirEntry = extern struct {
    entry_len: u16,
    name_len: u8,
    kind: FileKind,
};
