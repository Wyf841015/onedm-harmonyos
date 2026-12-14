/**
 * FFmpeg NAPI 桥接的 ArkTS 侧入口（单独一个模块，隔离 .so 加载失败）。
 * 静态 import 'libentry.so'：如果 .so 缺失/加载失败，import 抛错；
 * MediaConverter 用动态 import 加载本模块，捕获失败后退回系统转码，应用不会因此起不来。
 */
import ffmpeg from 'libentry.so';

/** offset>0：从输入该字节偏移起读（裁头直读，免整文件复制）；
 * maxBytes>0：至多读这么多输入字节（小样本探测）；faststart=false：moov 留尾。 */
export async function remux(input: string, output: string, offset: number = 0,
  maxBytes: number = 0, faststart: boolean = true): Promise<void> {
  await ffmpeg.remux(input, output, offset, maxBytes, faststart);
}

export async function merge(video: string, audio: string, output: string): Promise<void> {
  await ffmpeg.merge(video, audio, output);
}

/** r228：FFmpeg 直接拉 HLS（m3u8，HTTPS）并流复制转 MP4。headers 是 "Key: Value\r\n..." 串。 */
export async function downloadHls(url: string, output: string, headers: string): Promise<void> {
  await ffmpeg.downloadHls(url, output, headers);
}

/** r157：把 native 里程碑追踪文件路径传给 .so（同步；路径不存在时 native 静默不写）。 */
export function setTracePath(path: string): void {
  ffmpeg.setTracePath(path);
}
