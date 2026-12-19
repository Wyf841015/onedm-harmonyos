/**
 * 文件哈希（原创实现）
 * 对应原 1DM 的文件哈希校验（compare_with_hash_in_clipboard / copy_md5_clipboard）：
 * 算下载好的文件的 MD5 或 SHA-256，和剪贴板里的哈希值对比，确认文件没下坏。
 */
import fs from '@ohos.file.fs';
import cryptoFramework from '@ohos.security.cryptoFramework';
import { readFullyExact } from '../utils/FsIo';

type HashAlgorithm = 'MD5' | 'SHA256';

/** r491：哈希计算的取消控制（调用方置 cancelled=true 即在下一块边界中止） */
export class HashControl {
  cancelled: boolean = false;
}

/** r491：被取消时抛出的错误（message 固定 HASH_CANCELLED，调用方据此区分） */
export const HASH_CANCELLED: string = 'HASH_CANCELLED';

export class HashUtil {
  /**
   * 算一个文件的哈希（MD5 或 SHA-256），返回小写十六进制。
   * 增量摘要、1MB 分块流式读，整文件不入内存。
   * r491：可选 onProgress（已读字节, 总字节）与 control（取消）——老调用方
   * 不传参，行为逐字不变；取消时抛 Error(HASH_CANCELLED)。
   */
  static async hashFile(filePath: string, algorithm: HashAlgorithm,
    onProgress?: (done: number, total: number) => void,
    control?: HashControl): Promise<string> {
    const md = cryptoFramework.createMd(algorithm);
    const file: fs.File = fs.openSync(filePath, fs.OpenMode.READ_ONLY);
    const fd: number = file.fd;
    try {
      const stat: fs.Stat = fs.statSync(filePath);
      const CHUNK: number = 1024 * 1024;
      let offset = 0;
      while (offset < stat.size) {
        if (control && control.cancelled) {
          throw new Error(HASH_CANCELLED);
        }
        const len: number = Math.min(CHUNK, stat.size - offset);
        const buf: ArrayBuffer = new ArrayBuffer(len);
        // r751（审查表 HashUtil:42 ✅）：readFullyExact 读满 len 字节，
        // 短读/截断直接抛错，不再把未读零字节计入摘要
        readFullyExact(fd, buf, len, offset);
        await md.update({ data: new Uint8Array(buf) });
        offset += len;
        if (onProgress) {
          onProgress(offset, stat.size);
        }
      }
    } finally {
      fs.closeSync(file);
    }
    const digest = await md.digest();
    return HashUtil.bytesToHex(new Uint8Array(digest.data));
  }

  /** 和剪贴板里的哈希值对比（忽略大小写与空格） */
  static matches(computed: string, expected: string): boolean {
    const a: string = computed.trim().toLowerCase();
    const b: string = expected.trim().toLowerCase();
    return a.length > 0 && a === b;
  }

  /**
   * r609：算一段 ASCII 文本的 SHA-1（小写十六进制），用于 YouTube SAPISIDHASH。
   * SAPISID / 时间戳 / origin 都是纯 ASCII，逐字符转字节即可，避免 TextEncoder
   * 在此处的 API 差异；不会用于非 ASCII 文本。
   */
  static async sha1Text(text: string): Promise<string> {
    const bytes: Uint8Array = new Uint8Array(text.length);
    for (let i = 0; i < text.length; i++) {
      bytes[i] = text.charCodeAt(i) & 0xff;
    }
    const md = cryptoFramework.createMd('SHA1');
    await md.update({ data: bytes });
    const digest = await md.digest();
    return HashUtil.bytesToHex(new Uint8Array(digest.data));
  }

  /**
   * r751：算一段 ASCII 文本的 MD5（小写十六进制），与 sha1Text 同口径
   * 逐字符转字节（斗鱼直播签名等 ASCII 场景用）；不会用于非 ASCII 文本。
   */
  static async md5Text(text: string): Promise<string> {
    const bytes: Uint8Array = new Uint8Array(text.length);
    for (let i = 0; i < text.length; i++) {
      bytes[i] = text.charCodeAt(i) & 0xff;
    }
    const md = cryptoFramework.createMd('MD5');
    await md.update({ data: bytes });
    const digest = await md.digest();
    return HashUtil.bytesToHex(new Uint8Array(digest.data));
  }

  private static bytesToHex(bytes: Uint8Array): string {
    let hex = '';
    for (let i = 0; i < bytes.length; i++) {
      hex += bytes[i].toString(16).padStart(2, '0');
    }
    return hex;
  }
}
