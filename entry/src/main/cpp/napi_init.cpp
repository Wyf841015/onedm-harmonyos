/**
 * FFmpeg NAPI 桥接：把重封装/合并暴露给 ArkTS。
 * 两个函数都是异步的（napi_create_async_work，后台线程跑 FFmpeg，完成后 resolve/reject Promise），
 * 不会卡 ArkTS 主线程。进度不需要 NAPI 回调：ArkTS 侧沿用现成的输出文件大小轮询。
 *
 * 模块名必须是 "entry"：和 CMake 产物 libentry.so 对应，ArkTS 侧 import 'libentry.so'。
 */
#include <napi/native_api.h>
#include <string>
#include <cstring>
#include <cstdio>
#include <vector>

#include "ffmpeg_bridge.h"
#include "aria2_bridge.h"

namespace {

struct AsyncCtx {
  napi_async_work work = nullptr;
  napi_deferred deferred = nullptr;
  std::string input;
  std::string input2; // merge 时的第二路（音频）
  std::string output;
  std::string headers; // r228：downloadHls 的请求头（"Key: Value\r\n..."）
  std::string range; // r247：Aria2 的 Range（"" 或 "start-end"）
  std::string options; // r253：Aria2 的会话选项（"key=value\n..."，按设置现拼）
  std::string cancelKey; // r456：Aria2 取消键（"" = 不可取消），见 aria2_bridge.h
  // r253：Aria2 下载进度回调（线程安全函数，工作线程调、JS 线程执行）；没传回调时为空。
  napi_threadsafe_function progressTsfn = nullptr;
  bool is_merge = false;
  bool is_hls = false; // r228：FFmpeg 直接拉 HLS
  int64_t remux_offset = 0;    // remux 可选：输入字节偏移（裁头直读）
  int64_t remux_max_bytes = 0; // remux 可选：至多读的输入字节（小样本探测）
  bool remux_faststart = true; // remux 可选：false 时 moov 留文件尾
  bool is_aria2 = false; // r247：Aria2 下载单个文件
  bool is_aria2_batch = false; // r463：Aria2 单会话批量下载（HLS 分片）
  // r463：批量下载的四组平行数组（下标对齐）与结果 JSON（ExecuteWork 里生成）
  std::vector<std::string> batchUrls;
  std::vector<std::string> batchOuts;
  std::vector<std::string> batchHeaders;
  std::vector<std::string> batchRanges;
  std::string batchResultsJson;
  int result = 0;
  char errbuf[512] = {0};
};

// r253：Aria2 进度回调在工作线程上报的数据（已下载字节、总字节，总字节未知为 0）。
struct Aria2ProgressData {
  int64_t completed;
  int64_t total;
};

// r253：在 JS 线程执行进度回调（tsfn 的 call_js）：把字节数调回 ArkTS 传进来的
// 回调函数。data 是 Aria2ProgressData*（本函数内释放）；回调里抛错也不影响下载。
void ProgressCallJs(napi_env env, napi_value jsCallback, void * /*context*/, void *data) {
  Aria2ProgressData *p = static_cast<Aria2ProgressData *>(data);
  if (p && jsCallback) {
    napi_value argv[2] = {nullptr, nullptr};
    napi_create_double(env, static_cast<double>(p->completed), &argv[0]);
    napi_create_double(env, static_cast<double>(p->total), &argv[1]);
    napi_value global = nullptr;
    napi_get_global(env, &global);
    napi_value result = nullptr;
    napi_call_function(env, global, jsCallback, 2, argv, &result);
  }
  delete p;
}

// r253：aria2_download 的进度回调（工作线程调用）：把字节数排进 tsfn 队列，
// 非阻塞——JS 线程忙、队列满时丢掉这条进度，不阻塞下载线程。
void Aria2ProgressBridge(int64_t completed, int64_t total, void *userData) {
  napi_threadsafe_function tsfn = static_cast<napi_threadsafe_function>(userData);
  if (!tsfn) {
    return;
  }
  Aria2ProgressData *p = new Aria2ProgressData{completed, total};
  if (napi_call_threadsafe_function(tsfn, p, napi_tsfn_nonblocking) != napi_ok) {
    delete p;
  }
}

// r463：批量下载进度的数据（项下标 + 已下载字节 + 总字节）。
struct Aria2BatchProgressData {
  int index;
  int64_t completed;
  int64_t total;
};

// r463：在 JS 线程执行批量进度回调：(index, completed, total) 三个参数。
void BatchProgressCallJs(napi_env env, napi_value jsCallback, void * /*context*/, void *data) {
  Aria2BatchProgressData *p = static_cast<Aria2BatchProgressData *>(data);
  if (p && jsCallback) {
    napi_value argv[3] = {nullptr, nullptr, nullptr};
    napi_create_int32(env, p->index, &argv[0]);
    napi_create_double(env, static_cast<double>(p->completed), &argv[1]);
    napi_create_double(env, static_cast<double>(p->total), &argv[2]);
    napi_value global = nullptr;
    napi_get_global(env, &global);
    napi_value result = nullptr;
    napi_call_function(env, global, jsCallback, 3, argv, &result);
  }
  delete p;
}

// r463：aria2_download_batch 的进度回调（工作线程调用），同单文件口径排队上报。
void Aria2BatchProgressBridge(int index, int64_t completed, int64_t total, void *userData) {
  napi_threadsafe_function tsfn = static_cast<napi_threadsafe_function>(userData);
  if (!tsfn) {
    return;
  }
  Aria2BatchProgressData *p = new Aria2BatchProgressData{index, completed, total};
  if (napi_call_threadsafe_function(tsfn, p, napi_tsfn_nonblocking) != napi_ok) {
    delete p;
  }
}

// r463：JSON 字符串转义（逐项结果里的失败原因含 URL/引号/反斜杠，必须转义）。
std::string JsonEscape(const std::string &s) {
  std::string out;
  for (size_t i = 0; i < s.size(); i++) {
    unsigned char u = static_cast<unsigned char>(s[i]);
    if (s[i] == '"') {
      out += "\\\"";
    } else if (s[i] == '\\') {
      out += "\\\\";
    } else if (u < 0x20) {
      char b[8];
      snprintf(b, sizeof(b), "\\u%04x", u);
      out += b;
    } else {
      out += s[i];
    }
  }
  return out;
}

// r463：逐项结果序列化成 JSON 数组字符串，Promise resolve 给 ArkTS 解析。
// 格式：[{"i":0,"ok":true,"bytes":123,"cancelled":false,"err":""}, ...]
std::string SerializeBatchResults(const std::vector<Aria2BatchResult> &results) {
  std::string json = "[";
  for (size_t i = 0; i < results.size(); i++) {
    if (i > 0) {
      json += ",";
    }
    const Aria2BatchResult &r = results[i];
    json += "{\"i\":" + std::to_string(i);
    json += ",\"ok\":";
    json += (r.rc == 0 ? "true" : "false");
    json += ",\"bytes\":" + std::to_string(r.bytes);
    json += ",\"cancelled\":";
    json += (r.rc == ARIA2_RC_CANCELLED ? "true" : "false");
    json += ",\"err\":\"" + JsonEscape(r.error) + "\"}";
  }
  json += "]";
  return json;
}

bool GetStringArg(napi_env env, napi_value value, std::string &out) {
  size_t len = 0;
  napi_status st = napi_get_value_string_utf8(env, value, nullptr, 0, &len);
  if (st != napi_ok) {
    return false;
  }
  out.resize(len);
  // 用 &out[0] 而不用 out.data()：C++17 之前 data() 只返回 const char*，
  // 传给 napi_get_value_string_utf8（要 char*）会报 no matching function。
  st = napi_get_value_string_utf8(env, value, &out[0], len + 1, &len);
  if (st != napi_ok) {
    return false;
  }
  out.resize(len);
  return true;
}

napi_value MakeError(napi_env env, const char *msg) {
  napi_value message = nullptr;
  napi_value error = nullptr;
  napi_create_string_utf8(env, msg, NAPI_AUTO_LENGTH, &message);
  napi_create_error(env, nullptr, message, &error);
  return error;
}

void ExecuteWork(napi_env /*env*/, void *data) {
  AsyncCtx *ctx = static_cast<AsyncCtx *>(data);
  if (ctx->is_aria2_batch) {
    // r463：Aria2 单会话批量下载。指针数组在向量装满后现拼（避免扩容失效），
    // 结果逐项收回后序列化成 JSON，CompleteWork 里 resolve 给 ArkTS。
    size_t n = ctx->batchUrls.size();
    std::vector<Aria2BatchItem> items(n);
    std::vector<Aria2BatchResult> results(n);
    for (size_t i = 0; i < n; i++) {
      items[i].url = ctx->batchUrls[i].c_str();
      items[i].outPath = ctx->batchOuts[i].c_str();
      items[i].headers = ctx->batchHeaders[i].c_str();
      items[i].range = ctx->batchRanges[i].c_str();
    }
    ctx->result = aria2_download_batch(items.data(), static_cast<int>(n),
                                       ctx->options.c_str(), ctx->cancelKey.c_str(),
                                       ctx->progressTsfn ? Aria2BatchProgressBridge : nullptr,
                                       ctx->progressTsfn, results.data());
    if (ctx->result == 0) {
      ctx->batchResultsJson = SerializeBatchResults(results);
    } else {
      snprintf(ctx->errbuf, sizeof(ctx->errbuf), "Aria2 批量下载参数非法");
    }
  } else if (ctx->is_aria2) {
    // r247：Aria2 下载单个文件到 output（input 是 URL，headers 是请求头，range 可空）；
    // r253：options 是按设置现拼的会话选项串（空串用默认配置）；
    // progressTsfn 为空时不报进度（调 downloadAria2 没传回调的情况）。
    ctx->result = aria2_download(ctx->input.c_str(), ctx->output.c_str(),
                                 ctx->headers.c_str(), ctx->range.c_str(),
                                 ctx->options.c_str(), ctx->cancelKey.c_str(),
                                 ctx->progressTsfn ? Aria2ProgressBridge : nullptr,
                                 ctx->progressTsfn,
                                 ctx->errbuf, sizeof(ctx->errbuf));
  } else if (ctx->is_hls) {
    // r228：FFmpeg 直接拉 HLS（HTTPS）并转 MP4
    ctx->result = ffmpeg_download_hls(ctx->input.c_str(), ctx->output.c_str(),
                                      ctx->headers.c_str(), ctx->errbuf, sizeof(ctx->errbuf));
  } else if (ctx->is_merge) {
    ctx->result = ffmpeg_merge(ctx->input.c_str(), ctx->input2.c_str(),
                               ctx->output.c_str(), ctx->errbuf, sizeof(ctx->errbuf));
  } else {
    ctx->result = ffmpeg_remux_ex(ctx->input.c_str(), ctx->output.c_str(),
                                  ctx->remux_offset, ctx->remux_max_bytes,
                                  ctx->remux_faststart ? 1 : 0,
                                  ctx->errbuf, sizeof(ctx->errbuf));
  }
}

void CompleteWork(napi_env env, napi_status /*status*/, void *data) {
  AsyncCtx *ctx = static_cast<AsyncCtx *>(data);
  if (ctx->result == 0) {
    if (ctx->is_aria2_batch) {
      // r463：批量下载 resolve 的是逐项结果 JSON 字符串（单项成败在 JSON 里，
      // 不走 reject——reject 只留给参数非法这类整批没跑起来的情况）。
      napi_value json = nullptr;
      napi_create_string_utf8(env, ctx->batchResultsJson.c_str(), NAPI_AUTO_LENGTH, &json);
      napi_resolve_deferred(env, ctx->deferred, json);
    } else {
      napi_value undefined = nullptr;
      napi_get_undefined(env, &undefined);
      napi_resolve_deferred(env, ctx->deferred, undefined);
    }
  } else {
    const char *msg = ctx->errbuf[0] ? ctx->errbuf
        : (ctx->is_aria2 ? "Aria2 下载失败" : "FFmpeg 操作失败");
    napi_reject_deferred(env, ctx->deferred, MakeError(env, msg));
  }
  // r253：下载已结束（成功/失败都一样），释放进度回调：排队的进度一律丢弃，
  // 失败/取消/暂停后不再触发，不留僵尸回调。在 JS 线程释放，避免工作线程
  // 与正在执行的进度回调抢 tsfn 的析构。
  if (ctx->progressTsfn) {
    napi_release_threadsafe_function(ctx->progressTsfn, napi_tsfn_abort);
    ctx->progressTsfn = nullptr;
  }
  napi_delete_async_work(env, ctx->work);
  delete ctx;
}

napi_value StartAsync(napi_env env, napi_callback_info info, bool is_merge, bool is_hls = false) {
  // remux 2-5 个参数（input, output, offset?, maxBytes?, faststart?）；
  // merge 3 个（video, audio, output）；r228 downloadHls 3 个（url, output, headers）
  size_t argc = (is_merge || is_hls) ? 3 : 5;
  napi_value args[5] = {nullptr, nullptr, nullptr, nullptr, nullptr};
  napi_value this_arg = nullptr;
  if (napi_get_cb_info(env, info, &argc, args, &this_arg, nullptr) != napi_ok) {
    return nullptr;
  }
  size_t need = (is_merge || is_hls) ? 3 : 2;
  if (argc < need) {
    napi_throw_type_error(env, nullptr, is_hls
        ? "downloadHls(url, output, headers) 需要 3 个字符串参数"
        : (is_merge
          ? "merge(video, audio, output) 需要 3 个字符串参数"
          : "remux(input, output, offset?, maxBytes?, faststart?) 需要至少 2 个字符串参数"));
    return nullptr;
  }
  AsyncCtx *ctx = new AsyncCtx();
  ctx->is_merge = is_merge;
  ctx->is_hls = is_hls;
  // 参数顺序：remux(input, output)；merge(video, audio, output)；
  // r228 downloadHls(url, output, headers)——output 在 args[1]，headers 在 args[2]
  if (!GetStringArg(env, args[0], ctx->input) ||
      (is_merge && !GetStringArg(env, args[1], ctx->input2)) ||
      !GetStringArg(env, args[is_merge ? 2 : 1], ctx->output) ||
      (is_hls && !GetStringArg(env, args[2], ctx->headers))) {
    delete ctx;
    napi_throw_type_error(env, nullptr, "参数必须是字符串");
    return nullptr;
  }
  if (!is_merge && !is_hls) {
    // remux 可选参数：offset/maxBytes 为 number（字节数，double 承载 2GB+ 无损），
    // faststart 为 boolean；传了但类型不对直接报错，不静默忽略。
    if (argc >= 3 && args[2]) {
      double v = 0;
      if (napi_get_value_double(env, args[2], &v) != napi_ok || v < 0) {
        delete ctx;
        napi_throw_type_error(env, nullptr, "remux offset 必须是非负 number");
        return nullptr;
      }
      ctx->remux_offset = static_cast<int64_t>(v);
    }
    if (argc >= 4 && args[3]) {
      double v = 0;
      if (napi_get_value_double(env, args[3], &v) != napi_ok || v < 0) {
        delete ctx;
        napi_throw_type_error(env, nullptr, "remux maxBytes 必须是非负 number");
        return nullptr;
      }
      ctx->remux_max_bytes = static_cast<int64_t>(v);
    }
    if (argc >= 5 && args[4]) {
      bool v = true;
      if (napi_get_value_bool(env, args[4], &v) != napi_ok) {
        delete ctx;
        napi_throw_type_error(env, nullptr, "remux faststart 必须是 boolean");
        return nullptr;
      }
      ctx->remux_faststart = v;
    }
  }

  napi_value promise = nullptr;
  if (napi_create_promise(env, &ctx->deferred, &promise) != napi_ok) {
    delete ctx;
    return nullptr;
  }
  napi_value resource_name = nullptr;
  napi_create_string_utf8(env, is_hls ? "ffmpegDownloadHls" : (is_merge ? "ffmpegMerge" : "ffmpegRemux"),
                          NAPI_AUTO_LENGTH, &resource_name);
  if (napi_create_async_work(env, nullptr, resource_name, ExecuteWork, CompleteWork,
                             static_cast<void *>(ctx), &ctx->work) != napi_ok) {
    delete ctx;
    return nullptr;
  }
  if (napi_queue_async_work(env, ctx->work) != napi_ok) {
    napi_delete_async_work(env, ctx->work);
    delete ctx;
    return nullptr;
  }
  return promise;
}

napi_value Remux(napi_env env, napi_callback_info info) {
  return StartAsync(env, info, false);
}

napi_value Merge(napi_env env, napi_callback_info info) {
  return StartAsync(env, info, true);
}

/** r228：FFmpeg 直接拉 HLS（url, output, headers） */
napi_value DownloadHls(napi_env env, napi_callback_info info) {
  return StartAsync(env, info, false, true);
}

/** r247：Aria2 下载单个文件 downloadAria2(url, outPath, headers, range, options)，返回 Promise<void>。
 *  headers 是 "Key: Value\r\n..." 串；range 是 "" 或 "start-end"；
 *  r253：options 是 "key=value\n..." 的会话选项串（按设置现拼），空串用默认配置；
 *  r253：可选第 6 个参数 onProgress(completed, total)——下载进行中约每 200ms
 *  报一次已下载/总字节（total 未知为 0），不传则不报进度；
 *  r456：可选第 7 个参数 cancelKey（字符串）——本轮下载的取消键，
 *  cancelAria2Download(同键) 可中断它；不传/非字符串则不可取消。 */
napi_value DownloadAria2(napi_env env, napi_callback_info info) {
  size_t argc = 7;
  napi_value args[7] = {nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr};
  napi_value this_arg = nullptr;
  if (napi_get_cb_info(env, info, &argc, args, &this_arg, nullptr) != napi_ok) {
    return nullptr;
  }
  if (argc < 5) {
    napi_throw_type_error(env, nullptr,
        "downloadAria2(url, outPath, headers, range, options) 需要 5 个字符串参数");
    return nullptr;
  }
  AsyncCtx *ctx = new AsyncCtx();
  ctx->is_aria2 = true;
  if (!GetStringArg(env, args[0], ctx->input) ||
      !GetStringArg(env, args[1], ctx->output) ||
      !GetStringArg(env, args[2], ctx->headers) ||
      !GetStringArg(env, args[3], ctx->range) ||
      !GetStringArg(env, args[4], ctx->options)) {
    delete ctx;
    napi_throw_type_error(env, nullptr, "参数必须是字符串");
    return nullptr;
  }
  // r456：可选取消键（第 7 个参数，是字符串才取；取不到就留空 = 不可取消）。
  if (argc >= 7 && args[6]) {
    napi_valuetype keyType = napi_undefined;
    if (napi_typeof(env, args[6], &keyType) == napi_ok && keyType == napi_string) {
      GetStringArg(env, args[6], ctx->cancelKey);
    }
  }
  // r253：可选进度回调（第 6 个参数，必须是函数才建 tsfn；没传/不是函数就不报进度）。
  if (argc >= 6 && args[5]) {
    napi_valuetype argType = napi_undefined;
    if (napi_typeof(env, args[5], &argType) == napi_ok && argType == napi_function) {
      napi_value resourceName = nullptr;
      napi_create_string_utf8(env, "aria2Progress", NAPI_AUTO_LENGTH, &resourceName);
      // 队列只留最新一条进度（maxQueueSize=1）：JS 线程忙时旧进度直接丢，
      // 进度只求最新值，不求每一条都送达。
      if (napi_create_threadsafe_function(env, args[5], nullptr, resourceName,
          1, 1, nullptr, nullptr, nullptr, ProgressCallJs,
          &ctx->progressTsfn) != napi_ok) {
        ctx->progressTsfn = nullptr;
      }
    }
  }

  napi_value promise = nullptr;
  if (napi_create_promise(env, &ctx->deferred, &promise) != napi_ok) {
    if (ctx->progressTsfn) {
      napi_release_threadsafe_function(ctx->progressTsfn, napi_tsfn_abort);
    }
    delete ctx;
    return nullptr;
  }
  napi_value resource_name = nullptr;
  napi_create_string_utf8(env, "aria2Download", NAPI_AUTO_LENGTH, &resource_name);
  if (napi_create_async_work(env, nullptr, resource_name, ExecuteWork, CompleteWork,
                             static_cast<void *>(ctx), &ctx->work) != napi_ok) {
    if (ctx->progressTsfn) {
      napi_release_threadsafe_function(ctx->progressTsfn, napi_tsfn_abort);
    }
    delete ctx;
    return nullptr;
  }
  if (napi_queue_async_work(env, ctx->work) != napi_ok) {
    if (ctx->progressTsfn) {
      napi_release_threadsafe_function(ctx->progressTsfn, napi_tsfn_abort);
    }
    napi_delete_async_work(env, ctx->work);
    delete ctx;
    return nullptr;
  }
  return promise;
}

/** r463：Aria2 单会话批量下载 downloadAria2Batch(urls, outs, headersArr, ranges, options, onProgress?, cancelKey?)，
 *  返回 Promise<string>——逐项结果的 JSON 数组（见 SerializeBatchResults 的格式）。
 *  四个数组下标严格对齐（第 i 项是一个下载）；headersArr[i] 是 "Key: Value\r\n..." 串，
 *  ranges[i] 是 "" 或 "start-end"；options/cancelKey/onProgress 语义同 downloadAria2，
 *  onProgress 多一个下标参数：(index, completed, total)。 */
napi_value DownloadAria2Batch(napi_env env, napi_callback_info info) {
  size_t argc = 7;
  napi_value args[7] = {nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr};
  napi_value this_arg = nullptr;
  if (napi_get_cb_info(env, info, &argc, args, &this_arg, nullptr) != napi_ok) {
    return nullptr;
  }
  if (argc < 5) {
    napi_throw_type_error(env, nullptr,
        "downloadAria2Batch(urls, outs, headers, ranges, options) 需要 5 个参数");
    return nullptr;
  }
  AsyncCtx *ctx = new AsyncCtx();
  ctx->is_aria2_batch = true;
  // 读一个字符串数组参数（元素必须是字符串）
  auto readArray = [&](napi_value v, std::vector<std::string> &out) -> bool {
    bool isArray = false;
    if (napi_is_array(env, v, &isArray) != napi_ok || !isArray) {
      return false;
    }
    uint32_t len = 0;
    if (napi_get_array_length(env, v, &len) != napi_ok) {
      return false;
    }
    out.reserve(len);
    for (uint32_t i = 0; i < len; i++) {
      napi_value el = nullptr;
      if (napi_get_element(env, v, i, &el) != napi_ok) {
        return false;
      }
      std::string s;
      if (!GetStringArg(env, el, s)) {
        return false;
      }
      out.push_back(s);
    }
    return true;
  };
  if (!readArray(args[0], ctx->batchUrls) || !readArray(args[1], ctx->batchOuts) ||
      !readArray(args[2], ctx->batchHeaders) || !readArray(args[3], ctx->batchRanges) ||
      !GetStringArg(env, args[4], ctx->options) ||
      ctx->batchUrls.empty() ||
      ctx->batchOuts.size() != ctx->batchUrls.size() ||
      ctx->batchHeaders.size() != ctx->batchUrls.size() ||
      ctx->batchRanges.size() != ctx->batchUrls.size()) {
    delete ctx;
    napi_throw_type_error(env, nullptr, "参数必须是四个等长的非空字符串数组 + 选项字符串");
    return nullptr;
  }
  // 可选取消键（第 7 个参数）与可选进度回调（第 6 个参数），同 DownloadAria2 口径；
  // 批量进度回调走 BatchProgressCallJs（多带一个项下标）。
  if (argc >= 7 && args[6]) {
    napi_valuetype keyType = napi_undefined;
    if (napi_typeof(env, args[6], &keyType) == napi_ok && keyType == napi_string) {
      GetStringArg(env, args[6], ctx->cancelKey);
    }
  }
  if (argc >= 6 && args[5]) {
    napi_valuetype argType = napi_undefined;
    if (napi_typeof(env, args[5], &argType) == napi_ok && argType == napi_function) {
      napi_value resourceName = nullptr;
      napi_create_string_utf8(env, "aria2BatchProgress", NAPI_AUTO_LENGTH, &resourceName);
      if (napi_create_threadsafe_function(env, args[5], nullptr, resourceName,
          1, 1, nullptr, nullptr, nullptr, BatchProgressCallJs,
          &ctx->progressTsfn) != napi_ok) {
        ctx->progressTsfn = nullptr;
      }
    }
  }

  napi_value promise = nullptr;
  if (napi_create_promise(env, &ctx->deferred, &promise) != napi_ok) {
    if (ctx->progressTsfn) {
      napi_release_threadsafe_function(ctx->progressTsfn, napi_tsfn_abort);
    }
    delete ctx;
    return nullptr;
  }
  napi_value resource_name = nullptr;
  napi_create_string_utf8(env, "aria2DownloadBatch", NAPI_AUTO_LENGTH, &resource_name);
  if (napi_create_async_work(env, nullptr, resource_name, ExecuteWork, CompleteWork,
                             static_cast<void *>(ctx), &ctx->work) != napi_ok) {
    if (ctx->progressTsfn) {
      napi_release_threadsafe_function(ctx->progressTsfn, napi_tsfn_abort);
    }
    delete ctx;
    return nullptr;
  }
  if (napi_queue_async_work(env, ctx->work) != napi_ok) {
    if (ctx->progressTsfn) {
      napi_release_threadsafe_function(ctx->progressTsfn, napi_tsfn_abort);
    }
    napi_delete_async_work(env, ctx->work);
    delete ctx;
    return nullptr;
  }
  return promise;
}

/** r456：按取消键中断在途 Aria2 下载 cancelAria2Download(cancelKey)，同步调用。
 *  native 侧只置标志、立即返回（不阻塞 JS 线程、不等下载锁）；实际摘除由下载
 *  线程在自己的轮询里完成。没有同键下载在跑时是空操作。 */
napi_value CancelAria2Download(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) == napi_ok && argc >= 1) {
    std::string key;
    if (GetStringArg(env, args[0], key)) {
      aria2_cancel_download(key.c_str());
    }
  }
  napi_value undefined = nullptr;
  napi_get_undefined(env, &undefined);
  return undefined;
}

