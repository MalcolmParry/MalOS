const std = @import("std");
const arch = @import("../arch/arch.zig").current;
const mem = @import("../mem/memory.zig");
const gpa = @import("../mem/gpa.zig").allocator;
const Spinlock = @import("../sync/Spinlock.zig");
const Vmo = @import("Vmo.zig");
const Object = @import("Object.zig");
const PerCpu = @import("../PerCpu.zig");
const Vmar = @This();

obj: Object,
lock: Spinlock,
as: *AddressSpace,
first_region: ?*Region,

pub const AddressSpace = struct {
    lock: Spinlock,
    table: *arch.paging.Table,
    cpu_mask: PerCpu.Mask,
    root_vmar: Vmar,

    pub fn create() !*AddressSpace {
        const as = try gpa.create(AddressSpace);
        errdefer gpa.destroy(as);
        const table = try arch.paging.createTable();

        as.* = .{
            .lock = .init,
            .table = table,
            .cpu_mask = .empty,
            .root_vmar = .{
                .obj = .{
                    .kind = .vmar,
                    .ref_count = .init(1),
                    .id = Object.allocId(),
                    .signals = .{},
                },
                .lock = .init,
                .as = as,
                .first_region = null,
            },
        };

        return as;
    }
};

pub const Region = struct {
    next: ?*Region,

    prev_in_vmo: ?*Region,
    next_in_vmo: ?*Region,

    vmar: *Vmar,
    vmo: *Vmo,
    vmo_first_page: usize,
    first_page: usize,
    page_len: usize,
    flags: Flags,

    const Flags = packed struct {
        w: bool,
        x: bool,
    };
};

pub fn destroy(vmar: *Vmar) void {
    std.debug.assert(vmar.obj.ref_count.load(.monotonic) == 0);

    var maybe_region = vmar.first_region;
    while (maybe_region) |region| {
        maybe_region = region.next;
        const vmo = region.vmo;

        {
            vmo.lock.lock();
            defer vmo.lock.unlock();

            if (region.prev_in_vmo) |prev| {
                prev.next_in_vmo = region.next_in_vmo;
            } else {
                vmo.first_mapping = region.next_in_vmo;
            }

            if (region.next_in_vmo) |next| next.prev_in_vmo = region.prev_in_vmo;
        }

        vmo.obj.release();
        gpa.destroy(region);
    }

    arch.paging.destroyTable(vmar.as.table);
    gpa.destroy(vmar.as);
}

pub fn findLocked(vmar: *Vmar, page_index: usize) ?*Region {
    var maybe_region = vmar.first_region;
    while (maybe_region) |region| : (maybe_region = region.next) {
        if (region.first_page > page_index) return null;
        if (page_index - region.first_page < region.page_len) return region;
    }

    return null;
}

/// returns virtual page index
pub fn findGapLocked(vmar: *Vmar, page_count: usize, hint: ?usize) ?usize {
    _ = hint;

    const min_page = 1024 * 1024 / mem.page_size;
    const max_page = arch.layout.max_user_addr / mem.page_size;

    var gap_start: usize = min_page;
    var maybe_region = vmar.first_region;
    while (maybe_region) |region| : (maybe_region = region.next) {
        if (region.first_page > gap_start and region.first_page - gap_start >= page_count) {
            return gap_start;
        }

        gap_start = @max(gap_start, region.first_page + region.page_len);
    }

    if (max_page > gap_start and max_page - gap_start >= page_count) return gap_start;
    return null;
}

/// assumes vmar & vmo locks are held
pub fn mapLocked(vmar: *Vmar, vmo: *Vmo, vmo_first_page: usize, first_page: usize, page_count: usize, flags: Region.Flags) !void {
    if (vmo_first_page > vmo.pageCount()) return error.OutOfRange;

    const region = try gpa.create(Region);
    errdefer gpa.destroy(region);

    try vmar.unmapLocked(first_page, page_count);

    {
        vmar.as.lock.lock();
        defer vmar.as.lock.unlock();

        try arch.paging.mapVmoLocked(vmar.as.table, vmo, vmo_first_page, first_page, @min(page_count, vmo.pageCount() - vmo_first_page), .{
            .global = false,
            .user = true,
            .executable = flags.x,
            .cache_mode = .full,
            .writable = flags.w,
        });
    }

    var maybe_prev: ?*Region = null;
    var maybe_next = vmar.first_region;
    while (maybe_next) |next| : ({
        maybe_prev = maybe_next;
        maybe_next = next.next;
    }) {
        if (next.first_page > first_page) break;
    }

    vmo.obj.acquire();
    region.* = .{
        .next = maybe_next,

        .prev_in_vmo = null,
        .next_in_vmo = vmo.first_mapping,

        .vmar = vmar,
        .vmo = vmo,
        .vmo_first_page = vmo_first_page,
        .first_page = first_page,
        .page_len = page_count,
        .flags = flags,
    };

    if (vmo.first_mapping) |next| {
        next.prev_in_vmo = region;
    }
    vmo.first_mapping = region;

    if (maybe_prev) |prev| {
        prev.next = region;
    } else {
        vmar.first_region = region;
    }
}

pub fn unmapLocked(vmar: *Vmar, first_page: usize, page_count: usize) !void {
    _ = vmar;
    _ = first_page;
    _ = page_count;
}
