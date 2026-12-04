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
id: abi.syscall.ObjectId,

signal_lock: IrqSpinlock = .init,
signals: Signals,
first_waiter: ?*Waiter = null,

pub var id_bump: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(1);
pub fn allocId() abi.syscall.ObjectId {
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
            },
        }
    }
}

pub fn waitForSignals(obj: *Object, expected: Signals, deadline: abi.syscall.Deadline.Resolved) struct { bool, Signals } {
    const l = obj.signal_lock.lock();

    const first_observed = obj.signals;
    if (first_observed.intersect(expected) != Signals{}) {
        l.unlock();
        return .{ false, first_observed };
    }

    if (deadline == .no_wait) {
        l.unlock();
        return .{ true, first_observed };
    }

    var thread_waiter: ThreadWaiter = .{
        .waiter = .{
            .prev = null,
            .next = obj.first_waiter,
            .expected_signals = expected,
            .kind = .thread,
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

    const timeout: bool, const observed: Signals = blk: {
        obj.signal_lock.lockNoPreserveInt();
        defer obj.signal_lock.unlockNoPreserveInt();

        const observed = obj.signals;
        const in_list = obj.first_waiter == waiter or waiter.prev != null or waiter.next != null;
        if (!in_list) break :blk .{ false, observed };

        if (waiter.prev) |prev| {
            prev.next = waiter.next;
        } else {
            obj.first_waiter = waiter.next;
        }

        if (waiter.next) |next| {
            next.prev = waiter.prev;
        }

        break :blk .{ true, observed };
    };

    if (l.int_enable) arch.interrupt.enable();
    return .{ timeout, observed };
}

pub fn waitAsync(obj: *Object, port: *Port, expected: Signals, key: u64) !void {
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
        },
        .obj = obj,
        .observed = undefined,
    };

    const l = obj.signal_lock.lock();
    port.lock.lockNoPreserveInt();
    defer {
        port.lock.unlockNoPreserveInt();
        l.unlock();
    }

    obj.acquire();
    if (obj.signals.intersect(expected) == Signals{}) {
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
