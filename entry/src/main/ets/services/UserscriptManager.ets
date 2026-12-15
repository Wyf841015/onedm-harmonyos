/**
 * 轻量油猴脚本管理（r632）
 * - 独立 relationalStore 库 userscripts.db（平滑建表，不碰 downloads 库与红线文件）。
 * - 支持 Greasy Fork 页面链接（提取 ID 转 /code/script.user.js 拉取）、粘贴源码、导入 .user.js。
 * - 解析 ==UserScript== 头部 @name/@version/@match/@include；启用/禁用/删除。
 * - GM_getValue 同步读内存缓存（init 时全量载入 gm_values），GM_setValue 写缓存+落库。
 * - 强力嗅探模式开关存 preferences（不改 SettingsStore 红线）。
 */
import relationalStore from '@ohos.data.relationalStore';
import preferences from '@ohos.data.preferences';
import { HttpClient } from '../utils/HttpClient';
import { logInfo, logWarn } from '../utils/Logger';

export interface UserscriptInfo {
  id: string;
  name: string;
  version: string;
  matches: string[];
  includes: string[];
  code: string;
  enabled: boolean;
  sourceUrl: string;
  createdAt: number;
  updatedAt: number;
}

interface ParsedHeader {
  name: string;
  version: string;
  matches: string[];
  includes: string[];
}

const DB_NAME: string = 'userscripts.db';
const TABLE_SCRIPT: string = 'userscripts';
const TABLE_GM: string = 'gm_values';
const CREATE_SCRIPT_TABLE: string =
  'CREATE TABLE IF NOT EXISTS userscripts (' +
  'id TEXT PRIMARY KEY, name TEXT, version TEXT, match_json TEXT, include_json TEXT, ' +
  'code TEXT, enabled INTEGER DEFAULT 1, source_url TEXT, created_at INTEGER, updated_at INTEGER)';
const CREATE_GM_TABLE: string =
  'CREATE TABLE IF NOT EXISTS gm_values (' +
  'script_id TEXT, gm_key TEXT, gm_value TEXT, PRIMARY KEY (script_id, gm_key))';

export class UserscriptManager {
  private static instance: UserscriptManager | null = null;
  private rdbStore: relationalStore.RdbStore | null = null;
  private initPromise: Promise<void> | null = null;
  private scripts: UserscriptInfo[] = [];
  /** GM 值缓存：key = scriptId + '\n' + gmKey，value = JSON 编码后的值 */
  private gmCache: Map<string, string> = new Map<string, string>();
  /** 强力嗅探模式：开则主文档一律走 CSP 剥离代发（BrowserLite 读此字段） */
  strongSniff: boolean = false;
  private pref: preferences.Preferences | null = null;

  static getInstance(): UserscriptManager {
    if (!UserscriptManager.instance) {
      UserscriptManager.instance = new UserscriptManager();
    }
    return UserscriptManager.instance;
  }

  /** 初始化（幂等）：建表、载入脚本与 GM 缓存、读强力嗅探开关 */
  init(context: Context): Promise<void> {
    if (this.rdbStore) {
      return Promise.resolve();
    }
    if (this.initPromise) {
      return this.initPromise;
    }
    this.initPromise = this.doInit(context);
    return this.initPromise;
  }

  private async doInit(context: Context): Promise<void> {
    try {
      const config: relationalStore.StoreConfig = {
        name: DB_NAME,
        securityLevel: relationalStore.SecurityLevel.S1
      };
      this.rdbStore = await relationalStore.getRdbStore(context, config);
      await this.rdbStore.executeSql(CREATE_SCRIPT_TABLE);
      await this.rdbStore.executeSql(CREATE_GM_TABLE);
      // 老库平滑补列（列已存在报错忽略）
      const added: string[] = ['version TEXT', 'match_json TEXT', 'include_json TEXT',
        'enabled INTEGER DEFAULT 1', 'source_url TEXT', 'created_at INTEGER', 'updated_at INTEGER'];
      for (const col of added) {
        try {
          await this.rdbStore.executeSql(`ALTER TABLE userscripts ADD COLUMN ${col}`);
        } catch (e) {
          // 列已存在，忽略
        }
      }
      await this.reloadScripts();
      await this.reloadGmCache();
      this.pref = await preferences.getPreferences(context, 'userscript_prefs');
      this.strongSniff = (await this.pref.get('strong_sniff', false)) as boolean;
      logInfo(`油猴脚本管理初始化完成，脚本 ${this.scripts.length} 个，强力嗅探=${this.strongSniff}`);
    } catch (e) {
      logWarn(`油猴脚本管理初始化失败: ${(e as Error).message}`);
      this.initPromise = null;
    }
  }

