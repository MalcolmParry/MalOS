const std = @import("std");
const builtin = @import("builtin");
const mem = @import("mem/memory.zig");
const pmm = @import("mem/pmm.zig");
const arch = @import("arch/arch.zig").current;
const abi = @import("abi").syscall;
const gpa = @import("mem/gpa.zig").allocator;
const PerCpu = @import("PerCpu.zig");
const Object = @import("object/Object.zig");
const Channel = @import("object/Channel.zig");
const Socket = @import("object/Socket.zig");
const HandleTable = @import("proc/HandleTable.zig");
const Thread = @import("proc/Thread.zig");
const Vmo = @import("object/Vmo.zig");
const Vmar = @import("object/Vmar.zig");
const Process = @import("proc/Process.zig");
const KLog = @import("object/KLog.zig");
const Resource = @import("object/Resource.zig");
const Port = @import("object/Port.zig");
const scheduler = @import("proc/scheduler.zig");

const Handler = fn (args: [7]usize, result: *[3]usize) Error!void;
const Error = error{
    OutOfMemory,
    Fault,
    TooManyHandles,
    BadHandle,
    BadArg,
    BadHandleKind,
    TooBig,
    PeerClosed,
    IsFull,
    IsEmpty,
    NoRight,
    OutOfRange,
    NotAligned,
    NoGap,
    BadState,
    Timeout,
    Canceled,
    NotFound,
};

fn errorToStatus(err: Error) abi.Status {
    return switch (err) {
        Error.Fault => .fault,
        Error.TooManyHandles => .too_many_handles,
        Error.OutOfMemory => .out_of_memory,
        Error.BadHandle => .bad_handle,
        Error.BadHandleKind => .bad_handle_kind,
        Error.BadArg => .bad_arg,
        Error.TooBig => .too_big,
        Error.PeerClosed => .peer_closed,
        Error.IsFull => .is_full,
        Error.IsEmpty => .is_empty,
        Error.NoRight => .no_right,
        Error.OutOfRange => .out_of_range,
        Error.NotAligned => .not_aligned,
        Error.NoGap => .no_gap,
        Error.BadState => .bad_state,
        Error.Timeout => .timeout,
        Error.Canceled => .canceled,
        Error.NotFound => .not_found,
    };
}

pub fn handler(args: [7]usize) [4]usize {
    const code = std.enums.fromInt(abi.Syscall, args[0]) orelse return .{ @backingInt(abi.Status.bad_syscall), 0, 0, 0 };

    const inner_handler: *const Handler = switch (code) {
        .handle_close => &handleClose,
        .handle_duplicate => &handleDuplicate,

        .object_wait => &objectWait,
        .object_wait_async => &objectWaitAsync,

        .channel_create_pair => &channelCreatePair,
        .channel_send => &channelSend,
        .channel_receive => &channelReceive,

        .socket_create_pair => &socketCreatePair,
        .socket_send => &socketSend,
        .socket_receive => &socketReceive,

        .klog_write => &klogWrite,
        .klog_read => &klogRead,
        .klog_disable_backend => &klogDisableBackend,

        .vmo_create => &vmoCreate,
        .vmo_write => &vmoWrite,
        .vmo_read => &vmoRead,
        .vmo_get_size => &vmoGetSize,

        .vmar_map => &vmarMap,
        .vmar_unmap => &vmarUnmap,

        .port_create => &portCreate,
        .port_wait => &portWait,

        .process_create => &processCreate,
        .process_transfer_handles => &processTransferHandles,

        .thread_create => &threadCreate,
        .thread_start => &threadStart,
        .thread_exit => &threadExit,

        .get_boot_ns => &getBootNs,
        .sleep_until => &sleepUntil,

        .resource_clone => &resourceClone,

        .x86_ioports_acquire => if (builtin.target.cpu.arch.isX86()) &x86IoPortsAcquire else &badSyscall,
    };

    var result: [3]usize = @splat(0);
    inner_handler(args, &result) catch |err| {
        return [1]usize{@backingInt(errorToStatus(err))} ++ result;
    };

    return [1]usize{@backingInt(abi.Status.success)} ++ result;
}

fn getObj(handle_usize: usize, required_rights: abi.Rights) !*Object {
    const h: abi.Handle = try .fromUsize(handle_usize);
    const table = HandleTable.getCurrent();
    const l = table.lock.lock();
    defer l.unlock();

    const desc = table.getLocked(h) orelse return error.BadHandle;
    if (!desc.rights.hasAll(required_rights)) return error.NoRight;

    desc.obj.acquire();
    return desc.obj;
}

fn getObjNoRights(handle_usize: usize) !*Object {
    const h: abi.Handle = try .fromUsize(handle_usize);
    const table = HandleTable.getCurrent();
    const l = table.lock.lock();
    defer l.unlock();

    const desc = table.getLocked(h) orelse return error.BadHandle;
    desc.obj.acquire();
    return desc.obj;
}

