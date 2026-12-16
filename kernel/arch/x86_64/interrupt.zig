const std = @import("std");
const builtin = @import("builtin");
const options = @import("options");
const mem = @import("../../mem/memory.zig");
const arch = @import("x86_64.zig");
const apic = @import("apic.zig");
const scheduler = @import("../../proc/scheduler.zig");
const Thread = @import("../../proc/Thread.zig");
const syscall = @import("../../syscall.zig");
const abi = @import("abi").syscall;
const user_copy = @import("user_copy.zig");
const KLog = @import("../../object/KLog.zig");
const PerCpu = @import("../../PerCpu.zig");

const debug = switch (builtin.mode) {
    .ReleaseFast, .ReleaseSmall => false,
    .Debug, .ReleaseSafe => true,
};

const IDT = packed struct {
    // part of the ISR ptr
    offset1: u16,
    /// code segment to use
    selector: u16 = 8,
    ist: u3,
    padding3: u5 = 0,
    gate_type: GateType,
    padding1: u1 = 0,
    /// ring 0 for kernel, 3 for userspace
    dpl: u2,
    present: bool,
    offset2: u16,
    offset3: u32,
    padding2: u32 = 0,
};

const IDTR = extern struct {
    size: u16,
    base: *[256]IDT align(2),
};

const GateType = enum(u4) {
    interrupt = 0b1110,
    trap = 0b1111,
    task = 0b0101,
};

var idts: [256]IDT = undefined;
var idtr: IDTR = undefined;

pub fn enable() void {
    if (builtin.is_test) return;
    asm volatile ("sti");
}

pub fn disable() void {
    if (builtin.is_test) return;
    asm volatile ("cli");
}

pub fn assertEnabled() void {
    if (!debug) return;
    if (!isEnabled()) unreachable;
}

pub fn assertDisabled() void {
    if (!debug) return;
    if (isEnabled()) unreachable;
}

pub fn isEnabled() bool {
    if (builtin.is_test) return false;

    const rflags = asm volatile (
        \\ pushfq
        \\ popq %[flags]
        : [flags] "=r" (-> arch.cpu.Flags),
    );

    return rflags.IF;
}

pub fn popDisable() bool {
    const enabled = isEnabled();
    disable();
    return enabled;
}

pub fn set(enabled: bool) void {
    if (enabled) {
        enable();
    } else {
        disable();
    }
}

fn setupIDT(index: u8, isr_type: GateType, dpl: u2, present: bool) void {
    const isr_ptr = stub_table[index];
    const isr_int: u64 = @intFromPtr(isr_ptr);

    idts[index] = .{
        .offset1 = @truncate(isr_int),
        .offset2 = @truncate(isr_int >> 16),
        .offset3 = @truncate(isr_int >> 32),
        .ist = 0,
        .gate_type = isr_type,
        .dpl = dpl,
        .present = present,
    };
}

pub fn init() void {
    for (0..256) |i| {
        setupIDT(@intCast(i), .interrupt, 0, true);
    }

    setupIDT(0x80, .interrupt, 3, true);

    idtr.size = @sizeOf([256]IDT) - 1;
    idtr.base = &idts;
    initAp();
}

pub fn initAp() void {
    asm volatile ("lidt (%%rax)"
        :
        : [idtr] "{rax}" (&idtr),
    );
}

const PageFaultFlags = packed struct(u64) {
    present: bool,
    write_fault: bool,
    user_mode_fault: bool,
    reserved: u1,
    instruction_fetch_fault: bool,
    unused: u59,
};

fn handler(state: *align(1) arch.cpu.State) callconv(.{ .x86_64_sysv = .{} }) noreturn {
    arch.interrupt.assertDisabled();

    switch (state.int_code) {
        0...31 => handleException(state),
        0x20, apic.timer_int_vec => {
            apic.eoi(0);
            scheduler.preempt(state);
        },
        0x80 => {
            arch.interrupt.enable();

            const args: [7]usize = .{
                state.rax,
                state.rdi,
                state.rsi,
                state.rdx,
                state.r10,
                state.r8,
                state.r9,
            };

            if (options.strace) {
                std.log.info("thread 0x{x} syscall {{\x1b[94m.{s}\x1b[m (#{}), {}, {}, {}, {}, {}, {}}}", .{
                    @intFromPtr(Thread.current()),
                    if (std.enums.fromInt(abi.Syscall, args[0])) |x| @tagName(x) else "invalid",
                    args[0],
                    args[1],
                    args[2],
                    args[3],
                    args[4],
                    args[5],
                    args[6],
                });
            }

            const result = syscall.handler(args);
            if (options.strace) {
                std.log.info("thread 0x{x} syscall ret = {{\x1b[92m.{s}\x1b[m (#{}), {}, {}, {}}}", .{
                    @intFromPtr(Thread.current()),
                    @tagName(@as(abi.Status, @fromBackingInt(@intCast(result[0])))),
                    result[0],
                    result[1],
                    result[2],
                    result[3],
                });
            }

            state.rax = result[0];
            state.rdi = result[1];
            state.rsi = result[2];
            state.rdx = result[3];

            arch.interrupt.disable();
            state.restore();
        },
        apic.tlb_shootdown_int_vec => {
            arch.paging.tlbFlushOwnQueue();
            apic.eoi(0);
            state.restore();
        },
        apic.error_int_vec => apic.handleError(state),
        apic.reschedule_int_vec => {
            apic.eoi(0);
            scheduler.preempt(state);
        },
        apic.spurious_int_vec => state.restore(),
        else => {
            std.log.warn("unknown interrupt\n{f}", .{state});
            apic.eoi(0);
            state.restore();
        },
    }
}

