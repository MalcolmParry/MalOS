const std = @import("std");
const arch = @import("../arch/arch.zig").current;
const abi = @import("abi");
const Spinlock = @import("../sync/Spinlock.zig");
const scheduler = @import("../proc/scheduler.zig");
const Channel = @import("Channel.zig");
const Socket = @import("Socket.zig");
const KLog = @import("KLog.zig");
const Vmo = @import("Vmo.zig");
const Vmar = @import("Vmar.zig");
const Process = @import("../proc/Process.zig");
const Thread = @import("../proc/Thread.zig");
const Resource = @import("Resource.zig");
const Object = @This();
const Signals = abi.syscall.Signals;

kind: Kind,
ref_count: std.atomic.Value(u32),

signal_lock: Spinlock = .init,
signals: Signals,
first_waiter: ?*Waiter = null,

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

pub const Waiter = struct {
    next: ?*Waiter,
    expected_signals: abi.syscall.Signals,
    thread: *Thread,
};

pub fn updateSignals(obj: *Object, set_mask: Signals, clear_mask: Signals) void {
    const l = obj.signal_lock.lock();
    defer l.unlock();

    const original = obj.signals;
    const new = original.subtract(clear_mask).merge(set_mask);
    obj.signals = new;

    const added = new.subtract(original);
    if (added == Signals{}) return;

    var last_link: *?*Waiter = &obj.first_waiter;
    var maybe_waiter = last_link.*;
    while (maybe_waiter) |waiter| : (maybe_waiter = last_link.*) {
        if (waiter.expected_signals.intersect(added) == Signals{}) {
            last_link = &waiter.next;
            continue;
        }

        last_link.* = waiter.next;
        scheduler.wake(waiter.thread);
    }
}

pub fn waitForSignals(obj: *Object, expected: Signals) Signals {
    const l = obj.signal_lock.lock();

    const first_observed = obj.signals;
    if (first_observed.intersect(expected) != Signals{}) {
        l.unlock();
        return first_observed;
    }

    var waiter: Waiter = .{
        .next = obj.first_waiter,
        .expected_signals = expected,
        .thread = Thread.current(),
    };

    obj.first_waiter = &waiter;
    scheduler.lock.lockNoPreserveInt();
    obj.signal_lock.unlockNoPreserveInt();
    std.debug.assert(scheduler.scheduleLockHeld(.blocked));
    if (l.int_enable) arch.interrupt.enable();

    return @atomicLoad(Signals, &obj.signals, .monotonic);
}
