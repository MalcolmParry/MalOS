const std = @import("std");
const syscall = @import("syscall.zig");
const abi = @import("abi");
const fs = abi.fs;
const assert = std.debug.assert;
const Handle = abi.syscall.Handle;
const Server = @This();

slots: []Slot,
slot_bump: u32 = 1,
used_slots: u32 = 1,
first_free_slot: OptSlotId = .none,

port: Handle,
vtable: *const VTable,

pub const Key = packed struct(u64) {
    slot: u32,
    gen: u31,
    unused: u1 = 0,
};

pub const Slot = extern struct {
    gen_and_free: packed struct(u32) {
        gen: u31,
        free: bool,
    },
    handle_or_next_free: extern union {
        handle: Handle,
        next_free: OptSlotId,
    },
};

pub const OptSlotId = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub fn unwrap(opt: OptSlotId) ?u32 {
        if (opt == .none) return null;
        return @backingInt(opt);
    }

    pub fn wrap(id: ?u32) OptSlotId {
        if (id == null) return .none;
        return @fromBackingInt(id.?);
    }
};

pub const HostInfo = struct {
    channel: Handle,
    slots: []Slot,
    vtable: *const VTable,
};

pub const DirTraverseError = error{ NotSupported, WrongType, NotFound };
pub const DirReadError = error{ WrongType, NotSupported, End, TooBig };
pub const BdReadError = error{ WrongType, Io, OutOfRange, NoResources, Unexpected };

pub const DirEntry = struct {
    next_key: u64,
    name_len: u8,
    kind: fs.FileKind,
};

pub const VTable = struct {
    dir_traverse: *const fn (*Server, parent_slot: u32, child_slot: u32, path: []const u8) DirTraverseError!fs.FileKind,
    dir_read: *const fn (*Server, slot: u32, key: u64, name_buffer: []u8) DirReadError!DirEntry,

    bd_read: ?*const fn (*Server, slot: u32, vmo: Handle, vmo_offset: u64, extents: []const fs.BdRead.Extent) BdReadError!void = null,
};

pub fn host(info: HostInfo) !void {
    const port = try syscall.portCreate();
    defer syscall.handleClose(port);

    var server: Server = .{
        .slots = info.slots,
        .port = port,
        .vtable = info.vtable,
    };

    server.slots[0] = .{
        .gen_and_free = .{ .gen = 0, .free = false },
        .handle_or_next_free = .{ .handle = info.channel },
    };

    try syscall.objectWaitAsync(info.channel, port, .{ .peer_closed = true, .readable = true }, @bitCast(Key{ .slot = 0, .gen = 0 }));

    while (true) {
        if (server.used_slots == 0) return;

        var packet: abi.syscall.PortPacket = undefined;
        try syscall.portWait(port, .never, &packet);

        const key: Key = @bitCast(packet.key);
        const slot = server.getSlot(key) orelse continue;
        const handle = slot.handle_or_next_free.handle;

        assert(packet.kind == .signal);
        const signal = &packet.payload.signal;

        var msg_size: usize = undefined;
        var msg_handle_count: usize = undefined;
        var msg_buffer: [abi.syscall.max_channel_msg_bytes]u8 align(16) = undefined;
        var msg_handle_buffer: [abi.syscall.max_channel_msg_handles]abi.syscall.HandleReceive = undefined;
        syscall.channelReceive(handle, &msg_buffer, &msg_handle_buffer, &msg_size, &msg_handle_count) catch {
            server.closeSlot(key);
            continue;
        };

        const msg = msg_buffer[0..msg_size];
        const handles = msg_handle_buffer[0..msg_handle_count];
        defer for (handles) |recv| {
            if (recv.handle == .invalid) continue;
            syscall.handleClose(recv.handle);
        };

        if (msg.len < @sizeOf(fs.Request)) {
            server.closeSlot(key);
            continue;
        }
        const request: *const fs.Request = @ptrCast(msg.ptr);

        server.handleMessage(request.*, msg, handles, key) catch |err| switch (err) {
            error.CloseConnection => {
                server.closeSlot(key);
                continue;
            },
            else => |x| {
                const reply: fs.ReplyHeader = .{
                    .result = switch (x) {
                        error.NotSupported => .not_supported,
                        error.WrongType => .wrong_type,
                        error.OutOfRange => .out_of_range,
                        error.Unexpected => .unexpected,
                        error.NoResources => .no_resources,
                        error.Io => .io,
                    },
                    .request = request.*,
                };

                syscall.channelSend(handle, std.mem.asBytes(&reply), &.{}) catch {
                    server.closeSlot(key);
                    continue;
                };
            },
        };

        syscall.objectWaitAsync(handle, port, signal.trigger, @bitCast(key)) catch {
            server.closeSlot(key);
            continue;
        };
    }
}

