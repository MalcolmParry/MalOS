const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi").syscall;

pub fn handleClose(handle: abi.Handle) void {
    const result = syscall(.{
        @backingInt(abi.Syscall.handle_close),
        @backingInt(handle),
    });

    expectSuccess(result[0]);
}

pub fn handleCloseFallible(handle: abi.Handle) !void {
    const result = syscall(.{
        @backingInt(abi.Syscall.handle_close),
        @backingInt(handle),
    });

    return switch (try readStatus(result[0])) {
        .success => {},
        .bad_handle => error.BadHandle,
        else => unexpected(result[0]),
    };
}

pub fn handleDuplicate(handle: abi.Handle, rights: abi.Rights) !abi.Handle {
    const result = syscall(.{
        @backingInt(abi.Syscall.handle_duplicate),
        @backingInt(handle),
        rights.toUsize(),
    });

    return switch (try readStatus(result[0])) {
        .success => .fromUsizeUnsafe(result[1]),
        .bad_handle => error.BadHandle,
        .out_of_memory => error.OutOfMemory,
        .too_many_handles => error.TooManyHandles,
        .no_right => error.NoRight,
        else => unexpected(result[0]),
    };
}

const ObjectWaitStatus = enum {
    triggered,
    timeout,
    canceled,
};

pub fn objectWait(handle: abi.Handle, expected: abi.Signals, deadline: abi.Deadline) !struct { ObjectWaitStatus, abi.Signals } {
    const result = syscall(.{
        @backingInt(abi.Syscall.object_wait),
        @backingInt(handle),
        expected.toUsize(),
        @as(usize, @bitCast(deadline)),
    });

    const observed: abi.Signals = .fromUsizeUnsafe(result[1]);
    return switch (try readStatus(result[0])) {
        .success => .{ .triggered, observed },
        .timeout => .{ .timeout, observed },
        .canceled => .{ .canceled, observed },
        .bad_handle => error.BadHandle,
        .no_right => error.NoRight,
        else => unexpected(result[0]),
    };
}

pub fn objectWaitAsync(handle: abi.Handle, port: abi.Handle, expected: abi.Signals, key: u64) !void {
    const result = syscall(.{
        @backingInt(abi.Syscall.object_wait_async),
        @backingInt(handle),
        @backingInt(port),
        expected.toUsize(),
        key,
    });

    return switch (try readStatus(result[0])) {
        .success => {},
        .out_of_memory => error.OutOfMemory,
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        .no_right => error.NoRight,
        else => unexpected(result[0]),
    };
}

pub fn channelCreatePair() !struct { abi.Handle, abi.Handle } {
    const result = syscall(.{@backingInt(abi.Syscall.channel_create_pair)});

    return switch (try readStatus(result[0])) {
        .success => .{
            .fromUsizeUnsafe(result[1]),
            .fromUsizeUnsafe(result[2]),
        },
        .out_of_memory => error.OutOfMemory,
        .too_many_handles => error.TooManyHandles,
        else => unexpected(result[0]),
    };
}

pub fn channelSend(channel: abi.Handle, bytes: []const u8, handle_transfers: []const abi.HandleTransfer) !void {
    const result = syscall(.{
        @backingInt(abi.Syscall.channel_send),
        @backingInt(channel),
        @intFromPtr(bytes.ptr),
        bytes.len,
        @intFromPtr(handle_transfers.ptr),
        handle_transfers.len,
    });

    return switch (try readStatus(result[0])) {
        .success => {},
        .out_of_memory => error.OutOfMemory,
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        .too_big => error.TooBig,
        .peer_closed => error.PeerClosed,
        .fault => error.Fault,
        .no_right => error.NoRight,
        else => unexpected(result[0]),
    };
}

pub fn channelReceive(channel: abi.Handle, bytes: []u8, handles: []abi.HandleReceive, data_size: *usize, handle_count: *usize) !void {
    const result = syscall(.{
        @backingInt(abi.Syscall.channel_receive),
        @backingInt(channel),
        @intFromPtr(bytes.ptr),
        bytes.len,
        @intFromPtr(handles.ptr),
        handles.len,
    });

    data_size.* = result[1];
    handle_count.* = result[2];

    return switch (try readStatus(result[0])) {
        .success => {},
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        .too_big => error.TooBig,
        .too_many_handles => error.TooManyHandles,
        .out_of_memory => error.OutOfMemory,
        .fault => error.Fault,
        .no_right => error.NoRight,
        .is_empty => error.IsEmpty,
        else => unexpected(result[0]),
    };
}