/** r515：TLS 指纹整形结论串 getTlsShapingInfo()，同步调用、返回字符串。
 *  native 侧在首次 Aria2 初始化前写好结论（OPENSSL_CONF 是否设上、目标参数、
 *  OpenSSL 版本），ArkTS 在首次 Aria2 调用后取来打一行日志判读。 */
napi_value GetTlsShapingInfo(napi_env env, napi_callback_info /* info */) {
  napi_value result = nullptr;
  const char *info = aria2_tls_shaping_info();
  napi_create_string_utf8(env, info ? info : "", NAPI_AUTO_LENGTH, &result);
  return result;
}

/** r157：设置 native 里程碑追踪文件路径（同步调用，不返回 Promise）。 */
napi_value SetTracePath(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc < 1) {
    return nullptr;
  }
  std::string path;
  if (!GetStringArg(env, args[0], path)) {
    return nullptr;
  }
  ffmpeg_set_trace_path(path.c_str());
  napi_value undefined = nullptr;
  napi_get_undefined(env, &undefined);
  return undefined;
}

napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
    {"remux", nullptr, Remux, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"merge", nullptr, Merge, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"downloadHls", nullptr, DownloadHls, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"downloadAria2", nullptr, DownloadAria2, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"downloadAria2Batch", nullptr, DownloadAria2Batch, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"cancelAria2Download", nullptr, CancelAria2Download, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"getTlsShapingInfo", nullptr, GetTlsShapingInfo, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"setTracePath", nullptr, SetTracePath, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}

napi_module g_module = {
  .nm_version = 1,
  .nm_flags = 0,
  .nm_filename = nullptr,
  .nm_register_func = Init,
  .nm_modname = "entry",
  .nm_priv = nullptr,
  .reserved = {0},
};

} // namespace

extern "C" __attribute__((constructor)) void RegisterEntryModule() {
  napi_module_register(&g_module);
}
