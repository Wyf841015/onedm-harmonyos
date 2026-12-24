/**
 * 直播录制（r751 恢复，第7批分片C）。
 *
 * 斗鱼/虎牙直播流没有总大小、不会自然结束，走普通下载管线会卡死
 * 或被当短读失败。这里单独录制：
 * - FLV 直链（斗鱼、虎牙无后缀流）：streamToFile 直播模式整段拉，
 *   断流按退避重连续写（重连前截掉残缺 FLV Tag 尾、刷新斗鱼
 *   直链），连续短段判定下播收尾；用户停止/取消随时收尾。
 * - HLS 直播清单：轮询清单、按 seq/uri 去重追加新分片，直到
 *   ENDLIST / 长时间无新分片 / 用户停止。
 * 成品落任务 filePath（公共 Download 由下载引擎的落点决定，本模块
 * 只写这一份），收尾按魔数补 .flv/.ts 后缀。进度经 onProgress
 * 回调任务对象（downloadedSize/speed/liveRecordedSec 已更新）。
 *
 * 任务类型用结构化接口 LiveRecordTask（原版未 import 任务模型）；
 * DownloadTaskInfo 需含 isLiveRecording/liveRecordedSec 两字段。
 */
import fs from '@ohos.file.fs';
import { DouyuLive, DouyuRateCandidate } from './DouyuLive';
import { DouyinLive, DouyinLiveInfo, DouyinLiveRate } from './DouyinLive';
import { HuyaLive, HuyaLiveInfo, HuyaLiveRate } from './HuyaLive';
import { ERR_STREAM_PAUSED, HttpClient, RawHttpResponse, StreamStopDecision } from '../utils/HttpClient';
import { writeFully } from '../utils/FsIo';
import { logInfo, logWarn } from '../utils/Logger';
import { resolveUrl } from '../utils/UrlUtils';

/** 直播录制用到的任务字段（DownloadTaskInfo 的结构子集）。 */
export interface LiveRecordTask {
  id: string;
  url: string;
  fileName: string;
  filePath: string;
  referer: string;
  cookies: string;
  additionalHeaders: string;
  playlistText: string;
  totalSize: number;
  downloadedSize: number;
  speed: number;
  isCanceled: boolean;
  isLiveRecording: boolean;
  liveRecordedSec: number;
}

/** HLS 清单里的一片。 */
export class LiveSegment {
  uri: string = '';
  durationSec: number = 0;
  seq: number = -1;
}

/** parsePlaylist 的结果。 */
export class LivePlaylist {
  segments: LiveSegment[] = [];
  targetDuration: number = 4;
  ended: boolean = false;
  mediaSequence: number = -1;
}

export class LiveRecorder {
  private static recording: Set<string> = new Set<string>();
  private static stopFlags: Set<string> = new Set<string>();

  /** 该任务是否正在直播录制。 */
  static isRecording(taskId: string): boolean {
    return LiveRecorder.recording.has(taskId);
  }

  /** 请求停止录制（保留已录成品，按完成收尾）。 */
  static requestStop(taskId: string): void {
    LiveRecorder.stopFlags.add(taskId);
    logInfo(`直播录制停止请求 task=${taskId.substring(0, 8)}`);
  }

  /**
   * 是否直播来源：斗鱼/虎牙房间页 referer，或斗鱼 CDN 直链
   * （文件名带「斗鱼直播」标注时也认）；r931 加抖音直播——
   * referer 为 reflow 页 / live.douyin.com，或文件名带「抖音直播」
   * 且直链为 douyincdn .flv（服务器/本地候选同口径）。
   */
  static isLiveSource(task: LiveRecordTask): boolean {
    // r933：房间号口径与解析侧一致（裸域/www/m 都认）
    if (DouyuLive.roomIdOf(task.referer).length > 0) {
      return true;
    }
    if (new RegExp('douyucdn|livehwc4\\.com', 'i').test(task.url) &&
      task.fileName.includes('斗鱼直播')) {
      return true;
    }
    if (DouyinLive.roomIdOf(task.referer).length > 0) {
      return true;
    }
    if (task.fileName.includes('抖音直播') &&
      new RegExp('douyincdn', 'i').test(task.url) &&
      new RegExp('\\.flv(\\?|#|$)', 'i').test(task.url)) {
      return true;
    }
    if (HuyaLive.roomIdOf(task.referer).length > 0) {
      return true;
    }
    // r933：文件名带「虎牙直播」且虎牙 CDN .flv 也认（同抖音口径）
    return task.fileName.includes('虎牙直播') &&
      LiveRecorder.isHuyaCdnUrl(task.url) &&
      new RegExp('\\.flv(\\?|#|$)', 'i').test(task.url);
  }

