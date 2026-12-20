const std = @import("std");
const gdt = @import("gdt.zig");
const pmm = @import("../../mem/pmm.zig");
const arch = @import("x86_64.zig");
const Thread = @import("../../proc/Thread.zig");
const scheduler = @import("../../proc/scheduler.zig");
const mem = @import("../../mem/memory.zig");
const PerCpu = @import("../../PerCpu.zig");

pub const Fxsave = struct {
    data: [512]u8 align(16),

    pub const zero = blk: {
        var s: Fxsave = .{ .data = @splat(0) };
        std.mem.writeInt(u16, s.data[0..2], 0x037f, .little);
        std.mem.writeInt(u32, s.data[24..28], 0x1f80, .little);
        break :blk s;
    };

    pub inline fn save(state: *Fxsave) void {
        asm volatile (
            \\fxsave (%[addr])
            :
            : [addr] "r" (&state.data),
            : .{ .memory = true });
    }

    pub inline fn load(state: *const Fxsave) void {
        asm volatile (
            \\fxrstor (%[addr])
            :
            : [addr] "r" (&state.data),
            : .{
              // zig fmt: off
              .xmm0  = true, .xmm1  = true, .xmm2  = true, .xmm3  = true,
              .xmm4  = true, .xmm5  = true, .xmm6  = true, .xmm7  = true,
              .xmm8  = true, .xmm9  = true, .xmm10 = true, .xmm11 = true,
              .xmm12 = true, .xmm13 = true, .xmm14 = true, .xmm15 = true,
              .memory = true,
              // zig fmt: on
            });
    }
};

pub const exception_names = [_][]const u8{
    "divide error",
    "debug",
    "nmi",
    "breakpoint",
    "overflow",
    "bound range",
    "invalid opcode",
    "device not available",
    "double fault",
    "coprocessor overrun",
    "invalid tss",
    "segment not present",
    "stack fault",
    "general protection fault",
    "page fault",
    "reserved",
    "x87 fp error",
    "alignment check",
    "machine check",
    "simd fp error",
    "virtualization",
    "control protection",
};

pub const PerTask = struct {
    simd_state: Fxsave,

    pub const init: PerTask = .{ .simd_state = .zero };
};

pub const PerProcess = struct {
    io_map: [2]pmm.Index,
    running_cpu_mask: PerCpu.Mask,

    pub fn init(per_proc: *PerProcess) void {
        per_proc.* = .{
            .io_map = .{ pmm.onePage(), pmm.onePage() },
            .running_cpu_mask = .empty,
        };
    }

    pub fn deinit(per_proc: *PerProcess) void {
        for (&per_proc.io_map) |page| {
            if (page != pmm.zeroPage() and page != pmm.onePage()) pmm.freePage(page);
        }
    }
};

pub fn prepareThreadSwitch(prev: *Thread, next: *Thread) void {
    const pc = PerCpu.get();

    if (prev.proc != next.proc) {
        if (prev.proc) |proc| _ = proc.arch_specific.running_cpu_mask.unset(pc.id, .monotonic);
        if (next.proc) |proc| _ = proc.arch_specific.running_cpu_mask.set(pc.id, .seq_cst);
    }

    if (next.proc) |proc| {
        gdt.setIoMap(proc.arch_specific.io_map);
    }

    if (next == prev) return;
    const stack = next.stack.?;
    gdt.setKernelStackPtr(@intFromPtr(stack.ptr + stack.len));

    prev.arch_specific.simd_state.save();
    next.arch_specific.simd_state.load();

    const prev_as = if (prev.proc) |proc| proc.as else null;
    const next_as = if (next.proc) |proc| proc.as else null;

    if (prev_as != next_as) {
        if (prev_as) |as| _ = as.cpu_mask.unset(pc.id, .monotonic);
        if (next_as) |as| {
            _ = as.cpu_mask.set(pc.id, .seq_cst);
            as.table.use();
        } else {
            arch.paging.getGlobalKernelTable().use();
        }
    }
}