pub fn socketCreatePair() !struct { abi.Handle, abi.Handle } {
    const result = syscall(.{@backingInt(abi.Syscall.socket_create_pair)});

    return switch (try readStatus(result[0])) {
        .success => .{
            .fromUsizeUnsafe(result[1]),
            .fromUsizeUnsafe(result[2]),
        },
        .out_of_memory => error.OutOfMemory,
        .too_many_handles => error.TooManyHandles,
        else => unexpected(result[0]),
    };
}

pub fn socketSend(sock: abi.Handle, data: []const u8) !usize {
    const result = syscall(.{
        @backingInt(abi.Syscall.socket_send),
        @backingInt(sock),
        @intFromPtr(data.ptr),
        data.len,
    });

    return switch (try readStatus(result[0])) {
        .success => result[1],
        .is_full => error.IsFull,
        .fault => error.Fault,
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        .peer_closed => error.PeerClosed,
        .no_right => error.NoRight,
        else => unexpected(result[0]),
    };
}

pub fn socketReceive(sock: abi.Handle, buffer: []u8) !usize {
    const result = syscall(.{
        @backingInt(abi.Syscall.socket_receive),
        @backingInt(sock),
        @intFromPtr(buffer.ptr),
        buffer.len,
    });

    return switch (try readStatus(result[0])) {
        .success => result[1],
        .is_empty => error.IsEmpty,
        .fault => error.Fault,
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        .peer_closed => error.PeerClosed,
        .no_right => error.NoRight,
        else => unexpected(result[0]),
    };
}

pub fn klogWrite(klog: abi.Handle, data: []allowzero const u8, level: abi.KLogEntry.Level) !void {
    const result = syscall(.{
        @backingInt(abi.Syscall.klog_write),
        @backingInt(klog),
        @intFromPtr(data.ptr),
        data.len,
        @backingInt(level),
    });

    return switch (try readStatus(result[0])) {
        .success => {},
        .fault => error.Fault,
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        .no_right => error.NoRight,
        else => unexpected(result[0]),
    };
}

pub fn klogRead(klog: abi.Handle, buffer: []allowzero u8) !usize {
    const result = syscall(.{
        @backingInt(abi.Syscall.klog_read),
        @backingInt(klog),
        @intFromPtr(buffer.ptr),
        buffer.len,
    });

    return switch (try readStatus(result[0])) {
        .success => result[1],
        .fault => error.Fault,
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        .no_right => error.NoRight,
        .is_empty => error.IsEmpty,
        else => unexpected(result[0]),
    };
}

pub fn klogDisableBackend(resource: abi.Handle) !usize {
    const result = syscall(.{
        @backingInt(abi.Syscall.klog_disable_backend),
        @backingInt(resource),
    });

    return switch (try readStatus(result[0])) {
        .success => result[1],
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        else => unexpected(result[0]),
    };
}

pub fn vmoCreate(size: usize) !abi.Handle {
    const result = syscall(.{
        @backingInt(abi.Syscall.vmo_create),
        size,
    });

    return switch (try readStatus(result[0])) {
        .success => .fromUsizeUnsafe(result[1]),
        .out_of_memory => error.OutOfMemory,
        .too_many_handles => error.TooManyHandles,
        else => unexpected(result[0]),
    };
}

pub fn vmoWrite(vmo: abi.Handle, vmo_offset: usize, data: []const u8) !void {
    const result = syscall(.{
        @backingInt(abi.Syscall.vmo_write),
        @backingInt(vmo),
        vmo_offset,
        @intFromPtr(data.ptr),
        data.len,
    });

    return switch (try readStatus(result[0])) {
        .success => {},
        .out_of_memory => error.OutOfMemory,
        .fault => error.Fault,
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        .no_right => error.NoRight,
        .out_of_range => error.OutOfRange,
        else => unexpected(result[0]),
    };
}

