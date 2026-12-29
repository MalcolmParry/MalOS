const std = @import("std");
const PerCpu = @import("../PerCpu.zig");
const arch = @import("../arch/arch.zig").current;
const IrqSpinlock = @import("../sync/IrqSpinlock.zig");
const assert = std.debug.assert;
const Thread = @import("Thread.zig");
const boot_info = @import("../boot_info.zig");
const stack_alloc = @import("../mem/stack_alloc.zig");

pub var idle_mask: PerCpu.Mask = .empty;
pub var lock: IrqSpinlock = .init;

var ready_list: std.DoublyLinkedList = .{};
var sleeping_list: std.DoublyLinkedList = .{};

var reaper: *Thread = undefined;
var dying_list: std.DoublyLinkedList = .{};

pub fn init() !void {
    const idle_thread = try Thread.spawn(idleThread, .{});
    unlinkReady(idle_thread);
    idle_thread.state = .{ .ready = .{} };
    PerCpu.bsp.thread.idle = idle_thread;

    reaper = try Thread.spawn(reaperThread, .{});

    const boot: *Thread = try .create(null);
    boot.state = .running;
    boot.stack = boot_info.boot_stack;
    PerCpu.bsp.thread.current = boot;
}

pub fn initAp(cpu_local: *Thread.CpuLocal) !void {
    const idle_thread = try Thread.spawn(idleThread, .{});
    unlinkReady(idle_thread);
    idle_thread.state = .{ .ready = .{} };

    const boot: *Thread = try .create(null);
    try boot.maybeAllocStackLocked();
    boot.state = .running;

    cpu_local.* = .{
        .idle = idle_thread,
        .current = boot,
    };
}

pub fn preempt(state: *align(1) arch.cpu.State) noreturn {
    arch.interrupt.disable();
    const pc = PerCpu.get();
    if (pc.thread.preempt_disable_count > 0) {
        pc.thread.should_preempt = true;
        state.restore();
    }

    pc.thread.should_preempt = false;
    lock.lockNoPreserveInt();

    const now = arch.time.getBootNsOrdered();
    wakeSleeping(now);

    const last = pc.thread.current;
    assert(last.state == .running);
    last.cpu_state = state;

    if (last == PerCpu.get().thread.idle) {
        last.state = .{ .ready = .{} };
    } else {
        linkReady(last);
    }

    const next = chooseThread(now);
    prepareThreadSwitch(now, last, next);

    const s = next.cpu_state.?;
    next.cpu_state = null;
    s.restoreAndUnlock();
}

/// returns true if the context switch happened
pub fn scheduleLocked(now: u64) bool {
    const last = Thread.current();
    const next = chooseThread(now);

    if (next == last) {
        const pc = PerCpu.get();
        setPreemptionTimer(now, next == pc.thread.idle);
        return false;
    }

    prepareThreadSwitch(now, last, next);
    const s = next.cpu_state.?;
    next.cpu_state = null;
    s.saveAndRestore(&last.cpu_state);
    return true;
}

pub fn yield() void {
    const l = lock.lock();

    const last = Thread.current();
    assert(last.state == .running);

    if (last == PerCpu.get().thread.idle) {
        last.state = .{ .ready = .{} };
    } else {
        linkReady(last);
    }

    if (scheduleLocked(arch.time.getBootNs())) {
        if (l.int_enable) arch.interrupt.enable();
    } else {
        l.unlock();
    }
}

pub fn blockLocked() void {
    const last = Thread.current();
    assert(last.state == .running);
    last.state = .blocked;

    const switched = scheduleLocked(arch.time.getBootNs());
    assert(switched);
}

pub fn sleepUntilLocked(deadline_ns: u64) void {
    const now = arch.time.getBootNs();
    if (deadline_ns <= now) {
        lock.unlockNoPreserveInt();
        return;
    }

    const last = Thread.current();
    assert(last.state == .running);
    linkSleeping(last, deadline_ns);

    const switched = scheduleLocked(now);
    assert(switched);
}

pub fn exit() noreturn {
    const last = Thread.current();
    last.obj.updateSignals(.{ .terminated = true }, .{});

    _ = lock.lock();
    assert(last.state == .running);
    last.state = .{ .dying = .{} };
    dying_list.append(&last.state.dying);
    if (reaper.state != .running) wakeLocked(reaper);

    _ = scheduleLocked(arch.time.getBootNs());
    unreachable;
}

pub fn wake(thread: *Thread) void {
    const l = lock.lock();
    defer l.unlock();
    wakeLocked(thread);
}

pub fn wakeLocked(thread: *Thread) void {
    switch (thread.state) {
        .blocked => {},
        .sleeping => sleeping_list.remove(&thread.state.sleeping.node),
        else => return,
    }

    linkReady(thread);
    rescheduleFirstIdle();
}

