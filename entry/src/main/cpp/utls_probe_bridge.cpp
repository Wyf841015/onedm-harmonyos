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
#include <pthread.h>
#include <pthread.h>
#include <string>

namespace {

using FetchFn = char *(*)(const char *, const char *, const char *, const char *);
using FetchToFileFn = char *(*)(const char *, const char *, const char *, const char *, const char *);
using FetchFreeFn = void (*)(char *);
// r602: optional export (older libfetcher.so lacks it) — drop Go-side
// shared connection pools on network switch.
using ResetPoolFn = void (*)();

std::mutex g_mu;
// 请求执行持共享锁、ResetPool 持独占锁：连接池重置不与后台 Fetch 并发
pthread_rwlock_t g_poolMu = PTHREAD_RWLOCK_INITIALIZER; // OHOS libc++ 无 std::shared_mutex，用 pthread 读写锁等价实现
void *g_handle = nullptr;
FetchFn g_fetch = nullptr;
FetchToFileFn g_fetchToFile = nullptr;
FetchFreeFn g_fetchFree = nullptr;
ResetPoolFn g_resetPool = nullptr;
std::string g_loadError;
bool g_loadPermanentFailure = false;

bool EnsureLoaded() {
    std::lock_guard<std::mutex> lk(g_mu);
    if (g_fetch != nullptr) {
        return true;
    }
    if (g_loadPermanentFailure) {
        return false;
    }
    // dlopen 失败可能是临时故障（库尚未就绪）：不永久缓存，下次调用重试；
    // dlsym 缺必需符号是永久错误，dlclose 后不再重试。
    void *handle = dlopen("libfetcher.so", RTLD_NOW);
    if (handle == nullptr) {
        const char *err = dlerror();
        g_loadError = err != nullptr ? err : "dlopen libfetcher.so failed";
        return false;
    }
    FetchFn fetch = reinterpret_cast<FetchFn>(dlsym(handle, "Fetch"));
    FetchToFileFn fetchToFile = reinterpret_cast<FetchToFileFn>(dlsym(handle, "FetchToFile"));
    FetchFreeFn fetchFree = reinterpret_cast<FetchFreeFn>(dlsym(handle, "FetchFree"));
    // r602: ResetPool is optional — absence only loses pool clearing.
    ResetPoolFn resetPool = reinterpret_cast<ResetPoolFn>(dlsym(handle, "ResetPool"));
    if (fetch == nullptr || fetchToFile == nullptr || fetchFree == nullptr) {
        g_loadError = "dlsym Fetch/FetchToFile/FetchFree failed";
        g_loadPermanentFailure = true;
        dlclose(handle);
        return false;
    }
    g_handle = handle;
    g_fetch = fetch;
    g_fetchToFile = fetchToFile;
    g_fetchFree = fetchFree;
    g_resetPool = resetPool;
    g_loadError.clear();
    return true;
}

struct FetchWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string url;
    std::string referer;
    std::string cookie;
    std::string ua;
    // 独立操作类型区分普通请求与文件下载，不靠 destPath 是否为空猜
    bool toFile = false;
    std::string destPath;
    std::string result;
};

