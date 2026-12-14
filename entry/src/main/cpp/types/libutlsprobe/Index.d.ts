/**
 * r530：uTLS 指纹探针桥的 ArkTS 侧声明（与 entry/src/main/cpp/utls_probe_bridge.cpp 对应）。
 * utlsFetch 异步返回 libfetcher.so 的结果文本（多行键值：PROFILE/STATUS/
 * FINAL_URL/BODY_BYTES/BODY_HEAD，失败带 ERROR 行；桥加载失败时整个文本以
 * "ERROR:" 开头）。通道自身失败不 reject，调用方按文本判读。
 */
export const utlsFetch: (url: string, referer: string, cookie: string, ua: string) => Promise<string>;

/**
 * r532：utlsFetch 的落盘版（与 entry/src/main/cpp/utls_probe_bridge.cpp 对应）。
 * 正文由 libfetcher.so 流式写 destPath（不整读进内存），单片超时 120 秒；
 * 异步返回结果文本（多行键值：PROFILE/STATUS/FINAL_URL/BYTES，失败带 ERROR
 * 行；桥加载失败时整个文本以 "ERROR:" 开头）。通道自身失败不 reject，
 * 调用方按文本判读；失败时 destPath 不留文件。
 */
export const utlsFetchToFile: (url: string, referer: string, cookie: string, ua: string,
  destPath: string) => Promise<string>;

/**
 * r602: drop libfetcher's shared connection pools (network switch).
 * Synchronous; true when the Go-side ResetPool actually ran.
 */
export const utlsResetPool: () => boolean;
