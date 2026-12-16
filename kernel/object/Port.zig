const std = @import("std");
const arch = @import("../arch/arch.zig").current;
const abi = @import("abi");
const gpa = @import("../mem/gpa.zig").allocator;
const IrqSpinlock = @import("../sync/IrqSpinlock.zig");
const Object = @import("Object.zig");
const Thread = @import("../proc/Thread.zig");
const scheduler = @import("../proc/scheduler.zig");
const Port = @This();
const assert = std.debug.assert;

obj: Object,
lock: IrqSpinlock = .init,
closing: bool = false,
first_waiting: ?*Packet,
first_queued: ?*Packet,
last_queued: ?*Packet,

first_waiter: ?*Waiter,
last_waiter: ?*Waiter,

pub const Packet = struct {
    prev: ?*Packet = null,
    next: ?*Packet = null,

    port: *Port,
    kind: Kind,
    key: u64,

    pub const Kind = enum {
        signal,
    };
};

pub const SignalPacket = struct {
    packet: Packet,
    waiter: Object.Waiter,
    obj: *Object,
    observed: abi.syscall.Signals,
};

pub const Waiter = struct {
    prev: ?*Waiter,
    next: ?*Waiter,

    thread: *Thread,
    handle: abi.syscall.Handle,
    status: Status,

    pub const Status = union(enum) {
        pending,
        triggered: *Packet,
        canceled,
    };
};

pub fn create() !*Port {
    const port = try gpa.create(Port);
    port.* = .{
        .obj = .{
            .kind = .port,
            .ref_count = .init(1),
            .id = Object.allocId(),
            .signals = .{},
        },
        .first_waiting = null,
        .first_queued = null,
        .last_queued = null,

        .first_waiter = null,
        .last_waiter = null,
    };
    return port;
}

pub fn destroy(port: *Port) void {
    const port_l = port.lock.lock();
    port.closing = true;
    port_l.unlock();

    var maybe_packet = port.first_waiting;
    while (maybe_packet) |packet| switch (packet.kind) {
        .signal => {
            maybe_packet = packet.next;
            const signal: *SignalPacket = @fieldParentPtr("packet", packet);
            const obj = signal.obj;
            const l = obj.signal_lock.lock();

            const waiter = &signal.waiter;
            if (obj.first_waiter == waiter) {
                obj.first_waiter = waiter.next;
            }

            if (waiter.prev) |prev| prev.next = waiter.next;
            if (waiter.next) |next| next.prev = waiter.prev;

            l.unlock();
            gpa.destroy(signal);
            obj.release();
        },
    };

    maybe_packet = port.first_queued;
    while (maybe_packet) |packet| {
        maybe_packet = packet.next;
        switch (packet.kind) {
            .signal => {
                const signal: *SignalPacket = @fieldParentPtr("packet", packet);
                gpa.destroy(signal);
            },
        }
    }

    std.debug.assert(port.first_waiter == null);
    std.debug.assert(port.last_waiter == null);
    gpa.destroy(port);
}

pub fn linkWaitingLocked(port: *Port, packet: *Packet) void {
    assert(packet.prev == null);
    assert(packet.next == null);

    packet.next = port.first_waiting;
    if (port.first_waiting) |next| {
        next.prev = packet;
    }
    port.first_waiting = packet;
}

pub fn unlinkWaitingLocked(port: *Port, packet: *Packet) void {
    if (packet.prev) |prev| {
        prev.next = packet.next;
    } else {
        port.first_waiting = packet.next;
    }

    if (packet.next) |next| {
        next.prev = packet.prev;
    }

    packet.prev = null;
    packet.next = null;
}

pub fn linkQueuedLocked(port: *Port, packet: *Packet) void {
    assert(packet.prev == null);
    assert(packet.next == null);

    if (port.first_waiter) |waiter| {
        port.first_waiter = waiter.next;
        if (waiter.next) |next| {
            next.prev = null;
        } else {
            port.last_waiter = null;
        }

        assert(waiter.status == .pending);
        assert(waiter.prev == null);
        waiter.next = null;

        waiter.status = .{ .triggered = packet };
        scheduler.wake(waiter.thread);
        return;
    }

    packet.prev = port.last_queued;
    if (port.last_queued) |prev| {
        prev.next = packet;
    } else {
        port.first_queued = packet;
    }

    port.last_queued = packet;
}

/// unlocks the lock
pub fn waitLocked(port: *Port, handle: abi.syscall.Handle, deadline: abi.syscall.Deadline.Resolved) !*Packet {
    if (port.first_queued) |packet| {
        if (packet.next) |next| {
            next.prev = null;
        } else {
            port.last_queued = null;
        }

        port.first_queued = packet.next;
        port.lock.unlockNoPreserveInt();
        return packet;
    }

    if (deadline == .no_wait) {
        port.lock.unlockNoPreserveInt();
        return error.Timeout;
    }

    var waiter: Waiter = .{
        .next = null,
        .prev = port.last_waiter,

        .thread = Thread.current(),
        .handle = handle,
        .status = .pending,
    };

    if (port.last_waiter) |prev| {
        prev.next = &waiter;
    } else {
        port.first_waiter = &waiter;
    }

    port.last_waiter = &waiter;
    scheduler.lock.lockNoPreserveInt();
    port.lock.unlockNoPreserveInt();

    const context_switch = scheduler.scheduleLockHeld(switch (deadline) {
        .never => .blocked,
        .until_ns => |ns| .{ .sleeping = .{ .until_ns = ns } },
        .no_wait => unreachable,
    });
    if (!context_switch) scheduler.lock.unlockNoPreserveInt();

    port.lock.lockNoPreserveInt();
    switch (waiter.status) {
        .pending => {
            if (waiter.next) |next| {
                next.prev = waiter.prev;
            } else {
                port.last_waiter = waiter.prev;
            }

            if (waiter.prev) |prev| {
                prev.next = waiter.next;
            } else {
                port.first_waiter = waiter.next;
            }

            port.lock.unlockNoPreserveInt();
            return error.Timeout;
        },
        .triggered => |packet| {
            port.lock.unlockNoPreserveInt();

            assert(waiter.next == null);
            assert(waiter.prev == null);
            return packet;
        },
        .canceled => {
            port.lock.unlockNoPreserveInt();

            assert(waiter.next == null);
            assert(waiter.prev == null);
            return error.Canceled;
        },
    }
}

pub fn cancelWaitsByHandle(port: *Port, pid: Object.Id, handle: abi.syscall.Handle) void {
    const l = port.lock.lock();
    defer l.unlock();

    var maybe_waiter = port.first_waiter;
    while (maybe_waiter) |waiter| {
        maybe_waiter = waiter.next;
        if (waiter.handle != handle or waiter.thread.proc.?.obj.id != pid) continue;

        if (waiter.next) |next| {
            next.prev = waiter.prev;
        } else {
            port.last_waiter = waiter.prev;
        }

        if (waiter.prev) |prev| {
            prev.next = waiter.next;
        } else {
            port.first_waiter = waiter.next;
        }

        waiter.prev = null;
        waiter.next = null;

        assert(waiter.status == .pending);
        waiter.status = .canceled;
        scheduler.wake(waiter.thread);
    }
}