fn badSyscall(_: [7]usize, _: *[3]usize) !void {
    return error.BadSyscall;
}

fn handleClose(args: [7]usize, _: *[3]usize) abi.HandleCloseError!void {
    const handle: abi.Handle = try .fromUsize(args[1]);

    const desc = blk: {
        const table = HandleTable.getCurrent();
        const l = table.lock.lock();
        defer l.unlock();

        break :blk table.fetchRemoveLocked(handle) orelse return error.BadHandle;
    };

    const pid = Thread.current().proc.?.obj.id;
    desc.obj.cancelWaitsWithHandle(pid, handle);
    desc.obj.release();
}

fn handleDuplicate(args: [7]usize, result: *[3]usize) abi.HandleDuplicateError!void {
    const old: abi.Handle = try .fromUsize(args[1]);
    const requested_rights: abi.Rights = try .fromUsize(args[2]);

    const table = HandleTable.getCurrent();
    const l = table.lock.lock();
    defer l.unlock();

    const old_desc = table.getLocked(old) orelse return error.BadHandle;
    if (!old_desc.rights.duplicate) return error.NoRight;
    const rights = if (requested_rights.same) old_desc.rights else requested_rights;
    if (!old_desc.rights.hasAll(rights)) return error.NoRight;

    const new = try table.putLocked(.{ .obj = old_desc.obj, .rights = rights });
    old_desc.obj.acquire();
    result.* = .{ @backingInt(new), 0, 0 };
}

fn objectWait(args: [7]usize, result: *[3]usize) abi.ObjectWaitError!void {
    const signals: abi.Signals = try .fromUsize(args[2]);
    const deadline: abi.Deadline = @bitCast(args[3]);
    const handle: abi.Handle = try .fromUsize(args[1]);

    arch.interrupt.disable();
    const obj = blk: {
        const table = HandleTable.getCurrent();
        table.lock.lockNoPreserveInt();
        defer table.lock.unlockNoPreserveInt();

        const desc = table.getLocked(handle) orelse return error.BadHandle;
        if (!desc.rights.wait) return error.NoRight;

        desc.obj.acquire();
        desc.obj.signal_lock.lockNoPreserveInt();
        break :blk desc.obj;
    };
    defer obj.release();

    const status, const observed = obj.waitForSignalsLocked(handle, signals, deadline.resolve(arch.time.getBootNs()));
    result[0] = observed.toUsize();

    return switch (status) {
        .triggered => {},
        .timeout => error.Timeout,
        .canceled => error.Canceled,
    };
}

fn objectWaitAsync(args: [7]usize, _: *[3]usize) abi.ObjectWaitAsyncError!void {
    const signals: abi.Signals = try .fromUsize(args[3]);
    const key: u64 = args[4];
    const handle: abi.Handle = try .fromUsize(args[1]);

    const port_obj = try getObj(args[2], .{ .write = true });
    defer port_obj.release();
    const port = port_obj.get(Port) orelse return error.BadHandleKind;

    arch.interrupt.disable();
    const obj = blk: {
        const table = HandleTable.getCurrent();
        table.lock.lockNoPreserveInt();
        defer table.lock.unlockNoPreserveInt();

        const desc = table.getLocked(handle) orelse return error.BadHandle;
        if (desc.obj.kind == .port) return error.BadHandleKind;
        if (!desc.rights.wait) return error.NoRight;

        desc.obj.acquire();
        desc.obj.signal_lock.lockNoPreserveInt();
        break :blk desc.obj;
    };
    defer {
        obj.signal_lock.unlockNoPreserveInt();
        obj.release();
    }

    try obj.waitAsyncLocked(handle, port, signals, key);
}

fn socketCreatePair(_: [7]usize, result: *[3]usize) abi.SocketCreatePairError!void {
    const pair = try Socket.Pair.create();
    errdefer {
        pair.end0.obj.release();
        pair.end1.obj.release();
    }

    const d0: HandleTable.Desc = .{ .obj = &pair.end0.obj, .rights = .basic_rw };
    const d1: HandleTable.Desc = .{ .obj = &pair.end1.obj, .rights = .basic_rw };

    const table = HandleTable.getCurrent();
    const l = table.lock.lock();
    defer l.unlock();

    const h0 = try table.putLocked(d0);
    errdefer std.debug.assert(table.fetchRemoveLocked(h0) != null);
    const h1 = try table.putLocked(d1);

    result.* = .{ @backingInt(h0), @backingInt(h1), 0 };
}

fn socketSend(args: [7]usize, result: *[3]usize) abi.SocketSendError!void {
    const obj = try getObj(args[1], .{ .write = true });
    defer obj.release();
    const sock = obj.get(Socket) orelse return error.BadHandleKind;

    const user_data = @as([*]allowzero const u8, @ptrFromInt(args[2]))[0..args[3]];
    const sent = try sock.sendUser(user_data);
    result.* = .{ sent, 0, 0 };
}

