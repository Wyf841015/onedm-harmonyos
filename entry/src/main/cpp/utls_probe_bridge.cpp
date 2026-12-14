// r530：uTLS 指纹探针 NAPI 桥（独立库 libutlsprobe.so，不并入 libentry.so）。
//
// 暴露一个异步函数给 ArkTS：
//   utlsFetch(url, referer, cookie, ua) -> Promise<string>
// 它 dlopen() 同包内的 libfetcher.so（Go c-shared，bogdanfinn/tls-client
// Chrome_152 指纹画像），在工作线程（napi_async_work）里调它的 Fetch()
// 导出，把结果文本（PROFILE/STATUS/FINAL_URL/BODY_BYTES/BODY_HEAD/ERROR）
// 原样 resolve 回来。加载/调用失败一律以 "ERROR: ..." 文本返回，不吞错。
// 本文件是 r530 新增，既有 cpp 文件（napi_init/ffmpeg_bridge/aria2_bridge）
// 一概未动；桥的形态与 2026-12-05 utls-smoke 冒烟桥一致（那次真机已跑通）。
//
// r532：追加第二个导出（本文件是 r530 的自有新文件，在此续写）：
//   utlsFetchToFile(url, referer, cookie, ua, destPath) -> Promise<string>
// 调 libfetcher.so 的 FetchToFile()：正文由 Go 侧流式写 destPath，结果
// 文本为 PROFILE/STATUS/FINAL_URL/BYTES/ERROR。口径与 utlsFetch 一致——
// 异步工作线程执行、失败以文本返回不 reject、不吞错。
#include "napi/native_api.h"

#include <dlfcn.h>
#include <mutex>
#include <string>

namespace {

using FetchFn = char *(*)(const char *, const char *, const char *, const char *);
using FetchToFileFn = char *(*)(const char *, const char *, const char *, const char *, const char *);
using FetchFreeFn = void (*)(char *);
// r602: optional export (older libfetcher.so lacks it) — drop Go-side
// shared connection pools on network switch.
using ResetPoolFn = void (*)();

std::mutex g_mu;
FetchFn g_fetch = nullptr;
FetchToFileFn g_fetchToFile = nullptr;
FetchFreeFn g_fetchFree = nullptr;
ResetPoolFn g_resetPool = nullptr;
std::string g_loadError;

bool EnsureLoaded() {
    std::lock_guard<std::mutex> lk(g_mu);
    if (g_fetch != nullptr) {
        return true;
    }
    if (!g_loadError.empty()) {
        return false;
    }
    void *handle = dlopen("libfetcher.so", RTLD_NOW);
    if (handle == nullptr) {
        const char *err = dlerror();
        g_loadError = err != nullptr ? err : "dlopen libfetcher.so failed";
        return false;
    }
    g_fetch = reinterpret_cast<FetchFn>(dlsym(handle, "Fetch"));
    g_fetchToFile = reinterpret_cast<FetchToFileFn>(dlsym(handle, "FetchToFile"));
    g_fetchFree = reinterpret_cast<FetchFreeFn>(dlsym(handle, "FetchFree"));
    // r602: ResetPool is optional — absence only loses pool clearing.
    g_resetPool = reinterpret_cast<ResetPoolFn>(dlsym(handle, "ResetPool"));
    if (g_fetch == nullptr || g_fetchToFile == nullptr || g_fetchFree == nullptr) {
        g_loadError = "dlsym Fetch/FetchToFile/FetchFree failed";
        g_fetch = nullptr;
        g_fetchToFile = nullptr;
        g_fetchFree = nullptr;
        return false;
    }
    return true;
}

struct FetchWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string url;
    std::string referer;
    std::string cookie;
    std::string ua;
    // r532：非空 = 走 FetchToFile（正文流式落盘到此路径）；空 = 走 Fetch。
    std::string destPath;
    std::string result;
};