fn handleException(state: *align(1) arch.cpu.State) noreturn {
    switch (state.int_code) {
        0x0e => {
            const fault_addr = asm volatile (
                \\ mov %%cr2, %[out]
                : [out] "=r" (-> usize),
            );

            if (fault_addr < arch.layout.max_user_addr) {
                arch.interrupt.enable();
                const handled = maybeHandleUserPageFault(state, fault_addr);
                arch.interrupt.disable();
                if (handled) state.restore();
            }

            // TODO: add exceptions
        },
        0x02 => if (apic.shutting_down.load(.monotonic) > 0) {
            _ = apic.shutting_down.fetchAdd(1, .release);
            arch.spinWait();
        },
        else => {},
    }

    arch.shutdownOtherCpus();
    KLog.reclaim();

    std.log.err("{f}", .{state});

    var buffer: [abi.max_klog_msg]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);

    var ctx: std.debug.cpu_context.Native = undefined;
    ctx.gprs.set(.rip, state.rip);
    ctx.gprs.set(.rbp, state.rbp);
    ctx.gprs.set(.rsp, state.rsp);

    std.debug.writeCurrentStackTrace(.{
        .context = &ctx,
        .allow_unsafe_unwind = true,
    }, .{ .writer = &writer, .mode = .escape_codes }) catch {};
    std.log.err("\n{s}", .{writer.buffered()});

    if (state.int_code == 0x0e) {
        const flags: PageFaultFlags = @bitCast(state.error_code);
        const cr2: usize = asm volatile (
            \\mov %%cr2, %[out]
            : [out] "=r" (-> usize),
        );

        std.log.err("page fault at 0x{x}\n{}", .{ cr2, flags });

        const indices = arch.paging.getIndicesFromVirtAddr(cr2);
        std.log.err("page table indices: {any}", .{indices});

        const l4 = arch.paging.getCurrentTable();
        if (l4.entries[indices[3]].getLowerSafe()) |l3| {
            std.log.err("l3 addr 0x{x}", .{@intFromPtr(l3)});

            if (l3.entries[indices[2]].getLowerSafe()) |l2| {
                std.log.err("l2 addr 0x{x}", .{@intFromPtr(l2)});

                if (l2.entries[indices[1]].getLowerSafe()) |l1| {
                    std.log.err("l1 addr 0x{x}, {x}", .{ @intFromPtr(l1), l2.entries[indices[1]].address });

                    const entry = l1.entries[indices[0]];
                    std.log.err("present: {}", .{entry.present});
                    std.log.err("phys addr: 0x{x}", .{@as(usize, entry.address) * 4096});
                }
            }
        }
    }

    arch.spinWait();
}

fn maybeHandleUserPageFault(state: *align(1) arch.cpu.State, fault_addr: usize) bool {
    const flags: PageFaultFlags = @bitCast(state.error_code);

    blk: {
        const as = Thread.current().proc.?.as;
        const vmar = &as.root_vmar;
        vmar.lock.lock();
        defer vmar.lock.unlock();

        const region = vmar.findLocked(fault_addr / mem.page_size) orelse break :blk;
        if (flags.write_fault and !region.flags.w or flags.instruction_fetch_fault and !region.flags.x) break :blk;
        const region_page_offset = fault_addr / mem.page_size - region.first_page;
        const vmo_page_offset = region_page_offset + region.vmo_first_page;

        const vmo = region.vmo;
        vmo.lock.lock();
        defer vmo.lock.unlock();

        if (flags.write_fault) {
            region.vmo.commitLocked(vmo_page_offset, 1) catch {
                // TODO: add exceptions
                @panic("oom");
            };
        }

        as.lock.lock();
        defer as.lock.unlock();

        arch.paging.mapVmoLocked(as.table, vmo, vmo_page_offset, fault_addr / mem.page_size, 1, .{
            .cache_mode = .full,
            .user = true,
            .writable = region.flags.w,
            .executable = region.flags.x,
            .global = false,
        }) catch {
            @panic("oom");
        };

        return true;
    }

    if (user_copy.maybeHandleFault(state, fault_addr)) return true;
    return false;
}

// TODO: fix nmi before swapgs
fn commonStub() callconv(.naked) void {
    asm volatile (
        \\ testb $3, 0x18(%rsp)
        \\ jz 1f
        \\ swapgs
        \\ 1:
        \\
        \\ pushq %r15
        \\ pushq %r14
        \\ pushq %r13
        \\ pushq %r12
        \\ pushq %r11
        \\ pushq %r10
        \\ pushq %r9
        \\ pushq %r8
        \\ pushq %rdi
        \\ pushq %rsi
        \\ pushq %rdx
        \\ pushq %rcx
        \\ pushq %rbx
        \\ pushq %rax
        \\ pushq %rbp
        \\
        \\ cld
        \\ xor %ebp, %ebp
        \\ movq %rsp, %rdi // 1st arg in rdi
        \\ andq $~15, %rsp
        \\ pushq $0
        \\ jmp %[handler:P]
        :
        : [handler] "i" (&handler),
    );
}

const Stub = fn () callconv(.naked) void;
const stub_table = blk: {
    var result: [256]*const Stub = undefined;

    for (0..256) |i| {
        result[i] = &generateInterruptStub(i);
    }

    break :blk result;
};

fn generateInterruptStub(comptime int_num: u8) Stub {
    return struct {
        fn func() callconv(.naked) void {
            if (int_num != 8 and !(int_num >= 10 and int_num <= 14) and int_num != 17 and int_num != 21) {
                asm volatile (
                    \\ pushq $0
                );
            }

            asm volatile (
                \\ pushq %[int_num]
                \\ jmp %[commonStub:P]
                :
                : [int_num] "n" (@as(u64, int_num)),
                  [commonStub] "i" (&commonStub),
            );
        }
    }.func;
}
