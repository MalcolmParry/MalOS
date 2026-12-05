const std = @import("std");
const gdt = @import("gdt.zig");
const mem = @import("../../mem/memory.zig");
const pmm = @import("../../mem/pmm.zig");
const arch = @import("x86_64.zig");
const boot_info = @import("../../boot_info.zig");
const virt_layout = @import("../../mem/virt_layout.zig");
const apic = @import("apic.zig");
const IrqSpinlock = @import("../../sync/IrqSpinlock.zig");
const PerCpu = @import("../../PerCpu.zig");
const Vmo = @import("../../object/Vmo.zig");

pub const Entry = packed struct(u64) {
    present: bool,
    writable: bool,
    user: bool,
    write_through: bool,
    disable_cache: bool,
    /// cpu sets this, should be set to false by default
    accessed: bool = false,
    /// cpu sets this, should be set to false by default
    dirty: bool = false,
    huge: bool,
    global: bool,
    available: u3 = 0,
    address: u40, // address divided by 4096
    available2: u7 = 0,
    prot_key: u4 = 0,
    disable_execute: bool,

    const blank: Entry = .{
        .present = false,
        .writable = false,
        .user = false,
        .write_through = false,
        .disable_cache = false,
        .huge = false,
        .global = false,
        .address = 0,
        .disable_execute = false,
    };

    pub fn getPhysAddr(entry: Entry) *mem.PhysPage {
        return @ptrFromInt(entry.address * 4096);
    }

    /// only use if this entry isn't a leaf
    pub fn getLower(entry: Entry) *Table {
        std.debug.assert(entry.present);
        std.debug.assert(!entry.huge);
        return @ptrFromInt(entry.address * 4096 + mem.direct_map_base);
    }

    pub fn getLowerSafe(entry: Entry) ?*Table {
        if (!entry.present) return null;
        if (entry.huge) return null;
        return entry.getLower();
    }
};

/// table | table maps | entry maps
/// l1    | 2   mb     | 4   kb
/// l2    | 1   gb     | 2   mb
/// l3    | 512 gb     | 1   gb
/// l4    | 256 tb     | 512 gb
pub const Table = extern struct {
    pub const Index = u9;

    entries: [512]Entry align(4096),

    comptime {
        std.debug.assert(@sizeOf(Table) == 4096);
        std.debug.assert(@alignOf(Table) == 4096);
    }

    pub fn use(table: *Table) void {
        const new: u64 = table.physPage().toAddr();
        const old = getCr3();
        if (new != old) setCr3(new);
    }

    pub fn physPage(table: *Table) pmm.Index {
        return .fromDirect(@ptrCast(table));
    }

    fn clear(table: *Table) void {
        @memset(&table.entries, .blank);
    }

    const Level = enum(u2) {
        l1,
        l2,
        l3,
        l4,
    };
};

fn allocTable() !*Table {
    const phys = try pmm.allocPage();
    return @ptrCast(phys.toDirectMap());
}

fn getOrCreateTable(entry: *Entry) !*Table {
    if (entry.present) return entry.getLower();

    const table = try allocTable();
    table.clear();

    entry.* = .{
        .present = true,
        .writable = true,
        .user = true,
        .write_through = false,
        .disable_cache = false,
        .huge = false,
        .global = false,
        .address = @backingInt(table.physPage()),
        .disable_execute = false,
    };

    return table;
}

pub fn walk(l4: *Table, page_index: usize) *Table {
    const il2 = (page_index >> 9) & 0x1ff;
    const il3 = (page_index >> 18) & 0x1ff;
    const il4 = (page_index >> 27) & 0x1ff;

    const l3 = l4.entries[il4].getLower();
    const l2 = l3.entries[il3].getLower();
    const l1 = l2.entries[il2].getLower();
    return l1;
}

pub fn safeWalk(l4: *Table, page_index: usize) ?*Table {
    const il2 = (page_index >> 9) & 0x1ff;
    const il3 = (page_index >> 18) & 0x1ff;
    const il4 = (page_index >> 27) & 0x1ff;

    const l3 = l4.entries[il4].getLowerSafe() orelse return null;
    const l2 = l3.entries[il3].getLowerSafe() orelse return null;
    const l1 = l2.entries[il2].getLowerSafe() orelse return null;
    return l1;
}

