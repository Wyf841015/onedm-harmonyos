/**
 * Aria2 下载桥接（C++，无 NAPI 依赖）
 * 用 libaria2（静态链入）下载单个文件。跑在 NAPI 后台线程里，同步阻塞直到完成。
 *
 * 配置照搬用户实测能下通的那套（奇妙下载截图，2026-11-24）：
 * User-Agent: Transmission/2.94，单任务 16 线程，最小分片 20MB，
 * 单服务器最大连接 16，断点续传开，连接/下载超时 60s，最大重试 5 次，
 * 文件预分配 none，磁盘缓存 16MB。
 * r253：会话选项由 ArkTS 侧按设置现拼后传进来（options 参数），不再写死在 C++ 里；
 * 传空串时用下面这套默认值。check-certificate 仍在 C++ 里硬编码 false，不接受传入值。
 *
 * 注意：aria2::libraryInit 是进程级全局状态（Platform 单例 + OpenSSL provider），
 * r250 起进程内只初始化一次、不再每轮调 libraryDeinit——每轮都 init→deinit→再 init
 * 会在第二次调用时把进程直接搞死在 native 层（r249 日志 15:15:39 第二次 Aria2 调用无返回）。
 * 下载全程由全局互斥锁串行化（一次只跑一个 aria2_download，每个调用是独立
 * 会话、单文件内部 16 线程分段）；初始化标记只在锁内读写。诊断日志用同目录
 * 应用私有目录唯一临时日志文件（审查表628修复）。r461 曾试过并发闸门 + call_once + 按文件名分日志，真机
 * 多会话并发必崩，r462 已全部回滚（见 aria2_bridge.cpp 文件头 r462 注）。
 */
#ifndef ARIA2_BRIDGE_H
#define ARIA2_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/**
 * 下载进度回调（r253 补修下载进度实时化）：completed 已下载字节，
 * total 总字节（未知为 0），userData 透传。由 aria2 的工作线程调用，
 * 只做排队/上报，不阻塞、不调回 aria2。
 */
typedef void (*Aria2ProgressCallback)(int64_t completed, int64_t total, void *userData);

/**
 * r456：下载被 aria2_cancel_download 取消时的返回码。失败原因串（errbuf）
 * 以 "ARIA2_CANCELLED" 开头，ArkTS 侧据此识别“被暂停取消”与真实失败，
 * 取消不走分片的失败兜底/重试链。
 */
#define ARIA2_RC_CANCELLED (-100)

/**
 * 用 Aria2 下载一个 URL 到 outPath。
 * url：下载地址；outPath：完整输出路径（父目录须已存在）；
 * headers：请求头串，"Key: Value\r\n..."，空串表示不带头；
 * range："" 表示整文件，否则 "start-end"（如 "0-1023"），会转成 Range 请求头；
 * options：会话选项串，"key=value\n..."（如 "split=16\nmin-split-size=20M"），
 * 空串表示用默认配置；check-certificate 不接受传入值，固定 false。
 * progressCb：进度回调（可空），下载进行中约每 200ms 报一次（已下载、总字节）；
 * progressUserData：回调透传指针。
 * cancelKey：r456 取消键（可空/空串 = 不可取消）。非空时本轮下载按此键登记，
 * aria2_cancel_download(同键) 可中断它：排队等并发名额的在拿到名额后立即放弃，
 * 正在下的在当前 RUN_ONCE 轮询周期内（≲1 秒）被同线程 removeDownload 摘除，
 * 函数返回 ARIA2_RC_CANCELLED。同一键可被同一任务的多个并发调用共用
 * （HLS 一批分片同键），一次取消全部中断；键由调用方按“任务+运行代次”
 * 生成、新代次换新键，旧代次的取消不会误伤新代次。
 * 成功返回 0；失败返回 <0 并写 errbuf；被取消返回 ARIA2_RC_CANCELLED。
 */
int aria2_download(const char *url, const char *outPath, const char *headers,
                   const char *range, const char *options, const char *cancelKey,
                   Aria2ProgressCallback progressCb, void *progressUserData,
                   char *errbuf, size_t errbuf_size);

/**
 * r456：按取消键中断在途下载（HLS 暂停/取消任务时调用）。
 * 只置标志位、立即返回：不碰并发闸门、不碰任何 aria2 会话，所以不会与
 * 正在阻塞下载的线程死锁；实际摘除由下载线程在自己的轮询循环里完成。
 * 没有同键下载在跑时是空操作。
 */
void aria2_cancel_download(const char *cancelKey);

/**
 * r463：批量下载的一项（同一会话内的一个下载项）。字段语义与 aria2_download
 * 的同名参数一致：headers 是 "Key: Value\r\n..." 串，range 是 "" 或 "start-end"。
 */
struct Aria2BatchItem {
  const char *url;
  const char *outPath;
  const char *headers;
  const char *range;
};

/**
 * r463：批量下载的一项结果（与 items 按下标严格对齐）。
 * rc：0 = 成功；ARIA2_RC_CANCELLED = 被取消（未完成）；其余 <0 = 该项失败，
 * error 是与单文件路径同格式的失败原因串（成功/取消时 error 可为空/带取消标记）。
 * bytes：该项已下载字节（成功时即文件大小；失败/取消时是摘除前已下字节，仅供参考）。
 */
struct Aria2BatchResult {
  int rc;
  int64_t bytes;
  char error[512];
};

/**
 * r463：批量进度回调：index 是项在 items 里的下标，其余同 Aria2ProgressCallback。
 */
typedef void (*Aria2BatchProgressCallback)(int index, int64_t completed, int64_t total,
                                           void *userData);

/**
 * r463：单会话多分片批量下载——一次调用只建一个 aria2 会话，把 items 全部作为
 * 独立下载项（各自 gid）加入同一会话，会话选项 max-concurrent-downloads 强制
 * 设为 items 数，由 aria2 自带引擎并发驱动（与单文件 split=16 同款机制）。
 * 全程仍持 g_aria2Mutex：全进程同一时刻只有一个会话存在（r461 多会话并发必崩，
 * 本入口绝不放开这条纪律）；会话创建/选项组装与 aria2_download 共用同一套代码。
 *
 * 返回值：0 = 结果已逐项填满 results（单项成败看 results[i].rc，单项失败不
 * 拖垮整批）；<0 只用于参数非法（items/results 为空、count<=0）这类没法逐项
 * 填结果的情况。会话级故障（初始化/建会话失败）也逐项填同因失败、返回 0。
 * 取消：cancelKey 语义同 aria2_download——触发后由下载线程摘除本批全部未到
 * 终态的 gid，已完成/已失败的项保留真实结果，未完成项 rc=ARIA2_RC_CANCELLED。
 */
int aria2_download_batch(const Aria2BatchItem *items, int count, const char *options,
                         const char *cancelKey, Aria2BatchProgressCallback progressCb,
                         void *progressUserData, Aria2BatchResult *results);

/**
 * r515：TLS 指纹整形的结论串（OPENSSL_CONF 是否已在 libraryInit 前设好、配置文件
 * 落点、目标参数摘要、进程内 OpenSSL 版本）。供 ArkTS 侧在首次 Aria2 调用后
 * 打一行日志判读。初始化还没发生时返回已拼好的部分（可能为空串）。
 * 返回的是内部静态串，只读、不要释放。
 */
const char *aria2_tls_shaping_info(void);

#ifdef __cplusplus
}
#endif

#endif
