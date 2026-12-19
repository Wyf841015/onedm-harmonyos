/**
 * r537：旁听抄取的落盘 worker（TaskPool）。
 *
 * 背景：旁听每抄一片，主线程要对着数 MB 的 CDP 响应原文做正则提取 body、
 * 再 base64 解码、再同步写盘——jd60 一类任务 1972 片、每片约 0.6 秒全压在
 * UI 线程上，旁听期间全应用页面跟着卡。本文件把「提取 + 解码 + 写盘」整段
 * 搬进 TaskPool worker：主线程只把 CDP 响应原文（字符串，本来就已在主线程
 * 物化）整串交给 worker（序列化拷贝一次），worker 内提取出 body、解码、
 * 写临时文件，回传 {ok, bytes, err}；记账（covered/captured/settleWaiters、
 * 会话状态机）仍由 CdpPassiveSniffer 在主线程、且在 worker 兑现后才做——
 * 「落盘完成才记已抄」的时序与失败口径与卸载前逐项一致。
 *
 * 提取/解码纯函数在 SniffBodyCodec.ets（与 CdpPassiveSniffer 内的同名实现
 * 逐字同口径；独立模块是因为 @Concurrent 只能引用 import 的函数）。
 * 错误串口径与原主线程实现对齐：解码失败回原始错误消息；写盘失败回
 * 「落盘失败: …」，调用方原样喂 onBodyFail。
 *
 * r548：落盘改流式——不再把正文整体提取成串、整体解码。定案背景：
 * 2026-12-10 真机六次 APP_CRASH 均为 TaskPool 共享堆 OOM，崩溃堆栈落在
 * SniffBodyCodec.unescapeJsonString（逐字 += 拼接）：旧实现单片在 worker
 * 内同时持有 msg 原文、提取出的 body 全串、解码输出、slice 拷贝四份大
 * 对象（5MB 片约 37MB），文本支 unescape 又逐字分配翻搅共享堆；调用侧
 * 还无界并发投递，多片正文同刻堆在 worker 侧（并发已由 CdpPassiveSniffer
 * 的串行背压泵收束为 1）。现实现：findBodyRange 只定位正文区间下标，
 * 正文按 BODY_BLOCK_CHARS 分块——base64 块 4 字符对齐逐块 decodeSync、
 * 文本块逐块 unescape+UTF-8 编码——逐块 writeSync，worker 内除入参 msg
 * 一份外只剩块级缓冲（< 1.5MB，与片大小无关）。输出字节与旧 decodeBody
 * 全量实现逐字一致（见 SniffBodyCodec 的 unescapeBlock 口径注）。
 * 失败口径不变：解码错回原始 message、写盘错回「落盘失败: …」；另失败
 * 时删掉已写的半截临时文件（旧实现解码在开文件之前、失败不留文件，
 * 流式写盘以 unlink 补齐同一可观察终态——记账只认 covered 集合，
 * 不认文件存在性）。
 */
import fs from '@ohos.file.fs';
import {
  extractBool, findBodyRange, writeBase64BodyBlocks, writeTextBodyBlocks
} from './SniffBodyCodec';

/** worker 回传结果：ok=落盘成功；bytes=落盘字节数；err=失败原因（口径见文件头） */
export interface SniffBodyResult {
  ok: boolean;
  bytes: number;
  err: string;
}

/**
 * 把一条 getResponseBody 的 CDP 响应原文落盘成临时分片文件。
 * @param msg CDP 响应 JSON 原文（含 result.body / result.base64Encoded）
 * @param tmpPath 目标临时文件路径（与主线程原落盘同一路径口径）
 * @param charsetHint 响应字符集/content-type（可选；确认 utf-8/cp1252 时文本支按确认编码落盘）
 */
@Concurrent
export function sniffBodyToFile(msg: string, tmpPath: string,
  charsetHint: string = ''): SniffBodyResult {
  const base64: boolean = extractBool(msg, 'base64Encoded');
  const range: number[] = findBodyRange(msg);
  const start: number = range[0];
  const end: number = range[1];
  if (!(start >= 0 && end > start)) {
    return { ok: false, bytes: 0, err: '正文缺失、为空或已截断' };
  }
  let file: fs.File | null = null;
  let bytes: number = 0;
  try {
    try {
      file = fs.openSync(tmpPath,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    } catch (e) {
      return { ok: false, bytes: 0, err: `落盘失败: ${(e as Error).message}` };
    }
    const fd: number = file.fd;
    // 分块解码写盘在 Codec（base64 对齐/文本两遍编码判定/短写补齐）；
    // charsetHint 为响应字符集或 content-type，确认时不再靠启发式猜编码
    bytes += base64 ? writeBase64BodyBlocks(msg, start, end, fd) :
      writeTextBodyBlocks(msg, start, end, fd, charsetHint);
    if (bytes === 0) {
      throw new Error('落盘失败: 正文写入字节数为零');
    }
    try {
      fs.closeSync(file);
    } catch (e) {
      throw new Error(`落盘失败: ${(e as Error).message}`);
    }
    file = null;
  } catch (e) {
    if (file !== null) {
      try {
        fs.closeSync(file);
      } catch (ignored) {
        // 关闭失败不掩盖原始错误
      }
    }
    try {
      fs.unlinkSync(tmpPath);
    } catch (ignored) {
      // 半截文件删不掉不阻塞失败回传
    }
    return { ok: false, bytes: 0, err: (e as Error).message };
  }
  return { ok: true, bytes: bytes, err: '' };
}
