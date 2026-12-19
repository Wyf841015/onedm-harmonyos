/**
 * 书签（原创实现）
 * 对应原 1DM 的书签系统：添加/列表/编辑/删除/文件夹/导出/导入/书签小程序（bookmarklet）。
 * 书签存在偏好里，支持文件夹分组、按文件夹筛选、导出为 HTML（浏览器通用格式）与从 HTML 导入。
 */
import preferences from '@ohos.data.preferences';
import { logInfo } from '../utils/Logger';

const PREFS_NAME = 'onedm_lite_bookmarks';
/** r751：书签 id 自增计数（批量导入同毫秒也不撞 id，不再用随机数） */
let bookmarkIdCounter: number = 0;

/** 一条书签 */
export class Bookmark {
  id: string = '';
  title: string = '';
  url: string = '';
  /** 所属文件夹（空 = 默认） */
  folder: string = '';
  /** 创建时间（毫秒时间戳） */
  createdAt: number = 0;

  constructor(title: string, url: string, folder: string = '') {
    this.id = `${Date.now()}_${++bookmarkIdCounter}`;
    this.title = title;
    this.url = url;
    this.folder = folder;
    this.createdAt = Date.now();
  }
}

/** 一个书签小程序（bookmarklet：一段 JS，点书签时在当前页执行） */
export class Bookmarklet {
  name: string = '';
  script: string = '';

  constructor(name: string, script: string) {
    this.name = name;
    this.script = script;
  }
}

export class BookmarkStore {
  private static instance: BookmarkStore | null = null;
  private prefs: preferences.Preferences | null = null;
  // r692子任务C C-H2：共享初始化任务，区分加载中与加载成功
  private initPromise: Promise<void> | null = null;
  private loaded: boolean = false;
  private bookmarks: Bookmark[] = [];
  private bookmarklets: Bookmarklet[] = [];

  static getInstance(): BookmarkStore {
    if (!BookmarkStore.instance) {
      BookmarkStore.instance = new BookmarkStore();
    }
    return BookmarkStore.instance;
  }

  async init(context: Context): Promise<void> {
    // r692子任务C C-H2：并发初始化等待同一任务，失败后允许重试
    if (this.loaded) {
      return;
    }
    if (this.initPromise) {
      await this.initPromise;
      return;
    }
    this.initPromise = this.load(context);
    try {
      await this.initPromise;
    } finally {
      this.initPromise = null;
    }
  }

  private async load(context: Context): Promise<void> {
    try {
      const prefs: preferences.Preferences = await preferences.getPreferences(context, PREFS_NAME);
      // r692子任务C C-H3：在局部集合中解析并校验书签
      const text: preferences.ValueType = await prefs.get('bookmarks', '[]');
      if (typeof text !== 'string') {
        throw new Error('书签存储类型异常');
      }
      const arr: Bookmark[] = JSON.parse(text) as Bookmark[];
      if (!Array.isArray(arr)) {
        throw new Error('书签列表格式异常');
      }
      const bookmarks: Bookmark[] = [];
      for (const o of arr) {
        if (o === null || typeof o !== 'object' || Array.isArray(o) ||
          typeof o.title !== 'string' || typeof o.url !== 'string' ||
          (o.folder !== undefined && typeof o.folder !== 'string') ||
          (o.id !== undefined && typeof o.id !== 'string') ||
          (o.createdAt !== undefined && !Number.isFinite(o.createdAt))) {
          throw new Error('书签条目格式异常');
        }
        const b: Bookmark = new Bookmark(o.title, o.url, o.folder ?? '');
        b.id = o.id ?? b.id;
        b.createdAt = o.createdAt ?? 0;
        bookmarks.push(b);
      }

      // r692子任务C C-H4：在局部集合中解析并校验书签小程序
      const scriptText: preferences.ValueType = await prefs.get('bookmarklets', '[]');
      if (typeof scriptText !== 'string') {
        throw new Error('书签小程序存储类型异常');
      }
      const scripts: Bookmarklet[] = JSON.parse(scriptText) as Bookmarklet[];
      if (!Array.isArray(scripts)) {
        throw new Error('书签小程序列表格式异常');
      }
      const bookmarklets: Bookmarklet[] = [];
      for (const o of scripts) {
        if (o === null || typeof o !== 'object' || Array.isArray(o) ||
          typeof o.name !== 'string' || typeof o.script !== 'string') {
          throw new Error('书签小程序条目格式异常');
        }
        bookmarklets.push(new Bookmarklet(o.name, o.script));
      }

      // r692子任务C C-H3、C-H4：两个键全部读取成功后统一提交
      this.bookmarks = bookmarks;
      this.bookmarklets = bookmarklets;
      this.prefs = prefs;
      this.loaded = true;
    } catch (e) {
      logInfo(`BookmarkStore 初始化失败，保留原有数据：${e}`);
      return;
    }
    logInfo(`BookmarkStore 初始化完成，书签 ${this.bookmarks.length} 条，小程序 ${this.bookmarklets.length} 个`);
  }

