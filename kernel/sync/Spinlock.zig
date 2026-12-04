const std = @import("std");
const options = @import("options");
const arch = @import("../arch/arch.zig").current;
const builtin = @import("builtin");
const Spinlock = @This();

status: std.atomic.Value(Status),

pub const init: Spinlock = .{ .status = .init(.unlocked) };

const Status = enum(u8) {
    unlocked = 0,
    locked = 1,
};

pub fn tryLock(sl: *Spinlock) bool {
    arch.disablePreemption();

    if (sl.status.cmpxchgStrong(.unlocked, .locked, .acquire, .monotonic) == null) {
        return true;
    } else {
        arch.enablePreemption();
        return false;
    }
}

pub fn lock(sl: *Spinlock) void {
    while (true) {
        arch.disablePreemption();
        const result = sl.status.cmpxchgWeak(.unlocked, .locked, .acquire, .monotonic) orelse {
            @branchHint(.likely);
            return;
        };

        if (options.single_core and result == .locked) @panic("deadlock");

        arch.enablePreemption();
        while (sl.status.load(.monotonic) == .locked) {
            if (options.single_core) @panic("deadlock");
            std.atomic.spinLoopHint();
        }
    }
}

pub fn unlock(sl: *Spinlock) void {
    std.debug.assert(sl.status.load(.monotonic) == .locked);
    sl.status.store(.unlocked, .release);
    arch.enablePreemption();
}
