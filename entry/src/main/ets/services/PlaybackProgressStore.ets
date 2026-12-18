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
    try {
      p = decodeURIComponent(p);
    } catch (e) {
      // 非法转义保持原样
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
      return this.loading;
    }
    this.loading = this.doInit(context);
    return this.loading;
  }

  private async doInit(context: Context): Promise<void> {
    try {
      this.prefs = await preferences.getPreferences(context, PREFS_NAME);
      const text: string = (await this.prefs.get(PREFS_KEY, '[]')) as string;
      const arr: Object = JSON.parse(text) as Object;
      if (Array.isArray(arr)) {
        const list: PlaybackProgressEntry[] = [];
        for (const o of arr as Array<Record<string, string | number>>) {
          const key: string = (o.key ?? '') as string;
          const pos: number = (o.positionMs ?? 0) as number;
          if (key.length > 0 && pos > 0) {
            list.push({
              key: key,
              name: (o.name ?? '') as string,
              positionMs: pos,
              durationMs: (o.durationMs ?? 0) as number,
              updatedAt: (o.updatedAt ?? 0) as number
            });
          }
        }
        this.entries = list;
      }
    } catch (e) {
      this.entries = [];
    }
    this.loaded = true;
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

  /** 593修复第6批C：优先精确匹配路径，仅在路径未命中且同名唯一时兜底删除 */
  clear(path: string): void {
    if (!this.loaded) {
      return;
    }

    const key: string = PlaybackProgressStore.normalizeKey(path);
    const name: string = PlaybackProgressStore.baseName(path);
    let exactIndex: number = -1;
    let nameIndex: number = -1;
    let nameCount: number = 0;

    for (let i: number = 0; i < this.entries.length; i++) {
      const entry: PlaybackProgressEntry = this.entries[i];

      // 593修复第6批C：精确路径命中优先，只删除命中的一条记录
      if (entry.key === key) {
        exactIndex = i;
        break;
      }

      if (name.length > 0 && entry.name === name) {
        nameIndex = i;
        nameCount++;
      }
    }

    // 593修复第6批C：同名多条存在歧义，无精确命中时禁止删除
    const removeIndex: number = exactIndex >= 0
      ? exactIndex
      : (nameCount === 1 ? nameIndex : -1);

    if (removeIndex < 0) {
      return;
    }

    this.entries.splice(removeIndex, 1);
    this.persist();
  }

  private persist(): void {
    if (!this.prefs) {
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