fn socketReceive(args: [7]usize, result: *[3]usize) abi.SocketReceiveError!void {
    const obj = try getObj(args[1], .{ .read = true });
    defer obj.release();
    const sock = obj.get(Socket) orelse return error.BadHandleKind;

    const user_buffer = @as([*]allowzero u8, @ptrFromInt(args[2]))[0..args[3]];
    const read = try sock.receiveUser(user_buffer);
    result.* = .{ read, 0, 0 };
}

fn channelCreatePair(_: [7]usize, result: *[3]usize) abi.ChannelCreatePairError!void {
    const rights: abi.Rights = .{
        .transfer = true,
        .wait = true,
        .read = true,
        .write = true,
    };

    const pair = try Channel.Pair.create();
    errdefer {
        pair.end0.obj.release();
        pair.end1.obj.release();
    }

    const d0: HandleTable.Desc = .{ .obj = &pair.end0.obj, .rights = rights };
    const d1: HandleTable.Desc = .{ .obj = &pair.end1.obj, .rights = rights };

    const table = HandleTable.getCurrent();
    const l = table.lock.lock();
    defer l.unlock();

    const h0 = try table.putLocked(d0);
    errdefer std.debug.assert(table.fetchRemoveLocked(h0) != null);
    const h1 = try table.putLocked(d1);

    result.* = .{ @backingInt(h0), @backingInt(h1), 0 };
}

fn channelSend(args: [7]usize, _: *[3]usize) abi.ChannelSendError!void {
    const obj = try getObj(args[1], .{ .write = true });
    defer obj.release();
    const channel = obj.get(Channel) orelse return error.BadHandleKind;

    const data_size = args[3];
    const transfer_count = args[5];
    if (data_size > abi.max_channel_msg_bytes) return error.TooBig;
    if (transfer_count > abi.max_channel_msg_handles) return error.TooBig;
    const data_page_count = @divCeil(data_size, mem.page_size);

    const user_data = @as([*]allowzero const u8, @ptrFromInt(args[2]))[0..data_size];
    const user_transfers = @as([*]allowzero align(1) const abi.HandleTransfer, @ptrFromInt(args[4]))[0..transfer_count];

    var transfer_buffer: [abi.max_channel_msg_handles]abi.HandleTransfer = undefined;
    const transfers = transfer_buffer[0..transfer_count];
    if (!arch.copyFromUser(std.mem.sliceAsBytes(transfers), std.mem.sliceAsBytes(user_transfers))) return error.Fault;
    for (transfers) |transfer| if (!transfer.isValid()) return error.BadArg;

    {
        const peer = channel.getPeer();
        const l = peer.lock.lock();
        defer l.unlock();
        if (peer.closed) return error.PeerClosed;
    }

    const msg = try gpa.create(Channel.Message);
    errdefer gpa.destroy(msg);
    msg.* = .{
        .next = null,
        .data_size = @intCast(data_size),
        .desc_count = @intCast(transfer_count),
        .data_pages = undefined,
        .descs = undefined,
    };

    var data_pages_allocated: usize = 0;
    errdefer for (msg.data_pages[0..data_pages_allocated]) |index| pmm.freePage(index);
    for (msg.data_pages[0..data_page_count]) |*index| {
        index.* = try pmm.allocPage();
        data_pages_allocated += 1;
    }

    for (msg.data_pages[0..data_page_count], 0..) |index, i| {
        const remaining = user_data[i * mem.page_size ..];
        const to_send = remaining[0..@min(remaining.len, mem.page_size)];
        if (!arch.copyFromUser(index.toDirectMap().bytes[0..to_send.len], to_send)) return error.Fault;
    }

    const descs = msg.descs[0..transfer_count];

    {
        const table = HandleTable.getCurrent();
        const l = table.lock.lock();
        defer l.unlock();

        for (transfers, descs, 0..) |transfer, *desc, i| {
            desc.* = table.getLocked(transfer.handle) orelse return error.BadHandle;
            for (0..i) |k| if (transfer.handle == transfers[k].handle) return error.BadArg;
            if (!desc.rights.transfer or (transfer.op == .duplicate and !desc.rights.duplicate)) return error.NoRight;
            if (desc.obj.get(Channel)) |c| if (c.getPair() == channel.getPair()) return error.BadArg;
            if (!transfer.rights.same) {
                if (!desc.rights.hasAll(transfer.rights)) return error.NoRight;
                desc.rights = transfer.rights;
            }
        }

        const pid = Thread.current().proc.?.obj.id;
        for (transfers, descs) |transfer, desc| switch (transfer.op) {
            .transfer => {
                std.debug.assert(table.fetchRemoveLocked(transfer.handle) != null);
                desc.obj.cancelWaitsWithHandle(pid, transfer.handle);
            },
            .duplicate => desc.obj.acquire(),
            _ => unreachable,
        };
    }

    channel.send(msg) catch |err| switch (err) {
        // ignoring the error so that handles are only ever consumed on success
        // mostly fine bc if this message had been successfully sent
        // then the peer closed, the message would also just be destroyed,
        // and the caller would still receive success
        // so this just acts as if the send was before the closing of the peer
        error.PeerClosed => msg.destroy(),
    };
}