  async setStrongSniff(on: boolean): Promise<void> {
    this.strongSniff = on;
    try {
      if (this.pref) {
        await this.pref.put('strong_sniff', on);
        await this.pref.flush();
      }
    } catch (e) {
      logWarn(`强力嗅探开关保存失败: ${(e as Error).message}`);
    }
  }

  getAll(): UserscriptInfo[] {
    return this.scripts.slice();
  }

  /** 当前 URL 命中的已启用脚本（主文档拦截判定 + 注入清单共用） */
  matchedScripts(url: string): UserscriptInfo[] {
    const out: UserscriptInfo[] = [];
    for (const s of this.scripts) {
      if (!s.enabled) {
        continue;
      }
      if (UserscriptManager.scriptMatchesUrl(s, url)) {
        out.push(s);
      }
    }
    return out;
  }

  hasMatchedScript(url: string): boolean {
    return this.matchedScripts(url).length > 0;
  }

  private static scriptMatchesUrl(s: UserscriptInfo, url: string): boolean {
    const patterns: string[] = s.matches.concat(s.includes);
    if (patterns.length === 0) {
      return false;
    }
    for (const p of patterns) {
      if (UserscriptManager.patternMatches(p, url)) {
        return true;
      }
    }
    return false;
  }

  /** @match/@include 模式匹配：<all_urls>、scheme://host/path 通配、/正则/、含 * 的 glob */
  static patternMatches(pattern: string, url: string): boolean {
    const p: string = pattern.trim();
    if (p.length === 0) {
      return false;
    }
    if (p === '<all_urls>' || p === '*://*/*' || p === '*') {
      return url.startsWith('http://') || url.startsWith('https://');
    }
    // /正则/ 形式（@include 常见）
    if (p.length > 2 && p.startsWith('/') && p.endsWith('/')) {
      try {
        return new RegExp(p.substring(1, p.length - 1)).test(url);
      } catch (e) {
        return false;
      }
    }
    // scheme://host/path 形式
    const schemeSep: number = p.indexOf('://');
    if (schemeSep > 0) {
      const scheme: string = p.substring(0, schemeSep).toLowerCase();
      const rest: string = p.substring(schemeSep + 3);
      const slash: number = rest.indexOf('/');
      const hostPat: string = (slash >= 0 ? rest.substring(0, slash) : rest).toLowerCase();
      const pathPat: string = slash >= 0 ? rest.substring(slash) : '/*';
      const urlSchemeEnd: number = url.indexOf('://');
      if (urlSchemeEnd <= 0) {
        return false;
      }
      const urlScheme: string = url.substring(0, urlSchemeEnd).toLowerCase();
      if (scheme !== '*' && scheme !== urlScheme) {
        return false;
      }
      const urlRest: string = url.substring(urlSchemeEnd + 3);
      const urlSlash: number = urlRest.indexOf('/');
      let urlHost: string = (urlSlash >= 0 ? urlRest.substring(0, urlSlash) : urlRest).toLowerCase();
      const colon: number = urlHost.indexOf(':');
      if (colon >= 0) {
        urlHost = urlHost.substring(0, colon);
      }
      const urlPath: string = urlSlash >= 0 ? urlRest.substring(urlSlash) : '/';
      if (!UserscriptManager.hostMatches(hostPat, urlHost)) {
        return false;
      }
      return UserscriptManager.globMatches(pathPat, urlPath);
    }
    // 无 scheme 的 glob（如 *example.com/*）
    return UserscriptManager.globMatches(p, url);
  }

  private static hostMatches(hostPat: string, host: string): boolean {
    if (hostPat === '*' || hostPat.length === 0) {
      return true;
    }
    if (hostPat.startsWith('*.')) {
      const suffix: string = hostPat.substring(2);
      return host === suffix || host.endsWith('.' + suffix);
    }
    if (hostPat.includes('*')) {
      return UserscriptManager.globMatches(hostPat, host);
    }
    return hostPat === host;
  }