  /** referer 是否虎牙房间页。 */
  static isHuyaRoom(task: LiveRecordTask): boolean {
    return HuyaLive.roomIdOf(task.referer).length > 0;
  }

  /** URL host 是否虎牙自有域名（huya.com / huyacdn.com 及子域）。 */
  static isHuyaCdnUrl(url: string): boolean {
    const m: RegExpExecArray | null = new RegExp('^https?://([^/:?#]+)', 'i').exec(url);
    if (!m) {
      return false;
    }
    const host: string = m[1].toLowerCase();
    return host === 'huya.com' || host.endsWith('.huya.com') ||
      host === 'huyacdn.com' || host.endsWith('.huyacdn.com');
  }

  /**
   * 是否走 FLV 录制：直播来源且 .flv 直链；或虎牙房间的无后缀
   * 虎牙 CDN 流（排除已知的点播容器后缀）。
   */
  static isLiveFlv(task: LiveRecordTask): boolean {
    if (!LiveRecorder.isLiveSource(task)) {
      return false;
    }
    if (new RegExp('\\.flv(\\?|#|$)', 'i').test(task.url)) {
      return true;
    }
    if (LiveRecorder.isHuyaRoom(task) && LiveRecorder.isHuyaCdnUrl(task.url) &&
      !new RegExp('\\.(mp4|m4v|mov|mkv|webm|m3u8|mpd|mp3|m4a)(\\?|#|$)', 'i').test(task.url)) {
      logInfo(`直播判定: 虎牙无后缀流走录制 ${task.fileName}`);
      return true;
    }
    if (LiveRecorder.isHuyaRoom(task)) {
      const host: string = task.url.split('/')[2] ?? '';
      logWarn(`直播判定: 虎牙房间但流未命中录制白名单，走原管线 host=${host} file=${task.fileName}`);
    }
    return false;
  }

