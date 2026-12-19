/**
 * 同步文件读写补齐工具（r751 恢复）。
 * fs.readSync/writeSync 只保证尝试一次，短读/短写时必须循环补齐，
 * 否则分片、清单、配置等落盘数据会静默损坏（593 审查短读短写类）。
 * length=-1 表示用满整个 buffer；offset=-1 表示顺序读写（不带 offset 选项）。
 */
import fs from '@ohos.file.fs';
import util from '@ohos.util';

function resolveLength(buffer: ArrayBuffer, length: number): number {
  if (length === -1) {
    return buffer.byteLength;
  }
  if (length < 0 || length > buffer.byteLength || length !== Math.floor(length)) {
    throw new Error(`FsIo 非法长度 length=${length} buffer=${buffer.byteLength}`);
  }
  return length;
}

/**
 * 循环读满 length 字节或到 EOF，返回实际读到的字节数（可小于 length）。
 * 首读直接进目标 buffer；后续补读先读临时 buffer 再拷入，
 * 因为 readSync 的 offset 是文件偏移、不能表达 buffer 内偏移。
 */
export function readFully(fd: number, buffer: ArrayBuffer, length: number = -1,
  offset: number = -1): number {
  const total: number = resolveLength(buffer, length);
  let done: number = 0;
  while (done < total) {
    let n: number = 0;
    if (done === 0 && offset !== -1) {
      n = fs.readSync(fd, buffer, { offset: offset + done, length: total });
    } else if (done === 0) {
      n = fs.readSync(fd, buffer, { length: total });
    } else {
      const tmp: ArrayBuffer = new ArrayBuffer(total - done);
      if (offset !== -1) {
        n = fs.readSync(fd, tmp, { offset: offset + done, length: tmp.byteLength });
      } else {
        n = fs.readSync(fd, tmp, { length: tmp.byteLength });
      }
      if (n > 0) {
        if (n > tmp.byteLength) {
          throw new Error(`FsIo 读返回超量: 期望至多 ${tmp.byteLength}，返回 ${n}`);
        }
        new Uint8Array(buffer, done, n).set(new Uint8Array(tmp, 0, n));
      }
    }
    if (n === 0) {
      break;
    }
    if (n < 0 || n > total - done) {
      throw new Error(`FsIo 读返回非法: 已读 ${done}/${total}，本次返回 ${n}`);
    }
    done += n;
  }
  return done;
}

/** 读满 length 字节，短读（文件截断/EOF）直接抛错。 */
export function readFullyExact(fd: number, buffer: ArrayBuffer, length: number = -1,
  offset: number = -1): number {
  const total: number = resolveLength(buffer, length);
  const done: number = readFully(fd, buffer, length, offset);
  if (done !== total) {
    throw new Error(`FsIo 短读: 期望 ${total} 字节，实际 ${done} 字节（文件截断或 EOF）`);
  }
  return done;
}

/** 循环写满 length 字节，短写补齐；返回 0/负数/超量直接抛错。 */
export function writeFully(fd: number, buffer: ArrayBuffer, length: number = -1,
  offset: number = -1): number {
  const total: number = resolveLength(buffer, length);
  let done: number = 0;
  while (done < total) {
    let n: number = 0;
    if (done === 0 && offset !== -1) {
      n = fs.writeSync(fd, buffer, { offset: offset + done, length: total });
    } else if (done === 0) {
      n = fs.writeSync(fd, buffer, { length: total });
    } else {
      const rest: ArrayBuffer = buffer.slice(done, total);
      if (offset !== -1) {
        n = fs.writeSync(fd, rest, { offset: offset + done, length: rest.byteLength });
      } else {
        n = fs.writeSync(fd, rest, { length: rest.byteLength });
      }
    }
    if (n <= 0 || n > total - done) {
      throw new Error(`FsIo 短写无法补齐: 已写 ${done}/${total}，本次返回 ${n}`);
    }
    done += n;
  }
  return done;
}

/** 文本 UTF-8 编码后整段写满。 */
export function writeTextFully(fd: number, text: string): number {
  const encoded: Uint8Array = new util.TextEncoder().encodeInto(text);
  const buffer: ArrayBuffer = encoded.buffer.slice(encoded.byteOffset,
    encoded.byteOffset + encoded.byteLength);
  return writeFully(fd, buffer);
}