fn walkOrCreate(l4: *Table, page_index: usize) !*Table {
    const il2 = (page_index >> 9) & 0x1ff;
    const il3 = (page_index >> 18) & 0x1ff;
    const il4 = (page_index >> 27) & 0x1ff;

    const l3 = try getOrCreateTable(&l4.entries[il4]);
    const l2 = try getOrCreateTable(&l3.entries[il3]);
    const l1 = try getOrCreateTable(&l2.entries[il2]);
    return l1;
}

pub fn mapVmoLocked(l4: *Table, vmo: *Vmo, vmo_first_page: usize, first_page: usize, page_count: usize, flags: mem.PageFlags) !void {
    std.debug.assert(!flags.global);
    std.debug.assert(flags.user);

    var mapped: usize = 0;
    var l1: *Table = undefined;
    while (mapped < page_count) : (mapped += 1) {
        const page_index = first_page + mapped;
        const il1 = page_index & 0x1ff;
        if (mapped == 0 or il1 == 0)
            l1 = try walkOrCreate(l4, page_index);

        const phys_index = vmo.getPhysLocked(vmo_first_page + mapped);

        std.debug.assert(!l1.entries[il1].present);
        l1.entries[il1] = .{
            .present = false,
            .writable = flags.writable and phys_index != null,
            .user = true,
            .write_through = flags.cache_mode == .write_through,
            .disable_cache = flags.cache_mode == .disabled,
            .huge = false,
            .global = false,
            .address = @backingInt(phys_index orelse pmm.zeroPage()),
            .disable_execute = !flags.executable,
        };
    }

    mapped = 0;
    while (mapped < page_count) : (mapped += 1) {
        const page_index = first_page + mapped;
        const il1 = page_index & 0x1ff;
        if (mapped == 0 or il1 == 0)
            l1 = walk(l4, page_index);

        l1.entries[il1].present = true;
    }
}

pub fn remapVmoLocked(l4: *Table, vmo: *Vmo, vmo_first_page: usize, first_page: usize, page_count: usize, flags: mem.PageFlags) void {
    std.debug.assert(!flags.global);
    std.debug.assert(flags.user);

    var mapped: usize = 0;
    var l1: *Table = undefined;
    while (mapped < page_count) : (mapped += 1) {
        const page_index = first_page + mapped;
        const il1 = page_index & 0x1ff;
        if (mapped == 0 or il1 == 0)
            l1 = walk(l4, page_index);

        const phys_index = vmo.getPhysLocked(vmo_first_page + mapped);

        std.debug.assert(l1.entries[il1].present);
        l1.entries[il1] = .{
            .present = true,
            .writable = flags.writable and phys_index != null,
            .user = true,
            .write_through = flags.cache_mode == .write_through,
            .disable_cache = flags.cache_mode == .disabled,
            .huge = false,
            .global = false,
            .address = @backingInt(phys_index orelse pmm.zeroPage()),
            .disable_execute = !flags.executable,
        };
    }
}

pub fn unmap(l4: *Table, first_page: usize, page_count: usize) void {
    var l1: *Table = undefined;
    for (0..page_count) |i| {
        const page_index = first_page + i;
        const il1 = page_index & 0x1ff;
        if (i == 0 or il1 == 0)
            l1 = walk(l4, page_index);

        std.debug.assert(l1.entries[il1].present);
        l1.entries[il1] = .blank;
    }
}

pub fn mapPage(table: *Table, virt: *allowzero mem.Page, phys: pmm.Index, page_flags: mem.PageFlags) !void {
    try mapPageAnyLevel(table, .l4, virt, phys, page_flags);
}

fn mapPageAnyLevel(table: *Table, level: Table.Level, virt: *allowzero mem.Page, phys: pmm.Index, page_flags: mem.PageFlags) !void {
    const indices = getIndicesFromVirtAddr(@intFromPtr(virt));

    var cur = table;
    var cur_level: u8 = @backingInt(level);
    while (cur_level > 0) : (cur_level -= 1) {
        const entry = &cur.entries[indices[cur_level]];

        if (@as(Table.Level, @fromBackingInt(@intCast(cur_level))) == .l4 and indices[3] >= 256) {
            cur = entry.getLowerSafe() orelse @panic("cant allocate kernel l3 table after init");
            continue;
        }

        cur = try getOrCreateTable(entry);
    }

    const entry = &cur.entries[indices[0]];
    std.debug.assert(!entry.present);

    entry.* = .{
        .present = true,
        .writable = page_flags.writable,
        .user = page_flags.user,
        .write_through = page_flags.cache_mode == .write_through,
        .disable_cache = page_flags.cache_mode == .disabled,
        .huge = false,
        .global = page_flags.global,
        .address = @backingInt(phys),
        .disable_execute = !page_flags.executable,
    };
}

