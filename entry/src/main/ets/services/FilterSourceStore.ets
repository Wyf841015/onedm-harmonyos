/**
 * 拦截规则源与 Hosts 管理（原创实现）
 * 对应原 1DM 的 AdblockerSourceManagementActivity / ManualFilterSourceActivity /
 * HostsManagement / HostsSourceManagement / HostsWhitelistManagement：
 * - 规则源订阅：填一个过滤规则列表地址（如 EasyList/AdGuard 的域名规则），定期拉取更新，
 *   规则里的域名加进拦截库。
 * - Hosts 管理：用户自己维护一份 hosts 拦截清单（域名 → 拦截），另有白名单。
 * 规则格式：支持常见的“||域名^”（AdBlock 风格）和纯域名每行一条。
 */
import preferences from '@ohos.data.preferences';
import http from '@ohos.net.http';
import taskpool from '@ohos.taskpool';
import { AdBlocker } from './AdBlocker';
import { parseNetworkFilter, extractCosmeticSelectors } from './FilterEngine';
import {
  ParsedFilterSource, FilterSourceParseResult
} from './FilterSourceCodec';
import { parseFilterSourcesTask } from './FilterSourceWorker';
import { yieldToFrame } from '../utils/YieldFrame';
import { logInfo, logWarn } from '../utils/Logger';
import { UiActivity } from '../utils/UiActivity';

const PREFS_NAME = 'onedm_lite_filter_sources';

/** 一个规则源订阅 */
export class FilterSource {
  url: string = '';
  /** 显示名（不填就用地址） */
  name: string = '';
  /** 是否启用；禁用的源不参与拦截 */
  enabled: boolean = true;
  /** 上次更新时间（毫秒时间戳） */
  lastUpdated: number = 0;
  /** 本源提供的规则数 */
  ruleCount: number = 0;
  /** 本源拉下来的域名 */
  domains: string[] = [];
  /** r197：本源提供的网络过滤规则原文（解析后进 FilterEngine，持久化） */
  rules: string[] = [];
  /** r197：本源提供的化妆品 ## 选择器（进 M-06 化妆品过滤器） */
  cosmetic: string[] = [];

  constructor(url: string, name: string = '') {
    this.url = url;
    this.name = name.length > 0 ? name : url;
  }
}

/** 内置种子规则源（对应原 1DM 建库时预置的订阅源） */
const SEED_FILTER_SOURCES: FilterSource[] = [
  new FilterSource('https://easylist.to/easylist/easylist.txt', 'EasyList'),
  new FilterSource('https://easylist.to/easylist/easyprivacy.txt', 'EasyPrivacy'),
  new FilterSource('https://filters.adtidy.org/windows/filters/2.txt', 'AdGuard Base'),
  new FilterSource('https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/filters/filters.txt', 'uBlock filters'),
  new FilterSource('https://secure.fanboy.co.nz/fanboy-annoyance.txt', "Fanboy's Annoyance")
];

export class FilterSourceStore {
  private static instance: FilterSourceStore | null = null;
  private prefs: preferences.Preferences | null = null;
  // r692子任务C C-H13：共享初始化任务，全部加载成功后才允许写入。
  private initPromise: Promise<void> | null = null;
  private loaded: boolean = false;
  // r751：懒加载——启动期只登记 context，空闲 30 秒或首次真正需要
  // 规则时才读盘解析（启动期拦截只用内置规则），避免大订阅 JSON
  // 解析拖慢冷启动
  private context: Context | null = null;
  private idleTimer: number = -1;
  /** 空闲加载到点时在后台：挂起标记，回前台由 resumeIdleLoad 重新排程 */
  private idlePendingBackground: boolean = false;
  private sources: FilterSource[] = [];
  /** r942：TaskPool 解析失败标记——本次会话订阅源不可用（只用内置/
   * 手动/hosts），save 时绝不写 sources 键覆盖盘上存量 */
  private sourcesParseFailed: boolean = false;
  /** r942：化妆品选择器缓存（上限 500），源变更时失效，免每页全表扫 */
  private cosmeticCache: string[] | null = null;
  /** r751：domains 可由 rules 派生的源 url 集，落盘时省存 domains */
  private slimUrls: Set<string> = new Set<string>();
  /** 用户自维护的 hosts 拦截域名 */
  private hostsBlocked: Set<string> = new Set<string>();
  /** 手写过滤规则（对应原 1DM 的手动规则源 MFSU）：域名或 ||域名^ 格式 */
  private manualRules: Set<string> = new Set<string>();