pub fn vmoRead(vmo: abi.Handle, vmo_offset: usize, buffer: []u8) !void {
    const result = syscall(.{
        @backingInt(abi.Syscall.vmo_read),
        @backingInt(vmo),
        vmo_offset,
        @intFromPtr(buffer.ptr),
        buffer.len,
    });

    return switch (try readStatus(result[0])) {
        .success => {},
        .fault => error.Fault,
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        .no_right => error.NoRight,
        .out_of_range => error.OutOfRange,
        else => unexpected(result[0]),
    };
}

pub fn vmoGetSize(vmo: abi.Handle) !usize {
    const result = syscall(.{
        @backingInt(abi.Syscall.vmo_get_size),
        @backingInt(vmo),
    });

    return switch (try readStatus(result[0])) {
        .success => result[1],
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        else => unexpected(result[0]),
    };
}

pub fn vmarMap(vmar: abi.Handle, vmar_offset: usize, vmo: abi.Handle, vmo_offset: usize, len: usize, opts: abi.VmarMapOpts) ![]align(std.heap.page_size_min) u8 {
    const result = syscall(.{
        @backingInt(abi.Syscall.vmar_map),
        @backingInt(vmar),
        vmar_offset,
        @backingInt(vmo),
        vmo_offset,
        len,
        opts.toUsize(),
    });

    return switch (try readStatus(result[0])) {
        .success => @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(result[1]))[0..len],
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        .no_right => error.NoRight,
        .out_of_range => error.OutOfRange,
        .bad_arg => error.BadArg,
        .not_aligned => error.NotAligned,
        .no_gap => error.NoGap,
        .out_of_memory => error.OutOfMemory,
        else => unexpected(result[0]),
    };
}

pub fn vmarUnmap(vmar: abi.Handle, range: []allowzero align(std.heap.page_size_min) u8) !void {
    const result = syscall(.{
        @backingInt(abi.Syscall.vmar_unmap),
        @backingInt(vmar),
        @intFromPtr(range.ptr),
        range.len,
    });

    return switch (try readStatus(result[0])) {
        .success => {},
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        .bad_arg => error.BadArg,
        .out_of_memory => error.OutOfMemory,
        .not_found => error.NotFound,
        .no_right => error.NoRight,
        else => unexpected(result[0]),
    };
}

pub fn portCreate() !abi.Handle {
    const result = syscall(.{@backingInt(abi.Syscall.port_create)});

    return switch (try readStatus(result[0])) {
        .success => .fromUsizeUnsafe(result[1]),
        .out_of_memory => error.OutOfMemory,
        .too_many_handles => error.TooManyHandles,
        else => unexpected(result[0]),
    };
}

pub fn portWait(port: abi.Handle, deadline: abi.Deadline, packet: *allowzero align(1) abi.PortPacket) !void {
    const result = syscall(.{
        @backingInt(abi.Syscall.port_wait),
        @backingInt(port),
        @as(u64, @bitCast(deadline)),
        @intFromPtr(packet),
    });

    return switch (try readStatus(result[0])) {
        .success => {},
        .timeout => error.Timeout,
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        .no_right => error.NoRight,
        .fault => error.Fault,
        .canceled => error.Canceled,
        else => unexpected(result[0]),
    };
}

pub fn processCreate() !struct { abi.Handle, abi.Handle } {
    const result = syscall(.{@backingInt(abi.Syscall.process_create)});

    return switch (try readStatus(result[0])) {
        .success => .{
            .fromUsizeUnsafe(result[1]),
            .fromUsizeUnsafe(result[2]),
        },
        .out_of_memory => error.OutOfMemory,
        .too_many_handles => error.TooManyHandles,
        else => unexpected(result[0]),
    };
}

pub fn processTransferHandles(proc: abi.Handle, infos: []const abi.HandleTransfer, out: []abi.Handle) !void {
    std.debug.assert(infos.len == out.len);
    const result = syscall(.{
        @backingInt(abi.Syscall.process_transfer_handles),
        @backingInt(proc),
        @intFromPtr(infos.ptr),
        @intFromPtr(out.ptr),
        infos.len,
    });

    return switch (try readStatus(result[0])) {
        .success => {},
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        .out_of_memory => error.OutOfMemory,
        .too_many_handles => error.TooManyHandles,
        .too_big => error.TooBig,
        .fault => error.Fault,
        .bad_arg => error.BadArg,
        .bad_state => error.BadState,
        .no_right => error.NoRight,
        else => unexpected(result[0]),
    };
}

