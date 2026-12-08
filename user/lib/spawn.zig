const std = @import("std");
const lib = @import("lib.zig");
const abi = lib.abi;
const Handle = abi.syscall.Handle;

pub const LoadElfResult = struct { entry: usize };
pub fn loadElf(vmar: Handle, elf: []const u8) !LoadElfResult {
    var reader: std.Io.Reader = .fixed(elf);

    const header = try std.elf.Header.read(&reader);
    if (!header.is_64) return error.NotSupported;
    if (header.machine != .X86_64) return error.NotSupported;
    if (header.type != .EXEC) return error.NotSupported;

    const min_load_addr = 4096;
    const page_size = 4096;
    for (0..header.phnum) |i| {
        reader.seek = header.phoff + i * header.phentsize;
        const ph = try reader.takeStruct(std.elf.Elf64.Phdr, header.endian);
        if (ph.type != .LOAD) continue;
        if (ph.filesz > ph.memsz) return error.BadElf;
        if (ph.memsz == 0) continue;
        if (ph.vaddr < min_load_addr) return error.NotSupported;
        if (ph.flags.W and ph.flags.X) return error.NotSupported;
        if (ph.filesz > elf.len or ph.offset > elf.len - ph.filesz) return error.BadElf;

        const first_page = ph.vaddr / page_size;
        const offset_from_page = ph.vaddr % page_size;

        const vmo = try lib.syscall.vmoCreate(ph.memsz + offset_from_page);
        defer lib.syscall.handleClose(vmo) catch unreachable;

        try lib.syscall.vmoWrite(vmo, offset_from_page, elf[ph.offset..][0..ph.filesz]);

        _ = try lib.syscall.vmarMap(vmar, first_page * page_size, vmo, 0, ph.memsz + offset_from_page, .{
            .placement = .fixed,
            .perm = if (ph.flags.W) .rw else if (ph.flags.X) .rx else .ro,
        });
    }

    return .{ .entry = header.entry };
}

pub const SpawnResult = struct { proc: Handle, vmar: Handle, channel: Handle };
pub const SpawnInfo = struct {
    elf: []const u8,
    resources: []const ResourceDesc,

    pub const ResourceDesc = struct {
        kind: abi.syscall.ResourceKind,
        base: u64 = 0,
        len: u64 = 0,
    };
};

pub fn spawn(info: SpawnInfo) !SpawnResult {
    const channel_0, var channel_1 = try lib.syscall.channelCreatePair();
    errdefer {
        lib.syscall.handleClose(channel_0) catch unreachable;
        if (channel_1 != .invalid) lib.syscall.handleClose(channel_1) catch unreachable;
    }

    const proc, const vmar = try lib.syscall.processCreate();
    errdefer {
        lib.syscall.handleClose(proc) catch unreachable;
        lib.syscall.handleClose(vmar) catch unreachable;
    }

    const load_elf_result = try loadElf(vmar, info.elf);

    const stack_size = 2 * 1024 * 1024;
    const stack_vmo = try lib.syscall.vmoCreate(stack_size);
    defer lib.syscall.handleClose(stack_vmo) catch unreachable;
    const stack = try lib.syscall.vmarMap(vmar, 0, stack_vmo, 0, stack_size, .{ .perm = .rw });

    const resource_offset = std.mem.Alignment.of(abi.proc_args.Resource).forward(@sizeOf(abi.proc_args.Header));
    const args_size = resource_offset + @sizeOf(abi.proc_args.Resource) * info.resources.len;
    const args_vmo = try lib.syscall.vmoCreate(args_size);
    defer lib.syscall.handleClose(args_vmo) catch unreachable;

    var child_handles: [5]Handle = undefined;
    try lib.syscall.processTransferHandles(proc, &.{
        .{
            .handle = args_vmo,
            .op = .duplicate,
            .rights = .basic_ro,
        },
        .{
            .handle = vmar,
            .op = .duplicate,
            .rights = .{ .same = true },
        },
        .{
            .handle = lib.klog,
            .op = .duplicate,
            .rights = .{ .same = true },
        },
        .{
            .handle = channel_1,
            .op = .transfer,
            .rights = .{ .same = true },
        },
        .{
            .handle = proc,
            .op = .duplicate,
            .rights = .{ .same = true },
        },
    }, &child_handles);
    channel_1 = .invalid;

    const args_header: abi.proc_args.Header = .{
        .proc = child_handles[4],
        .vmar = child_handles[1],
        .channel = child_handles[3],
        .stdin = .none,
        .stdout = .none,
        .stderr = .{
            .kind = .klog,
            .control_channel = .invalid,
            .data_handle = child_handles[2],
        },
        .resource_offset = @intCast(resource_offset),
        .resource_count = @intCast(info.resources.len),
        .bind_offset = 0,
        .bind_count = 0,
        .string_offset = 0,
    };
    try lib.syscall.vmoWrite(args_vmo, 0, std.mem.asBytes(&args_header));

    var resources_written: usize = 0;
    while (resources_written < info.resources.len) {
        const batch_size = abi.syscall.max_process_handle_transfers;
        const remaining_descs = info.resources[resources_written..];
        const descs = remaining_descs[0..@min(remaining_descs.len, batch_size)];

        var resource_child_handles: [batch_size]Handle = undefined;
        var resource_transfers: [batch_size]abi.syscall.HandleTransfer = undefined;
        var transfers_written: usize = 0;
        errdefer for (resource_transfers[0..transfers_written]) |transfer| {
            if (transfer.op == .duplicate) continue;
            lib.syscall.handleClose(transfer.handle) catch unreachable;
        };

        for (descs, resource_transfers[0..descs.len]) |desc, *transfer| {
            const res = lib.getResource(desc.kind, desc.base, desc.len) orelse return error.NoResource;
            const handle, const owned = if (desc.base == res.base and desc.len == res.len)
                .{ res.handle, false }
            else
                .{ try lib.syscall.resourceClone(res.handle, desc.base, desc.len), true };

            transfer.* = .{
                .handle = handle,
                .op = if (owned) .transfer else .duplicate,
                .rights = .basic,
            };

            transfers_written += 1;
        }

        try lib.syscall.processTransferHandles(proc, resource_transfers[0..descs.len], resource_child_handles[0..descs.len]);
        transfers_written = 0;
        var resource_args: [batch_size]abi.proc_args.Resource = undefined;

        for (resource_args[0..descs.len], resource_child_handles[0..descs.len], descs) |*arg, child_h, desc| {
            arg.* = .{
                .handle = child_h,
                .kind = desc.kind,
                .base = desc.base,
                .len = desc.len,
            };
        }

        try lib.syscall.vmoWrite(args_vmo, resource_offset + @sizeOf(abi.proc_args.Resource) * resources_written, std.mem.sliceAsBytes(resource_args[0..descs.len]));
        resources_written += descs.len;
    }

    const thread = try lib.syscall.threadCreate(proc);
    defer lib.syscall.handleClose(thread) catch unreachable;

    try lib.syscall.threadStart(thread, &.{
        .ip = load_elf_result.entry,
        .sp = @intFromPtr(stack.ptr) + stack.len - 8,
        .args = .{ @backingInt(child_handles[0]), 0, 0, 0, 0, 0 },
    });

    return .{ .proc = proc, .vmar = vmar, .channel = channel_0 };
}
