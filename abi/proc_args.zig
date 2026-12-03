const std = @import("std");
const syscall = @import("syscall.zig");

pub const Header = extern struct {
    vmar: syscall.Handle,
    stdin: File,
    stdout: File,
    stderr: File,
    resource_offset: u32,
    resource_count: u32,
    bind_offset: u32,
    bind_count: u32,
    string_offset: u32,
};

pub const Resource = extern struct {
    handle: syscall.Handle,
    kind: syscall.ResourceKind,
    reserved: [3]u8 = @splat(0),
    base: u64,
    len: u64,
};

pub const Bind = extern struct {
    path_offset: u32,
    path_len: u16,
    reserved: [2]u8 = @splat(0),
    file: File,
};

pub const File = extern struct {
    kind: Kind,
    reserved: [3]u8 = @splat(0),
    control_channel: syscall.Handle,
    data_handle: syscall.Handle,

    pub const none: File = .{
        .kind = .none,
        .control_channel = .invalid,
        .data_handle = .invalid,
    };

    pub const Kind = enum(u8) {
        none,
        klog,
        vmo_backed,
        _,
    };
};
