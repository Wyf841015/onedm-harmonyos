/**
 * 播放进度记忆（r619 新增）：断点续播。
 * 存储：preferences 单键 JSON 数组（条目上限 200，按 updatedAt LRU 清理）。
 * Key：规范化路径（剥 query/fragment、file:// 前缀、统一斜杠）为主键；
 * 同一文件经不同入口（任务卡沙箱路径/文件页公共路径/相册副本路径）路径形态
 * 可能不同，条目同时记文件名，路径未命中时按文件名唯一匹配兜底
 * （同名多条不猜，避免串片）。签名参数在 query 里，剥掉后不失配。
 */
import preferences from '@ohos.data.preferences';
import { logInfo } from '../utils/Logger';

const PREFS_NAME: string = 'onedm_lite_playback_progress';
const PREFS_KEY: string = 'entries';
const MAX_ENTRIES: number = 200;

export interface PlaybackProgressEntry {
  key: string;
  name: string;
  positionMs: number;
  durationMs: number;
  updatedAt: number;
}

export class PlaybackProgressStore {
  private static instance: PlaybackProgressStore | null = null;
  private prefs: preferences.Preferences | null = null;
  private entries: PlaybackProgressEntry[] = [];
  private loaded: boolean = false;
  private loading: Promise<void> | null = null;

  static getInstance(): PlaybackProgressStore {
    if (!PlaybackProgressStore.instance) {
      PlaybackProgressStore.instance = new PlaybackProgressStore();
    }
    return PlaybackProgressStore.instance;
  }

  /** 规范化路径作主键：剥签名 query/fragment 与 file:// 前缀 */
  static normalizeKey(path: string): string {
    let p: string = path.trim();
    const q: number = p.indexOf('?');
    if (q >= 0) {
      p = p.substring(0, q);
    }
    const h: number = p.indexOf('#');
    if (h >= 0) {
      p = p.substring(0, h);
    }
    if (p.startsWith('file://')) {
      p = p.substring('file://'.length);
    }
    return p;
  }

  static baseName(path: string): string {
    const p: string = PlaybackProgressStore.normalizeKey(path);
    const idx: number = p.lastIndexOf('/');
    return idx >= 0 ? p.substring(idx + 1) : p;
  }

  async init(context: Context): Promise<void> {
    if (this.loaded) {
      return;
    }
    if (this.loading) {
      await this.loading;
      return;
    }
    this.loading = this.doInit(context);
    try {
      await this.loading;
    } finally {
      this.loading = null;
    }
  }

  // r751：局部集合解析并逐项校验，全部成功后统一提交；失败保留原有
  // 数据且 loaded 保持 false（persist 不会覆盖存量），下次 init 可重试
  private async doInit(context: Context): Promise<void> {
    try {
      const prefs: preferences.Preferences =
        await preferences.getPreferences(context, PREFS_NAME);
      const text: preferences.ValueType = await prefs.get(PREFS_KEY, '[]');
      if (typeof text !== 'string') {
        throw new Error('播放进度存储类型异常');
      }
      const arr: PlaybackProgressEntry[] =
        JSON.parse(text) as PlaybackProgressEntry[];
      if (!Array.isArray(arr)) {
        throw new Error('播放进度不是数组');
      }
      const list: PlaybackProgressEntry[] = [];
      for (const o of arr) {
        if (o === null || typeof o !== 'object' || Array.isArray(o) ||
          typeof o.key !== 'string' || o.key.length === 0 ||
          typeof o.positionMs !== 'number' || !Number.isFinite(o.positionMs) ||
          (o.name !== undefined && typeof o.name !== 'string') ||
          (o.durationMs !== undefined &&
            (typeof o.durationMs !== 'number' || !Number.isFinite(o.durationMs))) ||
          (o.updatedAt !== undefined &&
            (typeof o.updatedAt !== 'number' || !Number.isFinite(o.updatedAt)))) {
          throw new Error('播放进度条目格式异常');
        }
        if (o.positionMs > 0) {
          list.push({
            key: o.key,
            name: o.name ?? '',
            positionMs: o.positionMs,
            durationMs: o.durationMs ?? 0,
            updatedAt: o.updatedAt ?? 0
          });
        }
      }
      this.entries = list;
      this.prefs = prefs;
      this.loaded = true;
    } catch (e) {
      logInfo(`播放进度：初始化失败: ${(e as Error).message}`);
      return;
    }
    logInfo(`播放进度：已载入 ${this.entries.length} 条续播记录`);
  }

  /** 查进度：路径主键优先，文件名唯一匹配兜底；未载入/无记录回 null */
  lookup(path: string): PlaybackProgressEntry | null {
    if (!this.loaded) {
      return null;
    }
    const key: string = PlaybackProgressStore.normalizeKey(path);
    for (const e of this.entries) {
      if (e.key === key) {
        return e;
      }
    }
    const name: string = PlaybackProgressStore.baseName(path);
    if (name.length === 0) {
      return null;
    }
    let hit: PlaybackProgressEntry | null = null;
    for (const e of this.entries) {
      if (e.name === name) {
        if (hit) {
          return null;
        }
        hit = e;
      }
    }
    return hit;
  }

  /** 保存/更新一条（同 key 覆盖），超上限按 updatedAt 清最旧 */
  save(path: string, positionMs: number, durationMs: number): void {
    if (!this.loaded || positionMs <= 0) {
      return;
    }
    const key: string = PlaybackProgressStore.normalizeKey(path);
    const now: number = Date.now();
    let found: boolean = false;
    for (const e of this.entries) {
      if (e.key === key) {
        e.positionMs = positionMs;
        e.durationMs = durationMs;
        e.updatedAt = now;
        found = true;
        break;
      }
    }
    if (!found) {
      this.entries.push({
        key: key,
        name: PlaybackProgressStore.baseName(path),
        positionMs: positionMs,
        durationMs: durationMs,
        updatedAt: now
      });
    }
    if (this.entries.length > MAX_ENTRIES) {
      this.entries.sort((a: PlaybackProgressEntry, b: PlaybackProgressEntry) => a.updatedAt - b.updatedAt);
      this.entries = this.entries.slice(this.entries.length - MAX_ENTRIES);
    }
    this.persist();
  }

  /** r751：只按规范化路径精确删除一条；同名兜底只用于 lookup，
   * 删除不猜同名，避免完播一个视频清掉其它目录同名视频的进度 */
  clear(path: string): void {
    if (!this.loaded) {
      return;
    }
    const key: string = PlaybackProgressStore.normalizeKey(path);
    const idx: number = this.entries.findIndex((e) => e.key === key);
    if (idx < 0) {
      return;
    }
    this.entries.splice(idx, 1);
    this.persist();
  }

  private persist(): void {
    // r751：未加载成功时禁止覆盖存量
    if (!this.loaded || !this.prefs) {
      return;
    }
    const prefs: preferences.Preferences = this.prefs;
    const text: string = JSON.stringify(this.entries);
    prefs.put(PREFS_KEY, text).then(() => {
      return prefs.flush();
    }).catch(() => {
      // 写盘失败不挡播放，下次保存再试
    });
  }
}