fn channelReceive(args: [7]usize, result: *[3]usize) abi.ChannelReceiveError!void {
    const obj = try getObj(args[1], .{ .read = true });
    defer obj.release();
    const channel = obj.get(Channel) orelse return error.BadHandleKind;

    const msg = try channel.receive(args[3], args[5], &result[0], &result[1]) orelse return error.IsEmpty;
    defer msg.destroyNoReleaseHandles();

    var handle_buffer: [abi.max_channel_msg_handles]abi.HandleReceive = undefined;
    const handles = handle_buffer[0..msg.desc_count];

    const table = HandleTable.getCurrent();
    const l = table.lock.lock();

    for (msg.descs[0..msg.desc_count], handles, 0..) |desc, *h, i| {
        const handle = table.putLocked(desc) catch |err| {
            for (handles[0..i]) |x| std.debug.assert(table.fetchRemoveLocked(x.handle) != null);
            l.unlock();
            for (msg.descs[0..msg.desc_count], 0..) |d, k| {
                if (i == k) continue;
                d.obj.release();
            }
            return err;
        };

        h.* = .{
            .handle = handle,
            .rights = desc.rights,
            .kind = desc.obj.kind.toAbi(),
        };
    }

    l.unlock();

    const user_handles = @as([*]allowzero align(1) abi.HandleReceive, @ptrFromInt(args[4]))[0..msg.desc_count];
    if (!arch.copyToUser(std.mem.sliceAsBytes(user_handles), std.mem.sliceAsBytes(handles))) return error.Fault;

    const user_bytes = @as([*]allowzero u8, @ptrFromInt(args[2]))[0..msg.data_size];
    for (msg.data_pages[0..@divCeil(msg.data_size, mem.page_size)], 0..) |index, i| {
        const remaining = user_bytes[i * mem.page_size ..];
        const buffer = remaining[0..@min(remaining.len, mem.page_size)];
        if (!arch.copyToUser(buffer, index.toDirectMap().bytes[0..buffer.len])) return error.Fault;
    }
}

fn klogWrite(args: [7]usize, _: *[3]usize) abi.KLogWriteError!void {
    const obj = try getObj(args[1], .{ .write = true });
    defer obj.release();
    if (obj.kind != .klog) return error.BadHandleKind;

    const level = std.enums.fromInt(abi.KLogEntry.Level, args[4]) orelse return error.BadArg;

    var buffer: [abi.max_klog_msg]u8 = undefined;
    const len = @min(buffer.len, args[3]);
    const user_data = @as([*]allowzero const u8, @ptrFromInt(args[2]))[0..len];
    const data = buffer[0..len];
    if (!arch.copyFromUser(data, user_data)) return error.Fault;

    KLog.write(.{
        .str = data,
        .scope = "user",
        .level = level,
        .truncated = args[3] > abi.max_klog_msg,
        .pid = Thread.current().proc.?.obj.id,
    });
}

fn klogRead(args: [7]usize, result: *[3]usize) abi.KLogReadError!void {
    const obj = try getObj(args[1], .{ .read = true });
    defer obj.release();
    const klog = obj.get(KLog) orelse return error.BadHandleKind;

    const user_buffer = @as([*]allowzero u8, @ptrFromInt(args[2]))[0..args[3]];

    var full_buffer: [abi.max_klog_entry]u8 align(@alignOf(abi.KLogEntry)) = undefined;
    const header: *abi.KLogEntry = @ptrCast(&full_buffer);
    const msg_buffer = full_buffer[@sizeOf(abi.KLogEntry)..];

    const msg_len = try klog.read(msg_buffer, header);
    const full_len_capped = @min(msg_len + @sizeOf(abi.KLogEntry), user_buffer.len);
    if (!arch.copyToUser(user_buffer[0..full_len_capped], full_buffer[0..full_len_capped])) return error.Fault;

    result.* = .{ msg_len, 0, 0 };
}

fn klogDisableBackend(args: [7]usize, result: *[3]usize) abi.KLogDisableBackendError!void {
    const obj = try getObjNoRights(args[1]);
    defer obj.release();
    const resource = obj.get(Resource) orelse return error.BadHandleKind;

    const last_entry = try KLog.disableBackend(resource);
    result.* = .{ last_entry, 0, 0 };
}