void Execute(napi_env /*env*/, void *data) {
    auto *w = static_cast<FetchWork *>(data);
    if (!EnsureLoaded()) {
        w->result = "ERROR: libfetcher.so load failed: " + g_loadError;
        return;
    }
    pthread_rwlock_rdlock(&g_poolMu); struct PoolRdGuard { ~PoolRdGuard() { pthread_rwlock_unlock(&g_poolMu); } } poolGuard;
    char *r = nullptr;
    if (w->toFile) {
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

void Complete(napi_env env, napi_status status, void *data) {
    auto *w = static_cast<FetchWork *>(data);
    // 任务被取消/未执行时不以空字符串冒充成功；失败一律以 ERROR 文本
    // resolve（调用方契约：通道失败不 reject、按文本判读），Promise 必结算
    std::string text = w->result;
    if (status != napi_ok) {
        text = "ERROR: utls async work cancelled or failed (status " +
            std::to_string(static_cast<int>(status)) + ")";
    }
    napi_value res = nullptr;
    if (napi_create_string_utf8(env, text.c_str(), text.size(), &res) != napi_ok ||
        res == nullptr) {
        // 结果字符串创建失败时退回固定短文本再试，仍失败才 reject
        const char *fallback = "ERROR: utls result string creation failed";
        if (napi_create_string_utf8(env, fallback, NAPI_AUTO_LENGTH, &res) != napi_ok ||
            res == nullptr) {
            napi_value err = nullptr;
            napi_value msg = nullptr;
            if (napi_create_string_utf8(env, fallback, NAPI_AUTO_LENGTH, &msg) == napi_ok &&
                napi_create_error(env, nullptr, msg, &err) == napi_ok) {
                napi_reject_deferred(env, w->deferred, err);
            }
            napi_delete_async_work(env, w->work);
            delete w;
            return;
        }
    }
    napi_resolve_deferred(env, w->deferred, res);
    napi_delete_async_work(env, w->work);
    delete w;
}

bool GetArgString(napi_env env, napi_value v, std::string *out) {
    napi_valuetype type = napi_undefined;
    if (v == nullptr || napi_typeof(env, v, &type) != napi_ok || type != napi_string) {
        return false;
    }
    size_t len = 0;
    if (napi_get_value_string_utf8(env, v, nullptr, 0, &len) != napi_ok) {
        return false;
    }
    std::string s(len + 1, '\0');
    size_t written = 0;
    if (napi_get_value_string_utf8(env, v, &s[0], len + 1, &written) != napi_ok) {
        return false;
    }
    s.resize(written);
    // 内嵌 NUL 会在 c_str() 处截断 URL/路径，拒绝而非静默截断
    if (s.find('\0') != std::string::npos) {
        return false;
    }
    *out = s;
    return true;
}

// 统一异步任务启动：逐步检查 napi_status，任一步失败都释放已创建资源
// 并以 ERROR 文本结算 Promise（不泄漏 FetchWork、不永久 pending）。
napi_value StartFetchWork(napi_env env, FetchWork *w, const char *workNameText) {
    napi_value promise = nullptr;
    if (napi_create_promise(env, &w->deferred, &promise) != napi_ok || promise == nullptr) {
        delete w;
        napi_throw_error(env, nullptr, "utls: failed to create promise");
        return nullptr;
    }
    auto failWithErrorText = [&](const char *message) -> napi_value {
        napi_value res = nullptr;
        if (napi_create_string_utf8(env, message, NAPI_AUTO_LENGTH, &res) == napi_ok &&
            res != nullptr) {
            napi_resolve_deferred(env, w->deferred, res);
        } else {
            napi_value err = nullptr;
            napi_value msg = nullptr;
            if (napi_create_string_utf8(env, message, NAPI_AUTO_LENGTH, &msg) == napi_ok &&
                napi_create_error(env, nullptr, msg, &err) == napi_ok) {
                napi_reject_deferred(env, w->deferred, err);
            }
        }
        if (w->work != nullptr) {
            napi_delete_async_work(env, w->work);
        }
        delete w;
        return promise;
    };
    napi_value workName = nullptr;
    if (napi_create_string_utf8(env, workNameText, NAPI_AUTO_LENGTH, &workName) != napi_ok ||
        workName == nullptr) {
        return failWithErrorText("ERROR: utls async work name creation failed");
    }
    if (napi_create_async_work(env, nullptr, workName, Execute, Complete, w, &w->work) != napi_ok ||
        w->work == nullptr) {
        return failWithErrorText("ERROR: utls async work creation failed");
    }
    if (napi_queue_async_work(env, w->work) != napi_ok) {
        return failWithErrorText("ERROR: utls async work queue failed");
    }
    return promise;
}

bool ReadCommonArgs(napi_env env, napi_callback_info info, size_t expected,
    FetchWork *w, napi_value *args, size_t *argcOut) {
    size_t argc = expected;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok) {
        return false;
    }
    *argcOut = argc;
    std::string *fields[4] = {&w->url, &w->referer, &w->cookie, &w->ua};
    for (size_t i = 0; i < 4 && i < argc; i++) {
        if (!GetArgString(env, args[i], fields[i])) {
            return false;
        }
    }
    return true;
}

napi_value UtlsFetch(napi_env env, napi_callback_info info) {
    napi_value args[4] = {nullptr, nullptr, nullptr, nullptr};
    auto *w = new FetchWork();
    w->toFile = false;
    size_t argc = 0;
    if (!ReadCommonArgs(env, info, 4, w, args, &argc)) {
        delete w;
        napi_throw_type_error(env, nullptr, "utlsFetch: arguments must be strings");
        return nullptr;
    }
    return StartFetchWork(env, w, "UtlsFetch");
}

// r532：与 UtlsFetch 同构，多收一个 destPath（第 5 参，强制非空字符串，
// 缺失/类型错误/为空直接抛类型错误，绝不退化成普通 Fetch 把大文件载入内存）。
napi_value UtlsFetchToFile(napi_env env, napi_callback_info info) {
    napi_value args[5] = {nullptr, nullptr, nullptr, nullptr, nullptr};
    auto *w = new FetchWork();
    w->toFile = true;
    size_t argc = 0;
    if (!ReadCommonArgs(env, info, 5, w, args, &argc) || argc < 5 ||
        !GetArgString(env, args[4], &w->destPath) || w->destPath.empty()) {
        delete w;
        napi_throw_type_error(env, nullptr,
            "utlsFetchToFile: destPath must be a non-empty string");
        return nullptr;
    }
    return StartFetchWork(env, w, "UtlsFetchToFile");
}

// r602: pool reset under the exclusive pool lock (waits for in-flight
// fetches instead of racing them); returns whether the reset actually ran.
napi_value UtlsResetPool(napi_env env, napi_callback_info /*info*/) {
    bool ok = false;
    if (EnsureLoaded() && g_resetPool != nullptr) {
        pthread_rwlock_wrlock(&g_poolMu); struct PoolWrGuard { ~PoolWrGuard() { pthread_rwlock_unlock(&g_poolMu); } } poolGuard;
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
