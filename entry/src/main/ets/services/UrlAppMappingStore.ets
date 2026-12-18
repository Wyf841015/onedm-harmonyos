/**
 * 域名→App 映射（原创实现）
 * 对应原 1DM 的 UrlToAppMappingActivity：给域名配一个要打开它的 App，
 * 浏览器遇到匹配的域名时，提示用对应 App 打开。
 * 映射值是目标应用的包名（可多个，逗号分隔）；鸿蒙上用 startAbility 按包名拉起，
 * 拉不起时退回系统默认打开方式。
 */
import preferences from '@ohos.data.preferences';
import { logInfo } from '../utils/Logger';

const PREFS_NAME = 'onedm_lite_url_mapping';

/** 一条映射：域名 → 应用包名（逗号分隔可多个） */
export class UrlAppMapping {
  domain: string = '';
  mapping: string = '';

  constructor(domain: string, mapping: string) {
    this.domain = domain;
    this.mapping = mapping;
  }
}

/** 内置默认映射（对应原 1DM assets/domain_app_mapping.txt 的做法） */
const BUILTIN_MAPPINGS: UrlAppMapping[] = [
  new UrlAppMapping('*.youtube.com', 'com.google.android.youtube,com.google.android.apps.youtube.music'),
  new UrlAppMapping('play.google.com', 'com.android.vending'),
  new UrlAppMapping('*.reddit.com', 'com.reddit.frontpage'),
  new UrlAppMapping('*.twitter.com', 'com.twitter.android'),
  new UrlAppMapping('*.x.com', 'com.twitter.android'),
  new UrlAppMapping('*.instagram.com', 'com.instagram.android'),
  new UrlAppMapping('*.facebook.com', 'com.facebook.katana'),
  new UrlAppMapping('*.tiktok.com', 'com.zhiliaoapp.musically')
];

export class UrlAppMappingStore {
  private static instance: UrlAppMappingStore | null = null;
  private prefs: preferences.Preferences | null = null;
  private mappings: UrlAppMapping[] = [];

  static getInstance(): UrlAppMappingStore {
    if (!UrlAppMappingStore.instance) {
      UrlAppMappingStore.instance = new UrlAppMappingStore();
    }
    return UrlAppMappingStore.instance;
  }

  // 593修复第6批C：共享初始化任务，避免并发初始化提前返回
  private initPromise: Promise<void> | null = null;
  private loaded: boolean = false;

  async init(context: Context): Promise<void> {
    if (this.loaded) {
      return;
    }
    if (this.initPromise !== null) {
      await this.initPromise;
      return;
    }

    this.initPromise = this.loadMappings(context);
    try {
      await this.initPromise;
    } finally {
      this.initPromise = null;
    }
  }

  // 593修复第6批C：读盘及首次默认映射写入完成后才标记初始化完成
  private async loadMappings(context: Context): Promise<void> {
    const prefs: preferences.Preferences =
      await preferences.getPreferences(context, PREFS_NAME);
    this.prefs = prefs;

    try {
      const text: string = (await prefs.get('mappings', '')) as string;
      if (text.length === 0) {
        // 593修复第6批C：首次使用写入内置默认映射，初始化期间不重复等待自身任务
        this.mappings = BUILTIN_MAPPINGS.map((m): UrlAppMapping =>
          new UrlAppMapping(m.domain, m.mapping));
        await this.save();
      } else {
        const arr: Array<Record<string, string>> =
          JSON.parse(text) as Array<Record<string, string>>;
        this.mappings = Array.isArray(arr)
          ? arr.map((o: Record<string, string>): UrlAppMapping =>
            new UrlAppMapping((o.domain ?? '') as string, (o.mapping ?? '') as string))
          : [];
      }
    } catch (e) {
      this.mappings = [];
    }

    this.loaded = true;
    logInfo(`UrlAppMappingStore 初始化完成，${this.mappings.length} 条映射`);
  }

  private async save(): Promise<void> {
    if (!this.prefs) {
      return;
    }
    await this.prefs.put('mappings', JSON.stringify(this.mappings));
    await this.prefs.flush();
  }

  getAll(): UrlAppMapping[] {
    return this.mappings.slice();
  }