fn handleMessage(server: *Server, request: fs.Request, msg: []align(16) const u8, handles: []abi.syscall.HandleReceive, key: Key) !void {
    const slot = server.getSlot(key).?;
    const handle = slot.handle_or_next_free.handle;

    switch (request) {
        .dir_traverse => {
            if (msg.len < @sizeOf(fs.DirTraverse)) return error.CloseConnection;
            const dir_traverse: *const fs.DirTraverse = @ptrCast(msg.ptr);
            _ = dir_traverse;

            const path = msg[@sizeOf(fs.DirTraverse)..];
            if (handles.len != 1) return error.CloseConnection;

            const receive = &handles[0];
            if (receive.kind != .channel or !receive.rights.hasAll(.{ .read = true, .write = true })) return error.CloseConnection;

            const child = receive.handle;
            receive.handle = .invalid;

            const new_slot, const new_key = server.allocSlot() catch {
                const reply: fs.ReplyHeader = .{ .result = .no_resources, .request = request };
                syscall.channelSend(child, std.mem.asBytes(&reply), &.{}) catch {};
                syscall.handleClose(child);
                return;
            };

            new_slot.* = .{
                .gen_and_free = .{
                    .gen = new_slot.gen_and_free.gen,
                    .free = false,
                },
                .handle_or_next_free = .{ .handle = child },
            };

            const kind = server.vtable.dir_traverse(server, key.slot, new_key.slot, path) catch |err| {
                const reply: fs.ReplyHeader = .{
                    .result = switch (err) {
                        error.NotSupported => .not_supported,
                        error.WrongType => .wrong_type,
                        error.NotFound => .not_found,
                    },
                    .request = request,
                };

                syscall.channelSend(child, std.mem.asBytes(&reply), &.{}) catch {};
                server.closeSlot(new_key);
                return;
            };

            const reply: fs.DirTraverse.Reply = .{
                .header = .{ .result = .success, .request = request },
                .kind = kind,
            };

            syscall.channelSend(child, std.mem.asBytes(&reply), &.{}) catch {
                server.closeSlot(new_key);
                return;
            };

            syscall.objectWaitAsync(child, server.port, .{ .peer_closed = true, .readable = true }, @bitCast(new_key)) catch {
                server.closeSlot(new_key);
                return;
            };
        },
        .dir_read => {
            if (msg.len < @sizeOf(fs.DirRead)) return error.CloseConnection;
            const dir_read: *const fs.DirRead = @ptrCast(msg.ptr);

            var reply_buffer: [abi.syscall.max_channel_msg_bytes]u8 align(16) = undefined;
            var writer: std.Io.Writer = .fixed(&reply_buffer);

            const header: *fs.DirRead.Reply = @ptrCast(&reply_buffer);
            writer.end += @sizeOf(fs.DirRead.Reply);

            var next_key = dir_read.key;
            while (next_key != fs.DirRead.end_key) {
                if (writer.unusedCapacityLen() < @sizeOf(fs.DirRead.Entry)) break;
                const abi_entry: *fs.DirRead.Entry = @ptrCast(@alignCast(&reply_buffer[writer.end]));

                const name_buffer = writer.unusedCapacitySlice()[@sizeOf(fs.DirRead.Entry)..];
                const entry = server.vtable.dir_read(server, key.slot, next_key, name_buffer) catch |err| switch (err) {
                    error.End => {
                        next_key = fs.DirRead.end_key;
                        break;
                    },
                    error.TooBig => break,
                    else => |x| return x,
                };

                next_key = entry.next_key;
                const entry_align = std.mem.Alignment.@"8";
                const unaligned_len = @as(usize, @sizeOf(fs.DirRead.Entry)) + entry.name_len;
                const entry_len = entry_align.forward(unaligned_len);

                abi_entry.* = .{
                    .entry_len = @intCast(entry_len),
                    .name_len = entry.name_len,
                    .kind = entry.kind,
                };

                const start = writer.end;
                writer.end += entry_len;
                @memset(writer.buffer[start + unaligned_len .. writer.end], 0);
            }

            header.* = .{
                .header = .{ .result = .success, .request = request },
                .next_key = next_key,
            };

            syscall.channelSend(handle, writer.buffered(), &.{}) catch return error.CloseConnection;
        },
        .bd_read => {
            const func = server.vtable.bd_read orelse return error.NotSupported;

            if (msg.len < @sizeOf(fs.BdRead)) return error.CloseConnection;
            const bd_read: *const fs.BdRead = @ptrCast(msg.ptr);

            if (handles.len != 1) return error.CloseConnection;
            const vmo_recv = handles[0];
            if (vmo_recv.kind != .vmo or !vmo_recv.rights.hasAll(.{ .write = true })) return error.CloseConnection;
            const vmo = vmo_recv.handle;

            const extent_bytes = msg[@sizeOf(fs.BdRead)..];
            if (extent_bytes.len % @sizeOf(fs.BdRead.Extent) != 0) return error.CloseConnection;
            const extent_count = extent_bytes.len / @sizeOf(fs.BdRead.Extent);
            const extents = @as([*]const fs.BdRead.Extent, @ptrCast(@alignCast(extent_bytes.ptr)))[0..extent_count];

            try func(server, key.slot, vmo, bd_read.vmo_offset, extents);

            const reply: fs.ReplyHeader = .{ .result = .success, .request = .bd_read };
            syscall.channelSend(handle, std.mem.asBytes(&reply), &.{}) catch return error.CloseConnection;
        },
        else => return error.NotSupported,
    }
}

