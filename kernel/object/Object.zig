const std = @import("std");
const gpa = @import("../mem/gpa.zig").allocator;
const arch = @import("../arch/arch.zig").current;
const abi = @import("abi");
const IrqSpinlock = @import("../sync/IrqSpinlock.zig");
const scheduler = @import("../proc/scheduler.zig");
const Channel = @import("Channel.zig");
const Socket = @import("Socket.zig");
const KLog = @import("KLog.zig");
const Vmo = @import("Vmo.zig");
const Vmar = @import("Vmar.zig");
const Process = @import("../proc/Process.zig");
const Thread = @import("../proc/Thread.zig");
const Resource = @import("Resource.zig");
const Port = @import("Port.zig");
const Object = @This();
const Signals = abi.syscall.Signals;

kind: Kind,
ref_count: std.atomic.Value(u32),
id: Id,

signal_lock: IrqSpinlock = .init,
signals: Signals,
first_waiter: ?*Waiter = null,

pub const Id = abi.syscall.ObjectId;
pub var id_bump: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(1);
pub fn allocId() Id {
    return @fromBackingInt(id_bump.fetchAdd(1, .monotonic));
}

pub const Kind = enum {
    channel,
    socket,
    klog,

    process,
    thread,

    vmo,
    vmar,

    port,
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
            Port => .port,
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
            .port => .port,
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
        .port => obj.getAssertKind(Port).destroy(),
        .resource => obj.getAssertKind(Resource).destroy(),
    }
}

pub fn releaseAssertNoDestroy(obj: *Object) void {
    const prev = obj.ref_count.fetchSub(1, .acq_rel);
    std.debug.assert(prev > 1);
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
    prev: ?*Waiter,
    next: ?*Waiter,
    expected_signals: abi.syscall.Signals,
    kind: Waiter.Kind,
    pid: Id,
    handle: abi.syscall.Handle,
    canceled: bool = false,

    pub const Kind = enum {
        thread,
        port_packet,
    };
};

pub const ThreadWaiter = struct {
    waiter: Waiter,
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

    var maybe_waiter = obj.first_waiter;
    while (maybe_waiter) |waiter| {
        maybe_waiter = waiter.next;
        if (waiter.expected_signals.intersect(added) == Signals{}) continue;

        if (waiter.prev) |prev| {
            prev.next = waiter.next;
        } else {
            obj.first_waiter = waiter.next;
        }

        if (waiter.next) |next| {
            next.prev = waiter.prev;
        }

        waiter.prev = null;
        waiter.next = null;

        switch (waiter.kind) {
            .thread => {
                const thread_waiter: *ThreadWaiter = @fieldParentPtr("waiter", waiter);
                scheduler.wake(thread_waiter.thread);
            },
            .port_packet => {
                const packet: *Port.SignalPacket = @fieldParentPtr("waiter", waiter);
                const port = packet.packet.port;
                port.lock.lockNoPreserveInt();
                defer port.lock.unlockNoPreserveInt();

                if (port.closing) continue;

                packet.observed = new;
                port.unlinkWaitingLocked(&packet.packet);
                port.linkQueuedLocked(&packet.packet);
                obj.releaseAssertNoDestroy();
            },
        }
    }
}

const WaitForSignalsStatus = enum {
    triggered,
    timeout,
    canceled,
};