pub fn threadCreate(proc: abi.Handle) !abi.Handle {
    const result = syscall(.{
        @backingInt(abi.Syscall.thread_create),
        @backingInt(proc),
    });

    return switch (try readStatus(result[0])) {
        .success => .fromUsizeUnsafe(result[1]),
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        .out_of_memory => error.OutOfMemory,
        .too_many_handles => error.TooManyHandles,
        .no_right => error.NoRight,
        else => unexpected(result[0]),
    };
}

pub fn threadStart(thread: abi.Handle, info: *allowzero align(1) const abi.ThreadStartInfo) !void {
    const result = syscall(.{
        @backingInt(abi.Syscall.thread_start),
        @backingInt(thread),
        @intFromPtr(info),
    });

    return switch (try readStatus(result[0])) {
        .success => {},
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        .fault => error.Fault,
        .bad_state => error.BadState,
        .bad_arg => error.BadArg,
        .out_of_memory => error.OutOfMemory,
        .no_right => error.NoRight,
        else => unexpected(result[0]),
    };
}

pub fn threadExit() noreturn {
    _ = syscall(.{@backingInt(abi.Syscall.thread_exit)});
    unreachable;
}

pub fn getBootNs() u64 {
    const result = syscall(.{@backingInt(abi.Syscall.get_boot_ns)});
    expectSuccess(result[0]);
    return result[1];
}

pub fn sleepUntil(deadline: abi.Deadline) void {
    const result = syscall(.{
        @backingInt(abi.Syscall.sleep_until),
        @as(usize, @bitCast(deadline)),
    });

    expectSuccess(result[0]);
}

pub fn resourceClone(handle: abi.Handle, new_base: u64, new_len: u64) !abi.Handle {
    const result = syscall(.{
        @backingInt(abi.Syscall.resource_clone),
        @backingInt(handle),
        new_base,
        new_len,
    });

    return switch (try readStatus(result[0])) {
        .success => .fromUsizeUnsafe(result[1]),
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        .no_right => error.NoRight,
        .out_of_memory => error.OutOfMemory,
        .too_many_handles => error.TooManyHandles,
        else => unexpected(result[0]),
    };
}

pub fn x86IoPortsAcquire(resource: abi.Handle, base: u64, len: u64) !void {
    const result = syscall(.{
        @backingInt(abi.Syscall.x86_ioports_acquire),
        @backingInt(resource),
        base,
        len,
    });

    return switch (try readStatus(result[0])) {
        .success => {},
        .bad_handle => error.BadHandle,
        .bad_handle_kind => error.BadHandleKind,
        .no_right => error.NoRight,
        .out_of_memory => error.OutOfMemory,
        else => unexpected(result[0]),
    };
}

fn readStatus(int: usize) error{Unexpected}!abi.Status {
    return std.enums.fromInt(abi.Status, int) orelse unexpected(int);
}

fn unexpected(status: usize) error{Unexpected} {
    if (builtin.optimize.runtimeSafety()) {
        // TODO: print warning
    }

    _ = status;
    return error.Unexpected;
}

fn expectSuccess(int: usize) void {
    if (int == @backingInt(abi.Status.success)) return;
    unexpected(int) catch {};
    @panic("infallible syscall failed");
}

pub fn syscall(args: anytype) [4]usize {
    const args7 = args ++ @as([7 - args.len]usize, @splat(0));
    return syscall7(args7);
}

pub fn syscall7(args: [7]usize) [4]usize {
    var ret0: usize = undefined;
    var ret1: usize = undefined;
    var ret2: usize = undefined;
    var ret3: usize = undefined;

    asm volatile (
        \\ int $0x80
        : [ret0] "={rax}" (ret0),
          [ret1] "={rdi}" (ret1),
          [ret2] "={rsi}" (ret2),
          [ret3] "={rdx}" (ret3),
        : [arg0] "{rax}" (args[0]),
          [arg1] "{rdi}" (args[1]),
          [arg2] "{rsi}" (args[2]),
          [arg3] "{rdx}" (args[3]),
          [arg4] "{r10}" (args[4]),
          [arg5] "{r8}" (args[5]),
          [arg6] "{r9}" (args[6]),
        : .{ .memory = true });

    return .{ ret0, ret1, ret2, ret3 };
}