pub fn allocAndMap(virt: []mem.Page, flags: mem.PageFlags) !void {
    std.debug.assert(!flags.user);
    std.debug.assert(flags.global);

    const l4 = getGlobalKernelTable();
    var mapped: usize = 0;
    var l1: *Table = undefined;
    errdefer for (virt[0..mapped], 0..) |*page, i| {
        const page_index = @intFromPtr(page) / mem.page_size;
        const il1 = page_index & 0x1ff;
        if (i == 0 or il1 == 0)
            l1 = walk(l4, page_index);

        pmm.freePage(@fromBackingInt(@intCast(l1.entries[il1].address)));
    };

    while (mapped < virt.len) : (mapped += 1) {
        const page_index = @intFromPtr(virt.ptr) / mem.page_size + mapped;
        const il1 = page_index & 0x1ff;
        if (mapped == 0 or il1 == 0)
            l1 = try walkOrCreate(l4, page_index);

        std.debug.assert(!l1.entries[il1].present);
        const phys = try pmm.allocPage();
        l1.entries[il1] = .{
            .present = false,
            .writable = flags.writable,
            .user = false,
            .write_through = flags.cache_mode == .write_through,
            .disable_cache = flags.cache_mode == .disabled,
            .huge = false,
            .global = true,
            .address = @backingInt(phys),
            .disable_execute = !flags.executable,
        };
    }

    for (virt, 0..) |*page, i| {
        const page_index = @intFromPtr(page) / mem.page_size;
        const il1 = page_index & 0x1ff;
        if (i == 0 or il1 == 0)
            l1 = walk(l4, page_index);

        l1.entries[il1].present = true;
    }
}

pub fn getEntry(l4: *Table, page_index: usize) ?mem.PageFlags {
    const il1 = page_index & 0x1ff;
    const l1 = safeWalk(l4, page_index) orelse return null;
    const entry = l1.entries[il1];
    if (!entry.present) return null;

    return .{
        .executable = !entry.disable_execute,
        .global = entry.global,
        .writable = entry.writable,
        .user = entry.user,
        .cache_mode = if (entry.disable_cache)
            .disabled
        else if (entry.write_through)
            .write_through
        else
            .full,
    };
}

pub fn getIndicesFromVirtAddr(addr: usize) [4]Table.Index {
    const l4 = (addr >> 39) & 0x1ff;
    const l3 = (addr >> 30) & 0x1ff;
    const l2 = (addr >> 21) & 0x1ff;
    const l1 = (addr >> 12) & 0x1ff;
    return .{
        @intCast(l1),
        @intCast(l2),
        @intCast(l3),
        @intCast(l4),
    };
}

fn getVirtAddrFromIndices(l4: Table.Index, l3: Table.Index, l2: Table.Index, l1: Table.Index) *mem.Page {
    const ul4: usize = l4;
    const ul3: usize = l3;
    const ul2: usize = l2;
    const ul1: usize = l1;

    const addr: usize = (ul1 << 12) | (ul2 << 21) | (ul3 << 30) | (ul4 << 39);
    const mask: usize = @truncate(std.math.boolMask(usize, true) << 48);
    const full: usize = addr | if (l4 & (1 << 8) != 0) mask else 0;
    return @ptrFromInt(full);
}

pub var l4_table: Table = undefined;
var l3_kernel_table: Table = undefined;
var l2_init_kernel_table: Table = undefined;
var l2_kernel_table: Table = undefined;

var direct_map_l3: Table = undefined;
var first_direct_map_l2: Table = undefined;
var other_l3_kernel_tables: [needed_l4_indices.len]Table = undefined;

const direct_map_l4_index = getIndicesFromVirtAddr(mem.getRegion(.direct_map).base)[3];
const needed_l4_indices = blk: {
    var bitset: std.bit_set.Static(512) = .empty;
    for (virt_layout.regions) |region| {
        const end = @as(comptime_int, region.base) + @as(comptime_int, region.size);
        var current: comptime_int = std.mem.alignBackward(usize, region.base, 4096 * 512 * 512 * 512);
        while (current < end) : (current += 4096 * 512 * 512 * 512) {
            bitset.set(getIndicesFromVirtAddr(current)[3]);
        }
    }

    std.debug.assert(bitset.isSet(511));
    std.debug.assert(bitset.isSet(direct_map_l4_index));
    bitset.unset(511);
    bitset.unset(direct_map_l4_index);

    var needed: []const u16 = &.{};
    while (bitset.findFirstSet()) |i| {
        std.debug.assert(i >= 256);
        bitset.unset(i);
        needed = needed ++ [1]u16{i};
    }

    break :blk needed;
};