  static getInstance(): FilterSourceStore {
    if (!FilterSourceStore.instance) {
      FilterSourceStore.instance = new FilterSourceStore();
    }
    return FilterSourceStore.instance;
  }

  /** 立即加载（登记 context 后马上读盘解析） */
  async init(context: Context): Promise<void> {
    this.context = context;
    await this.ensureLoaded('init');
  }

  /** r751：只登记 context 并排空闲 30 秒后台加载，启动期不读盘。
   * Batch 优化第一轮：到点时用户正在滑动就延后 5 秒重试（最多
   * 12 次约 60 秒，之后照常加载防无限推迟）——Batch 0 实测空闲
   * 加载与滑文件列表重合出 566ms severe 掉帧。首次拦截/进规则
   * 页走 ensureLoaded 立即加载，不受避让影响，过滤语义不变。 */
  registerContext(context: Context): void {
    this.context = context;
    if (this.loaded || this.initPromise || this.idleTimer >= 0) {
      return;
    }
    // r890：不再开机 30 秒空闲解析 12.5MB 规则源（停首页白烧发烫）；
    // 首次拦截/进规则页 ensureLoaded 按需加载，语义不变
    logInfo('[启动耗时] FilterSource 懒加载待首次拦截（启动期只用内置91条）');
  }

  private armIdleLoad(delayMs: number, deferCount: number): void {
    this.idleTimer = setTimeout(() => {
      this.idleTimer = -1;
      if (this.loaded || this.initPromise) {
        return;
      }
      if (!UiActivity.isForeground()) {
        this.idlePendingBackground = true;
        logInfo('[启动耗时] FilterSource 空闲加载在后台挂起，回前台再加载');
        return;
      }
      if (deferCount < 12 && UiActivity.isInteracting()) {
        logInfo(`[启动耗时] FilterSource 空闲加载避让滑动，延后5秒（第${deferCount + 1}次）`);
        this.armIdleLoad(5000, deferCount + 1);
        return;
      }
      this.ensureLoaded('idle').catch(() => {
        // 加载失败已在 load 内记日志，空闲触发不向上抛
      });
    }, delayMs);
  }

  /** 回前台恢复后台挂起的空闲加载（与 AdBlocker 缓存错峰：本源延后 4 秒） */
  resumeIdleLoad(): void {
    if (!this.idlePendingBackground || this.loaded || this.initPromise ||
      this.idleTimer >= 0) {
      return;
    }
    this.idlePendingBackground = false;
    logInfo('[启动耗时] FilterSource 回前台，空闲加载重新排程4秒');
    this.armIdleLoad(4000, 0);
  }

  /** r942：是否已加载完成（拦截热路径短路用，免每请求调 ensureLoaded） */
  isLoaded(): boolean {
    return this.loaded;
  }

  /** r751：确保已加载（并发共用同一任务；无 context 时直接返回）。
   * r942：已 loaded 首行短路（原有口径保留）。 */
  ensureLoaded(reason: string): Promise<void> {
    if (this.loaded) {
      return Promise.resolve();
    }
    this.idlePendingBackground = false;
    if (this.idleTimer >= 0) {
      clearTimeout(this.idleTimer);
      this.idleTimer = -1;
    }
    if (this.initPromise) {
      return this.initPromise;
    }
    const context: Context | null = this.context;
    if (!context) {
      return Promise.resolve();
    }
    logInfo(`[启动耗时] FilterSource 触发后台加载 reason=${reason}`);
    this.initPromise = this.load(context);
    const task: Promise<void> = this.initPromise;
    task.then(() => {
      if (this.initPromise === task) {
        this.initPromise = null;
      }
    }).catch(() => {
      if (this.initPromise === task) {
        this.initPromise = null;
      }
    });
    return task;
  }

