const std = @import("std");
const abi = @import("abi");
const Channel = @import("Channel.zig");
const Socket = @import("Socket.zig");
const KLog = @import("KLog.zig");
const Vmo = @import("Vmo.zig");
const Vmar = @import("Vmar.zig");
const Process = @import("../proc/Process.zig");
const Thread = @import("../proc/Thread.zig");
const Resource = @import("Resource.zig");
const Object = @This();

kind: Kind,
ref_count: std.atomic.Value(u32),

pub const Kind = enum {
    channel,
    socket,
    klog,

    process,
    thread,

    vmo,
    vmar,

    resource,

    pub fn fromType(comptime T: type) Kind {
        return switch (T) {
            Channel => .channel,
            Socket => .socket,
            KLog => .klog,
            Process => .process,
            Thread => .thread,
            Vmo => .vmo,
            Vmar => .vmar,
            Resource => .resource,
            else => @compileError("bad type"),
        };
    }

    pub fn toAbi(kind: Kind) abi.syscall.ObjectKind {
        return switch (kind) {
            .channel => .channel,
            .socket => .socket,
            .klog => .klog,
            .process => .process,
            .thread => .thread,
            .vmo => .vmo,
            .vmar => .vmar,
            .resource => .resource,
        };
    }
};

pub fn acquire(obj: *Object) void {
    const prev = obj.ref_count.fetchAdd(1, .monotonic);
    std.debug.assert(prev != 0);
}

pub fn release(obj: *Object) void {
    const prev = obj.ref_count.fetchSub(1, .acq_rel);
    std.debug.assert(prev != 0);
    if (prev != 1) return;

    switch (obj.kind) {
        .channel => obj.getAssertKind(Channel).destroyEnd(),
        .socket => obj.getAssertKind(Socket).destroyEnd(),
        .klog => obj.getAssertKind(KLog).destroy(),
        .process => obj.getAssertKind(Process).destroy(),
        .thread => obj.getAssertKind(Thread).destroy(),
        .vmo => obj.getAssertKind(Vmo).destroy(),
        .vmar => obj.getAssertKind(Vmar).destroy(),
        .resource => obj.getAssertKind(Resource).destroy(),
    }
}

pub fn get(obj: *Object, T: type) ?*T {
    if (obj.kind != Kind.fromType(T)) return null;
    return @alignCast(@fieldParentPtr("obj", obj));
}

pub fn getAssertKind(obj: *Object, T: type) *T {
    std.debug.assert(obj.kind == Kind.fromType(T));
    return @alignCast(@fieldParentPtr("obj", obj));
}
