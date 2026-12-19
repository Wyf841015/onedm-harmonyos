/**
 * 分片文件复制与内容指纹比对（r751 恢复）。
 * 大文件不整段载入内存：512KB 分片异步读写、短读短写循环补齐、
 * 每复制 4MB 让出主线程 10ms，避免成品落位时卡 UI。
 * 内容比对：8MB 内全量逐字节；更大只抽头/1/4/中/3/4/尾 5 处 64KB 采样。
 */
import fs from '@ohos.file.fs';

const CHUNK_BYTES: number = 512 * 1024;
const THROTTLE_EVERY_BYTES: number = 4 * 1024 * 1024;
const THROTTLE_MS: number = 10;
const FULL_COMPARE_MAX: number = 8 * 1024 * 1024;
const SAMPLE_BYTES: number = 64 * 1024;

function yieldMain(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void): void => {
    setTimeout(resolve, ms);
  });
}

function bytesEqual(a: ArrayBuffer, b: ArrayBuffer): boolean {
  if (a.byteLength !== b.byteLength) {
    return false;
  }
  const ua: Uint8Array = new Uint8Array(a);
  const ub: Uint8Array = new Uint8Array(b);
  for (let i: number = 0; i < ua.length; i++) {
    if (ua[i] !== ub[i]) {
      return false;
    }
  }
  return true;
}

/** 在 offset 处读满 length 字节，短读抛错。 */
async function readAt(file: fs.File, offset: number, length: number): Promise<ArrayBuffer> {
  const buffer: ArrayBuffer = new ArrayBuffer(length);
  let done: number = 0;
  while (done < length) {
    const tmp: ArrayBuffer = new ArrayBuffer(length - done);
    const n: number = await fs.read(file.fd, tmp,
      { offset: offset + done, length: length - done });
    if (n <= 0) {
      throw new Error(`指纹比对短读 offset=${offset + done}`);
    }
    new Uint8Array(buffer, done, n).set(new Uint8Array(tmp, 0, n));
    done += n;
  }
  return buffer;
}

/** 分片复制 src 到 dst（dst 截断重写），源不是普通文件抛错。 */
export async function copyFileChunked(src: string, dst: string): Promise<void> {
  const stat: fs.Stat = await fs.stat(src);
  if (!stat.isFile()) {
    throw new Error(`分片复制源不是普通文件: ${src}`);
  }
  const size: number = stat.size;
  let srcFile: fs.File | undefined = undefined;
  let dstFile: fs.File | undefined = undefined;
  try {
    srcFile = await fs.open(src, fs.OpenMode.READ_ONLY);
    dstFile = await fs.open(dst,
      fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    const buffer: ArrayBuffer = new ArrayBuffer(CHUNK_BYTES);
    let copied: number = 0;
    let sinceYield: number = 0;
    while (copied < size) {
      const want: number = Math.min(CHUNK_BYTES, size - copied);
      let got: number = 0;
      while (got < want) {
        const tmp: ArrayBuffer = new ArrayBuffer(want - got);
        const n: number = await fs.read(srcFile.fd, tmp,
          { offset: copied + got, length: want - got });
        if (n <= 0) {
          throw new Error(`分片复制短读: 已读 ${copied + got}/${size}`);
        }
        new Uint8Array(buffer, got, n).set(new Uint8Array(tmp, 0, n));
        got += n;
      }
      let written: number = 0;
      while (written < got) {
        const w: number = await fs.write(dstFile.fd, buffer.slice(written, got));
        if (w <= 0) {
          throw new Error(`分片复制短写: 已写 ${copied + written}/${size}`);
        }
        written += w;
      }
      copied += got;
      sinceYield += got;
      if (copied < size && sinceYield >= THROTTLE_EVERY_BYTES) {
        await yieldMain(THROTTLE_MS);
        sinceYield = 0;
      }
    }
  } finally {
    if (dstFile !== undefined) {
      await fs.close(dstFile);
    }
    if (srcFile !== undefined) {
      await fs.close(srcFile);
    }
  }
}

/**
 * 两文件内容是否一致：大小不同直接 false；8MB 内全量比对；
 * 更大抽 5 处采样比对（指纹口径，非全量证明）。
 */
export async function filesContentIdentical(pathA: string, pathB: string): Promise<boolean> {
  const sizeA: number = (await fs.stat(pathA)).size;
  const sizeB: number = (await fs.stat(pathB)).size;
  if (sizeA !== sizeB) {
    return false;
  }
  if (sizeA === 0) {
    return true;
  }
  let fileA: fs.File | undefined = undefined;
  let fileB: fs.File | undefined = undefined;
  try {
    fileA = await fs.open(pathA, fs.OpenMode.READ_ONLY);
    fileB = await fs.open(pathB, fs.OpenMode.READ_ONLY);
    if (sizeA > FULL_COMPARE_MAX) {
      const offsets: number[] = [
        0,
        Math.max(0, Math.floor(sizeA * 0.25) - SAMPLE_BYTES / 2),
        Math.max(0, Math.floor(sizeA * 0.5) - SAMPLE_BYTES / 2),
        Math.max(0, Math.floor(sizeA * 0.75) - SAMPLE_BYTES / 2),
        Math.max(0, sizeA - SAMPLE_BYTES)
      ];
      for (const offset of offsets) {
        const length: number = Math.min(SAMPLE_BYTES, sizeA - offset);
        const bufA: ArrayBuffer = await readAt(fileA, offset, length);
        const bufB: ArrayBuffer = await readAt(fileB, offset, length);
        if (!bytesEqual(bufA, bufB)) {
          return false;
        }
        await yieldMain(0);
      }
      return true;
    }
    let offset: number = 0;
    while (offset < sizeA) {
      const length: number = Math.min(CHUNK_BYTES, sizeA - offset);
      const bufA: ArrayBuffer = await readAt(fileA, offset, length);
      const bufB: ArrayBuffer = await readAt(fileB, offset, length);
      if (!bytesEqual(bufA, bufB)) {
        return false;
      }
      offset += length;
      if (offset < sizeA) {
        await yieldMain(0);
      }
    }
    return true;
  } finally {
    if (fileB !== undefined) {
      await fs.close(fileB);
    }
    if (fileA !== undefined) {
      await fs.close(fileA);
    }
  }
}