  // r692子任务C C-H14、C-H15、C-H16：字符串数组逐项校验，不丢弃异常元素。
  private static checkStrings(values: Array<string | null>): string[] {
    if (!Array.isArray(values)) {
      throw new Error('规则或域名列表不是数组');
    }
    for (const value of values) {
      if (typeof value !== 'string') {
        throw new Error('规则或域名列表元素不是字符串');
      }
    }
    return values as string[];
  }


  /** r869：整串分片拆回数组——192KB 块原生 split（JS 逐行 indexOf 太慢），
   * 块间等下一帧（setTimeout(0) 连环切片饿死帧回调出 666ms 大帧）。 */
  private static async splitJoinedChunked(text: string): Promise<string[]> {
    let out: string[] = [];
    if (text.length === 0) {
      return out;
    }
    let start: number = 0;
    while (start < text.length) {
      let end: number = Math.min(start + 192 * 1024, text.length);
      if (end < text.length) {
        const nl: number = text.lastIndexOf('\n', end);
        if (nl > start) {
          end = nl;
        }
      }
      const part: string[] = text.substring(start, end).split('\n');
      // r942：concat 每片整表拷贝（20 万条时 O(n²)），改逐项 push
      for (const item of part) {
        out.push(item);
      }
      start = end < text.length ? end + 1 : end;
      if (start < text.length) {
        await yieldToFrame();
      }
    }
    return out;
  }

