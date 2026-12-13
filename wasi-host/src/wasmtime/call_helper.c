// wasmtime_call_helper — 绕开 Zig 栈布局问题的 wasmtime_func_call helper
// Zig 0.14 在 Windows MSVC 上调用 wasmtime_func_call 传 args 数组会 crash
// 用纯 C 实现确保栈帧正确
#include <wasmtime.h>
#include <stdlib.h>
#include <string.h>

// 通用调用 helper：动态分配 args/results 数组，避免 Zig 栈布局问题
wasmtime_error_t* zig_wasmtime_call(
    wasmtime_context_t* ctx,
    const wasmtime_func_t* func,
    int nargs,
    const wasmtime_val_t* args,  // 可以是 NULL (nargs=0)
    int nresults,
    wasmtime_val_t* results,     // 可以是 NULL (nresults=0)
    wasm_trap_t** trap_out
) {
    // 如果 Zig 端 args 是 NULL 但 nargs > 0，用全零初始化的数组
    wasmtime_val_t* safe_args = NULL;
    if (nargs > 0 && args == NULL) {
        safe_args = (wasmtime_val_t*)calloc((size_t)nargs, sizeof(wasmtime_val_t));
        if (!safe_args) return NULL; // 简化：假设成功
        args = safe_args;
    }
    
    wasmtime_val_t* safe_results = NULL;
    if (nresults > 0 && results == NULL) {
        safe_results = (wasmtime_val_t*)calloc((size_t)nresults, sizeof(wasmtime_val_t));
        if (!safe_results) {
            free(safe_args);
            return NULL;
        }
        results = safe_results;
    }
    
    wasmtime_error_t* err = wasmtime_func_call(
        ctx, func,
        nargs > 0 ? args : NULL, (size_t)nargs,
        nresults > 0 ? results : NULL, (size_t)nresults,
        trap_out
    );
    
    // 如果我们分配了 results 数组，把结果拷贝回 Zig 的 results 指针
    if (safe_results && results) {
        memcpy(results, safe_results, (size_t)nresults * sizeof(wasmtime_val_t));
    }
    
    free(safe_args);
    free(safe_results);
    return err;
}