/// signal lock must be held
pub fn waitForSignalsLocked(obj: *Object, handle: abi.syscall.Handle, expected: Signals, deadline: abi.syscall.Deadline.Resolved) struct { WaitForSignalsStatus, Signals } {
    const first_observed = obj.signals;
    if (first_observed.intersect(expected) != Signals{}) {
        obj.signal_lock.unlockNoPreserveInt();
        return .{ .triggered, first_observed };
    }

    if (deadline == .no_wait) {
        obj.signal_lock.unlockNoPreserveInt();
        return .{ .timeout, first_observed };
    }

    var thread_waiter: ThreadWaiter = .{
        .waiter = .{
            .prev = null,
            .next = obj.first_waiter,
            .expected_signals = expected,
            .kind = .thread,
            .pid = Thread.current().proc.?.obj.id,
            .handle = handle,
        },
        .thread = Thread.current(),
    };

    const waiter = &thread_waiter.waiter;
    if (obj.first_waiter) |next| next.prev = waiter;
    obj.first_waiter = waiter;

    scheduler.lock.lockNoPreserveInt();
    obj.signal_lock.unlockNoPreserveInt();

    const next_state: Thread.State = switch (deadline) {
        .never => .blocked,
        .until_ns => |ns| .{ .sleeping = .{ .until_ns = ns } },
        .no_wait => unreachable,
    };

    const context_switch = scheduler.scheduleLockHeld(next_state);
    if (!context_switch) scheduler.lock.unlockNoPreserveInt();

    obj.signal_lock.lockNoPreserveInt();
    defer obj.signal_lock.unlockNoPreserveInt();

    const observed = obj.signals;
    const in_list = obj.first_waiter == waiter or waiter.prev != null or waiter.next != null;
    if (!in_list) return .{ if (waiter.canceled) .canceled else .triggered, observed };

    if (waiter.prev) |prev| {
        prev.next = waiter.next;
    } else {
        obj.first_waiter = waiter.next;
    }

    if (waiter.next) |next| {
        next.prev = waiter.prev;
    }

    return .{ .timeout, observed };
}

/// signal lock must be held
pub fn waitAsyncLocked(obj: *Object, handle: abi.syscall.Handle, port: *Port, expected: Signals, key: u64) !void {
    const packet = try gpa.create(Port.SignalPacket);
    packet.* = .{
        .packet = .{
            .port = port,
            .kind = .signal,
            .key = key,
        },
        .waiter = .{
            .prev = null,
            .next = null,
            .expected_signals = expected,
            .kind = .port_packet,
            .pid = Thread.current().proc.?.obj.id,
            .handle = handle,
        },
        .obj = obj,
        .observed = undefined,
    };

    port.lock.lockNoPreserveInt();
    defer port.lock.unlockNoPreserveInt();

    if (obj.signals.intersect(expected) == Signals{}) {
        obj.acquire();

        const waiter = &packet.waiter;
        if (obj.first_waiter) |next| next.prev = waiter;
        waiter.next = obj.first_waiter;
        obj.first_waiter = waiter;

        port.linkWaitingLocked(&packet.packet);
    } else {
        packet.observed = obj.signals;
        port.linkQueuedLocked(&packet.packet);
    }
}

pub fn cancelWaitsWithHandle(obj: *Object, pid: abi.syscall.ObjectId, handle: abi.syscall.Handle) void {
    if (obj.get(Port)) |port| port.cancelWaitsByHandle(pid, handle);

    const l = obj.signal_lock.lock();
    defer l.unlock();

    var maybe_waiter = obj.first_waiter;
    while (maybe_waiter) |waiter| {
        maybe_waiter = waiter.next;
        if (waiter.pid != pid or waiter.handle != handle) continue;

        if (waiter.prev) |prev| {
            prev.next = waiter.next;
        } else {
            obj.first_waiter = waiter.next;
        }

        if (waiter.next) |next| {
            next.prev = waiter.prev;
        }

        waiter.canceled = true;
        waiter.prev = null;
        waiter.next = null;

        switch (waiter.kind) {
            .thread => {
                const thread_waiter: *Object.ThreadWaiter = @fieldParentPtr("waiter", waiter);
                scheduler.wake(thread_waiter.thread);
            },
            .port_packet => {
                const packet: *Port.SignalPacket = @fieldParentPtr("waiter", waiter);
                const port = packet.packet.port;

                {
                    port.lock.lockNoPreserveInt();
                    defer port.lock.unlockNoPreserveInt();

                    if (port.closing) continue;
                    port.unlinkWaitingLocked(&packet.packet);
                }

                packet.obj.releaseAssertNoDestroy();
                gpa.destroy(packet);
            },
        }
    }
}
