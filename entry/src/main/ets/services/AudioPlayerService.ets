/**
 * 内置音乐播放服务（r751 恢复，第7批分片C）。
 *
 * 单例 AVPlayer + 播放队列：页面（AudioPlayer）订阅快照渲染，
 * 离开页面不停止播放（后台保活经 SniffBackgroundKeepAlive，
 * 播放中持有、暂停/播完/出错释放）。切歌用 requestId 代次防
 * 快速连点串歌；播完自动下一首。倍速档位与 AUDIO_RATE_LABELS
 * 一一对应（1.0/1.25/1.75/2.0/0.75 循环）。
 */
import fs from '@ohos.file.fs';
import media from '@ohos.multimedia.media';
import { BusinessError } from '@ohos.base';
import { SniffBackgroundKeepAlive } from './SniffBackgroundKeepAlive';
import { logInfo, logWarn } from '../utils/Logger';

/** 倍速档位文案（与内部 PlaybackSpeed 表同序）。 */
export const AUDIO_RATE_LABELS: string[] = ['1.0', '1.25', '1.75', '2.0', '0.75'];

const AUDIO_RATE_SPEEDS: media.PlaybackSpeed[] = [
  media.PlaybackSpeed.SPEED_FORWARD_1_00_X,
  media.PlaybackSpeed.SPEED_FORWARD_1_25_X,
  media.PlaybackSpeed.SPEED_FORWARD_1_75_X,
  media.PlaybackSpeed.SPEED_FORWARD_2_00_X,
  media.PlaybackSpeed.SPEED_FORWARD_0_75_X
];

/** 播放队列项（与 PlayerQueueItem 同构）。 */
export class AudioQueueItem {
  filePath: string = '';
  fileName: string = '';
}

/** 订阅者收到的播放快照。 */
export class AudioPlayerSnapshot {
  filePath: string = '';
  fileName: string = '';
  playing: boolean = false;
  positionMs: number = 0;
  durationMs: number = 0;
  queueIndex: number = -1;
  queueLength: number = 0;
  rateIndex: number = 0;
  error: string = '';
}

export class AudioPlayerService {
  private static instance: AudioPlayerService | null = null;

  private player: media.AVPlayer | null = null;
  private currentFile: fs.File | null = null;
  private queue: AudioQueueItem[] = [];
  private queueIndex: number = -1;
  private playing: boolean = false;
  private wantPlay: boolean = false;
  private positionMs: number = 0;
  private durationMs: number = 0;
  private rateIndex: number = 0;
  private errorText: string = '';
  private requestId: number = 0;
  private keepAliveHeld: boolean = false;
  private listeners: Array<(snapshot: AudioPlayerSnapshot) => void> = [];

  static getInstance(): AudioPlayerService {
    if (AudioPlayerService.instance === null) {
      AudioPlayerService.instance = new AudioPlayerService();
    }
    return AudioPlayerService.instance;
  }

  /** 订阅快照（立即回一帧当前状态）。 */
  subscribe(listener: (snapshot: AudioPlayerSnapshot) => void): void {
    if (!this.listeners.includes(listener)) {
      this.listeners.push(listener);
    }
    listener(this.snapshot());
  }

  unsubscribe(listener: (snapshot: AudioPlayerSnapshot) => void): void {
    this.listeners = this.listeners.filter(
      (fn: (snapshot: AudioPlayerSnapshot) => void) => fn !== listener);
  }

  snapshot(): AudioPlayerSnapshot {
    const item: AudioQueueItem | null =
      (this.queueIndex >= 0 && this.queueIndex < this.queue.length) ?
        this.queue[this.queueIndex] : null;
    const snap: AudioPlayerSnapshot = new AudioPlayerSnapshot();
    snap.filePath = item ? item.filePath : '';
    snap.fileName = item ? item.fileName : '';
    snap.playing = this.playing;
    snap.positionMs = this.positionMs;
    snap.durationMs = this.durationMs;
    snap.queueIndex = this.queueIndex;
    snap.queueLength = this.queue.length;
    snap.rateIndex = this.rateIndex;
    snap.error = this.errorText;
    return snap;
  }

