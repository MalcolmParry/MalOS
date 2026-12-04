const std = @import("std");
const abi = @import("abi");
const gpa = @import("../mem/gpa.zig").allocator;
const IrqSpinlock = @import("../sync/IrqSpinlock.zig");
const Object = @import("Object.zig");
const Port = @This();
const assert = std.debug.assert;

obj: Object,
lock: IrqSpinlock = .init,
closing: bool = false,
first_waiting: ?*Packet,
first_queued: ?*Packet,
last_queued: ?*Packet,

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
                signal.obj.release();
                gpa.destroy(signal);
            },
        }
    }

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

    if (port.first_queued == null) {
        port.obj.updateSignals(.{ .readable = true }, .{});
    }

    packet.prev = port.last_queued;
    if (port.last_queued) |prev| {
        prev.next = packet;
    } else {
        port.first_queued = packet;
    }

    port.last_queued = packet;
}

pub fn popQueued(port: *Port) ?*Packet {
    const l = port.lock.lock();
    defer l.unlock();

    const packet = port.first_queued orelse return null;
    if (packet.next) |next| {
        next.prev = null;
    } else {
        port.last_queued = null;
        port.obj.updateSignals(.{}, .{ .readable = true });
    }

    port.first_queued = packet.next;
    return packet;
}
