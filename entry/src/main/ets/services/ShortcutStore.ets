/**
 * 快捷菜单条（原创实现）
 * 对应原 1DM 的 ShortcutMenuStripSettingsActivity：浏览器底部一条可自定义的快捷方式栏，
 * 快捷方式可增删改、上下调序；每项是标题 + 链接 + 颜色。
 */
import preferences from '@ohos.data.preferences';
import { logInfo, logWarn } from '../utils/Logger';

const PREFS_NAME = 'onedm_lite_shortcuts';

/** 一个快捷方式 */
export class ShortcutItem {
  id: string = '';
  title: string = '';
  url: string = '';
  color: string = '#1A73E8';

  constructor(title: string, url: string, color: string) {
    this.id = `${Date.now()}_${Math.floor(Math.random() * 100000)}`;
    this.title = title;
    this.url = url;
    this.color = color;
  }
}

export class ShortcutStore {
  private static instance: ShortcutStore | null = null;
  private prefs: preferences.Preferences | null = null;
  private items: ShortcutItem[] = [];
  private loadFailed: boolean = false;
  private loaded: boolean = false;
  private initPromise: Promise<void> | null = null;

  static getInstance(): ShortcutStore {
    if (!ShortcutStore.instance) {
      ShortcutStore.instance = new ShortcutStore();
    }
    return ShortcutStore.instance;
  }

  async init(context: Context): Promise<void> {
    if (this.loaded) {
      return;
    }
    if (this.initPromise !== null) {
      await this.initPromise;
      return;
    }
    this.initPromise = this.loadItems(context);
    try {
      await this.initPromise;
    } finally {
      this.initPromise = null;
    }
  }

  private async loadItems(context: Context): Promise<void> {
    this.loadFailed = true;
    try {
      const prefs: preferences.Preferences = await preferences.getPreferences(context, PREFS_NAME);
      const text: preferences.ValueType = await prefs.get('items', '[]');
      if (typeof text !== 'string') {
        throw new Error('快捷方式偏好数据类型错误');
      }
      const arr = JSON.parse(text) as Array<Record<string, string>>;
      if (!Array.isArray(arr)) {
        throw new Error('快捷方式数据不是数组');
      }
      const items: ShortcutItem[] = [];
      for (const o of arr) {
        // 逐条校验：异常记录跳过，不因一条坏数据清空整个列表
        if (o === null || typeof o !== 'object' || Array.isArray(o)) {
          continue;
        }
        if (typeof o.title !== 'string' || o.title.trim().length === 0 ||
          typeof o.url !== 'string' || o.url.trim().length === 0) {
          continue;
        }
        const color: string = typeof o.color === 'string' && o.color.trim().length > 0 ? o.color : '#1A73E8';
        const it: ShortcutItem = new ShortcutItem(o.title, o.url, color);
        if (typeof o.id === 'string' && o.id.trim().length > 0) {
          it.id = o.id;
        }
        items.push(it);
      }
      this.items = items;
      this.prefs = prefs;
      this.loadFailed = false;
      this.loaded = true;
      logInfo(`ShortcutStore 初始化完成，${this.items.length} 个快捷方式`);
    } catch (e) {
      // 读取失败：禁止后续保存覆盖原有数据，允许重试 init
      this.loadFailed = true;
      this.loaded = false;
      logWarn(`快捷方式加载失败，已禁止覆盖原有数据: ${(e as Error).message}`);
    }
  }

  private async save(): Promise<void> {
    if (this.loadFailed) {
      throw new Error('快捷方式加载失败，禁止覆盖原有数据');
    }
    if (!this.prefs) {
      return;
    }
    await this.prefs.put('items', JSON.stringify(this.items));
    await this.prefs.flush();
  }

  /** 写操作前等待进行中的初始化 */
  private async awaitInit(): Promise<void> {
    if (!this.loaded && this.initPromise !== null) {
      await this.initPromise;
    }
  }

  getAll(): ShortcutItem[] {
    return this.items.slice();
  }

  async add(title: string, url: string, color: string): Promise<boolean> {
    const t: string = title.trim();
    let u: string = url.trim();
    if (t.length === 0 || u.length === 0) {
      return false;
    }
    await this.awaitInit();
    if (this.loadFailed || !this.loaded) {
      return false;
    }
    if (!u.startsWith('http://') && !u.startsWith('https://')) {
      u = `https://${u}`;
    }
    const item: ShortcutItem = new ShortcutItem(t, u, color.length > 0 ? color : '#1A73E8');
    this.items.push(item);
    try {
      await this.save();
    } catch (e) {
      const idx: number = this.items.indexOf(item);
      if (idx >= 0) {
        this.items.splice(idx, 1);
      }
      throw e instanceof Error ? e : new Error(`${e}`);
    }
    return true;
  }

  async remove(id: string): Promise<void> {
    await this.awaitInit();
    if (this.loadFailed) {
      throw new Error('快捷方式加载失败，禁止删除原有数据');
    }
    if (!this.loaded) {
      throw new Error('快捷方式尚未加载，禁止删除原有数据');
    }
    const idx: number = this.items.findIndex((x: ShortcutItem): boolean => x.id === id);
    if (idx < 0) {
      return;
    }
    const prev: ShortcutItem | undefined = idx > 0 ? this.items[idx - 1] : undefined;
    const next: ShortcutItem | undefined = idx + 1 < this.items.length ? this.items[idx + 1] : undefined;
    const removed: ShortcutItem = this.items[idx];
    this.items.splice(idx, 1);
    try {
      await this.save();
    } catch (e) {
      // 保存失败回滚：按原邻居位置重新插入（并发增删时不覆盖他人改动）
      if (this.items.findIndex((x: ShortcutItem): boolean => x.id === id) < 0) {
        let at: number = Math.min(idx, this.items.length);
        if (prev !== undefined && this.items.indexOf(prev) >= 0) {
          at = this.items.indexOf(prev) + 1;
        } else if (next !== undefined && this.items.indexOf(next) >= 0) {
          at = this.items.indexOf(next);
        }
        this.items.splice(at, 0, removed);
      }
      throw e instanceof Error ? e : new Error(`${e}`);
    }
  }

  /** 上移/下移一位 */
  async move(id: string, up: boolean): Promise<void> {
    await this.awaitInit();
    if (this.loadFailed) {
      throw new Error('快捷方式加载失败，禁止移动原有数据');
    }
    if (!this.loaded) {
      throw new Error('快捷方式尚未加载，禁止移动原有数据');
    }
    const idx: number = this.items.findIndex((x: ShortcutItem): boolean => x.id === id);
    if (idx < 0) {
      return;
    }
    const target: number = up ? idx - 1 : idx + 1;
    if (target < 0 || target >= this.items.length) {
      return;
    }
    const item: ShortcutItem = this.items[idx];
    const other: ShortcutItem = this.items[target];
    this.items[idx] = other;
    this.items[target] = item;
    try {
      await this.save();
    } catch (e) {
      const cur: number = this.items.indexOf(item);
      const oth: number = this.items.indexOf(other);
      if (cur >= 0 && oth >= 0 && Math.abs(cur - oth) === 1) {
        this.items[cur] = other;
        this.items[oth] = item;
      }
      throw e instanceof Error ? e : new Error(`${e}`);
    }
  }
}