fn vmoCreate(args: [7]usize, result: *[3]usize) abi.VmoCreateError!void {
    const size = args[1];
    const vmo = try Vmo.create(size);

    const table = HandleTable.getCurrent();
    const l = table.lock.lock();
    defer l.unlock();

    const h = try table.putLocked(.{
        .obj = &vmo.obj,
        .rights = .basic_rwx,
    });

    result.* = .{ @backingInt(h), 0, 0 };
}

fn vmoWrite(args: [7]usize, _: *[3]usize) abi.VmoWriteError!void {
    const obj = try getObj(args[1], .{ .write = true });
    defer obj.release();
    const vmo = obj.get(Vmo) orelse return error.BadHandleKind;

    var vmo_offset = args[2];
    var remaining_user = @as([*]allowzero const u8, @ptrFromInt(args[3]))[0..args[4]];
    while (remaining_user.len != 0) {
        var buffer: [8 * 1024]u8 = undefined;
        const user = remaining_user[0..@min(remaining_user.len, buffer.len)];
        const data = buffer[0..user.len];
        if (!arch.copyFromUser(data, user)) return error.Fault;

        try vmo.write(vmo_offset, data);
        remaining_user = remaining_user[data.len..];
        vmo_offset += data.len;
    }
}

fn vmoRead(args: [7]usize, _: *[3]usize) abi.VmoReadError!void {
    const obj = try getObj(args[1], .{ .read = true });
    defer obj.release();
    const vmo = obj.get(Vmo) orelse return error.BadHandleKind;

    var vmo_offset = args[2];
    var remaining_user = @as([*]allowzero u8, @ptrFromInt(args[3]))[0..args[4]];
    while (remaining_user.len != 0) {
        var full_buffer: [8 * 1024]u8 = undefined;
        const user = remaining_user[0..@min(remaining_user.len, full_buffer.len)];
        const buffer = full_buffer[0..user.len];

        try vmo.read(vmo_offset, buffer);
        remaining_user = remaining_user[buffer.len..];
        vmo_offset += buffer.len;

        if (!arch.copyToUser(user, buffer)) return error.Fault;
    }
}

fn vmoGetSize(args: [7]usize, result: *[3]usize) abi.VmoGetSizeError!void {
    const obj = try getObjNoRights(args[1]);
    defer obj.release();
    const vmo = obj.get(Vmo) orelse return error.BadHandleKind;
    vmo.lock.lock();
    defer vmo.lock.unlock();
    result.* = .{ vmo.size, 0, 0 };
}

fn vmarMap(args: [7]usize, result: *[3]usize) abi.VmarMapError!void {
    const requested_vmar_offset = args[2];
    const vmo_offset = args[4];
    const len = args[5];
    const opts: abi.VmarMapOpts = try .fromUsize(args[6]);

    if (len == 0) return error.BadArg;
    if (opts.placement == .normal and requested_vmar_offset != 0) return error.BadArg;
    if (requested_vmar_offset % mem.page_size != 0) return error.NotAligned;
    if (vmo_offset % mem.page_size != 0) return error.NotAligned;

    const vmo_end = std.math.add(usize, vmo_offset, len) catch return error.OutOfRange;
    if (vmo_end >= std.math.maxInt(usize) - mem.page_size) return error.OutOfRange;
    const vmo_page_offset = (vmo_offset + mem.page_size - 1) / mem.page_size;
    const page_count = (len + mem.page_size - 1) / mem.page_size;

    var rights: abi.Rights = switch (opts.perm) {
        .ro => .{ .read = true },
        .rw => .{ .read = true, .write = true },
        .rx => .{ .read = true, .exec = true },
        _ => unreachable,
    };
    rights.unmap = opts.placement == .fixed_overwrite;

    const vmar_obj = try getObj(args[1], rights);
    defer vmar_obj.release();
    const vmar = vmar_obj.get(Vmar) orelse return error.BadHandleKind;

    const vmo_obj = try getObj(args[3], rights);
    defer vmo_obj.release();
    const vmo = vmo_obj.get(Vmo) orelse return error.BadHandleKind;

    vmar.lock.lock();
    defer vmar.lock.unlock();

    const vmar_page_offset = blk: switch (opts.placement) {
        .normal => vmar.findGapLocked(page_count, null) orelse return error.NoGap,
        .fixed, .fixed_overwrite => {
            const vmar_end = std.math.add(usize, requested_vmar_offset, len) catch return error.BadArg;
            if (vmar_end > arch.layout.max_user_addr) return error.BadArg;
            const requested_vmar_page_offset = @divExact(requested_vmar_offset, mem.page_size);

            switch (opts.placement) {
                .fixed => if (vmar.isExistingLocked(requested_vmar_page_offset, page_count)) return error.NoGap,
                .fixed_overwrite => vmar.unmapLocked(requested_vmar_page_offset, page_count) catch |err| switch (err) {
                    error.NotFound => {},
                    else => |x| return x,
                },
                else => unreachable,
            }

            break :blk requested_vmar_page_offset;
        },
        _ => unreachable,
    };

    vmo.lock.lock();
    defer vmo.lock.unlock();

    try vmar.mapLocked(vmo, vmo_page_offset, vmar_page_offset, page_count, .{
        .w = rights.write,
        .x = rights.exec,
    });

    result.* = .{ vmar_page_offset * mem.page_size, 0, 0 };
}