  private notify(): void {
    const snap: AudioPlayerSnapshot = this.snapshot();
    for (const listener of this.listeners) {
      listener(snap);
    }
  }

  /**
   * 打开队列的第 index 首并播放。已在播同一文件且无错误时只
   * 刷新队列不重开（从列表重复点进播放页不打断）。
   */
  async open(queue: AudioQueueItem[], index: number): Promise<void> {
    if (index < 0 || index >= queue.length) {
      return;
    }
    const current: AudioQueueItem | null =
      (this.queueIndex >= 0 && this.queueIndex < this.queue.length) ?
        this.queue[this.queueIndex] : null;
    const sameFile: boolean = current !== null &&
      current.filePath === queue[index].filePath &&
      this.player !== null && this.errorText.length === 0;
    this.queue = queue.slice();
    if (sameFile) {
      this.notify();
      return;
    }
    await this.switchTo(index);
  }

  /** 播放/暂停切换；播放器还没建时按当前队列位置开播。 */
  async togglePlay(): Promise<void> {
    if (this.player === null) {
      if (this.queueIndex >= 0) {
        await this.switchTo(this.queueIndex);
      }
      return;
    }
    try {
      if (this.playing) {
        this.wantPlay = false;
        await this.player.pause();
      } else {
        this.wantPlay = true;
        await this.player.play();
      }
    } catch (e) {
      if (this.playing) {
        logWarn(`音乐暂停失败: ${(e as Error).message}`);
      } else {
        this.onError(e as BusinessError);
      }
    }
  }

  async next(): Promise<void> {
    if (this.queueIndex + 1 < this.queue.length) {
      await this.switchTo(this.queueIndex + 1);
    }
  }

  /** 上一首：已播过 3s 先回本曲开头（与主流播放器一致）。 */
  async previous(): Promise<void> {
    if (this.positionMs > 3000 && this.player !== null) {
      this.seekTo(0);
      return;
    }
    if (this.queueIndex > 0) {
      await this.switchTo(this.queueIndex - 1);
    }
  }

  seekTo(positionMs: number): void {
    if (this.player === null || this.durationMs <= 0) {
      return;
    }
    const target: number = Math.floor(
      Math.max(0, Math.min(this.durationMs, positionMs)));
    try {
      this.player.seek(target);
      this.positionMs = target;
    } catch (e) {
      logWarn(`音乐 seek 失败: ${(e as Error).message}`);
    }
    this.notify();
  }

  /** 倍速循环切换一档。 */
  cycleRate(): void {
    this.rateIndex = (this.rateIndex + 1) % AUDIO_RATE_LABELS.length;
    this.applyRate();
    this.notify();
  }

  /** 彻底关闭：释放播放器/文件/保活，状态归零。 */
  async close(): Promise<void> {
    this.requestId++;
    this.wantPlay = false;
    const player: media.AVPlayer | null = this.player;
    this.player = null;
    this.playing = false;
    this.positionMs = 0;
    this.durationMs = 0;
    this.errorText = '';
    if (player !== null) {
      try {
        await player.release();
      } catch (e) {
        // 释放失败忽略
      }
    }
    this.closeCurrentFile();
    this.releaseKeepAlive();
    this.notify();
  }

  /** 切到队列第 index 首：重置播放器、开文件、设 fdSrc 等状态机推进。 */
  private async switchTo(index: number): Promise<void> {
    const item: AudioQueueItem = this.queue[index];
    const requestId: number = ++this.requestId;
    this.queueIndex = index;
    this.positionMs = 0;
    this.durationMs = 0;
    this.errorText = '';
    this.wantPlay = true;
    this.notify();
    try {
      const player: media.AVPlayer = await this.ensurePlayer();
      if (requestId !== this.requestId) {
        return;
      }
      if (player.state !== 'idle') {
        await player.reset();
      }
      if (requestId !== this.requestId) {
        return;
      }
      this.closeCurrentFile();
      const file: fs.File = await fs.open(item.filePath, fs.OpenMode.READ_ONLY);
      if (requestId !== this.requestId) {
        try {
          fs.closeSync(file);
        } catch (e) {
          // 已关闭则忽略
        }
        return;
      }
      this.currentFile = file;
      player.fdSrc = { fd: file.fd };
      logInfo(`音乐播放: ${item.fileName}`);
    } catch (e) {
      if (requestId === this.requestId) {
        this.onError(e as BusinessError);
      }
    }
  }

