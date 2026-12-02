/// P2P 宿主函数：给 WASM 插件调用 DHT 能力。
///
/// Phase 1：经 Discovery 接口访问网络后端（当前为 Chord 适配器），
/// 不再直接持有 *ChordNode。行为与迁移前逐字一致。
const std = @import("std");
const wasm3 = @cImport({
    @cInclude("wasm3.h");
});

const discovery_mod = @import("../p2p/discovery.zig");
const Discovery = discovery_mod.Discovery;
const meta_types = @import("../p2p/metadata/types.zig");
const Permission = meta_types.Permission;

/// 从 wasm3 运行时获取 Discovery 指针（由 main 在创建 runtime 时注入）
fn getDiscovery(runtime: wasm3.IM3Runtime) ?*Discovery {
    const userdata = wasm3.m3_GetUserData(runtime);
    if (userdata) |u| {
        return @as(*Discovery, @ptrCast(@alignCast(u)));
    }
    return null;
}

/// 从 WASM 线性内存读取字符串
fn readWasmMem(runtime: wasm3.IM3Runtime, ptr: u32, len: u32) []const u8 {
    var mem_size: u32 = 0;
    const mem = wasm3.m3_GetMemory(runtime, &mem_size, 0) orelse return "";
    if (ptr + len > mem_size) return "";
    return mem[ptr .. ptr + len];
}

/// 向 WASM 线性内存写入数据，返回写入的指针
/// 使用 64KB 偏移处，避免与 WASM 数据段（<16KB）和栈（顶部）冲突
fn writeWasmMem(runtime: wasm3.IM3Runtime, data: []const u8) u32 {
    var mem_size: u32 = 0;
    const mem = wasm3.m3_GetMemory(runtime, &mem_size, 0) orelse return 0;
    const offset = 64 * 1024;
    if (data.len == 0 or offset + data.len > mem_size) return 0;
    @memcpy(mem[offset..][0..data.len], data);
    return @intCast(offset);
}

/// wasm3 原始调用栈访问：sp[0]=返回值槽, sp[1]=第1个参数, sp[2]=第2个参数, ...
fn spParam(sp: ?*u64, index: usize) u64 {
    const arr = @as([*]u64, @ptrCast(@alignCast(sp.?)));
    return arr[index];
}

fn setRet(sp: ?*u64, val: i32) void {
    @as(*i32, @ptrCast(@alignCast(sp.?))).* = val;
}

/// 计算 key 的 SHA-1 哈希（与 Chord ID 生成一致），转成环位置 NodeId
fn hashKeyId(key: []const u8) discovery_mod.NodeId {
    var ctx = std.crypto.hash.Sha1.init(.{});
    ctx.update(key);
    const digest = ctx.finalResult();
    return std.mem.readInt(discovery_mod.NodeId, &digest, .big);
}

/// dht_get(key_ptr: i32, key_len: i32) → value_ptr: i32
/// 从 DHT 获取值，返回指向 WASM 内存中 JSON 字符串的指针（0=未找到）
pub fn host_dht_get(rt: ?*anyopaque, _: ?*anyopaque, sp: ?*u64, _: ?*anyopaque) callconv(.C) ?*const anyopaque {
    const runtime = @as(wasm3.IM3Runtime, @ptrCast(rt));
    const disc = getDiscovery(runtime) orelse {
        setRet(sp, 0);
        return null;
    };

    const key_ptr = @as(u32, @truncate(spParam(sp, 1)));
    const key_len = @as(u32, @truncate(spParam(sp, 2)));
    const key = readWasmMem(runtime, key_ptr, key_len);
    if (key.len == 0) {
        setRet(sp, 0);
        return null;
    }

    const alloc = std.heap.page_allocator;
    // entry 的切片由 alloc 拥有，用完须释放（本地/远程路径均如此）
    const entry = disc.dhtGet(alloc, hashKeyId(key), key) catch null orelse {
        setRet(sp, 0);
        return null;
    };
    defer {
        alloc.free(entry.key);
        alloc.free(entry.value);
        alloc.free(entry.owner);
    }

    const json = std.json.stringifyAlloc(alloc, entry, .{}) catch {
        setRet(sp, 0);
        return null;
    };
    defer alloc.free(json);
    setRet(sp, @intCast(writeWasmMem(runtime, json)));
    return null;
}

/// dht_put(key_ptr, key_len, value_ptr, value_len, permission) → i32(0=ok, 1=err)
pub fn host_dht_put(rt: ?*anyopaque, _: ?*anyopaque, sp: ?*u64, _: ?*anyopaque) callconv(.C) ?*const anyopaque {
    const runtime = @as(wasm3.IM3Runtime, @ptrCast(rt));
    const disc = getDiscovery(runtime) orelse {
        setRet(sp, 1);
        return null;
    };

    const key_ptr = @as(u32, @truncate(spParam(sp, 1)));
    const key_len = @as(u32, @truncate(spParam(sp, 2)));
    const value_ptr = @as(u32, @truncate(spParam(sp, 3)));
    const value_len = @as(u32, @truncate(spParam(sp, 4)));
    const permission = @as(u32, @truncate(spParam(sp, 5)));

    const key = readWasmMem(runtime, key_ptr, key_len);
    const value = readWasmMem(runtime, value_ptr, value_len);

    if (key.len == 0 or value.len == 0) {
        setRet(sp, 1);
        return null;
    }

    // 归一化 permission（与迁移前一致：非法值钳制为 private），再交给后端
    const perm = Permission.fromU8(@as(u8, @truncate(permission)));
    const owner = disc.state().own_pk_hex;
    const ok = disc.dhtPut(hashKeyId(key), key, value, owner, @intFromEnum(perm)) catch false;

    if (ok) {
        std.debug.print("[p2p_bindings] dht_put: key={s} 已存储\n", .{key});
        setRet(sp, 0);
    } else {
        setRet(sp, 1);
    }
    return null;
}

/// node_info() → ptr: i32
pub fn host_node_info(rt: ?*anyopaque, _: ?*anyopaque, sp: ?*u64, _: ?*anyopaque) callconv(.C) ?*const anyopaque {
    const runtime = @as(wasm3.IM3Runtime, @ptrCast(rt));
    const disc = getDiscovery(runtime) orelse {
        setRet(sp, 0);
        return null;
    };

    const st = disc.state();
    const info = std.json.stringifyAlloc(std.heap.page_allocator, .{
        .id = std.mem.toBytes(st.own_id),
        .host = st.own_host,
        .port = st.own_port,
        .successor = if (st.successor) |s| .{
            .id = std.mem.toBytes(s.id),
            .host = s.host,
            .port = s.port,
        } else null,
        .predecessor = if (st.predecessor) |p| .{
            .id = std.mem.toBytes(p.id),
            .host = p.host,
            .port = p.port,
        } else null,
        .store_count = st.store_count,
    }, .{}) catch {
        setRet(sp, 0);
        return null;
    };
    defer std.heap.page_allocator.free(info);

    setRet(sp, @intCast(writeWasmMem(runtime, info)));
    return null;
}