fn vmarUnmap(args: [7]usize, _: *[3]usize) abi.VmarUnmapError!void {
    const vmar_obj = try getObj(args[1], .{ .unmap = true });
    defer vmar_obj.release();
    const vmar = vmar_obj.get(Vmar) orelse return error.BadHandleKind;

    const addr = args[2];
    const len = args[3];

    if (addr % mem.page_size != 0) return error.BadArg;
    if (len == 0) return error.BadArg;
    const first_page = addr / mem.page_size;
    const page_count = @divCeil(len, mem.page_size);

    const end_page = std.math.add(usize, first_page, page_count) catch return error.BadArg;
    if (end_page > arch.layout.max_user_addr / mem.page_size) return error.BadArg;

    vmar.lock.lock();
    defer vmar.lock.unlock();
    try vmar.unmapLocked(first_page, page_count);
}

fn portCreate(_: [7]usize, result: *[3]usize) abi.PortCreateError!void {
    const port = try Port.create();

    const table = HandleTable.getCurrent();
    const l = table.lock.lock();
    defer l.unlock();

    const handle = try table.putLocked(.{
        .obj = &port.obj,
        .rights = .basic_rw,
    });

    result.* = .{ @backingInt(handle), 0, 0 };
}

fn portWait(args: [7]usize, _: *[3]usize) abi.PortWaitError!void {
    const handle: abi.Handle = try .fromUsize(args[1]);
    const deadline_unresolved: abi.Deadline = @bitCast(args[2]);
    const deadline = deadline_unresolved.resolve(arch.time.getBootNs());

    arch.interrupt.disable();
    const port = blk: {
        const table = HandleTable.getCurrent();
        table.lock.lockNoPreserveInt();
        defer table.lock.unlockNoPreserveInt();

        const desc = table.getLocked(handle) orelse return error.BadHandle;
        if (!desc.rights.wait or !desc.rights.read) return error.NoRight;
        const port = desc.obj.get(Port) orelse return error.BadHandleKind;

        desc.obj.acquire();
        port.lock.lockNoPreserveInt();
        break :blk port;
    };
    defer port.obj.release();

    const packet = try port.waitLocked(handle, deadline);
    arch.interrupt.enable();

    var abi_packet: abi.PortPacket = .{
        .kind = switch (packet.kind) {
            .signal => .signal,
        },
        .key = packet.key,
        .payload = undefined,
    };

    switch (packet.kind) {
        .signal => {
            const signal: *Port.SignalPacket = @fieldParentPtr("packet", packet);

            abi_packet.payload = .{ .signal = .{
                .trigger = signal.waiter.expected_signals,
                .observed = signal.observed,
            } };

            gpa.destroy(signal);
        },
    }

    const user_packet: *allowzero align(1) abi.PortPacket = @ptrFromInt(args[3]);
    if (!arch.copyToUser(std.mem.asBytes(user_packet), std.mem.asBytes(&abi_packet))) return error.Fault;
}

fn processCreate(_: [7]usize, result: *[3]usize) abi.ProcessCreateError!void {
    const handle_table = HandleTable.getCurrent();
    const proc = try Process.create();
    const l = handle_table.lock.lock();
    defer l.unlock();

    const proc_h = try handle_table.putLocked(.{
        .obj = &proc.obj,
        .rights = abi.Rights.basic.merge(.{ .transfer_to = true, .manage_process = true }),
    });
    errdefer handle_table.fetchRemoveLocked(proc_h).?.obj.release();

    proc.as.root_vmar.obj.acquire();
    const vmar_h = try handle_table.putLocked(.{
        .obj = &proc.as.root_vmar.obj,
        .rights = .default_vmar,
    });

    result.* = .{ @backingInt(proc_h), @backingInt(vmar_h), 0 };
}

