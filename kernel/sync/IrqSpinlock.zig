const std = @import("std");
const options = @import("options");
const arch = @import("../arch/arch.zig").current;
const builtin = @import("builtin");
const IrqSpinlock = @This();

status: std.atomic.Value(Status),

pub const init: IrqSpinlock = .{ .status = .init(.unlocked) };

const Status = enum(u8) {
    unlocked = 0,
    locked = 1,
};

pub fn tryLock(sl: *IrqSpinlock) ?Lock {
    const int = arch.interrupt.popDisable();

    if (sl.status.cmpxchgStrong(.unlocked, .locked, .acquire, .monotonic) == null) {
        return .{
            .sl = sl,
            .int_enable = int,
        };
    } else {
        arch.interrupt.set(int);
        return null;
    }
}

pub fn lock(sl: *IrqSpinlock) Lock {
    while (true) {
        const int = arch.interrupt.popDisable();
        const result = sl.status.cmpxchgWeak(.unlocked, .locked, .acquire, .monotonic) orelse {
            @branchHint(.likely);

            return .{
                .sl = sl,
                .int_enable = int,
            };
        };

        if (options.single_core and result == .locked) @panic("deadlock");

        arch.interrupt.set(int);
        while (sl.status.load(.monotonic) == .locked) {
            if (builtin.is_test) @panic("");
            std.atomic.spinLoopHint();
        }
    }
}

pub fn lockNoPreserveInt(sl: *IrqSpinlock) void {
    arch.interrupt.assertDisabled();

    while (true) {
        const result = sl.status.cmpxchgWeak(.unlocked, .locked, .acquire, .monotonic) orelse {
            @branchHint(.likely);
            return;
        };

        if (options.single_core and result == .locked) @panic("deadlock");
        while (sl.status.load(.monotonic) == .locked) std.atomic.spinLoopHint();
    }
}

pub fn unlockNoPreserveInt(sl: *IrqSpinlock) void {
    arch.interrupt.assertDisabled();
    std.debug.assert(sl.status.load(.monotonic) == .locked);
    sl.status.store(.unlocked, .release);
}

pub const Lock = struct {
    sl: *IrqSpinlock,
    int_enable: bool,

    pub fn unlock(l: Lock) void {
        std.debug.assert(!arch.interrupt.isEnabled());
        std.debug.assert(l.sl.status.load(.monotonic) == .locked);
        l.sl.status.store(.unlocked, .release);
        arch.interrupt.set(l.int_enable);
    }
};