void Execute(napi_env /*env*/, void *data) {
    auto *w = static_cast<FetchWork *>(data);
    if (!EnsureLoaded()) {
        w->result = "ERROR: libfetcher.so load failed: " + g_loadError;
        return;
    }
    char *r = nullptr;
    if (!w->destPath.empty()) {
        r = g_fetchToFile(w->url.c_str(), w->referer.c_str(), w->cookie.c_str(), w->ua.c_str(),
            w->destPath.c_str());
    } else {
        r = g_fetch(w->url.c_str(), w->referer.c_str(), w->cookie.c_str(), w->ua.c_str());
    }
    if (r != nullptr) {
        w->result = r;
        g_fetchFree(r);
    } else {
        w->result = "ERROR: Fetch returned null";
    }
}

void Complete(napi_env env, napi_status /*status*/, void *data) {
    auto *w = static_cast<FetchWork *>(data);
    napi_value res = nullptr;
    napi_create_string_utf8(env, w->result.c_str(), w->result.size(), &res);
    napi_resolve_deferred(env, w->deferred, res);
    napi_delete_async_work(env, w->work);
    delete w;
}

std::string GetArgString(napi_env env, napi_value v) {
    size_t len = 0;
    napi_get_value_string_utf8(env, v, nullptr, 0, &len);
    std::string s(len + 1, '\0');
    size_t written = 0;
    napi_get_value_string_utf8(env, v, &s[0], len + 1, &written);
    s.resize(written);
    return s;
}

napi_value UtlsFetch(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value args[4] = {nullptr, nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    auto *w = new FetchWork();
    if (argc > 0) {
        w->url = GetArgString(env, args[0]);
    }
    if (argc > 1) {
        w->referer = GetArgString(env, args[1]);
    }
    if (argc > 2) {
        w->cookie = GetArgString(env, args[2]);
    }
    if (argc > 3) {
        w->ua = GetArgString(env, args[3]);
    }
    napi_value promise = nullptr;
    napi_create_promise(env, &w->deferred, &promise);
    napi_value workName = nullptr;
    napi_create_string_utf8(env, "UtlsFetch", NAPI_AUTO_LENGTH, &workName);
    napi_create_async_work(env, nullptr, workName, Execute, Complete, w, &w->work);
    napi_queue_async_work(env, w->work);
    return promise;
}

// r532：与 UtlsFetch 同构，多收一个 destPath（第 5 参）；Execute 按
// destPath 非空分流到 FetchToFile。
napi_value UtlsFetchToFile(napi_env env, napi_callback_info info) {
    size_t argc = 5;
    napi_value args[5] = {nullptr, nullptr, nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    auto *w = new FetchWork();
    if (argc > 0) {
        w->url = GetArgString(env, args[0]);
    }
    if (argc > 1) {
        w->referer = GetArgString(env, args[1]);
    }
    if (argc > 2) {
        w->cookie = GetArgString(env, args[2]);
    }
    if (argc > 3) {
        w->ua = GetArgString(env, args[3]);
    }
    if (argc > 4) {
        w->destPath = GetArgString(env, args[4]);
    }
    napi_value promise = nullptr;
    napi_create_promise(env, &w->deferred, &promise);
    napi_value workName = nullptr;
    napi_create_string_utf8(env, "UtlsFetchToFile", NAPI_AUTO_LENGTH, &workName);
    napi_create_async_work(env, nullptr, workName, Execute, Complete, w, &w->work);
    napi_queue_async_work(env, w->work);
    return promise;
}

// r602: synchronous pool reset (Go side just drops a map) — called from
// the network-switch listener; returns whether the reset actually ran.
napi_value UtlsResetPool(napi_env env, napi_callback_info /*info*/) {
    bool ok = false;
    if (EnsureLoaded() && g_resetPool != nullptr) {
        g_resetPool();
        ok = true;
    }
    napi_value res = nullptr;
    napi_get_boolean(env, ok, &res);
    return res;
}

napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"utlsFetch", nullptr, UtlsFetch, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"utlsFetchToFile", nullptr, UtlsFetchToFile, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"utlsResetPool", nullptr, UtlsResetPool, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

} // namespace

static napi_module g_module = {
    1, 0, nullptr, Init, "utlsprobe", nullptr, {0},
};

extern "C" __attribute__((constructor)) void RegisterUtlsProbeModule() {
    napi_module_register(&g_module);
}
