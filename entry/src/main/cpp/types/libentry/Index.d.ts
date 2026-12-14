/**
 * FFmpeg NAPI 桥接的 ArkTS 侧声明（与 entry/src/main/cpp/napi_init.cpp 对应）。
 * 两个函数都是异步的，返回 Promise；失败时 reject 一个 Error（message 是 FFmpeg 的错误文本）。
 */
export const remux: (input: string, output: string, offset?: number,
  maxBytes?: number, faststart?: boolean) => Promise<void>;
/** r228：FFmpeg 直接拉 HLS 并流复制转 MP4（声明此前缺失，补齐与 napi_init.cpp 对应）。 */
export const downloadHls: (url: string, output: string, headers: string) => Promise<void>;
/** r157：设置 native 里程碑追踪文件路径（声明此前缺失，补齐）。 */
export const setTracePath: (path: string) => void;
export const merge: (video: string, audio: string, output: string) => Promise<void>;
/** r247：Aria2 下载单个文件；r253：可选第 6 个参数 onProgress，下载进行中约每 200ms 报一次（已下载字节、总字节，总字节未知为 0）。
 *  r456：可选第 7 个参数 cancelKey——本轮下载的取消键，cancelAria2Download(同键) 可中断它；
 *  被取消时 Promise reject 的 Error message 以 "ARIA2_CANCELLED" 开头。 */
export const downloadAria2: (url: string, outPath: string, headers: string, range: string,
  options: string, onProgress?: (completed: number, total: number) => void,
  cancelKey?: string) => Promise<void>;
/** r456：按取消键中断在途 Aria2 下载（同步、立即返回；没有同键下载在跑时是空操作）。 */
export const cancelAria2Download: (cancelKey: string) => void;
/** r515：TLS 指纹整形结论串（同步）：OPENSSL_CONF 是否已在 Aria2 初始化前设好、目标参数、进程内 OpenSSL 版本。 */
export const getTlsShapingInfo: () => string;
/** r463：Aria2 单会话批量下载（HLS 分片用）：四个等长字符串数组（url/输出路径/请求头串/Range）下标对齐，
 *  resolve 的是逐项结果 JSON 数组字符串：[{"i":0,"ok":true,"bytes":123,"cancelled":false,"err":""}, ...]；
 *  onProgress 多带项下标 (index, completed, total)；cancelKey 语义同 downloadAria2。 */
export const downloadAria2Batch: (urls: string[], outs: string[], headers: string[], ranges: string[],
  options: string, onProgress?: (index: number, completed: number, total: number) => void,
  cancelKey?: string) => Promise<string>;
