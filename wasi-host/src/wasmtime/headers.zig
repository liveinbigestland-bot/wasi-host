/// wasmtime C API 封装 — 集中 @cImport 入口
///
/// 第三方库：third_party/wasmtime/ (官方 C API artifact)
/// - include/    wasmtime.h, wasm.h, wasi.h
/// - lib/.../wasmtime.lib  import lib (Windows)
/// - 运行时：wasmtime.dll (Windows)
///
/// 交叉编译：armv7-linux-musleabihf + x86_64-linux-musl 待构建 (Phase 0 cross)
pub const c = @cImport({
    // 避免 wasmtime.h 里的宏和 zig 冲突
    @cDefine("WASM_API_EXTERN", "");
    @cDefine("WASI_API_EXTERN", "");
    @cDefine("WASMTIME_API_EXTERN", "");
    @cInclude("wasmtime.h");
});

// 类型别名 — 让代码更可读
pub const Engine = c.wasm_engine_t;
pub const Config = c.wasm_config_t;
pub const Module = c.wasmtime_module_t;
pub const Store = c.wasmtime_store_t;
pub const Context = c.wasmtime_context_t;
pub const Linker = c.wasmtime_linker_t;
pub const Instance = c.wasmtime_instance_t;
pub const Trap = c.wasm_trap_t;
pub const Error = c.wasmtime_error_t;
pub const Extern = c.wasmtime_extern_t;
pub const Func = c.wasmtime_func_t;
pub const Val = c.wasmtime_val_t;
pub const ValKind = c.wasmtime_valkind_t;

// ValKind 常量（WASMTIME_I32 = 0, WASMTIME_I64 = 1, ...）
// 注：不叫 i32/i64/f32/f64 以避免遮蔽 Zig 内建类型名
pub const Kind = struct {
    pub const int32: u8 = c.WASMTIME_I32;
    pub const int64: u8 = c.WASMTIME_I64;
    pub const float32: u8 = c.WASMTIME_F32;
    pub const float64: u8 = c.WASMTIME_F64;
    pub const v128: u8 = c.WASMTIME_V128;
    pub const funcref: u8 = c.WASMTIME_FUNCREF;
    pub const externref: u8 = c.WASMTIME_EXTERNREF;
    pub const anyref: u8 = c.WASMTIME_ANYREF;
};

// Extern kind 常量
pub const ExternKind = struct {
    pub const func: u8 = c.WASMTIME_EXTERN_FUNC;
    pub const global: u8 = c.WASMTIME_EXTERN_GLOBAL;
    pub const table: u8 = c.WASMTIME_EXTERN_TABLE;
    pub const memory: u8 = c.WASMTIME_EXTERN_MEMORY;
};

// WASI config
pub const WasiConfig = c.wasi_config_t;

/// wasmtime 返回值 — Zig 友好的错误处理
pub const WasmError = error{
    ConfigNew,
    EngineNew,
    ModuleNew,
    StoreNew,
    FuelSet,
    WasiConfig,
    WasiSet,
    WasiLink,
    LinkerNew,
    Instantiate,
    InstantiateTrap,
    FuncCall,
    Trap,
    ExportNotFound,
    OutOfMemory,
};