  private static globMatches(glob: string, text: string): boolean {
    const escaped: string = glob.replace(/[.+?^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*');
    try {
      return new RegExp('^' + escaped + '$').test(text);
    } catch (e) {
      return false;
    }
  }

  /** 解析 ==UserScript== 头部 */
  static parseHeader(code: string): ParsedHeader {
    const header: ParsedHeader = { name: '', version: '', matches: [], includes: [] };
    const start: number = code.indexOf('==UserScript==');
    const end: number = code.indexOf('==/UserScript==');
    const block: string = (start >= 0 && end > start) ? code.substring(start, end) : code.substring(0, 4096);
    const lines: string[] = block.split('\n');
    for (const rawLine of lines) {
      const line: string = rawLine.trim().replace(/^\/\/\s*/, '');
      const m: RegExpExecArray | null = /^@(name|version|match|include)\s+(.+)$/.exec(line);
      if (!m) {
        continue;
      }
      const key: string = m[1];
      const value: string = m[2].trim();
      if (key === 'name' && header.name.length === 0) {
        header.name = value;
      } else if (key === 'version' && header.version.length === 0) {
        header.version = value;
      } else if (key === 'match') {
        header.matches.push(value);
      } else if (key === 'include') {
        header.includes.push(value);
      }
    }
    return header;
  }

  /** Greasy Fork 页面链接 → 源码直链；非 GF 链接原样返回 */
  static greasyForkCodeUrl(url: string): string {
    const m: RegExpExecArray | null =
      /greasyfork\.org\/(?:[a-zA-Z-]+\/)?scripts\/(\d+)/.exec(url);
    if (m) {
      return `https://greasyfork.org/scripts/${m[1]}/code/script.user.js`;
    }
    return url;
  }

  static isGreasyForkPage(url: string): boolean {
    return /greasyfork\.org\/(?:[a-zA-Z-]+\/)?scripts\/\d+/.test(url);
  }

  /** 从链接安装：GF 页面自动转源码直链，其余按直链拉取 */
  async installFromUrl(url: string): Promise<UserscriptInfo> {
    const codeUrl: string = UserscriptManager.greasyForkCodeUrl(url.trim());
    const code: string = await HttpClient.fetchText(codeUrl);
    return this.installFromCode(code, codeUrl);
  }

  /** 从源码安装（粘贴/导入文件共用）：同名脚本覆盖更新 */
  async installFromCode(code: string, sourceUrl: string = ''): Promise<UserscriptInfo> {
    if (!this.rdbStore) {
      throw new Error('油猴脚本管理未初始化');
    }
    const trimmed: string = code.trim();
    if (trimmed.length === 0) {
      throw new Error('脚本源码为空');
    }
    const header: ParsedHeader = UserscriptManager.parseHeader(trimmed);
    const now: number = Date.now();
    const existing: UserscriptInfo | undefined =
      this.scripts.find((s: UserscriptInfo) => header.name.length > 0 && s.name === header.name);
    const info: UserscriptInfo = {
      id: existing ? existing.id : `us_${now}_${Math.floor(Math.random() * 1000000)}`,
      name: header.name.length > 0 ? header.name : '未命名脚本',
      version: header.version,
      matches: header.matches,
      includes: header.includes,
      code: trimmed,
      enabled: existing ? existing.enabled : true,
      sourceUrl: sourceUrl,
      createdAt: existing ? existing.createdAt : now,
      updatedAt: now
    };
    const values: relationalStore.ValuesBucket = {
      id: info.id,
      name: info.name,
      version: info.version,
      match_json: JSON.stringify(info.matches),
      include_json: JSON.stringify(info.includes),
      code: info.code,
      enabled: info.enabled ? 1 : 0,
      source_url: info.sourceUrl,
      created_at: info.createdAt,
      updated_at: info.updatedAt
    };
    if (existing) {
      const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_SCRIPT);
      predicates.equalTo('id', info.id);
      await this.rdbStore.update(values, predicates);
    } else {
      await this.rdbStore.insert(TABLE_SCRIPT, values);
    }
    await this.reloadScripts();
    logInfo(`油猴脚本已安装: ${info.name} v${info.version} match=${info.matches.length} include=${info.includes.length}`);
    return info;
  }

  async setEnabled(id: string, enabled: boolean): Promise<void> {
    if (!this.rdbStore) {
      return;
    }
    const values: relationalStore.ValuesBucket = { enabled: enabled ? 1 : 0, updated_at: Date.now() };
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_SCRIPT);
    predicates.equalTo('id', id);
    await this.rdbStore.update(values, predicates);
    await this.reloadScripts();
  }