comptime {
    @export(&l4_table.entries, .{ .name = "page_table_l4_virt" });
    @export(&l3_kernel_table.entries, .{ .name = "page_table_l3_virt" });
    @export(&l2_init_kernel_table.entries, .{ .name = "page_table_l2_virt" });
}

pub fn init() void {
    @memset(l4_table.entries[0..511], .blank);
    @memset(l3_kernel_table.entries[0..511], .blank);

    direct_map_l3.clear();
    l4_table.entries[direct_map_l4_index] = .{
        .present = true,
        .writable = true,
        .user = false,
        .write_through = false,
        .disable_cache = false,
        .huge = false,
        .global = false,
        .address = @intCast((@intFromPtr(&direct_map_l3) - mem.kernel_virt_base) / mem.page_size),
        .disable_execute = true,
    };

    for (needed_l4_indices, &other_l3_kernel_tables) |i, *table| {
        table.clear();
        l4_table.entries[i] = .{
            .present = true,
            .writable = true,
            .user = false,
            .write_through = false,
            .disable_cache = false,
            .huge = false,
            .global = false,
            .address = @intCast((@intFromPtr(table) - mem.kernel_virt_base) / mem.page_size),
            .disable_execute = false,
        };
    }

    invalidatePages();

    if (@intFromPtr(boot_info.max_phys_addr) > arch.layout.direct_map_size)
        @panic("cant direct map more than 512gb");

    const max_page_index = @intFromPtr(boot_info.max_phys_addr) / mem.page_size;
    var direct_page_index: usize = 0;

    while (direct_page_index < max_page_index) {
        const l3_entry_index = direct_page_index / 512 / 512;

        const l2: *Table = if (direct_page_index == 0)
            &first_direct_map_l2
        else
            allocTable() catch @panic("failed to allocate tables for direct map");

        const l2_phys: *mem.PhysPage = if (direct_page_index == 0)
            @ptrFromInt(@intFromPtr(&first_direct_map_l2) - mem.kernel_virt_base)
        else
            l2.physPage().toPtr();

        for (&l2.entries) |*entry| {
            entry.* = .{
                .present = true,
                .writable = true,
                .user = false,
                .write_through = false,
                .disable_cache = false,
                .huge = true,
                .global = true,
                .address = @intCast(direct_page_index),
                .disable_execute = true,
            };

            direct_page_index += 512;
        }

        direct_map_l3.entries[l3_entry_index] = .{
            .present = true,
            .writable = true,
            .user = false,
            .write_through = false,
            .disable_cache = false,
            .huge = false,
            .global = false,
            .address = @intCast(@intFromPtr(l2_phys) / mem.page_size),
            .disable_execute = true,
        };
    }

    const stack_guard_page = &boot_info.boot_stack[0];

    l2_kernel_table.clear();
    for (boot_info.kernel_regions.items) |region| {
        for (region.pages) |*page| {
            if (@intFromPtr(page) < mem.kernel_virt_base) continue;
            if (page == stack_guard_page) continue;
            const phys: *mem.PhysPage = @ptrFromInt(@intFromPtr(page) - mem.kernel_virt_base);
            std.debug.assert(@intFromPtr(phys) < 4096 * 512 * 512);

            mapPageAnyLevel(&l2_kernel_table, .l2, page, .fromPtr(phys), region.flags) catch @panic("failed to map kernel");
        }
    }

    l3_kernel_table.entries[511] = .{
        .present = true,
        .writable = true,
        .user = false,
        .write_through = false,
        .disable_cache = false,
        .huge = false,
        .global = false,
        .address = @intCast((@intFromPtr(&l2_kernel_table.entries) - mem.kernel_virt_base) / mem.page_size),
        .disable_execute = false,
    };

    invalidatePages();

    gdt.init(.get());
    gdt.load();
}

pub fn invalidatePages() void {
    asm volatile (
        \\movq %%cr3, %%rax
        \\movq %%rax, %%cr3
        ::: .{ .rax = true, .memory = true });
}

pub fn getCurrentTable() *Table {
    const cr3 = asm volatile (
        \\ movq %cr3, %[reg]
        : [reg] "=r" (-> usize),
    );

    return @ptrFromInt(cr3 + @intFromPtr(mem.direct_map.ptr));
}

