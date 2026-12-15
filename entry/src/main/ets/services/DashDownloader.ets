/**
 * r587：DASH（MPD 静态 VOD）双轨下载。
 *
 * 流程：拉清单 → MpdParser 选最高码率视频/音频轨 → 分片按序拼轨文件
 * （批内并发拉取、按序写盘）→ MediaConverter.mergeAudioVideo 流复制合并。
 * 暂停/取消在批次边界检查（task.isPaused/isCanceled + 本类登记表），
 * 恢复时整轨重下（不做分片级续传，清单签名变化也不怕拼坏）。
 */
import fs from '@ohos.file.fs';
import { DownloadTaskInfo } from '../models/DownloadTask';
import { HttpClient } from '../utils/HttpClient';
import { logInfo, logWarn } from '../utils/Logger';
import { DashManifest, DashSegment, DashTrack, looksLikeMpdText, parseMpd } from './MpdParser';
import { MediaConverter } from './MediaConverter';
import { TempDirs } from './TempDirs';

const BATCH: number = 4;
const SEG_RETRIES: number = 3;

export class DashDownloader {
  private static paused: Set<string> = new Set<string>();
  private static canceled: Set<string> = new Set<string>();

  static pause(taskId: string): void {
    DashDownloader.paused.add(taskId);
  }

  static cancel(taskId: string): void {
    DashDownloader.canceled.add(taskId);
    DashDownloader.paused.add(taskId);
  }

  private static stopped(task: DownloadTaskInfo): string {
    if (task.isCanceled || DashDownloader.canceled.has(task.id)) {
      return 'cancel';
    }
    if (task.isPaused || DashDownloader.paused.has(task.id)) {
      return 'pause';
    }
    return '';
  }

  static async download(task: DownloadTaskInfo,
    onProgress: (task: DownloadTaskInfo) => void): Promise<void> {
    DashDownloader.paused.delete(task.id);
    DashDownloader.canceled.delete(task.id);
    task.isPaused = false;
    task.isCanceled = false;
    const headers: Record<string, string> = HttpClient.downloadHeaders(
      task.referer, task.cookies, task.additionalHeaders, task.url);
    let xml: string = task.playlistText;
    if (!looksLikeMpdText(xml)) {
      xml = await HttpClient.fetchText(task.url, headers);
    }
    const manifest: DashManifest = parseMpd(xml, task.url);
    const tracks: DashTrack[] = [];
    if (manifest.video) {
      tracks.push(manifest.video);
    }
    if (manifest.audio) {
      tracks.push(manifest.audio);
    }
    // 总大小估算：码率 × 时长（分片实际字节累计会修正 downloadedSize）
    let estimate: number = 0;
    for (const t of tracks) {
      if (t.bandwidth > 0 && manifest.durationSec > 0) {
        estimate += Math.floor(t.bandwidth * manifest.durationSec / 8);
      }
    }
    if (estimate > 0) {
      task.totalSize = estimate;
    }
    task.downloadedSize = 0;
    logInfo(`DASH 开始: ${task.fileName} 时长 ${Math.round(manifest.durationSec)}s ` +
      tracks.map((t: DashTrack) => `${t.kind} ${t.codecs} ${Math.round(t.bandwidth / 1000)}kbps ${t.segments.length}片`).join(' + '));

    const dir: string = TempDirs.taskTempDir(task); // r631：轨临时文件进 video/<taskId>
    const tmpPaths: string[] = [];
    try {
      for (const track of tracks) {
        const tmp: string = `${dir}/.dash_${task.id}_${track.kind}.tmp`;
        tmpPaths.push(tmp);
        await DashDownloader.downloadTrack(task, track, tmp, headers, onProgress);
        const stop: string = DashDownloader.stopped(task);
        if (stop.length > 0) {
          // 暂停保留临时轨（恢复整轨重下会覆盖）；取消清掉
          if (stop === 'cancel') {
            DashDownloader.cleanup(tmpPaths);
          }
          return;
        }
      }
      if (tracks.length === 2) {
        logInfo(`DASH 双轨齐，FFmpeg 流复制合并 → ${task.fileName}`);
        await MediaConverter.mergeAudioVideo(tmpPaths[0], tmpPaths[1], task.filePath);
      } else {
        // 单轨：直接落到最终路径
        try {
          fs.unlinkSync(task.filePath);
        } catch (e) {
          // 不存在忽略
        }
        fs.copyFileSync(tmpPaths[0], task.filePath);
      }
      DashDownloader.cleanup(tmpPaths);
      try {
        task.downloadedSize = fs.statSync(task.filePath).size;
        task.totalSize = task.downloadedSize;
      } catch (e) {
        // 统计失败不影响完成判定
      }
      onProgress(task);
      logInfo(`DASH 完成: ${task.fileName} ${task.downloadedSize}B`);
    } catch (e) {
      const stop: string = DashDownloader.stopped(task);
      if (stop === 'cancel') {
        DashDownloader.cleanup(tmpPaths);
      }
      if (stop.length > 0) {
        return;
      }
      throw e instanceof Error ? e : new Error(`${e}`);
    }
  }

  private static cleanup(paths: string[]): void {
    for (const p of paths) {
      try {
        fs.unlinkSync(p);
      } catch (e) {
        // 不存在忽略
      }
    }
  }

  private static async fetchSegment(seg: DashSegment,
    headers: Record<string, string>): Promise<ArrayBuffer> {
    let lastErr: Error = new Error('DASH 分片拉取失败');
    for (let attempt: number = 0; attempt < SEG_RETRIES; attempt++) {
      try {
        if (seg.rangeStart >= 0 && seg.rangeEnd >= seg.rangeStart) {
          return await HttpClient.fetchRange(seg.url, seg.rangeStart, seg.rangeEnd, headers);
        }
        if (seg.rangeStart >= 0) {
          // 开区间 range：fetchRange 要求闭区间，改带 Range 头直拉
          const h: Record<string, string> = {};
          for (const k of Object.keys(headers)) {
            h[k] = headers[k];
          }
          h['Range'] = `bytes=${seg.rangeStart}-`;
          return await HttpClient.fetchArrayBuffer(seg.url, h);
        }
        return await HttpClient.fetchArrayBuffer(seg.url, headers);
      } catch (e) {
        lastErr = e instanceof Error ? e : new Error(`${e}`);
        if (attempt + 1 < SEG_RETRIES) {
          await new Promise<void>((resolve: () => void) => setTimeout(resolve, 500 * (attempt + 1)));
        }
      }
    }
    throw lastErr;
  }

  private static async downloadTrack(task: DownloadTaskInfo, track: DashTrack, tmpPath: string,
    headers: Record<string, string>, onProgress: (task: DownloadTaskInfo) => void): Promise<void> {
    const file: fs.File = fs.openSync(tmpPath,
      fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      let idx: number = 0;
      while (idx < track.segments.length) {
        if (DashDownloader.stopped(task).length > 0) {
          return;
        }
        const batch: DashSegment[] = track.segments.slice(idx, idx + BATCH);
        const bufs: ArrayBuffer[] = await Promise.all(
          batch.map((seg: DashSegment) => DashDownloader.fetchSegment(seg, headers)));
        for (const buf of bufs) {
          if (buf.byteLength > 0) {
            fs.writeSync(file.fd, buf);
            task.downloadedSize += buf.byteLength;
          }
        }
        idx += batch.length;
        onProgress(task);
      }
    } finally {
      try {
        fs.closeSync(file.fd);
      } catch (e) {
        // 忽略
      }
    }
    logInfo(`DASH ${track.kind} 轨完成: ${track.segments.length} 片`);
  }
}
