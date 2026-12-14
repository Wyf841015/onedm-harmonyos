/**
 * r530：uTLS 指纹探针桥的 ArkTS 侧入口。
 * 静态 import 'libutlsprobe.so'（独立 NAPI 桥，运行时再 dlopen 同包的
 * libfetcher.so——Go + bogdanfinn/tls-client、Chrome_152 指纹画像）；
 * 调用方（CdpPassiveSniffer 的诊断探针电池）用动态 import 加载本模块，
 * 加载/调用失败只让 P7 记异常，不拖垮旁听主链（与 Aria2Bridge 同口径）。
 * r535：结果文本新增 CERT_RELAXED 行（Go 侧遇 x509 校验错误已跳过校验
 * 重试过时为 1）——桥原样透传文本，各调用方仍按 ^STATUS:/^ERROR: 锚行
 * 解析，新增行天然兼容。
 */
import utlsProbe from 'libutlsprobe.so';

/**
 * 以 Chrome 指纹直取一条 URL（指纹探针专用）：只带 UA/Referer/Cookie
 * 三项头（传空串即不带），重定向至多跟随 3 次，超时 30 秒。resolve 的
 * 是 libfetcher 的多行键值结果文本（PROFILE/CERT_RELAXED/STATUS/
 * FINAL_URL/BODY_BYTES/BODY_HEAD，失败带 ERROR 行）；桥或 libfetcher
 * 加载失败时整个文本以 "ERROR:" 开头——通道自身失败不 reject，由调用
 * 方按文本判读。
 */
export async function utlsFetchText(url: string, referer: string, cookie: string,
  ua: string): Promise<string> {
  return utlsProbe.utlsFetch(url, referer, cookie, ua);
}

/**
 * r532：以 Chrome 指纹直取一条 URL 并把正文流式落盘到 destPath（正式
 * 下载级用）：头口径与 utlsFetchText 相同（只带 UA/Referer/Cookie、
 * 传空串即不带），重定向至多跟随 3 次，单片超时 120 秒。resolve 的是
 * libfetcher 的多行键值结果文本（PROFILE/CERT_RELAXED/STATUS/FINAL_URL/
 * BYTES，失败带 ERROR 行）；STATUS 为 2xx 且无 ERROR 才算成功，失败时
 * destPath 不留文件。桥或 libfetcher 加载失败时整个文本以 "ERROR:"
 * 开头——通道自身失败不 reject，由调用方按文本判读。
 */
export async function utlsFetchToFileText(url: string, referer: string, cookie: string,
  ua: string, destPath: string): Promise<string> {
  return utlsProbe.utlsFetchToFile(url, referer, cookie, ua, destPath);
}

/**
 * r602：清 libfetcher 的共享连接池（切网时调）——旧网络上建的池连接
 * 切网后全是死连接，留着会被后续分片复用撞 unexpected EOF。同步调用
 * （Go 侧只丢一张 map）；桥/libfetcher 不可用时回 false、不抛。
 */
export function utlsResetPool(): boolean {
  try {
    return utlsProbe.utlsResetPool();
  } catch (e) {
    return false;
  }
}