  // r751：四键并行读，sources 大文本交 TaskPool worker 解析（异常
  // 回落主线程同口径解析）；全部校验成功后再补种和提交
  private async load(context: Context): Promise<void> {
    const startedAt: number = Date.now();
    try {
      const prefs: preferences.Preferences = await preferences.getPreferences(context, PREFS_NAME);
      const values: preferences.ValueType[] = await Promise.all([
        prefs.get('seeded', false),
        prefs.get('sources', '__missing__'),
        prefs.get('manual_rules', '[]'),
        prefs.get('hosts_blocked', '[]')
      ]);
      const seeded: preferences.ValueType = values[0];
      const sourceText: preferences.ValueType = values[1];
      const manualText: preferences.ValueType = values[2];
      const hostsText: preferences.ValueType = values[3];
      logInfo(`[启动耗时] FilterSource prefs读完 elapsedMs=${Date.now() - startedAt}` +
        ` sourcesBytes=${typeof sourceText === 'string' ? sourceText.length : 0}`);
      if (typeof seeded !== 'boolean' || typeof sourceText !== 'string' ||
        typeof manualText !== 'string' || typeof hostsText !== 'string') {
        throw new Error('规则源存储键类型异常');
      }
      const sourcesMissing: boolean = sourceText === '__missing__' && !(await prefs.has('sources'));
      let sources: FilterSource[] = [];
      if (!sourcesMissing) {
        let parsed: FilterSourceParseResult | null = null;
        try {
          const res: object = await taskpool.execute(
            new taskpool.Task(parseFilterSourcesTask, sourceText as string));
          parsed = res as FilterSourceParseResult;
        } catch (e) {
          // r942：TaskPool 失败绝不回落主线程同步解析（存量 sources
          // 可达 12.5MB，主线程整表 JSON.parse+校验就是 APP_FREEZE）。
          // 本次会话订阅源按空处理，只用内置/手动/hosts；盘上存量
          // 不动（save 跳过 sources 键），下次启动再试 worker。
          logWarn(`[r942] FilterSource worker 解析异常，不回落主线程` +
            `（sourcesBytes=${(sourceText as string).length}），` +
            `本次只用内置/手动/hosts: ${(e as Error).message}`);
          this.sourcesParseFailed = true;
        }
        if (parsed !== null && !parsed.ok) {
          throw new Error(parsed.err);
        }
        if (parsed !== null) {
        // Batch 优化第一轮：worker 结果回传（20 万条规则字符串跨线程
        // 反序列化）刚占完主线程，先让出一帧再做映射/提交/引擎重建，
        // 避免几段同步活连成一帧长卡。
        // r865：映射+domains 派生分片进行，每片后让出一帧（16ms），
        // 不再整段同步占主线程；worker 已省回传可派生 domains。
        this.slimUrls = new Set<string>(
          parsed.sources.filter((x) => x.domainsDerivable).map((x) => x.url));
        sources = [];
        for (const x of parsed.sources) {
          const f: FilterSource = new FilterSource(x.url, x.name);
          f.enabled = x.enabled;
          f.lastUpdated = x.lastUpdated;
          f.ruleCount = x.ruleCount;
          f.rules = await FilterSourceStore.splitJoinedChunked(x.rulesText);
          f.cosmetic = await FilterSourceStore.splitJoinedChunked(x.cosmeticText);
          // r942：domains 可由 rules 派生的源不物化 domains 数组
          // （数万条字符串白占内存+拆分耗时；enabledDomains 需要时
          // 现场从 rules 派生，save 本就省存）。不可派生的照常拆。
          f.domains = x.domainsDerivable ? [] :
            await FilterSourceStore.splitJoinedChunked(x.domainsText);
          sources.push(f);
        }
        }
      }
      const manualRules: Set<string> = new Set<string>(
        FilterSourceStore.checkStrings(JSON.parse(manualText as string) as Array<string | null>));
      const hostsBlocked: Set<string> = new Set<string>(
        FilterSourceStore.checkStrings(JSON.parse(hostsText as string) as Array<string | null>));
      // r942：解析失败会话不补种写盘（会覆盖盘上存量 sources）
      if ((!seeded || sourcesMissing) && sources.length === 0 && !this.sourcesParseFailed) {
        // 首次使用：写入内置种子源（只记订阅，不立即拉取，点“更新全部规则源”时拉）。
        // 593修复第3批C：sources 与 seeded 必须同批落盘——旧口径只写
        // seeded，重启后预置源全丢且不再初始化；sources 键缺失的存量
        // （旧版已中招）同样在此补种，用户主动删空（键为 '[]'）不重种。
        sources = SEED_FILTER_SOURCES.map((x: FilterSource): FilterSource => new FilterSource(x.url, x.name));
        await prefs.put('sources', JSON.stringify(sources));
        await prefs.put('seeded', true);
        await prefs.flush();
      }
      // r692子任务C C-H14、C-H15、C-H16：补种落盘成功后一次性提交，失败保留原状态。
      this.sources = sources;
      this.cosmeticCache = null;
      this.manualRules = manualRules;
      this.hostsBlocked = hostsBlocked;
      this.prefs = prefs;
      // r197：持久化的规则进过滤引擎（AdBlocker.init 未必已跑，rebuildEngine 是幂等的、会取当前状态）
      AdBlocker.getInstance().rebuildEngine();
      this.loaded = true;
      logInfo(`[启动耗时] FilterSource 解析完成 elapsedMs=${Date.now() - startedAt}`);
      logInfo(`FilterSourceStore 初始化完成，规则源 ${this.sources.length} 个，手动规则 ${this.manualRules.size} 条，hosts ${this.hostsBlocked.size} 条`);
    } catch (e) {
      logWarn(`FilterSourceStore 初始化失败: ${(e as Error).message}`);
    }
  }

  private async save(): Promise<void> {
    // r692子任务C C-H14、C-H15、C-H16：加载未成功时禁止覆盖任何存量键。
    if (!this.loaded || !this.prefs) {
      return;
    }
    // r751：slim 源省存 domains（可由 rules 派生，加载时 Codec 补回），
    // 大订阅落盘体积与下次解析量都小一截；domainsDerivable 一并写明
    const slim: ParsedFilterSource[] = this.sources.map((x: FilterSource): ParsedFilterSource => {
      const o: ParsedFilterSource = new ParsedFilterSource();
      o.url = x.url;
      o.name = x.name;
      o.enabled = x.enabled;
      o.lastUpdated = x.lastUpdated;
      o.ruleCount = x.ruleCount;
      o.domains = this.slimUrls.has(x.url) ? [] : x.domains;
      o.domainsDerivable = this.slimUrls.has(x.url);
      o.rules = x.rules;
      o.cosmetic = x.cosmetic;
      return o;
    });
    this.cosmeticCache = null;
    if (!this.sourcesParseFailed) {
      await this.prefs.put('sources', JSON.stringify(slim));
    } else {
      // r942：worker 解析失败会话，sources 键保持盘上原样
      logWarn('[r942] FilterSource save 跳过 sources 键（解析失败会话，保护存量）');
    }
    await this.prefs.put('manual_rules', JSON.stringify(Array.from(this.manualRules)));
    await this.prefs.put('hosts_blocked', JSON.stringify(Array.from(this.hostsBlocked)));
    await this.prefs.flush();
  }