fn processTransferHandles(args: [7]usize, _: *[3]usize) abi.ProcessTransferHandlesError!void {
    arch.interrupt.disable();

    const proc = Thread.current().proc.?;
    const other_obj = try getObj(args[1], .{ .transfer_to = true });
    defer other_obj.release();
    const other = other_obj.get(Process) orelse return error.BadHandleKind;

    if (proc == other) return error.BadArg;

    const transfer_count = args[4];
    if (transfer_count > abi.max_process_handle_transfers) return error.TooBig;

    const user_handle_transfers = @as([*]allowzero align(1) const abi.HandleTransfer, @ptrFromInt(args[2]))[0..transfer_count];
    var handle_transfer_buffer: [abi.max_process_handle_transfers]abi.HandleTransfer = undefined;
    const handle_transfers = handle_transfer_buffer[0..transfer_count];
    if (!arch.copyFromUser(std.mem.sliceAsBytes(handle_transfers), std.mem.sliceAsBytes(user_handle_transfers))) return error.Fault;

    for (handle_transfers) |transfer| if (!transfer.isValid()) return error.BadArg;

    const user_out_handles = @as([*]allowzero align(1) abi.Handle, @ptrFromInt(args[3]))[0..transfer_count];
    var out_handle_buffer: [abi.max_process_handle_transfers]abi.Handle = undefined;
    const out_handles = out_handle_buffer[0..transfer_count];

    {
        other.lock.lockNoPreserveInt();
        if (other.state != .initial) {
            other.lock.unlockNoPreserveInt();
            return error.BadState;
        }

        other.handle_table.lock.lockNoPreserveInt();
        other.lock.unlockNoPreserveInt();
        defer other.handle_table.lock.unlockNoPreserveInt();

        for (out_handles, 0..) |*h, i| {
            h.* = other.handle_table.reserveLocked() catch |err| {
                for (out_handles[0..i]) |x| other.handle_table.unreserveLocked(x);
                return err;
            };
        }
    }

    if (!arch.copyToUser(std.mem.sliceAsBytes(user_out_handles), std.mem.sliceAsBytes(out_handles))) {
        other.lock.lockNoPreserveInt();
        if (other.state == .dead) {
            other.lock.unlockNoPreserveInt();
            return error.Fault;
        }

        other.handle_table.lock.lockNoPreserveInt();
        other.lock.unlockNoPreserveInt();
        defer other.handle_table.lock.unlockNoPreserveInt();

        for (out_handles) |h| other.handle_table.unreserveLocked(h);
        return error.Fault;
    }

    const lower_proc = if (@intFromPtr(proc) < @intFromPtr(other)) proc else other;
    const upper_proc = if (@intFromPtr(proc) > @intFromPtr(other)) proc else other;

    lower_proc.lock.lockNoPreserveInt();
    upper_proc.lock.lockNoPreserveInt();
    if (other.state == .dead) {
        upper_proc.lock.unlockNoPreserveInt();
        lower_proc.lock.unlockNoPreserveInt();
        return error.BadState;
    }

    lower_proc.handle_table.lock.lockNoPreserveInt();
    upper_proc.handle_table.lock.lockNoPreserveInt();
    proc.lock.unlockNoPreserveInt();
    defer {
        upper_proc.handle_table.lock.unlockNoPreserveInt();
        lower_proc.handle_table.lock.unlockNoPreserveInt();
        other.lock.unlockNoPreserveInt();
    }

    errdefer for (out_handles) |h| other.handle_table.unreserveLocked(h);
    if (other.state != .initial) return error.BadState;

    const my_table = proc.handle_table;
    const other_table = other.handle_table;

    var desc_buffer: [abi.max_process_handle_transfers]HandleTable.Desc = undefined;
    const descs = desc_buffer[0..transfer_count];

    for (handle_transfers, descs, 0..) |transfer, *desc, i| {
        desc.* = my_table.getLocked(transfer.handle) orelse return error.BadHandle;
        for (0..i) |k| if (transfer.handle == handle_transfers[k].handle) return error.BadArg;
        if (!desc.rights.transfer or (transfer.op == .duplicate and !desc.rights.duplicate)) return error.NoRight;
        if (!transfer.rights.same) {
            if (!desc.rights.hasAll(transfer.rights)) return error.NoRight;
            desc.rights = transfer.rights;
        }
    }

    for (descs, out_handles) |desc, out| {
        other_table.fillReservedLocked(out, desc);
    }

    const pid = Thread.current().proc.?.obj.id;
    for (handle_transfers, descs) |transfer, *desc| {
        switch (transfer.op) {
            .transfer => {
                std.debug.assert(my_table.fetchRemoveLocked(transfer.handle) != null);
                desc.obj.cancelWaitsWithHandle(pid, transfer.handle);
            },
            .duplicate => desc.obj.acquire(),
            _ => unreachable,
        }
    }
}

fn threadCreate(args: [7]usize, result: *[3]usize) abi.ThreadCreateError!void {
    const handle_table = HandleTable.getCurrent();
    const proc_obj = try getObj(args[1], .{ .manage_process = true });
    defer proc_obj.release();
    const proc = proc_obj.get(Process) orelse return error.BadHandleKind;

    const thread = try Thread.create(proc);

    const l = handle_table.lock.lock();
    defer l.unlock();

    const h = try handle_table.putLocked(.{
        .obj = &thread.obj,
        .rights = abi.Rights.basic.merge(.{ .manage_thread = true }),
    });

    result.* = .{ @backingInt(h), 0, 0 };
}