fn getSlot(server: *Server, key: Key) ?*Slot {
    if (key.slot >= server.slot_bump) return null;
    const slot = &server.slots[key.slot];
    if (slot.gen_and_free.free) return null;
    if (slot.gen_and_free.gen != key.gen) return null;
    return slot;
}

fn closeSlot(server: *Server, key: Key) void {
    const slot = server.getSlot(key).?;
    assert(!slot.gen_and_free.free);
    syscall.handleClose(slot.handle_or_next_free.handle);

    slot.gen_and_free = .{
        .free = true,
        .gen = slot.gen_and_free.gen +% 1,
    };

    slot.handle_or_next_free = .{ .next_free = server.first_free_slot };
    server.first_free_slot = .wrap(key.slot);
    server.used_slots -= 1;
}

fn allocSlot(server: *Server) !struct { *Slot, Key } {
    if (server.first_free_slot.unwrap()) |id| {
        const slot = &server.slots[id];
        assert(slot.gen_and_free.free);

        server.first_free_slot = slot.handle_or_next_free.next_free;
        server.used_slots += 1;

        slot.gen_and_free.free = false;
        slot.handle_or_next_free = undefined;
        return .{ slot, .{ .slot = id, .gen = slot.gen_and_free.gen } };
    } else {
        const id = server.slot_bump;
        if (id >= server.slots.len) return error.NoResources;

        server.slot_bump += 1;
        server.used_slots += 1;

        const slot = &server.slots[id];
        slot.* = .{
            .gen_and_free = .{ .gen = 0, .free = false },
            .handle_or_next_free = undefined,
        };

        return .{ slot, .{ .slot = id, .gen = slot.gen_and_free.gen } };
    }
}
