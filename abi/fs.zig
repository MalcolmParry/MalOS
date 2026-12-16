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
    read_dir,
    _,
};

pub const Result = enum(u16) {
    success,
    not_supported,
    _,
};

pub const ReplyHeader = extern struct {
    result: Result,
    reserved: [6]u8 = @splat(0),
};

pub const ReadDir = extern struct {
    request: Request = .read_dir,
    reserved: [6]u8 = @splat(0),
    key: u64,

    pub const start_key = 0;
    pub const end_key = std.math.maxInt(u64);
    pub const Reply = extern struct {
        header: ReplyHeader,
        next_key: u64,
    };
};

pub const DirEntry = extern struct {
    entry_len: u16,
    name_len: u8,
    kind: FileKind,
};