pub fn createTable() !*Table {
    const phys = try pmm.allocPage();
    const table: *Table = @ptrCast(phys.toDirectMap());

    @memset(table.entries[0..256], .blank);
    @memcpy(table.entries[256..], l4_table.entries[256..]);

    return table;
}

pub fn destroyTable(l4: *Table) void {
    std.debug.assert(l4 != getCurrentTable());

    for (0..256) |il4| {
        const l3 = l4.entries[il4].getLowerSafe() orelse continue;

        for (0..512) |il3| {
            const l2 = l3.entries[il3].getLowerSafe() orelse continue;

            for (0..512) |il2| {
                const l1 = l2.entries[il2].getLowerSafe() orelse continue;
                pmm.freePage(l1.physPage());
            }

            pmm.freePage(l2.physPage());
        }

        pmm.freePage(l3.physPage());
    }

    pmm.freePage(l4.physPage());
}

pub fn getGlobalKernelTable() *Table {
    return @ptrFromInt(@intFromPtr(&l4_table) - mem.kernel_virt_base + mem.direct_map_base);
}

pub fn tlbFlushSingleLocal(addr: usize) void {
    asm volatile (
        \\invlpg (%[addr])
        :
        : [addr] "r" (addr),
        : .{ .memory = true });
}

pub fn tlbFlushLocal(range: []allowzero mem.Page) void {
    if (range.len >= 32 and @intFromPtr(range.ptr + range.len) <= arch.layout.max_user_addr) {
        asm volatile (
            \\ mov %cr3, %rax
            \\ mov %rax, %cr3
            ::: .{ .rax = true, .memory = true });

        return;
    }

    for (range) |*page| tlbFlushSingleLocal(@intFromPtr(page));
}

pub const TlbShootdownQueue = struct {
    read_index: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
    write_index: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
    write_lock: IrqSpinlock = .init,
    buffer: [16]Shootdown = undefined,

    pub const Shootdown = struct {
        range: []allowzero mem.Page,
    };
};

pub fn tlbFlush(range: []allowzero mem.Page, cpu_mask: PerCpu.UnorderedMask) void {
    const int = arch.interrupt.popDisable();
    defer if (int) arch.interrupt.enable();
    tlbFlushLocal(range);

    var iter = cpu_mask;
    iter.unset(PerCpu.get().id);
    const actual_mask = iter;
    var wait_indices: [PerCpu.max_cpus]u64 = undefined;

    while (iter.findFirstSet()) |cpu| {
        const queue = &PerCpu.cpus[cpu].?.arch_specific.shootdown_queue;
        queue.write_lock.lockNoPreserveInt();

        const i = queue.write_index.load(.monotonic);
        if (queue.read_index.load(.acquire) + queue.buffer.len == i) {
            queue.write_lock.unlockNoPreserveInt();
            tlbFlushOwnQueue();
            std.atomic.spinLoopHint();
            continue;
        }

        wait_indices[cpu] = i + 1;
        queue.buffer[i % queue.buffer.len] = .{ .range = range };
        queue.write_index.store(i + 1, .release);
        queue.write_lock.unlockNoPreserveInt();

        apic.sendIpi(@intCast(cpu), apic.tlb_shootdown_int_vec);
        iter.unset(cpu);
    }

    iter = actual_mask;
    while (iter.findFirstSet()) |cpu| {
        const queue = &PerCpu.cpus[cpu].?.arch_specific.shootdown_queue;
        if (queue.read_index.load(.acquire) >= wait_indices[cpu]) {
            iter.unset(cpu);
            continue;
        }

        tlbFlushOwnQueue();
        std.atomic.spinLoopHint();
    }
}

pub fn tlbFlushOwnQueue() void {
    arch.interrupt.assertDisabled();
    const queue = &PerCpu.get().arch_specific.shootdown_queue;
    const write_index = queue.write_index.load(.acquire);
    var read_index = queue.read_index.load(.monotonic);

    while (read_index < write_index) {
        const entry = queue.buffer[read_index % queue.buffer.len];
        tlbFlushLocal(entry.range);
        read_index += 1;
        queue.read_index.store(read_index, .release);
    }
}

fn getCr3() u64 {
    return asm volatile (
        \\ movq %cr3, %[addr]
        : [addr] "=r" (-> u64),
    );
}

fn setCr3(phys_addr: u64) void {
    asm volatile (
        \\movq %[addr], %cr3
        :
        : [addr] "r" (phys_addr),
        : .{ .memory = true });
}
