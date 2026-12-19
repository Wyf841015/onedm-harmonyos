/**
 * 浏览器历史（原创实现）
 * 对应原 1DM 的浏览器历史：记录访问过的地址（标题 + 时间），支持列表、删除单条、
 * 清空、按标题/地址搜索。隐私模式不记录。退出时清除历史走设置。
 */
import preferences from '@ohos.data.preferences';
import { logInfo } from '../utils/Logger';

const PREFS_NAME = 'onedm_lite_history';
const MAX_HISTORY = 500;

/** 一条历史记录 */
export class HistoryEntry {
  url: string = '';
  title: string = '';
  /** 访问时间（毫秒时间戳） */
  visitedAt: number = 0;

  constructor(url: string, title: string) {
    this.url = url;
    this.title = title;
    this.visitedAt = Date.now();
  }
}

export class HistoryStore {
  private static instance: HistoryStore | null = null;
  private prefs: preferences.Preferences | null = null;
  private entries: HistoryEntry[] = [];
  private initPromise: Promise<void> | null = null;
  private loaded: boolean = false;

  static getInstance(): HistoryStore {
    if (!HistoryStore.instance) {
      HistoryStore.instance = new HistoryStore();
    }
    return HistoryStore.instance;
  }

  async init(context: Context): Promise<void> {
    if (this.loaded) {
      return;
    }
    if (this.initPromise !== null) {
      await this.initPromise;
      return;
    }
    this.initPromise = this.loadEntries(context);
    try {
      await this.initPromise;
    } finally {
      this.initPromise = null;
    }
  }

  private async loadEntries(context: Context): Promise<void> {
    try {
      const prefs: preferences.Preferences = await preferences.getPreferences(context, PREFS_NAME);
      const text: string = (await prefs.get('entries', '[]')) as string;
      const arr = JSON.parse(text) as Array<Record<string, string | number>>;
      if (!Array.isArray(arr)) {
        // 数据损坏：不置 loaded、不赋值 prefs，后续 save 被拦，不覆盖原数据，可重试 init
        return;
      }
      this.entries = arr.map((o: Record<string, string | number>): HistoryEntry => {
        const e: HistoryEntry = new HistoryEntry(
          (o.url ?? '') as string, (o.title ?? '') as string);
        e.visitedAt = (o.visitedAt ?? 0) as number;
        return e;
      });
      this.prefs = prefs;
      this.loaded = true;
    } catch (e) {
      // 读取失败：保留未加载状态，允许重试，禁止用空列表覆盖原有历史
      return;
    }
    logInfo(`HistoryStore 初始化完成，${this.entries.length} 条历史`);
  }

  /** 写操作前等待进行中的初始化；返回是否已加载可写 */
  private async ensureLoaded(): Promise<boolean> {
    if (!this.loaded && this.initPromise !== null) {
      await this.initPromise;
    }
    return this.loaded && this.prefs !== null;
  }

  private async save(): Promise<void> {
    if (!this.loaded || !this.prefs) {
      return;
    }
    await this.prefs.put('entries', JSON.stringify(this.entries));
    await this.prefs.flush();
  }

  /** 记一条访问（同地址重复访问时只更新时间，不重复记） */
  async add(url: string, title: string): Promise<void> {
    if (url.length === 0 || url.startsWith('about:') || url.startsWith('data:')) {
      return;
    }
    if (!(await this.ensureLoaded())) {
      return;
    }
    this.entries = this.entries.filter((e) => e.url !== url);
    this.entries.unshift(new HistoryEntry(url, title.length > 0 ? title : url));
    if (this.entries.length > MAX_HISTORY) {
      this.entries = this.entries.slice(0, MAX_HISTORY);
    }
    await this.save();
  }

  /** 搜索历史（标题或地址包含关键字） */
  search(keyword: string): HistoryEntry[] {
    const k: string = keyword.trim().toLowerCase();
    if (k.length === 0) {
      return this.entries.slice();
    }
    return this.entries.filter((e) =>
      e.title.toLowerCase().includes(k) || e.url.toLowerCase().includes(k));
  }

  getAll(): HistoryEntry[] {
    return this.entries.slice();
  }

  async remove(url: string): Promise<void> {
    if (!(await this.ensureLoaded())) {
      return;
    }
    this.entries = this.entries.filter((e) => e.url !== url);
    await this.save();
  }

  /** 按日期范围清除历史（startMs <= visitedAt < endMs） */
  async clearRange(startMs: number, endMs: number): Promise<number> {
    if (!(await this.ensureLoaded())) {
      return 0;
    }
    const before: number = this.entries.length;
    this.entries = this.entries.filter((e) => e.visitedAt < startMs || e.visitedAt >= endMs);
    const removed: number = before - this.entries.length;
    await this.save();
    return removed;
  }

  /** 清除 N 天前的历史 */
  async clearOlderThan(days: number): Promise<number> {
    if (!Number.isFinite(days) || days < 0) {
      return 0;
    }
    const cutoff: number = Date.now() - days * 24 * 60 * 60 * 1000;
    if (!(await this.ensureLoaded())) {
      return 0;
    }
    const before: number = this.entries.length;
    this.entries = this.entries.filter((e) => e.visitedAt >= cutoff);
    const removed: number = before - this.entries.length;
    await this.save();
    return removed;
  }

  async clear(): Promise<void> {
    if (!(await this.ensureLoaded())) {
      return;
    }
    this.entries = [];
    await this.save();
  }
}