  private async save(): Promise<void> {
    // r692子任务C C-H3、C-H4：任一键读取失败时禁止覆盖存量
    if (!this.loaded || !this.prefs) {
      return;
    }
    await this.prefs.put('bookmarks', JSON.stringify(this.bookmarks));
    await this.prefs.put('bookmarklets', JSON.stringify(this.bookmarklets));
    await this.prefs.flush();
  }

  /** 添加书签（同地址已存在时不重复） */
  async add(title: string, url: string, folder: string = ''): Promise<boolean> {
    // r692子任务C C-H2、C-H3、C-H4：等待初始化成功后再添加
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return false;
    }
    if (this.bookmarks.some((b) => b.url === url)) {
      return false;
    }
    this.bookmarks.unshift(new Bookmark(title, url, folder));
    await this.save();
    return true;
  }

  async update(id: string, title: string, url: string, folder: string): Promise<void> {
    // r692子任务C C-H2、C-H3、C-H4：等待初始化成功后再更新
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    const b: Bookmark | undefined = this.bookmarks.find((x) => x.id === id);
    if (b) {
      b.title = title;
      b.url = url;
      b.folder = folder;
      await this.save();
    }
  }

  async remove(id: string): Promise<void> {
    // r692子任务C C-H2、C-H3、C-H4：等待初始化成功后再删除
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    this.bookmarks = this.bookmarks.filter((b) => b.id !== id);
    await this.save();
  }

  async removeFolder(folder: string): Promise<void> {
    // r692子任务C C-H2、C-H3、C-H4：等待初始化成功后再删除文件夹
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    this.bookmarks = this.bookmarks.filter((b) => b.folder !== folder);
    await this.save();
  }

  async renameFolder(oldName: string, newName: string): Promise<void> {
    // r692子任务C C-H2、C-H3、C-H4：等待初始化成功后再重命名
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    for (const b of this.bookmarks) {
      if (b.folder === oldName) {
        b.folder = newName;
      }
    }
    await this.save();
  }

  getAll(folder: string = ''): Bookmark[] {
    if (folder.length === 0) {
      return this.bookmarks.slice();
    }
    return this.bookmarks.filter((b) => b.folder === folder);
  }

  getFolders(): string[] {
    const set: Set<string> = new Set<string>();
    for (const b of this.bookmarks) {
      if (b.folder.length > 0) {
        set.add(b.folder);
      }
    }
    return Array.from(set).sort();
  }

  /** 导出为浏览器通用书签 HTML */
  exportHtml(): string {
    let html: string = '<!DOCTYPE NETSCAPE-Bookmark-file-1>\n<META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">\n<TITLE>Bookmarks</TITLE>\n<H1>Bookmarks</H1>\n<DL><p>\n';
    for (const b of this.bookmarks) {
      html += `    <DT><A HREF="${BookmarkStore.escapeHtml(b.url)}">${BookmarkStore.escapeHtml(b.title)}</A>\n`;
    }
    html += '</DL><p>\n';
    return html;
  }

  /** 593修复第6批C：单次解码常用命名实体及十进制、十六进制数字实体，避免重复解码 */
  private static decodeHtml(text: string): string {
    return text.replace(/&(?:amp|lt|gt|quot|apos|nbsp|#[0-9]+|#[xX][0-9a-fA-F]+);/g,
      (entity: string): string => {
        switch (entity) {
          case '&amp;':
            return '&';
          case '&lt;':
            return '<';
          case '&gt;':
            return '>';
          case '&quot;':
            return '"';
          case '&apos;':
            return "'";
          case '&nbsp;':
            return '\u00A0';
          default:
            break;
        }

        const hex: boolean = entity.charAt(2) === 'x' || entity.charAt(2) === 'X';
        const digits: string = entity.slice(hex ? 3 : 2, -1);
        const code: number = parseInt(digits, hex ? 16 : 10);

        // 593修复第6批C：非法码点保留原实体，避免污染书签内容
        if (code <= 0 || code > 0x10FFFF || (code >= 0xD800 && code <= 0xDFFF)) {
          return entity;
        }
        if (code <= 0xFFFF) {
          return String.fromCharCode(code);
        }

        // 593修复第6批C：补充平面字符使用 UTF-16 代理对还原
        const value: number = code - 0x10000;
        return String.fromCharCode(0xD800 + (value >> 10), 0xDC00 + (value & 0x3FF));
      });
  }

  /** 593修复第6批C：批量导入书签，解码实体、统一去重并仅保存一次 */
  async importHtml(html: string): Promise<number> {
    // r692子任务C C-H2、C-H3、C-H4：等待初始化成功后再导入
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return 0;
    }
    const re: RegExp = /<A\s+HREF="([^"]+)"[^>]*>([^<]*)<\/A>/gi;
    const existing: Set<string> = new Set<string>();
    for (const b of this.bookmarks) {
      existing.add(b.url);
    }

    const imported: Bookmark[] = [];
    let m: RegExpExecArray | null;
    while ((m = re.exec(html)) !== null) {
      const url: string = BookmarkStore.decodeHtml(m[1]);
      if (existing.has(url)) {
        continue;
      }

      const decodedTitle: string = BookmarkStore.decodeHtml(m[2]).trim();
      const title: string = decodedTitle.length > 0 ? decodedTitle : url;
      existing.add(url);
      imported.push(new Bookmark(title, url, ''));
    }

    const count: number = imported.length;
    if (count === 0) {
      return 0;
    }

    // 593修复第6批C：反转后整体拼接，保持与逐条调用 add 的头插顺序一致
    imported.reverse();
    this.bookmarks = imported.concat(this.bookmarks);

    // 593修复第6批C：统一持久化一次；r751：保存失败回滚本次导入再抛出，
    // 避免内存里留着没落盘的书签、重启后又消失
    try {
      await this.save();
    } catch (e) {
      const importedSet: Set<Bookmark> = new Set<Bookmark>(imported);
      this.bookmarks = this.bookmarks.filter((b) => !importedSet.has(b));
      throw e instanceof Error ? e : new Error(`${e}`);
    }
    return count;
  }

  /** 添加书签小程序 */
  async addBookmarklet(name: string, script: string): Promise<void> {
    // r692子任务C C-H2、C-H3、C-H4：等待初始化成功后再添加小程序
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    this.bookmarklets = this.bookmarklets.filter((b) => b.name !== name);
    this.bookmarklets.push(new Bookmarklet(name, script));
    await this.save();
  }

  async removeBookmarklet(name: string): Promise<void> {
    // r692子任务C C-H2、C-H3、C-H4：等待初始化成功后再删除小程序
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    this.bookmarklets = this.bookmarklets.filter((b) => b.name !== name);
    await this.save();
  }

  getBookmarklets(): Bookmarklet[] {
    return this.bookmarklets.slice();
  }

  private static escapeHtml(text: string): string {
    return text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  }
}