fn updateIdleState(next: *Thread) void {
    const pc = PerCpu.get();
    _ = idle_mask.unset(pc.id, .monotonic);
    rescheduleFirstIdle();
    if (next == pc.thread.idle) _ = idle_mask.set(pc.id, .monotonic);
}

pub fn rescheduleFirstIdle() void {
    if (ready_list.first == null) return;
    if (idle_mask.findFirstAndUnset()) |cpu| blk: {
        if (cpu == PerCpu.get().id) break :blk;
        arch.sendRescheduleIpi(cpu);
    }
}

fn prepareThreadSwitch(now: u64, prev: *Thread, next: *Thread) void {
    const pc = PerCpu.get();
    pc.thread.current = next;
    updateIdleState(next);

    arch.cpu.prepareThreadSwitch(prev, next);
    setPreemptionTimer(now, next == pc.thread.idle);
}

/// assumes lock is held
fn setPreemptionTimer(now: u64, is_idle: bool) void {
    const default_idle_time = 10 * std.time.ns_per_ms;

    if (is_idle) if (sleeping_list.first) |node| {
        const t = threadFromNode(node, .sleeping);
        arch.time.setTimerNs(@min(t.state.sleeping.until_ns - now, default_idle_time));
        return;
    };

    arch.time.setTimerNs(10 * std.time.ns_per_ms);
}

/// assumes lock is held
fn wakeSleeping(now: u64) void {
    while (true) {
        const node = sleeping_list.first orelse break;
        const t = threadFromNode(node, .sleeping);
        if (t.state.sleeping.until_ns > now) break;

        _ = sleeping_list.popFirst();
        linkReady(t);
    }
}

/// assumes lock is held
fn chooseThread(now: u64) *Thread {
    wakeSleeping(now);

    if (ready_list.popFirst()) |node| {
        const thread = threadFromNode(node, .ready);
        thread.state = .running;
        return thread;
    }

    const thread = PerCpu.get().thread.idle;
    assert(thread.state == .ready);
    thread.state = .running;
    return thread;
}

/// assumes lock is held
pub fn linkReady(t: *Thread) void {
    t.state = .{ .ready = .{} };
    ready_list.append(&t.state.ready);
}

/// assumes task list lock is held
fn unlinkReady(t: *Thread) void {
    assert(t.state == .ready);
    ready_list.remove(&t.state.ready);
    t.state = undefined;
}

/// assumes task list lock is held
fn linkSleeping(t: *Thread, deadline_ns: u64) void {
    t.state = .{ .sleeping = .{
        .node = .{},
        .until_ns = deadline_ns,
    } };

    var next_node = sleeping_list.first orelse {
        sleeping_list.append(&t.state.sleeping.node);
        return;
    };

    while (true) {
        const next = threadFromNode(next_node, .sleeping);
        if (next.state.sleeping.until_ns <= deadline_ns) {
            if (next_node.next) |x| {
                next_node = x;
                continue;
            }

            sleeping_list.append(&t.state.sleeping.node);
            return;
        }

        sleeping_list.insertBefore(next_node, &t.state.sleeping.node);
        return;
    }
}

fn threadFromNode(node: *std.DoublyLinkedList.Node, comptime state_tag: std.meta.Tag(Thread.State)) *Thread {
    switch (state_tag) {
        .initial, .running, .blocked, .dead => @compileError("bad state"),
        .ready, .dying => {
            const state: *Thread.State = @alignCast(@fieldParentPtr(@tagName(state_tag), node));
            const thread: *Thread = @alignCast(@fieldParentPtr("state", state));
            return thread;
        },
        .sleeping => {
            const sleeping: *Thread.State.Sleeping = @alignCast(@fieldParentPtr("node", node));
            const state: *Thread.State = @alignCast(@fieldParentPtr("sleeping", sleeping));
            const thread: *Thread = @alignCast(@fieldParentPtr("state", state));
            return thread;
        },
    }
}

fn idleThread() noreturn {
    arch.spinWait();
}

fn reaperThread() noreturn {
    while (true) {
        const l = lock.lock();
        const node = dying_list.popFirst() orelse {
            blockLocked();
            arch.interrupt.enable();
            continue;
        };

        const t = threadFromNode(node, .dying);
        t.state = .dead;
        l.unlock();

        if (t.proc) |proc| {
            t.proc = null;
            proc.unlinkLiveThread(t);
            proc.obj.release();
        }

        if (t.stack.?.ptr != boot_info.boot_stack.ptr) stack_alloc.free(t.stack.?);
        t.stack = null;
        t.obj.release();
    }
}