pub const State = extern struct {
    rbp: u64,

    rax: u64 = 0,
    rbx: u64 = 0,
    rcx: u64 = 0,
    rdx: u64 = 0,
    rsi: u64 = 0,
    rdi: u64 = 0,
    r8: u64 = 0,
    r9: u64 = 0,
    r10: u64 = 0,
    r11: u64 = 0,
    r12: u64 = 0,
    r13: u64 = 0,
    r14: u64 = 0,
    r15: u64 = 0,

    int_code: u64 = 0,
    error_code: u64 = 0,

    rip: u64,
    cs: u64 = 0x8,
    flags: Flags,
    rsp: u64,
    ss: u64 = 0x10,

    pub const zero = std.mem.zeroes(State);
    pub fn format(s: *align(1) const State, w: *std.Io.Writer) !void {
        const name = if (s.int_code < exception_names.len) exception_names[s.int_code] else "interrupt";
        try w.print(
            \\{s} (#{d}) err=0x{x}
            \\rip {x:0>16}  rsp {x:0>16}  rbp {x:0>16}
            \\rax {x:0>16}  rbx {x:0>16}  rcx {x:0>16}
            \\rdx {x:0>16}  rsi {x:0>16}  rdi {x:0>16}
            \\r8  {x:0>16}  r9  {x:0>16}  r10 {x:0>16}
            \\r11 {x:0>16}  r12 {x:0>16}  r13 {x:0>16}
            \\r14 {x:0>16}  r15 {x:0>16}
            \\cs {x:0>2} ss {x:0>2} rflags {x:0>8} [ {f} ]
            \\
        , .{
            // zig fmt: off
            name, s.int_code, s.error_code,
            s.rip, s.rsp, s.rbp,
            s.rax, s.rbx, s.rcx,
            s.rdx, s.rsi, s.rdi,
            s.r8,  s.r9,  s.r10,
            s.r11, s.r12, s.r13,
            s.r14, s.r15,
            s.cs,  s.ss,  @as(u64, @bitCast(s.flags)), s.flags,
            // zig fmt: on
        });
    }

    comptime {
        const Status = @TypeOf(scheduler.lock.status.raw);
        std.debug.assert(@sizeOf(Status) == 1);
        std.debug.assert(@backingInt(Status.unlocked) == 0);
    }

    // TODO: fix nmi after swapgs
    fn nakedRestore() callconv(.naked) noreturn {
        asm volatile (
            \\ popq %rbp
            \\ popq %rax
            \\ popq %rbx
            \\ popq %rcx
            \\ popq %rdx
            \\ popq %rsi
            \\ popq %rdi
            \\ popq %r8
            \\ popq %r9
            \\ popq %r10
            \\ popq %r11
            \\ popq %r12
            \\ popq %r13
            \\ popq %r14
            \\ popq %r15
            \\
            \\ addq $0x10, %rsp
            \\ testb $3, 8(%rsp)
            \\ jz 1f
            \\ swapgs
            \\ 1:
            \\ iretq
            :
            : [lock] "i" (&scheduler.lock.status.raw),
        );
    }

    // assumes task list lock is held
    pub fn restoreAndUnlock(state: *align(1) const State) noreturn {
        std.debug.assert(scheduler.lock.status.load(.monotonic) == .locked);

        asm volatile (
            \\ movb $0, %[lock:P](%rip)
            \\ jmp %[nakedRestore:P]
            :
            : [state] "{rsp}" (state),
              [lock] "i" (&scheduler.lock.status.raw),
              [nakedRestore] "i" (&nakedRestore),
            : .{ .memory = true });

        unreachable;
    }

    pub fn restore(state: *align(1) const State) noreturn {
        arch.interrupt.assertDisabled();

        asm volatile (
            \\ jmp %[nakedRestore:P]
            :
            : [state] "{rsp}" (state),
              [nakedRestore] "i" (&nakedRestore),
            : .{ .memory = true });

        unreachable;
    }

    // assumes task list lock is held
    // assumes interrupts are disabled
    pub fn saveAndRestore(new: *align(1) const State, old: *?*align(1) State) void {
        std.debug.assert(scheduler.lock.status.load(.monotonic) == .locked);

        asm volatile (
            \\ mov %rsp, %rcx
            \\
            \\ push $0x10
            \\ push %rcx
            \\ pushfq
            \\ push $0x8
            \\ lea 1f(%rip), %rdx
            \\ push %rdx
            \\ push $0
            \\ push $0
            \\ subq $112, %rsp
            \\ push %rbp
            \\
            \\ mov %rsp, (%rax)
            \\ mov %rbx, %rsp
            \\ movb $0, %[lock:P](%rip)
            \\ jmp %[nakedRestore:P]
            \\ 1:
            :
            : [old] "{rax}" (old),
              [new_base] "{rbx}" (new),
              [lock] "i" (&scheduler.lock.status.raw),
              [nakedRestore] "i" (&nakedRestore),
            : .{
              // zig fmt: off
                .rax = true, .rcx = true, .rdx = true, .rbx = true, .rsi = true, .rdi = true,
                .r8  = true, .r9  = true, .r10 = true, .r11 = true, .r12 = true, .r13 = true,
                .r14 = true, .r15 = true,

                .mm0 = true, .mm1 = true, .mm2 = true, .mm3 = true,
                .mm4 = true, .mm5 = true, .mm6 = true, .mm7 = true,

                .zmm0  = true, .zmm1  = true, .zmm2  = true, .zmm3  = true,
                .zmm4  = true, .zmm5  = true, .zmm6  = true, .zmm7  = true,
                .zmm8  = true, .zmm9  = true, .zmm10 = true, .zmm11 = true,
                .zmm12 = true, .zmm13 = true, .zmm14 = true, .zmm15 = true,
                .zmm16 = true, .zmm17 = true, .zmm18 = true, .zmm19 = true,
                .zmm20 = true, .zmm21 = true, .zmm22 = true, .zmm23 = true,
                .zmm24 = true, .zmm25 = true, .zmm26 = true, .zmm27 = true,
                .zmm28 = true, .zmm29 = true, .zmm30 = true, .zmm31 = true,

                .fpsr = true,
                .fpcr = true,
                .mxcsr = true,
                .rflags = true,
                .dirflag = true,
                .memory = true,
                // zig fmt: on
            });
    }
};

pub const thread_callconv: std.lang.CallingConvention = .{ .x86_64_sysv = .{} };
const ThreadInitInfo = struct {
    entry: usize,
    stack_top: usize,
    arg: usize,
};

pub fn getInitThreadFrame(info: ThreadInitInfo) State {
    return .{
        .rbp = 0,
        .rip = info.entry,
        .flags = .{ .IF = true },
        .rsp = (info.stack_top & ~@as(usize, 15)) - 8,
        .rdi = info.arg,
    };
}

const UserThreadInfo = struct {
    entry: usize,
    args: [6]usize,
    sp: usize,
};

pub fn getUserThreadFrame(info: UserThreadInfo) State {
    return .{
        .rip = info.entry,
        .flags = .{ .IF = true },
        .rbp = 0,
        .rsp = info.sp,
        .cs = 0x23,
        .ss = 0x1b,
        .rdi = info.args[0],
        .rsi = info.args[1],
        .rdx = info.args[2],
        .rcx = info.args[3],
        .r8 = info.args[4],
        .r9 = info.args[5],
    };
}

pub const Flags = packed struct(u64) {
    CF: bool = false,
    _1: bool = true,
    PF: bool = false,
    _3: bool = false,
    AF: bool = false,
    _5: bool = false,
    ZF: bool = false,
    SF: bool = false,
    TF: bool = false,
    IF: bool = false,
    DF: bool = false,
    OF: bool = false,
    IOPL: u2 = 0,
    NT: bool = false,
    _15: bool = false,
    RF: bool = false,
    VM: bool = false,
    AC: bool = false,
    VIF: bool = false,
    VIP: bool = false,
    ID: bool = false,
    _22_63: u42 = 0,

    pub const format = flagsFormat(Flags);
};

pub fn halt() void {
    asm volatile ("hlt");
}

pub fn spinWait() noreturn {
    while (true) {
        halt();
    }
}

pub fn memoryBarrier() void {
    asm volatile ("mfence" ::: .{ .memory = true });
}

pub fn readMsr(msr: u32) u64 {
    var high: u32 = undefined;
    var low: u32 = undefined;

    asm volatile (
        \\rdmsr
        : [low] "={eax}" (low),
          [high] "={edx}" (high),
        : [msr] "{ecx}" (msr),
        : .{});

    return @as(u64, high) << 32 | low;
}

pub fn writeMsr(msr: u32, value: u64) void {
    const high: u32 = @intCast(value >> 32);
    const low: u32 = @truncate(value);

    asm volatile (
        \\wrmsr
        :
        : [msr] "{ecx}" (msr),
          [low] "{eax}" (low),
          [high] "{edx}" (high),
        : .{ .memory = true });
}

pub const CpuId = struct {
    eax: u32,
    ebx: u32,
    ecx: u32,
    edx: u32,

    pub const zeroed: CpuId = .{ .eax = 0, .ebx = 0, .ecx = 0, .edx = 0 };
};

pub fn cpuid(leaf: u32, sub_leaf: u32) CpuId {
    var a: u32 = undefined;
    var b: u32 = undefined;
    var c: u32 = undefined;
    var d: u32 = undefined;

    asm volatile (
        \\ cpuid
        : [a] "={eax}" (a),
          [b] "={ebx}" (b),
          [c] "={ecx}" (c),
          [d] "={edx}" (d),
        : [eax] "{eax}" (leaf),
          [ecx] "{ecx}" (sub_leaf),
    );

    return .{ .eax = a, .ebx = b, .ecx = c, .edx = d };
}

pub fn rdtsc() u64 {
    var low: u32 = undefined;
    var high: u32 = undefined;

    asm volatile (
        \\ rdtsc
        : [low] "={eax}" (low),
          [high] "={edx}" (high),
    );

    return @as(u64, high) << 32 | low;
}

pub fn rdtscOrdered() u64 {
    var low: u32 = undefined;
    var high: u32 = undefined;

    asm volatile (
        \\ lfence
        \\ rdtsc
        : [low] "={eax}" (low),
          [high] "={edx}" (high),
        :
        : .{ .memory = true });

    return @as(u64, high) << 32 | low;
}

pub fn getPerCpu() *PerCpu {
    return asm volatile (
        \\ movq %%gs:0, %[result]
        : [result] "=r" (-> *PerCpu),
    );
}

const per_cpu_gs_base_offset = @offsetOf(PerCpu, "arch_specific") + @offsetOf(arch.CpuLocal, "per_cpu");
const preempt_counter_gs_base_offset = @offsetOf(PerCpu, "thread") + @offsetOf(Thread.CpuLocal, "preempt_disable_count") - per_cpu_gs_base_offset;
pub fn disablePreemption() void {
    asm volatile (
        \\ incl %gs:%[offset:c]
        :
        : [offset] "i" (preempt_counter_gs_base_offset),
        : .{ .memory = true });
}

pub fn enablePreemption() void {
    const int = arch.interrupt.popDisable();
    const pc = PerCpu.get();
    std.debug.assert(pc.thread.preempt_disable_count != 0);
    pc.thread.preempt_disable_count -= 1;

    if (int and pc.thread.preempt_disable_count == 0 and pc.thread.should_preempt) {
        pc.thread.should_preempt = false;
        scheduler.schedule(.ready);
    }

    if (int) arch.interrupt.enable();
}

pub const msrs = struct {
    pub const gs_base = 0xc000_0101;
    pub const kernel_gs_base = 0xc000_0102;
    pub const fs_base = 0xc000_0100;
    pub const efer = 0xc000_0080;
    pub const apic_base = 0x1b;
};

pub const Cr0 = packed struct(u64) {
    pe: bool = false,
    mp: bool = false,
    em: bool = false,
    ts: bool = false,
    et: bool = false,
    ne: bool = false,
    reserved: u10 = 0,
    wp: bool = false,
    reserved2: u1 = 0,
    am: bool = false,
    reserved3: u10 = 0,
    nw: bool = false,
    cd: bool = false,
    pg: bool = false,
    reserved4: u32 = 0,

    pub const format = flagsFormat(Cr0);
    pub fn get() Cr0 {
        return asm volatile ("mov %%cr0, %[reg]"
            : [reg] "=r" (-> Cr0),
        );
    }

    pub fn set(cr0: Cr0) void {
        asm volatile ("mov %[reg], %%cr0"
            :
            : [reg] "r" (cr0),
            : .{ .memory = true });
    }
};

pub const Cr4 = packed struct(u64) {
    vme: bool = false,
    pvi: bool = false,
    tsd: bool = false,
    de: bool = false,
    pse: bool = false,
    pae: bool = false,
    mce: bool = false,
    pge: bool = false,
    pce: bool = false,
    osfxsr: bool = false,
    osxmmexcpt: bool = false,
    umip: bool = false,
    la57: bool = false,
    vmxe: bool = false,
    smxe: bool = false,
    reserved: u1 = 0,
    fsgsbase: bool = false,
    pcide: bool = false,
    osxsave: bool = false,
    reserved2: u1 = 0,
    smep: bool = false,
    smap: bool = false,
    pke: bool = false,
    cet: bool = false,
    pks: bool = false,
    reserved3: u39 = 0,

    pub const format = flagsFormat(Cr4);
    pub fn get() Cr4 {
        return asm volatile ("mov %%cr4, %[reg]"
            : [reg] "=r" (-> Cr4),
        );
    }

    pub fn set(cr4: Cr4) void {
        asm volatile ("mov %[reg], %%cr4"
            :
            : [reg] "r" (cr4),
            : .{ .memory = true });
    }
};

pub const Efer = packed struct(u64) {
    sce: bool = false,
    reserved: u7 = 0,
    lme: bool = false,
    reserved2: u1 = 0,
    lma: bool = false,
    nxe: bool = false,
    reserved3: u52 = 0,

    pub const format = flagsFormat(Efer);
};

fn flagsFormat(T: type) fn (T, *std.Io.Writer) std.Io.Writer.Error!void {
    return struct {
        fn format(flags: T, w: *std.Io.Writer) !void {
            var first: bool = true;
            const info = @typeInfo(T).@"struct";
            inline for (info.field_names, info.field_types) |name, Field| {
                if (Field == bool and name[0] != '_' and @field(flags, name)) {
                    if (!first) try w.writeAll(" ");
                    first = false;
                    try w.writeAll(name);
                }
            }
        }
    }.format;
}