  /**
   * 录制请求头：下载头基础上剥掉 Range/If-Range（直播不续传），
   * 斗鱼房间强制桌面 Referer/UA（CDN 认这个身份）。
   */
  static headers(task: LiveRecordTask): Record<string, string> {
    const raw: Record<string, string> = HttpClient.downloadHeaders(
      task.referer, task.cookies, task.additionalHeaders, task.url);
    const roomId: string = DouyuLive.roomIdOf(task.referer);
    if (roomId.length > 0) {
      raw['Referer'] = `https://www.douyu.com/${roomId}`;
      raw['User-Agent'] = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) ' +
        'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36';
    }
    // r931：抖音直播录制 Referer 用 reflow 页（候选头里是主站
    // Referer，直播 CDN 按房间页认来源更稳）
    const dyRoomId: string = DouyinLive.roomIdOf(task.referer);
    if (dyRoomId.length > 0) {
      raw['Referer'] = DouyinLive.reflowUrl(dyRoomId);
    }
    // r933：虎牙录制 Referer 用房间页（anti-code 按房间页认来源）
    const hyRoomId: string = HuyaLive.roomIdOf(task.referer);
    if (hyRoomId.length > 0) {
      raw['Referer'] = HuyaLive.roomUrl(hyRoomId);
    }
    const out: Record<string, string> = {};
    for (const key of Object.keys(raw)) {
      const lower: string = key.toLowerCase();
      if (lower !== 'range' && lower !== 'if-range') {
        out[key] = raw[key];
      }
    }
    return out;
  }

  /**
   * 刷新斗鱼直链（断流重连前）：按文件名里的档位名匹配同档，
   * 匹配不到用最高档。成功更新 task.url 返回 true。
   */
  static async refreshDouyuUrl(task: LiveRecordTask): Promise<boolean> {
    const roomId: string = DouyuLive.roomIdOf(task.referer);
    if (roomId.length === 0) {
      return false;
    }
    try {
      const candidates: DouyuRateCandidate[] = await DouyuLive.fetchRateCandidates(roomId);
      if (candidates.length === 0) {
        logWarn(`斗鱼直链刷新无档位 rid=${roomId}（疑似下播），保留原链`);
        return false;
      }
      let pick: DouyuRateCandidate = candidates[0];
      for (const cand of candidates) {
        if (task.fileName.includes(cand.rateName)) {
          pick = cand;
          break;
        }
      }
      task.url = pick.url;
      logInfo(`斗鱼直链已刷新 rid=${roomId} 档位=${pick.rateName}`);
      return true;
    } catch (e) {
      logWarn(`斗鱼直链刷新失败，保留原链: ${(e as Error).message}`);
      return false;
    }
  }

  /**
   * r931：刷新抖音直播直链（开录前/断流重连前）：从 referer 抠
   * room_id 调 reflow/info，按文件名档位名匹配同档、匹配不到用
   * 最高档。返回 'ok' 已刷新 / 'ended' 直播已结束（调用方收尾
   * 保留成品）/ 'fail' 刷新失败保留原链（非抖音任务也走 fail）。
   */
  static async refreshDouyinUrl(task: LiveRecordTask): Promise<string> {
    const roomId: string = DouyinLive.roomIdOf(task.referer);
    if (roomId.length === 0) {
      return 'fail';
    }
    const info: DouyinLiveInfo = await DouyinLive.fetchInfo(roomId, task.referer);
    if (info.ended) {
      logInfo(`抖音直播已结束 room=${roomId}，收尾保留成品`);
      return 'ended';
    }
    if (info.error.length > 0 || info.rates.length === 0) {
      logWarn(`抖音直链刷新失败，保留原链: ${info.error}`);
      return 'fail';
    }
    let pick: DouyinLiveRate = info.rates[0];
    for (const rate of info.rates) {
      if (task.fileName.includes(rate.rateName)) {
        pick = rate;
        break;
      }
    }
    task.url = pick.url;
    logInfo(`抖音直链已刷新 room=${roomId} 档位=${pick.rateName}`);
    return 'ok';
  }

  /**
   * r933：刷新虎牙直播直链（开录前/断流重连前）：anti-code 有时效，
   * 从 referer 抠房间号调 profileRoom，按文件名档位名匹配同档、
   * 匹配不到用最高档。返回 'ok'/'ended'/'fail'，口径同抖音。
   */
  static async refreshHuyaUrl(task: LiveRecordTask): Promise<string> {
    const roomId: string = HuyaLive.roomIdOf(task.referer);
    if (roomId.length === 0) {
      return 'fail';
    }
    const info: HuyaLiveInfo = await HuyaLive.fetchInfo(roomId);
    if (info.ended) {
      logInfo(`虎牙直播已结束 room=${roomId}，收尾保留成品`);
      return 'ended';
    }
    if (info.error.length > 0 || info.rates.length === 0) {
      logWarn(`虎牙直链刷新失败，保留原链: ${info.error}`);
      return 'fail';
    }
    let pick: HuyaLiveRate = info.rates[0];
    for (const rate of info.rates) {
      if (task.fileName.includes(rate.rateName)) {
        pick = rate;
        break;
      }
    }
    task.url = pick.url;
    logInfo(`虎牙直链已刷新 room=${roomId} 档位=${pick.rateName}`);
    return 'ok';
  }

  /**
   * 重连续写前把文件截到最后一个完整 FLV Tag 边界，返回截后
   * 字节数。文件太小/非 FLV 头/解析失败时保留原文件，返回
   * task.downloadedSize（或实际大小）。
   */
  static truncateToLastCompleteFlvTag(task: LiveRecordTask): number {
    let file: fs.File | null = null;
    try {
      const size: number = fs.statSync(task.filePath).size;
      if (size < 13) {
        if (size > 0) {
          fs.truncateSync(task.filePath, 0);
        }
        return 0;
      }
      file = fs.openSync(task.filePath, fs.OpenMode.READ_WRITE);
      const fd: number = file.fd;
      const headBuf: ArrayBuffer = new ArrayBuffer(13);
      fs.readSync(fd, headBuf, { offset: 0, length: 13 });
      const head: Uint8Array = new Uint8Array(headBuf);
      if (!(head[0] === 0x46 && head[1] === 0x4c && head[2] === 0x56)) {
        fs.closeSync(file);
        file = null;
        return size;
      }
      const dataOffset: number =
        head[5] * 0x1000000 + head[6] * 0x10000 + head[7] * 0x100 + head[8];
      let pos: number = (dataOffset >= 9 && dataOffset <= 1024) ? dataOffset + 4 : 13;
      const tagBuf: ArrayBuffer = new ArrayBuffer(11);
      let guard: number = 0;
      while (pos + 11 <= size && guard < 2000000) {
        guard++;
        fs.readSync(fd, tagBuf, { offset: pos, length: 11 });
        const tag: Uint8Array = new Uint8Array(tagBuf);
        const dataSize: number = tag[1] * 0x10000 + tag[2] * 0x100 + tag[3];
        const next: number = pos + 11 + dataSize + 4;
        if (next > size) {
          break;
        }
        pos = next;
      }
      if (pos < size && pos > 13) {
        fs.closeSync(file);
        file = null;
        fs.truncateSync(task.filePath, pos);
        logInfo(`直播重连截残缺Tag尾 ${size}->${pos}B ${task.fileName}`);
        return pos;
      }
      fs.closeSync(file);
      file = null;
      return size;
    } catch (e) {
      logWarn(`直播截残缺Tag失败（保留原文件）: ${(e as Error).message}`);
      return task.downloadedSize;
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file);
        } catch (e) {
          // 已关闭则忽略
        }
      }
    }
  }

  static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, ms);
    });
  }

  /** r783：可被停止请求打断的等待（100ms 分片查 stop 标志）。
   * 此前 HLS 轮询整段 sleep(waitMs 最长 6 秒) 不可打断，删直播任务
   * 要等睡醒才停录（真机约 2 秒）；分片查标志后轮询等待段的停录
   * 检查间隔为 100ms（在途请求仍等其返回后丢弃不写）。 */
  static async sleepInterruptible(ms: number, task: LiveRecordTask): Promise<void> {
    const until: number = Date.now() + ms;
    while (Date.now() < until && !task.isCanceled &&
      !LiveRecorder.stopFlags.has(task.id)) {
      await LiveRecorder.sleep(Math.min(100, until - Date.now()));
    }
  }

  /**
   * 清单是否可直播录制：是 HLS 媒体清单、无 ENDLIST/VOD 标记、
   * 非 master、无 MAP/BYTERANGE、未加密（KEY 仅 METHOD=NONE）。
   */
  static isSupportedLivePlaylist(text: string): boolean {
    if (!text.includes('#EXTM3U') || !text.includes('#EXTINF')) {
      return false;
    }
    if (text.includes('#EXT-X-ENDLIST') || text.includes('#EXT-X-PLAYLIST-TYPE:VOD') ||
      text.includes('#EXT-X-STREAM-INF') || text.includes('#EXT-X-MAP') ||
      text.includes('#EXT-X-BYTERANGE')) {
      return false;
    }
    const key: RegExpExecArray | null = new RegExp('#EXT-X-KEY:([^\\n]*)').exec(text);
    if (key && !new RegExp('METHOD=NONE', 'i').test(key[1])) {
      return false;
    }
    return true;
  }

  /** 解析直播媒体清单：分片（uri 已 resolve）、目标时长、媒体序号。 */
  static parsePlaylist(text: string, playlistUrl: string): LivePlaylist {
    const out: LivePlaylist = new LivePlaylist();
    let mediaSequence: number = -1;
    let pendingDuration: number = 0;
    for (const rawLine of text.split('\n')) {
      const line: string = rawLine.trim();
      if (line.startsWith('#EXT-X-TARGETDURATION:')) {
        const v: number = parseFloat(line.substring(22));
        if (v > 0) {
          out.targetDuration = v;
        }
      } else if (line.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
        mediaSequence = parseInt(line.substring(22), 10);
      } else if (line.startsWith('#EXTINF:')) {
        const v: number = parseFloat(line.substring(8));
        pendingDuration = v > 0 ? v : 0;
      } else if (line.length > 0 && !line.startsWith('#')) {
        const seg: LiveSegment = new LiveSegment();
        seg.uri = resolveUrl(playlistUrl, line);
        seg.durationSec = pendingDuration;
        seg.seq = mediaSequence >= 0 ? mediaSequence + out.segments.length : -1;
        out.segments.push(seg);
        pendingDuration = 0;
      }
    }
    out.ended = text.includes('#EXT-X-ENDLIST');
    out.mediaSequence = mediaSequence;
    return out;
  }

  /** master 清单里最高 BANDWIDTH 变体的绝对地址；非 master 返回空串。 */
  static masterVariantUrl(text: string, playlistUrl: string): string {
    if (!text.includes('#EXT-X-STREAM-INF')) {
      return '';
    }
    let bestUrl: string = '';
    let bestBandwidth: number = -1;
    let pendingBandwidth: number = 0;
    for (const rawLine of text.split('\n')) {
      const line: string = rawLine.trim();
      if (line.startsWith('#EXT-X-STREAM-INF')) {
        const m: RegExpExecArray | null = new RegExp('BANDWIDTH=(\\d+)').exec(line);
        pendingBandwidth = m ? parseInt(m[1], 10) : 0;
      } else if (line.length > 0 && !line.startsWith('#')) {
        if (pendingBandwidth >= bestBandwidth) {
          bestBandwidth = pendingBandwidth;
          bestUrl = resolveUrl(playlistUrl, line);
        }
        pendingBandwidth = 0;
      }
    }
    return bestUrl;
  }

  /**
   * 探测是否 HLS 直播：是则返回可录制的媒体清单地址（master 已
   * 展开到最高变体），否则空串（走点播引擎）。嗅探到的清单正文
   * 优先用，避免多拉一跳被 CDN 拒。
   */
  static async probeLiveHls(task: LiveRecordTask): Promise<string> {
    if (!LiveRecorder.isLiveSource(task)) {
      return '';
    }
    try {
      let playlistUrl: string = task.url;
      let text: string = task.playlistText;
      if (!text.includes('#EXTM3U')) {
        text = await HttpClient.fetchText(task.url, LiveRecorder.headers(task));
      }
      const variant: string = LiveRecorder.masterVariantUrl(text, task.url);
      if (variant.length > 0) {
        playlistUrl = variant;
        text = await HttpClient.fetchText(variant, LiveRecorder.headers(task));
      }
      if (!LiveRecorder.isSupportedLivePlaylist(text)) {
        logInfo(`直播判定: 非直播清单（有ENDLIST/加密/复杂清单），走点播引擎 ${task.fileName}`);
        return '';
      }
      logInfo(`直播判定: HLS 直播录制 ${task.fileName} 清单=${playlistUrl.substring(0, 80)}`);
      return playlistUrl;
    } catch (e) {
      logWarn(`直播判定探测失败，走点播引擎: ${(e as Error).message}`);
      return '';
    }
  }

  /**
   * HLS 直播录制：轮询清单追加新分片（seq 与去查询串 uri 双去重），
   * ENDLIST/长时间无新分片/清单连续失效/用户停止收尾。取消或
   * 一片没录到抛错；其余正常返回（成品在 task.filePath）。
   */
  static async recordHls(task: LiveRecordTask, playlistUrl: string,
    onProgress: (task: LiveRecordTask) => void): Promise<void> {
    LiveRecorder.recording.add(task.id);
    LiveRecorder.stopFlags.delete(task.id);
    task.isLiveRecording = true;
    task.liveRecordedSec = 0;
    task.totalSize = -1;
    task.downloadedSize = 0;
    const startedAt: number = Date.now();
    let fd: number = -1;
    let totalSegments: number = 0;
    let lastNewSegAt: number = Date.now();
    let failStreak: number = 0;
    let endReason: string = '';
    const seenSeq: Set<number> = new Set<number>();
    const seenUri: Set<string> = new Set<string>();
    try {
      fd = fs.openSync(task.filePath,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC).fd;
      while (endReason.length === 0) {
        if (LiveRecorder.stopFlags.has(task.id)) {
          endReason = '用户停止录制';
          break;
        }
        if (task.isCanceled) {
          endReason = '用户取消';
          break;
        }
        let parsed: LivePlaylist | null = null;
        try {
          const text: string = await HttpClient.fetchText(playlistUrl,
            LiveRecorder.headers(task));
          if (totalSegments > 0 && !LiveRecorder.isSupportedLivePlaylist(text) &&
            !text.includes('#EXT-X-ENDLIST')) {
            endReason = '清单格式变化（加密/复杂清单），保留已录';
            break;
          }
          parsed = LiveRecorder.parsePlaylist(text, playlistUrl);
          failStreak = 0;
        } catch (e) {
          failStreak++;
          logWarn(`直播清单拉取失败(${failStreak}/5): ${(e as Error).message}`);
          if (failStreak >= 5) {
            const reason: string = totalSegments > 0 ? '清单连续失效（疑似下播）' : '';
            if (reason.length === 0) {
              throw new Error(`直播清单拉取失败: ${(e as Error).message}`);
            }
            endReason = reason;
            break;
          }
          await LiveRecorder.sleepInterruptible(2000, task); // r783：停录可打断
          continue;
        }
        if (parsed === null) {
          continue;
        }
        let added: number = 0;
        for (const seg of parsed.segments) {
          if (LiveRecorder.stopFlags.has(task.id) || task.isCanceled) {
            break;
          }
          const uriKey: string = seg.uri.split('?')[0];
          if ((seg.seq >= 0 && seenSeq.has(seg.seq)) || seenUri.has(uriKey)) {
            continue;
          }
          try {
            const resp: RawHttpResponse = await HttpClient.fetchRaw(seg.uri, 'GET',
              LiveRecorder.headers(task));
            if (LiveRecorder.stopFlags.has(task.id) || task.isCanceled) {
              break; // r783：拉片途中收到停录，丢弃该片不写盘
            }
            if (resp.code !== 200 || resp.body.byteLength === 0) {
              logWarn(`直播分片跳过 HTTP ${resp.code} seq=${seg.seq}`);
              continue;
            }
            writeFully(fd, resp.body);
            if (seg.seq >= 0) {
              seenSeq.add(seg.seq);
            }
            seenUri.add(uriKey);
            if (seenUri.size > 10000) {
              seenUri.clear();
            }
            added++;
            totalSegments++;
            task.downloadedSize += resp.body.byteLength;
            task.liveRecordedSec += seg.durationSec;
          } catch (e) {
            logWarn(`直播分片下载失败 seq=${seg.seq}: ${(e as Error).message}`);
          }
        }
        if (added > 0) {
          lastNewSegAt = Date.now();
          task.speed = Math.round(task.downloadedSize /
            Math.max(1, (Date.now() - startedAt) / 1000));
          onProgress(task);
          logInfo(`直播录制追加 +${added}片 累计${totalSegments}片 ` +
            `${task.downloadedSize}B 已录${Math.round(task.liveRecordedSec)}s`);
        }
        if (parsed.ended) {
          endReason = '主播下播（ENDLIST）';
          break;
        }
        if (Date.now() - lastNewSegAt > 90000 && totalSegments > 0) {
          endReason = '长时间无新分片（疑似下播）';
          break;
        }
        const waitMs: number = Math.min(6000,
          Math.max(1000, parsed.targetDuration * 500));
        await LiveRecorder.sleepInterruptible(waitMs, task); // r783：停录可打断，不等整段轮询睡醒
      }
    } finally {
      if (fd >= 0) {
        try {
          fs.closeSync(fd);
        } catch (e) {
          // 已关闭则忽略
        }
      }
      LiveRecorder.recording.delete(task.id);
      LiveRecorder.stopFlags.delete(task.id);
      task.isLiveRecording = false;
      task.speed = 0;
    }
    if (task.isCanceled) {
      throw new Error('直播录制已取消');
    }
    if (totalSegments === 0 || task.downloadedSize === 0) {
      throw new Error('直播录制未录到任何分片');
    }
    logInfo(`直播录制收尾: ${endReason} 累计${totalSegments}片 ${task.downloadedSize}B ` +
      `已录${Math.round(task.liveRecordedSec)}s ${task.fileName}`);
  }

  /** 成品无已知后缀时按魔数补 .flv/.ts（改名并同步 task 路径/文件名）。 */
  static fixLiveExtension(task: LiveRecordTask): void {
    if (new RegExp('\\.(flv|ts|mp4|mkv|webm|mov|m4v)$', 'i').test(task.filePath)) {
      return;
    }
    try {
      const file: fs.File = fs.openSync(task.filePath, fs.OpenMode.READ_ONLY);
      const buf: ArrayBuffer = new ArrayBuffer(4);
      const read: number = fs.readSync(file.fd, buf, { offset: 0, length: 4 });
      fs.closeSync(file);
      if (read < 3) {
        return;
      }
      const bytes: Uint8Array = new Uint8Array(buf);
      let ext: string = '';
      if (bytes[0] === 0x46 && bytes[1] === 0x4c && bytes[2] === 0x56) {
        ext = '.flv';
      } else if (bytes[0] === 0x47) {
        ext = '.ts';
      }
      if (ext.length === 0) {
        logWarn(`直播成品魔数未知，不补后缀: ${task.fileName}`);
        return;
      }
      const newPath: string = task.filePath + ext;
      fs.renameSync(task.filePath, newPath);
      task.filePath = newPath;
      task.fileName = task.fileName + ext;
      logInfo(`直播成品补后缀 ${ext}: ${task.fileName}`);
    } catch (e) {
      logWarn(`直播成品补后缀失败（保留原文件）: ${(e as Error).message}`);
    }
  }

  /**
   * FLV 直播录制：整段拉流，断流退避重连续写（截残缺 Tag +
   * 刷新斗鱼直链 + 剥重连段 FLV 头）。段时长 >=20s 视为健康段
   * 清零短段计数；连续 5 个短段判定下播收尾。取消/零数据抛错。
   */
  static async recordFlv(task: LiveRecordTask,
    onProgress: (task: LiveRecordTask) => void): Promise<void> {
    LiveRecorder.recording.add(task.id);
    LiveRecorder.stopFlags.delete(task.id);
    task.isLiveRecording = true;
    task.liveRecordedSec = 0;
    task.totalSize = -1;
    task.downloadedSize = 0;
    const startedAt: number = Date.now();
    let endReason: string = '直播流结束（疑似下播）';
    logInfo(`直播判定: FLV 直播录制 ${task.fileName}`);
    try {
      await LiveRecorder.refreshDouyuUrl(task);
      // r931：抖音开录前先刷新直链（候选直链可能已过期）；
      // 已下播直接报结束，不拿死链空转重连
      if (await LiveRecorder.refreshDouyinUrl(task) === 'ended') {
        throw new Error('抖音直播已结束/未开播');
      }
      // r933：虎牙开录前同理刷新（anti-code 时效短，候选链可能已过期）
      if (await LiveRecorder.refreshHuyaUrl(task) === 'ended') {
        throw new Error('虎牙直播已结束/未开播');
      }
      // r932/r933：直播 FLV 明文直链鸿蒙端拉不到数据（虎牙解析出
      // 候选但下载 0B 同因），录制前无条件升 https（覆盖服务器
      // 旧缓存/嗅探候选；斗鱼直链本为 https 不受影响）
      if (task.url.startsWith('http://')) {
        task.url = 'https://' + task.url.substring(7);
        logInfo('[r932] 直播直链升 https');
      }
      let segment: number = 0;
      let shortStreak: number = 0;
      const backoff: number[] = [1000, 2000, 4000, 8000, 15000];
      while (true) {
        if (task.isCanceled || LiveRecorder.stopFlags.has(task.id)) {
          endReason = task.isCanceled ? '用户取消' : '用户停止录制';
          break;
        }
        segment++;
        const segStartedAt: number = Date.now();
        const segStartBytes: number = task.downloadedSize;
        let reason: string = 'SERVER_EOF';
        let spdT: number = Date.now();
        let spdB: number = task.downloadedSize;
        try {
          await HttpClient.streamToFile(task.url, task.filePath,
            LiveRecorder.headers(task),
            (chunkBytes: number, received: number, total: number) => {
              task.downloadedSize = received;
              task.liveRecordedSec = (Date.now() - startedAt) / 1000;
              const nowMs: number = Date.now();
              if (nowMs - spdT >= 500) {
                task.speed = Math.round((received - spdB) * 1000 / (nowMs - spdT));
                spdT = nowMs;
                spdB = received;
              }
              onProgress(task);
            },
            (): StreamStopDecision => {
              if (task.isCanceled) {
                return 'cancel';
              }
              return LiveRecorder.stopFlags.has(task.id) ? 'pause' : 'continue';
            },
            { connect: 15000, read: 86400000 }, // r934 readTimeout整段上限，直播24h
            {
              resumeFrom: 0,
              liveStream: true,
              appendFrom: task.downloadedSize,
              stripFlvHeader: task.downloadedSize > 13
            });
        } catch (e) {
          const message: string = (e as Error).message;
          if (message.startsWith(ERR_STREAM_PAUSED)) {
            reason = 'USER_STOP';
          } else if (task.isCanceled) {
            reason = 'USER_CANCEL';
          } else {
            reason = `ERROR: ${message}`;
          }
        }
        const segSec: number = (Date.now() - segStartedAt) / 1000;
        logInfo(`直播录制段结束 seg=${segment} reason=${reason} ` +
          `段时长=${Math.round(segSec)}s 段字节=${task.downloadedSize - segStartBytes} ` +
          `累计=${task.downloadedSize}B ${task.fileName}`);
        if (reason === 'USER_STOP' || reason === 'USER_CANCEL' || task.isCanceled ||
          LiveRecorder.stopFlags.has(task.id)) {
          endReason = task.isCanceled ? '用户取消' : '用户停止录制';
          break;
        }
        shortStreak = segSec >= 20 ? 0 : shortStreak + 1;
        if (shortStreak >= 5) {
          const reasonText: string = task.downloadedSize > 0 ?
            `直播流连续短断收尾（${reason}）` : '';
          if (reasonText.length === 0) {
            throw new Error(`直播录制失败: ${reason}`);
          }
          endReason = reasonText;
          break;
        }
        const waitMs: number = task.downloadedSize > segStartBytes ? 300 : backoff[Math.min(shortStreak, backoff.length - 1)];
        logInfo(`直播断流重连 ${waitMs}ms 后第 ${segment + 1} 段（短段连 ${shortStreak}/5）`);
        const waitUntil: number = Date.now() + waitMs;
        while (Date.now() < waitUntil && !task.isCanceled &&
          !LiveRecorder.stopFlags.has(task.id)) {
          await LiveRecorder.sleep(250);
        }
        if (task.isCanceled || LiveRecorder.stopFlags.has(task.id)) {
          endReason = task.isCanceled ? '用户取消' : '用户停止录制';
          break;
        }
        task.downloadedSize = LiveRecorder.truncateToLastCompleteFlvTag(task);
        await LiveRecorder.refreshDouyuUrl(task);
        // r931：抖音断流刷新同档直链；查到已下播立即收尾保留成品，
        // 不等连续短段判定
        if (await LiveRecorder.refreshDouyinUrl(task) === 'ended') {
          endReason = '主播下播（抖音直播已结束）';
          break;
        }
        // r933：虎牙断流刷新同档直链；查到下播立即收尾保留成品
        if (await LiveRecorder.refreshHuyaUrl(task) === 'ended') {
          endReason = '主播下播（虎牙直播已结束）';
          break;
        }
      }
    } finally {
      LiveRecorder.recording.delete(task.id);
      LiveRecorder.stopFlags.delete(task.id);
      task.isLiveRecording = false;
      task.speed = 0;
    }
    if (task.isCanceled) {
      throw new Error('直播录制已取消');
    }
    if (task.downloadedSize === 0) {
      throw new Error('直播录制未录到任何数据');
    }
    task.liveRecordedSec = (Date.now() - startedAt) / 1000;
    LiveRecorder.fixLiveExtension(task);
    logInfo(`直播录制收尾: ${endReason} ${task.downloadedSize}B ` +
      `已录${Math.round(task.liveRecordedSec)}s ${task.fileName}`);
  }
}
