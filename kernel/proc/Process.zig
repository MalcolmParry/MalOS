const std = @import("std");
const arch = @import("../arch/arch.zig").current;
const IrqSpinlock = @import("../sync/IrqSpinlock.zig");
const Object = @import("../object/Object.zig");
const HandleTable = @import("HandleTable.zig");
const Vmar = @import("../object/Vmar.zig");
const Thread = @import("Thread.zig");
const PerCpu = @import("../PerCpu.zig");
const gpa = @import("../mem/gpa.zig").allocator;
const Process = @This();

obj: Object,
handle_table: *HandleTable,
arch_specific: arch.cpu.PerProcess,
as: *Vmar.AddressSpace,

lock: IrqSpinlock,
/// owned by lock
state: State,
/// owned by lock
first_thread: ?*Thread,
running_cpu_mask: PerCpu.Mask,

pub const State = enum {
    initial,
    running,
    dead,
};

pub fn create() !*Process {
    const as = try Vmar.AddressSpace.create();
    errdefer as.root_vmar.obj.release();

    const proc = try gpa.create(Process);
    errdefer gpa.destroy(proc);

    const htable = try HandleTable.init();
    errdefer htable.deinit();

    proc.* = .{
        .obj = .{
            .kind = .process,
            .ref_count = .init(1),
            .id = Object.allocId(),
            .signals = .{},
        },
        .handle_table = htable,
        .arch_specific = undefined,
        .as = as,

        .lock = .init,
        .state = .initial,
        .first_thread = null,
        .running_cpu_mask = .empty,
    };

    proc.arch_specific.init();
    errdefer proc.arch_specific.deinit();
    return proc;
}

pub fn destroy(proc: *Process) void {
    std.debug.assert(proc.obj.ref_count.load(.monotonic) == 0);

    if (proc.state == .initial) {
        proc.handle_table.deinit(proc.obj.id);
        proc.arch_specific.deinit();
        proc.as.root_vmar.obj.release();
    }

    gpa.destroy(proc);
}

/// must be holding scheduler.lock
pub fn linkLiveThread(proc: *Process, thread: *Thread) !void {
    const l = proc.lock.lock();
    defer l.unlock();
    if (proc.state == .dead) return error.BadState;

    if (proc.state == .initial) proc.state = .running;
    if (proc.first_thread) |next| next.prev_sibling = thread;
    thread.next_sibling = proc.first_thread;
    proc.first_thread = thread;
}

pub fn unlinkLiveThread(proc: *Process, thread: *Thread) void {
    const l = proc.lock.lock();
    std.debug.assert(proc.state == .running);

    if (thread.next_sibling) |next| next.prev_sibling = thread.prev_sibling;
    if (thread.prev_sibling) |prev| {
        prev.next_sibling = thread.next_sibling;
    } else {
        proc.first_thread = thread.next_sibling;
    }

    if (proc.first_thread != null) {
        l.unlock();
        return;
    }

    proc.state = .dead;
    l.unlock();

    const l2 = proc.handle_table.lock.lock();
    l2.unlock();
    proc.handle_table.deinit(proc.obj.id);
    proc.arch_specific.deinit();
    proc.as.root_vmar.obj.release();
}