fn threadStart(args: [7]usize, _: *[3]usize) abi.ThreadStartError!void {
    var info: abi.ThreadStartInfo = undefined;
    if (!arch.copyFromUser(std.mem.asBytes(&info), @as([*]allowzero const u8, @ptrFromInt(args[2]))[0..@sizeOf(abi.ThreadStartInfo)])) return error.Fault;

    if (info.ip >= arch.layout.max_user_addr) return error.BadArg;

    const state = arch.cpu.getUserThreadFrame(.{
        .entry = info.ip,
        .sp = info.sp,
        .args = info.args,
    });

    const thread_obj = try getObj(args[1], .{ .manage_thread = true });
    defer thread_obj.release();
    const thread = thread_obj.get(Thread) orelse return error.BadHandleKind;

    try thread.start(&state);
}

fn threadExit(_: [7]usize, _: *[3]usize) !void {
    Thread.exitCurrent();
}

fn getBootNs(_: [7]usize, result: *[3]usize) !void {
    result.* = .{ arch.time.getBootNs(), 0, 0 };
}

fn sleepUntil(args: [7]usize, _: *[3]usize) !void {
    const deadline: abi.Deadline = @bitCast(args[1]);
    const resolved = deadline.resolve(arch.time.getBootNs());

    if (resolved == .no_wait) return;
    const l = scheduler.lock.lock();
    defer if (l.int_enable) arch.interrupt.enable();

    switch (resolved) {
        .no_wait => unreachable,
        .never => scheduler.blockLocked(),
        .until_ns => |ns| scheduler.sleepUntilLocked(ns),
    }
}

fn resourceClone(args: [7]usize, result: *[3]usize) abi.ResourceCloneError!void {
    const handle_table = HandleTable.getCurrent();
    const l = handle_table.lock.lock();
    defer l.unlock();

    const desc = handle_table.getLocked(try .fromUsize(args[1])) orelse return error.BadHandle;
    if (!desc.rights.duplicate) return error.NoRight;
    const old = desc.obj.get(Resource) orelse return error.BadHandleKind;

    const new_base: u64 = args[2];
    const new_len: u64 = args[3];
    if (old.base > new_base) return error.NoRight;
    if (old.len < new_len) return error.NoRight;
    if (new_base - old.base > old.len - new_len) return error.NoRight;

    const new = try Resource.create(old.kind);
    new.base = new_base;
    new.len = new_len;

    const h = try handle_table.putLocked(.{
        .obj = &new.obj,
        .rights = desc.rights,
    });

    result.* = .{ @backingInt(h), 0, 0 };
}

fn x86IoPortsAcquire(args: [7]usize, _: *[3]usize) abi.X86IoPortsAcquireError!void {
    const obj = try getObj(args[1], .{});
    defer obj.release();
    const resource = obj.get(Resource) orelse return error.BadHandleKind;
    if (resource.kind != .x86_ioports) return error.BadHandleKind;

    const base = args[2];
    const len = args[3];
    if (len == 0) return;
    if (base >= 65536 or len > 65536 - base) return error.NoRight;
    const end = base + len;
    if (base < resource.base or end > resource.base + resource.len) return error.NoRight;

    const proc = Thread.current().proc.?;
    const l = proc.lock.lock();
    defer l.unlock();

    const ports_per_page = mem.page_size * 8;
    var replaced: bool = false;
    for (&proc.arch_specific.io_map, 0..) |*page, i| {
        const port_offset = i * ports_per_page;
        if (base >= port_offset + ports_per_page) continue;
        if (end <= port_offset) break;

        if (page.* == pmm.zeroPage()) continue;
        if (page.* == pmm.onePage()) {
            page.* = try pmm.allocPage();
            @memset(&page.toDirectMap().bytes, 0xff);
            replaced = true;
        }

        const direct = &page.toDirectMap().bytes;
        const base_in_page = if (base > port_offset) base - port_offset else 0;
        const end_in_page = @min(end - port_offset, ports_per_page);

        for (base_in_page..end_in_page) |k| {
            const mask = @as(u8, 1) << @intCast(k % 8);
            direct[k / 8] &= ~mask;
        }
    }

    if (replaced) {
        arch.gdt.setIoMap(proc.arch_specific.io_map);

        arch.cpu.memoryBarrier();
        var mask = proc.arch_specific.running_cpu_mask.load(.acquire);
        mask.unset(PerCpu.get().id);

        while (mask.findFirstSet()) |cpu| {
            mask.unset(cpu);
            arch.sendRescheduleIpi(@intCast(cpu));
        }
    }
}