  async remove(id: string): Promise<void> {
    if (!this.rdbStore) {
      return;
    }
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_SCRIPT);
    predicates.equalTo('id', id);
    await this.rdbStore.delete(predicates);
    const gmPredicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_GM);
    gmPredicates.equalTo('script_id', id);
    await this.rdbStore.delete(gmPredicates);
    const prefix: string = id + '\n';
    const stale: string[] = [];
    this.gmCache.forEach((_v: string, k: string) => {
      if (k.startsWith(prefix)) {
        stale.push(k);
      }
    });
    for (const k of stale) {
      this.gmCache.delete(k);
    }
    await this.reloadScripts();
  }

  /** GM_getValue 同步读缓存，返回 JSON 编码值；无值返回空串 */
  gmGetValueJson(scriptId: string, key: string): string {
    return this.gmCache.get(scriptId + '\n' + key) ?? '';
  }

  /** GM_setValue：写缓存后异步落库 */
  gmSetValueJson(scriptId: string, key: string, valueJson: string): void {
    this.gmCache.set(scriptId + '\n' + key, valueJson);
    const store: relationalStore.RdbStore | null = this.rdbStore;
    if (!store) {
      return;
    }
    const values: relationalStore.ValuesBucket = {
      script_id: scriptId,
      gm_key: key,
      gm_value: valueJson
    };
    store.insert(TABLE_GM, values, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE)
      .catch((e: Error) => {
        logWarn(`GM_setValue 落库失败: ${e.message}`);
      });
  }

  private async reloadScripts(): Promise<void> {
    if (!this.rdbStore) {
      return;
    }
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_SCRIPT);
    const rs: relationalStore.ResultSet = await this.rdbStore.query(predicates,
      ['id', 'name', 'version', 'match_json', 'include_json', 'code', 'enabled',
        'source_url', 'created_at', 'updated_at']);
    const list: UserscriptInfo[] = [];
    while (rs.goToNextRow()) {
      list.push({
        id: rs.getString(rs.getColumnIndex('id')),
        name: rs.getString(rs.getColumnIndex('name')),
        version: rs.getString(rs.getColumnIndex('version')),
        matches: UserscriptManager.parseStringArray(rs.getString(rs.getColumnIndex('match_json'))),
        includes: UserscriptManager.parseStringArray(rs.getString(rs.getColumnIndex('include_json'))),
        code: rs.getString(rs.getColumnIndex('code')),
        enabled: rs.getLong(rs.getColumnIndex('enabled')) !== 0,
        sourceUrl: rs.getString(rs.getColumnIndex('source_url')),
        createdAt: rs.getLong(rs.getColumnIndex('created_at')),
        updatedAt: rs.getLong(rs.getColumnIndex('updated_at'))
      });
    }
    rs.close();
    list.sort((a: UserscriptInfo, b: UserscriptInfo) => a.createdAt - b.createdAt);
    this.scripts = list;
  }

  private async reloadGmCache(): Promise<void> {
    if (!this.rdbStore) {
      return;
    }
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_GM);
    const rs: relationalStore.ResultSet = await this.rdbStore.query(predicates,
      ['script_id', 'gm_key', 'gm_value']);
    this.gmCache.clear();
    while (rs.goToNextRow()) {
      const sid: string = rs.getString(rs.getColumnIndex('script_id'));
      const key: string = rs.getString(rs.getColumnIndex('gm_key'));
      const value: string = rs.getString(rs.getColumnIndex('gm_value'));
      this.gmCache.set(sid + '\n' + key, value);
    }
    rs.close();
  }

  private static parseStringArray(json: string): string[] {
    if (!json || json.length === 0) {
      return [];
    }
    try {
      const parsed: string[] = JSON.parse(json) as string[];
      return Array.isArray(parsed) ? parsed : [];
    } catch (e) {
      return [];
    }
  }
}