  /** 建 AVPlayer 并挂状态/进度/时长/错误回调（只建一次）。 */
  private async ensurePlayer(): Promise<media.AVPlayer> {
    if (this.player !== null) {
      return this.player;
    }
    const player: media.AVPlayer = await media.createAVPlayer();
    this.player = player;
    player.on('stateChange', (state: media.AVPlayerState) => {
      this.onStateChange(state);
    });
    player.on('timeUpdate', (positionMs: number) => {
      this.positionMs = positionMs;
      this.notify();
    });
    player.on('durationUpdate', (durationMs: number) => {
      if (durationMs > 0) {
        this.durationMs = durationMs;
        this.notify();
      }
    });
    player.on('error', (err: BusinessError) => {
      this.onError(err);
    });
    return player;
  }

  private onStateChange(state: media.AVPlayerState): void {
    const player: media.AVPlayer | null = this.player;
    if (player === null) {
      return;
    }
    if (state === 'initialized') {
      player.prepare().catch((e: BusinessError) => {
        this.onError(e);
      });
    } else if (state === 'prepared') {
      if (player.duration > 0) {
        this.durationMs = player.duration;
      }
      this.applyRate();
      if (this.wantPlay) {
        player.play().catch((e: BusinessError) => {
          this.onError(e);
        });
      }
    } else if (state === 'playing') {
      this.playing = true;
      this.acquireKeepAlive();
    } else if (state === 'paused') {
      this.playing = false;
      this.releaseKeepAlive();
    } else if (state === 'completed') {
      this.playing = false;
      this.releaseKeepAlive();
      if (this.queueIndex + 1 < this.queue.length) {
        this.switchTo(this.queueIndex + 1).catch(() => {});
        return;
      }
      this.positionMs = this.durationMs;
    } else if (state === 'error') {
      this.playing = false;
      this.releaseKeepAlive();
    }
    this.notify();
  }

  private onError(err: BusinessError): void {
    const code: number = err.code ?? 0;
    logWarn(`音乐播放失败 code=${code}: ${err.message ?? ''}`);
    this.playing = false;
    this.wantPlay = false;
    this.errorText = '无法播放此音频（格式可能不受支持或文件已损坏）';
    this.releaseKeepAlive();
    this.notify();
  }

  /** 把当前倍速档应用到播放器（prepared/playing/paused 才可设）。 */
  private applyRate(): void {
    const player: media.AVPlayer | null = this.player;
    if (player === null) {
      return;
    }
    if (player.state === 'prepared' || player.state === 'playing' ||
      player.state === 'paused') {
      try {
        player.setSpeed(AUDIO_RATE_SPEEDS[this.rateIndex]);
      } catch (e) {
        logWarn(`音乐倍速设置失败: ${(e as Error).message}`);
      }
    }
  }

  private closeCurrentFile(): void {
    if (this.currentFile !== null) {
      try {
        fs.closeSync(this.currentFile);
      } catch (e) {
        // 已关闭则忽略
      }
      this.currentFile = null;
    }
  }

  private acquireKeepAlive(): void {
    if (!this.keepAliveHeld) {
      this.keepAliveHeld = true;
      SniffBackgroundKeepAlive.acquire();
    }
  }

  private releaseKeepAlive(): void {
    if (this.keepAliveHeld) {
      this.keepAliveHeld = false;
      SniffBackgroundKeepAlive.release();
    }
  }
}