  /** 全部已启用源的域名并集（每次查拦截时现算） */
  private enabledDomains(): Set<string> {
    const out: Set<string> = new Set<string>();
    for (const s of this.sources) {
      if (!s.enabled) {
        continue;
      }
      if (s.domains.length > 0) {
        for (const d of s.domains) {
          out.add(d);
        }
      } else {
        // r942：domains 未物化（可派生源）时现场从 rules 派生，
        // 只在真有人查时才付这笔钱，加载期不物化
        for (const r of s.rules) {
          const d: string = FilterSourceStore.ruleToDomain(r);
          if (d.length > 0) {
            out.add(d.toLowerCase());
          }
        }
      }
    }
    return out;
  }

  /** 启用/禁用一个规则源 */
  async setSourceEnabled(url: string, enabled: boolean): Promise<void> {
    // r692子任务C C-H13、C-H14：等待初始化，加载失败不修改规则源。
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    const s: FilterSource | undefined = this.sources.find((x) => x.url === url);
    if (s) {
      s.enabled = enabled;
      await this.save();
      AdBlocker.getInstance().rebuildEngine();
    }
  }

  /** 添加一个规则源并立即拉取 */
  async addSource(url: string): Promise<number> {
    // r692子任务C C-H13、C-H14：等待初始化，加载失败不添加或拉取规则源。
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return 0;
    }
    const clean: string = url.trim();
    if (clean.length === 0 || this.sources.some((s) => s.url === clean)) {
      return 0;
    }
    const source: FilterSource = new FilterSource(clean);
    this.sources.push(source);
    const count: number = await this.updateSource(source);
    await this.save();
    AdBlocker.getInstance().rebuildEngine();
    return count;
  }

  async removeSource(url: string): Promise<void> {
    // r692子任务C C-H13、C-H14：等待初始化，加载失败不删除规则源。
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    this.sources = this.sources.filter((s) => s.url !== url);
    await this.save();
    AdBlocker.getInstance().rebuildEngine();
  }

  getSources(): FilterSource[] {
    return this.sources.slice();
  }

  /** 更新全部规则源，返回新增的规则域名数 */
  async updateAllSources(): Promise<number> {
    // r692子任务C C-H13、C-H14：等待初始化，加载失败不更新规则源。
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return 0;
    }
    let total = 0;
    for (const source of this.sources) {
      total += await this.updateSource(source);
    }
    await this.save();
    AdBlocker.getInstance().rebuildEngine();
    return total;
  }

  /** 拉取一个规则源，解析域名并入拦截库 */
  private async updateSource(source: FilterSource): Promise<number> {
    const request: http.HttpRequest = http.createHttp();
    try {
      const response: http.HttpResponse = await request.request(source.url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 15000,
        readTimeout: 30000
      });
      if (response.responseCode !== 200) {
        throw new Error(`HTTP ${response.responseCode}`);
      }
      const text: string = response.result as string;
      const domains: string[] = FilterSourceStore.parseRules(text);
      // r197：同时解析完整网络规则与化妆品选择器，进过滤引擎
      const rules: string[] = [];
      for (const raw of text.split('\n')) {
        if (parseNetworkFilter(raw)) {
          rules.push(raw.trim());
        }
      }
      const cosmetic: string[] = extractCosmeticSelectors(text);
      // r751：更新结果全空（源站返回空/错误页）且原有规则非空时保留
      // 原有规则，不把好规则冲掉；新源本来就空则照常写入
      if (domains.length === 0 && rules.length === 0 && cosmetic.length === 0 &&
        (source.domains.length > 0 || source.rules.length > 0 || source.cosmetic.length > 0)) {
        logWarn(`规则源更新结果全空，保留原有规则: ${source.url}`);
        return 0;
      }
      source.domains = domains;
      source.rules = rules;
      source.cosmetic = cosmetic;
      source.lastUpdated = Date.now();
      source.ruleCount = domains.length;
      logInfo(`规则源更新完成: ${source.url}，${domains.length} 条规则`);
      return domains.length;
    } catch (e) {
      logWarn(`规则源更新失败 ${source.url}: ${(e as Error).message}`);
      return 0;
    } finally {
      request.destroy();
    }
  }

  /** 某域名是否被规则源、手动规则或 hosts 拦截 */
  isBlockedBySourceOrHosts(host: string): boolean {
    const h: string = host.toLowerCase();
    if (this.hostsBlocked.has(h)) {
      return true;
    }
    const domains: Set<string> = this.enabledDomains();
    if (domains.has(h)) {
      return true;
    }
    for (const rule of this.manualRules) {
      const d: string = FilterSourceStore.ruleToDomain(rule);
      if (d.length > 0 && (h === d || h.endsWith(`.${d}`))) {
        return true;
      }
    }
    // 子域名继承：ads.example.com 命中 example.com 的规则
    const parts: string[] = h.split('.');
    for (let i = 1; i < parts.length - 1; i++) {
      const parent: string = parts.slice(i).join('.');
      if (domains.has(parent) || this.hostsBlocked.has(parent)) {
        return true;
      }
    }
    return false;
  }

  /** r197：全部已启用源的网络规则原文（去重），供 AdBlocker 重建过滤引擎 */
  getEnabledRules(): string[] {
    const out: string[] = [];
    const seen: Set<string> = new Set<string>();
    for (const s of this.sources) {
      if (!s.enabled) {
        continue;
      }
      for (const r of s.rules) {
        if (!seen.has(r)) {
          seen.add(r);
          out.push(r);
        }
      }
    }
    return out;
  }

  /** r751：全部已启用源的规则数组（不去重、不拍平，供引擎按源增量重建） */
  getEnabledRuleArrays(): string[][] {
    const out: string[][] = [];
    for (const s of this.sources) {
      if (s.enabled && s.rules.length > 0) {
        out.push(s.rules);
      }
    }
    return out;
  }

  /** r197：全部已启用源的化妆品 ## 选择器（去重）。
   * r942：上限 5000→500（5000 条选择器的 <style> 让每页样式重算
   * 爆炸，是 APP_FREEZE 大头）；结果缓存，源变更（load/save）失效，
   * 每页注入不再全表扫描去重。 */
  getEnabledCosmeticSelectors(): string[] {
    if (this.cosmeticCache !== null) {
      return this.cosmeticCache.slice();
    }
    const out: string[] = [];
    const seen: Set<string> = new Set<string>();
    for (const s of this.sources) {
      if (!s.enabled) {
        continue;
      }
      for (const sel of s.cosmetic) {
        if (!seen.has(sel)) {
          seen.add(sel);
          out.push(sel);
          if (out.length >= 500) {
            this.cosmeticCache = out;
            return out.slice();
          }
        }
      }
    }
    this.cosmeticCache = out;
    return out.slice();
  }

  /** r197：某域名是否被 hosts 拦截（只查 hosts，不查规则源域名——规则源走过滤引擎） */
  isHostBlocked(host: string): boolean {
    const h: string = host.toLowerCase();
    if (this.hostsBlocked.has(h)) {
      return true;
    }
    const parts: string[] = h.split('.');
    for (let i = 1; i < parts.length - 1; i++) {
      if (this.hostsBlocked.has(parts.slice(i).join('.'))) {
        return true;
      }
    }
    return false;
  }

  /** 手写过滤规则：增删查（一条规则就是一个域名或 ||域名^） */
  getManualRules(): string[] {
    return Array.from(this.manualRules).sort();
  }

  async addManualRule(rule: string): Promise<boolean> {
    // r692子任务C C-H13、C-H15：等待初始化，加载失败不添加手动规则。
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return false;
    }
    const r: string = rule.trim().toLowerCase();
    if (r.length === 0 || this.manualRules.has(r)) {
      return false;
    }
    if (FilterSourceStore.ruleToDomain(r).length === 0) {
      return false;
    }
    this.manualRules.add(r);
    await this.save();
    AdBlocker.getInstance().rebuildEngine();
    return true;
  }

  async removeManualRule(rule: string): Promise<void> {
    // r692子任务C C-H13、C-H15：等待初始化，加载失败不删除手动规则。
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    this.manualRules.delete(rule);
    await this.save();
    AdBlocker.getInstance().rebuildEngine();
  }

  // 593修复第9批：批量同步删除手动规则，仅在实际删除后统一落盘并重建一次引擎。
  async removeManualRules(rules: string[]): Promise<void> {
    // r692子任务C C-H13、C-H15：等待初始化，加载失败不批量删除手动规则。
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    let changed: boolean = false;
    for (let i: number = 0; i < rules.length; i++) {
      if (this.manualRules.delete(rules[i])) {
        changed = true;
      }
    }
    if (!changed) {
      return;
    }
    await this.save();
    AdBlocker.getInstance().rebuildEngine();
  }

  async clearManualRules(): Promise<void> {
    // r692子任务C C-H13、C-H15：等待初始化，加载失败不清空手动规则。
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    this.manualRules.clear();
    await this.save();
    AdBlocker.getInstance().rebuildEngine();
  }

  /** 一条手动规则转成域名（||example.com^ → example.com） */
  private static ruleToDomain(rule: string): string {
    const r: string = rule.trim();
    if (r.startsWith('||')) {
      const rest: string = r.substring(2);
      const end: number = rest.search(/[\^\/\$]/);
      return end >= 0 ? rest.substring(0, end) : rest;
    }
    if (/^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$/.test(r)) {
      return r;
    }
    return '';
  }

  /** Hosts 拦截：添加/删除一个域名 */
  async addHostsDomain(domain: string): Promise<void> {
    // r692子任务C C-H13、C-H16：等待初始化，加载失败不添加 Hosts 域名。
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    const d: string = domain.trim().toLowerCase();
    if (d.length === 0) {
      return;
    }
    this.hostsBlocked.add(d);
    await this.save();
  }

  async removeHostsDomain(domain: string): Promise<void> {
    // r692子任务C C-H13、C-H16：等待初始化，加载失败不删除 Hosts 域名。
    if (!this.loaded && this.initPromise) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    this.hostsBlocked.delete(domain);
    await this.save();
  }

  getHostsDomains(): string[] {
    return Array.from(this.hostsBlocked).sort();
  }

  /** 解析规则文本：支持“||域名^”和纯域名每行一条，返回域名列表 */
  private static parseRules(text: string): string[] {
    // 593修复第3批C：Set 去重（旧口径 indexOf 逐条查，数万条规则 O(n²)
    // 同步阻塞主线程）
    const seen: Set<string> = new Set<string>();
    const domains: string[] = [];
    const lines: string[] = text.split('\n');
    for (const raw of lines) {
      const line: string = raw.trim();
      if (line.length === 0 || line.startsWith('!') || line.startsWith('#') || line.startsWith('[')) {
        continue;
      }
      let domain: string = '';
      if (line.startsWith('||')) {
        // AdBlock 风格：||example.com^
        const rest: string = line.substring(2);
        const end: number = rest.search(/[\^\/\$]/);
        domain = end >= 0 ? rest.substring(0, end) : rest;
      } else if (/^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$/.test(line)) {
        domain = line;
      } else if (line.startsWith('0.0.0.0 ') || line.startsWith('127.0.0.1 ')) {
        // hosts 风格：0.0.0.0 example.com
        const parts: string[] = line.split(/\s+/);
        if (parts.length >= 2) {
          domain = parts[1];
        }
      }
      domain = domain.toLowerCase().trim();
      if (domain.length > 0 && !domain.includes('*') && !seen.has(domain)) {
        seen.add(domain);
        domains.push(domain);
      }
    }
    return domains;
  }
}