  /** 新增或更新一条映射（同域名覆盖） */
  async set(domain: string, mapping: string): Promise<boolean> {
    // 593修复第6批C：单条更新等待初始化，成功后独立保存
    if (!this.loaded && this.initPromise !== null) {
      await this.initPromise;
    }

    const success: boolean = this.setInMemory(domain, mapping);
    if (!success) {
      return false;
    }

    await this.save();
    return true;
  }

  // 593修复第6批C：复用原有校验及同域名覆盖逻辑，仅更新内存
  private setInMemory(domain: string, mapping: string): boolean {
    const d: string = UrlAppMappingStore.normalizeDomain(domain);
    const m: string = mapping.trim();
    if (d.length === 0 || m.length === 0 || d === 'intent') {
      return false;
    }
    const idx: number = this.mappings.findIndex((x) => x.domain === d);
    if (idx >= 0) {
      this.mappings[idx].mapping = m;
    } else {
      this.mappings.push(new UrlAppMapping(d, m));
    }
    // 593修复第6批C：由单条更新或批量导入调用方统一保存
    return true;
  }

  async remove(domain: string): Promise<void> {
    // 593修复第6批C：等待初始化完成，避免映射修改被读盘结果覆盖
    if (!this.loaded && this.initPromise !== null) {
      await this.initPromise;
    }
    this.mappings = this.mappings.filter((x) => x.domain !== domain);
    await this.save();
  }

  /** 恢复内置默认映射 */
  async resetToDefaults(): Promise<void> {
    // 593修复第6批C：等待初始化完成，避免映射修改被读盘结果覆盖
    if (!this.loaded && this.initPromise !== null) {
      await this.initPromise;
    }
    this.mappings = BUILTIN_MAPPINGS.map((m) => new UrlAppMapping(m.domain, m.mapping));
    await this.save();
  }

  /** 按域名查找映射：精确匹配优先，其次 *.通配与子域名继承 */
  findForUrl(url: string): UrlAppMapping | null {
    const host: string = UrlAppMappingStore.hostOf(url);
    if (host.length === 0) {
      return null;
    }
    for (const m of this.mappings) {
      if (m.domain === host) {
        return m;
      }
    }
    for (const m of this.mappings) {
      if (m.domain.startsWith('*.')) {
        const base: string = m.domain.substring(2);
        if (host === base || host.endsWith(`.${base}`)) {
          return m;
        }
      }
    }
    // 子域名继承：a.b.example.com 命中 example.com 的映射
    const parts: string[] = host.split('.');
    for (let i = 1; i < parts.length - 1; i++) {
      const parent: string = parts.slice(i).join('.');
      for (const m of this.mappings) {
        if (m.domain === parent) {
          return m;
        }
      }
    }
    return null;
  }

  /** 导出为文本：每行“域名 映射”，空格分隔（对应原 1DM 的导入导出格式） */
  exportText(): string {
    return this.mappings.map((m) => `${m.domain} ${m.mapping}`).join('\n');
  }

  /** 从文本导入：每行“域名 映射”，返回成功条数 */
  /** 593修复第6批C：批量更新内存后统一保存，重复域名按成功行计数且后行覆盖前行 */
  async importText(text: string): Promise<number> {
    if (!this.loaded && this.initPromise !== null) {
      await this.initPromise;
    }

    let count: number = 0;
    const lines: string[] = text.split('\n');

    for (const raw of lines) {
      const line: string = raw.trim();
      if (line.length === 0) {
        continue;
      }

      const sp: number = line.search(/\s/);
      if (sp <= 0) {
        continue;
      }

      const domain: string = line.substring(0, sp).trim();
      const mapping: string = line.substring(sp).trim();

      if (this.setInMemory(domain, mapping)) {
        count++;
      }
    }

    // 593修复第6批C：存在成功记录时仅序列化及刷新一次
    if (count > 0) {
      await this.save();
    }

    return count;
  }

  static normalizeDomain(domain: string): string {
    let d: string = domain.trim().toLowerCase();
    d = d.replace(/^https?:\/\//, '').replace(/^www\./, '');
    const slash: number = d.indexOf('/');
    if (slash >= 0) {
      d = d.substring(0, slash);
    }
    return d;
  }

  static hostOf(url: string): string {
    try {
      const noScheme: string = url.replace(/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//, '');
      const host: string = noScheme.split('/')[0].split(':')[0].toLowerCase();
      return host.startsWith('www.') ? host.substring(4) : host;
    } catch (e) {
      return '';
    }
  }
}
