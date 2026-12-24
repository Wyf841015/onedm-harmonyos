/**
 * uBlock / Adblock Plus 风格网络过滤引擎（原创实现）
 * 对应原 1DM 的广告拦截引擎（C0585Ok + C1440iJ + 订阅源 + assets/adblocker/ 重定向资源）：
 * 原版是完整规则引擎——通配符/锚点/分隔符/正则、@@ 例外、$domain/$third-party/资源类型、
 * $redirect（返回中性化资源防页面报错）、## 化妆品过滤。移植版之前只有域名级拦截
 * （parseRules 只抽 ||域名^/纯域名/hosts），EasyList 里大量带路径、带 $ 选项的规则
 * 全被丢掉。本文件实现网络过滤部分；化妆品 ## 规则由 FilterSourceStore 解析后
 * 交给化妆品过滤器（M-06），$redirect 资源见 RedirectResources。
 *
 * 匹配性能：||域名^ 规则按域名建索引（查 host 及各级父域），其余规则用“必含子串”
 * 预筛（先看 URL 里有没有规则里最长的一段字面量，没有直接跳过，不跑正则）；
 * 大量 ||域名^ 规则（无通配符/分隔符）不用正则，用 host + 路径前缀直接比。
 */
import util from '@ohos.util';

/** 资源类型（ABP/uBlock 的 $ 选项名） */
export type ResourceType = 'script' | 'image' | 'stylesheet' | 'xmlhttprequest' | 'subdocument' |
  'object' | 'media' | 'font' | 'other' | 'document' | 'popup' | 'websocket';

const ALL_TYPES: ResourceType[] = ['script', 'image', 'stylesheet', 'xmlhttprequest', 'subdocument',
  'object', 'media', 'font', 'other', 'document', 'popup', 'websocket'];

/** 一条解析后的网络过滤规则 */
export interface NetworkFilter {
  raw: string;
  isException: boolean;
  /** 模式原文（去掉 @@ 与 $ 选项后），小写（正则除外） */
  pattern: string;
  /** 是否 /正则/ 规则 */
  isRegex: boolean;
  /** 编译后的正则（简单域名规则为 null，走 host + 路径前缀比；快照恢复时懒编译） */
  regex: RegExp | null;
  /** 正则源码（regex 的可序列化形，编译缓存快照用） */
  regexSource: string;
  /** 简单域名规则：||域名^ 或 ||域名/路径，无通配符/分隔符/锚点 */
  simpleDomain: string;
  /** 简单域名规则的路径前缀（'' 表示只拦域名本身） */
  simplePath: string;
  /** 域名锚点 || 的域名（索引用），无锚点为空 */
  anchorDomain: string;
  /** 必含子串（通用规则预筛用，最长一段字面量，'' 表示无） */
  mustContain: string;
  /** $domain= 允许的页面域名（空 = 不限） */
  domains: string[];
  /** $domain=~ 排除的页面域名 */
  notDomains: string[];
  /** $third-party：true 只第三方，false 只第一方，null 不限 */
  thirdParty: boolean | null;
  /** 允许的资源类型（空 = 不限） */
  types: string[];
  /** 排除的资源类型（$~script 等） */
  notTypes: string[];
  /** $redirect= 资源名（'' = 无） */
  redirect: string;
  /** $document（导航） */
  isDocument: boolean;
  /** $popup */
  isPopup: boolean;
}

/** 匹配结果 */
export interface FilterMatch {
  /** 'block' 拦掉，'redirect' 返回中性化资源，'allow' 例外放行 */
  action: 'block' | 'redirect' | 'allow';
  redirect: string;
}

const SEPARATOR_CLASS = '[^a-zA-Z0-9_\\-.%]';

/** 把 ABP 模式转成正则源码（不含 ^$ 锚点，由调用方按锚点包） */
function patternToRegexSource(pattern: string): string {
  let out: string = '';
  for (let i = 0; i < pattern.length; i++) {
    const ch: string = pattern.charAt(i);
    if (ch === '*') {
      out += '.*';
    } else if (ch === '^') {
      out += `(?:${SEPARATOR_CLASS}|$)`;
    } else if ('.+?()|[]{} \\'.includes(ch)) {
      out += '\\' + ch;
    } else {
      out += ch;
    }
  }
  return out;
}

/** 从模式里抽最长一段字面量（不含 * ^ | 等），供通用规则预筛 */
function longestLiteral(pattern: string): string {
  let best: string = '';
  let cur: string = '';
  for (let i = 0; i < pattern.length; i++) {
    const ch: string = pattern.charAt(i);
    if ('*^|/'.includes(ch)) {
      if (cur.length > best.length) {
        best = cur;
      }
      cur = '';
    } else {
      cur += ch;
    }
  }
  if (cur.length > best.length) {
    best = cur;
  }
  return best.length >= 3 ? best.toLowerCase() : '';
}

/** 解析一条网络过滤规则；不是网络规则（注释/化妆品/空行）返回 null */
export function parseNetworkFilter(line: string): NetworkFilter | null {
  let s: string = line.trim();
  if (s.length === 0 || s.startsWith('!') || s.startsWith('[')) {
    return null;
  }
  // 化妆品过滤（## / #@# / #$#）不是网络规则，走另一条路
  if (s.includes('##') || s.includes('#@#') || s.includes('#$#')) {
    return null;
  }
  // 元素隐藏的旧式 $ 写法里带 # 的也不是网络规则
  if (s.includes('#')) {
    return null;
  }
  let isException: boolean = false;
  if (s.startsWith('@@')) {
    isException = true;
    s = s.substring(2);
  }
  if (s.length === 0) {
    return null;
  }
  // 切 $ 选项：/正则/ 的闭合 / 须未转义、不在字符类内，且后接 $ 选项或行尾；
  // /ads/banner.js 这类普通路径规则找不到合法闭合，按普通模式处理
  let pattern: string = s;
  let optionsPart: string = '';
  let regexClose: number = -1;
  if (s.startsWith('/')) {
    let escaped: boolean = false;
    let inClass: boolean = false;
    for (let i: number = 1; i < s.length; i++) {
      const ch: string = s.charAt(i);
      if (escaped) {
        escaped = false;
      } else if (ch === '\\') {
        escaped = true;
      } else if (ch === '[') {
        inClass = true;
      } else if (ch === ']') {
        inClass = false;
      } else if (ch === '/' && !inClass &&
        (i === s.length - 1 || s.charAt(i + 1) === '$')) {
        regexClose = i;
        break;
      }
    }
  }
  if (regexClose > 0) {
    pattern = s.substring(0, regexClose + 1);
    if (regexClose + 1 < s.length) {
      optionsPart = s.substring(regexClose + 2);
    }
  } else {
    const dollar: number = s.indexOf('$');
    if (dollar >= 0) {
      pattern = s.substring(0, dollar);
      optionsPart = s.substring(dollar + 1);
    }
  }
  if (pattern.length === 0) {
    return null;
  }
  const f: NetworkFilter = {
    raw: line.trim(), isException, pattern: '', isRegex: false, regex: null,
    regexSource: '', simpleDomain: '', simplePath: '', anchorDomain: '',
    mustContain: '', domains: [], notDomains: [], thirdParty: null, types: [],
    notTypes: [], redirect: '', isDocument: false, isPopup: false
  };
  // 解析 $ 选项：不支持且影响匹配/处置语义的选项（badfilter、removeparam、
  // csp= 等）整条拒绝，不退化为普通拦截规则误拦
  if (optionsPart.length > 0) {
    const opts: string[] = optionsPart.split(',');
    for (const rawOpt of opts) {
      const opt: string = rawOpt.trim().toLowerCase();
      if (opt.length === 0) {
        continue;
      }
      if (opt.startsWith('domain=')) {
        const list: string[] = opt.substring('domain='.length).split('|');
        for (const d of list) {
          const dd: string = d.trim();
          if (dd.length === 0 || dd === '~') {
            continue;
          }
          if (dd.startsWith('~')) {
            f.notDomains.push(dd.substring(1));
          } else {
            f.domains.push(dd);
          }
        }
      } else if (opt === 'third-party') {
        if (f.thirdParty === false) {
          return null;
        }
        f.thirdParty = true;
      } else if (opt === '~third-party' || opt === 'first-party') {
        if (f.thirdParty === true) {
          return null;
        }
        f.thirdParty = false;
      } else if (opt.startsWith('redirect=')) {
        f.redirect = opt.substring('redirect='.length).trim();
        if (f.redirect.length === 0) {
          return null;
        }
      } else if (opt === 'document' || opt === 'popup') {
        // document/popup 纳入统一 types 匹配（多类型组合按 types 语义）
        if (opt === 'document') {
          f.isDocument = true;
        } else {
          f.isPopup = true;
        }
        f.types.push(opt);
      } else if (opt.startsWith('~') && (ALL_TYPES as string[]).includes(opt.substring(1))) {
        f.notTypes.push(opt.substring(1));
      } else if ((ALL_TYPES as string[]).includes(opt)) {
        f.types.push(opt);
      } else {
        return null;
      }
    }
  }
  // 解析模式
  if (regexClose > 0) {
    f.isRegex = true;
    f.pattern = pattern;
    f.regexSource = pattern.substring(1, pattern.length - 1);
    try {
      f.regex = new RegExp(f.regexSource, 'i');
    } catch (e) {
      return null;
    }
    f.mustContain = '';
    return f;
  }
  let p: string = pattern.toLowerCase();
  let domainAnchor: boolean = false;
  let leftAnchor: boolean = false;
  let rightAnchor: boolean = false;
  if (p.startsWith('||')) {
    domainAnchor = true;
    p = p.substring(2);
  } else if (p.startsWith('|')) {
    leftAnchor = true;
    p = p.substring(1);
  }
  if (p.endsWith('|')) {
    rightAnchor = true;
    p = p.substring(0, p.length - 1);
  }
  f.pattern = p;
  // 锚点域名（索引用）：|| 后到第一个 / ^ 为止；域名内含通配符时不建
  // 残缺索引键（ads*.example.com 查不到），改走通用规则集
  if (domainAnchor) {
    const endIdx: number = p.search(/[\/\^]/);
    const candidate: string = endIdx >= 0 ? p.substring(0, endIdx) : p;
    if (!candidate.includes('*')) {
      f.anchorDomain = candidate;
    }
  }
  // 简单域名规则：||域名^ 或 ||域名/路径，无通配符/分隔符；带右锚点
  // 时禁用快速路径（startsWith 会误拦更长路径），走正则严格匹配
  const hasWildcard: boolean = p.includes('*') || p.includes('^');
  if (domainAnchor && !hasWildcard && !rightAnchor && f.anchorDomain.length > 0) {
    f.simpleDomain = f.anchorDomain;
    const slash: number = p.indexOf('/');
    f.simplePath = slash >= 0 ? p.substring(slash) : '';
    f.mustContain = '';
    return f;
  }
  // 通用规则：转正则
  let src: string = patternToRegexSource(p);
  if (domainAnchor) {
    src = `^[a-zA-Z][a-zA-Z0-9+.-]*://(?:[^/]*\.)?` + src;
  } else if (leftAnchor) {
    src = '^' + src;
  }
  if (rightAnchor) {
    src = src + '$';
  }
  f.regexSource = src;
  try {
    f.regex = new RegExp(src, 'i');
  } catch (e) {
    return null;
  }
  f.mustContain = longestLiteral(p);
  return f;
}

/** r942：uBlock/ABP 过程式（扩展）选择器判定——:has/:contains 等不是
 * 标准 CSS，注进 <style> 轻则整组规则失效、重则引擎逐节点求值卡死渲染；
 * 提取与注入两道都剔除。含 { } ; 的也丢（会冲破 CSS 块）。 */
export function isExtendedCosmeticSelector(sel: string): boolean {
  const low: string = sel.toLowerCase();
  if (low.includes('{') || low.includes('}') || low.includes(';')) {
    return true;
  }
  const markers: string[] = [
    ':has(', ':contains(', ':has-text(', ':contains-text(', ':-abp-',
    ':matches-css', ':matches-attr', ':matches-property', ':matches-media',
    ':xpath(', ':nth-ancestor(', ':upward(', ':remove(', ':style(',
    ':if(', ':if-not(', ':min-text-length(', ':watch-attr(', '+js('
  ];
  for (const m of markers) {
    if (low.includes(m)) {
      return true;
    }
  }
  return false;
}

/** 从一整份规则文本里抽化妆品 ## 选择器（交给 M-06 化妆品过滤器） */
export function extractCosmeticSelectors(text: string): string[] {
  const out: string[] = [];
  const seen: Set<string> = new Set<string>();
  const lines: string[] = text.split('\n');
  for (const raw of lines) {
    const line: string = raw.trim();
    if (line.length === 0 || line.startsWith('!') || line.startsWith('[')) {
      continue;
    }
    // r943 只收通用 ##selector：domain##selector 是站点专属规则，
    // 此前剥掉域名后全局注入，别站的登录/验证码隐藏规则会藏掉
    // 本页元素（B站登录二次校验空白）。#@# 例外同样不收。
    const idx: number = line.indexOf('##');
    if (idx !== 0 || line.includes('#@#')) {
      continue;
    }
    const sel: string = line.substring(idx + 2).trim();
    if (sel.length > 0 && !seen.has(sel) && !isExtendedCosmeticSelector(sel)) {
      seen.add(sel);
      out.push(sel);
    }
  }
  return out;
}

/** 常见二级公共后缀（co.uk/com.cn 等）：可注册域名要多取一段 */
const COMMON_SECOND_LEVEL_SUFFIXES: string[] = [
  'co.uk', 'org.uk', 'ac.uk', 'gov.uk', 'net.uk', 'me.uk',
  'sch.uk', 'com.cn', 'net.cn', 'org.cn', 'gov.cn', 'edu.cn',
  'ac.cn', 'com.au', 'net.au', 'org.au', 'edu.au', 'gov.au',
  'id.au', 'co.jp', 'ne.jp', 'or.jp', 'ac.jp', 'go.jp',
  'co.kr', 'ne.kr', 'or.kr', 'ac.kr', 'go.kr', 'com.tw',
  'net.tw', 'org.tw', 'edu.tw', 'gov.tw', 'com.hk', 'net.hk',
  'org.hk', 'edu.hk', 'gov.hk', 'com.br', 'net.br', 'org.br',
  'gov.br', 'com.sg', 'net.sg', 'org.sg', 'edu.sg', 'gov.sg',
  'co.in', 'net.in', 'org.in', 'ac.in', 'gov.in', 'com.mx',
  'net.mx', 'org.mx', 'edu.mx', 'gob.mx', 'co.nz', 'net.nz',
  'org.nz', 'ac.nz', 'govt.nz', 'co.za', 'net.za', 'org.za',
  'ac.za', 'gov.za', 'com.my', 'net.my', 'org.my', 'edu.my',
  'gov.my', 'com.tr', 'net.tr', 'org.tr', 'edu.tr', 'gov.tr'
];

/**
 * host 的可注册域名：二级公共后缀（a.co.uk）多取一段、IPv4 按完整地址，
 * 避免 a.co.uk/b.co.uk 或末两段相同的 IPv4 被判第一方。
 * 与 UrlUtils.registrableDomain 同口径（那边另含托管平台后缀）。
 */
function registrableOf(host: string): string {
  const parts: string[] = (host ?? '').split('.')
    .filter((p: string) => p.length > 0);
  if (parts.length <= 2) {
    return parts.join('.');
  }
  if (parts.length === 4 &&
    parts.every((p: string) => /^[0-9]{1,3}$/.test(p) && Number(p) <= 255)) {
    return host;
  }
  const lastTwo: string = parts.slice(-2).join('.');
  if (COMMON_SECOND_LEVEL_SUFFIXES.indexOf(lastTwo) >= 0) {
    return parts.slice(-3).join('.');
  }
  return lastTwo;
}

function hostOf(url: string): string {
  try {
    const parts: string[] = url.split('/');
    if (parts.length >= 3) {
      return parts[2].split(':')[0].toLowerCase();
    }
  } catch (e) {
    // 忽略
  }
  return '';
}

/** 域名 d 是否等于 host 或是 host 的父域（子域名继承）。
 * 前置条件：host（hostOf 产出）与 d（规则解析/快照恢复）均已小写，
 * r942 起匹配热路径不再逐候选 toLowerCase。 */
function domainMatches(host: string, d: string): boolean {
  return host === d || host.endsWith('.' + d);
}

export class FilterEngine {
  /** ||域名^ 规则按锚点域名索引 */
  private byDomain: Map<string, NetworkFilter[]> = new Map<string, NetworkFilter[]>();
  /** 其余通用规则（mustContain 不足 4 字符、无 gram 索引的） */
  private generic: NetworkFilter[] = [];
  /** 通用规则按 mustContain 前 4 字符（gram）索引，匹配时只查 URL 里出现的 gram */
  private genericByGram: Map<string, NetworkFilter[]> = new Map<string, NetworkFilter[]>();
  /** 规则总数 */
  ruleCount: number = 0;
  /** r942 诊断：最近一次 match 的候选规则数（慢匹配日志用） */
  lastMatchCandidates: number = 0;

  /** r942：通用规则总数（gram 索引 + 无 gram 直扫），引擎就绪日志用 */
  genericCount(): number {
    let n: number = this.generic.length;
    this.genericByGram.forEach((arr: NetworkFilter[]) => {
      n += arr.length;
    });
    return n;
  }

  /** r942：无 gram 索引、每次 match 全量直扫的通用规则数 */
  genericNoGramCount(): number {
    return this.generic.length;
  }

  /** 清空全部规则 */
  clear(): void {
    this.byDomain.clear();
    this.generic = [];
    this.genericByGram.clear();
    this.ruleCount = 0;
  }

  /** 全部规则（编译缓存快照序列化用） */
  allRules(): NetworkFilter[] {
    const out: NetworkFilter[] = [];
    this.byDomain.forEach((arr: NetworkFilter[]) => {
      for (const r of arr) {
        out.push(r);
      }
    });
    this.genericByGram.forEach((arr: NetworkFilter[]) => {
      for (const r of arr) {
        out.push(r);
      }
    });
    for (const r of this.generic) {
      out.push(r);
    }
    return out;
  }

  /** 加入一批已解析规则 */
  addRules(rules: NetworkFilter[]): void {
    for (const r of rules) {
      if (r.anchorDomain.length > 0 && !r.anchorDomain.includes('*')) {
        let arr: NetworkFilter[] | undefined = this.byDomain.get(r.anchorDomain);
        if (!arr) {
          arr = [];
          this.byDomain.set(r.anchorDomain, arr);
        }
        arr.push(r);
      } else if (r.mustContain.length >= 4) {
        const gram: string = r.mustContain.substring(0, 4);
        let arr: NetworkFilter[] | undefined = this.genericByGram.get(gram);
        if (!arr) {
          arr = [];
          this.genericByGram.set(gram, arr);
        }
        arr.push(r);
      } else {
        this.generic.push(r);
      }
      this.ruleCount++;
    }
  }

  /** 从规则文本解析并加入一批规则，返回加入的规则数 */
  addText(text: string): number {
    let added: number = 0;
    const lines: string[] = text.split('\n');
    for (const raw of lines) {
      const f: NetworkFilter | null = parseNetworkFilter(raw);
      if (f) {
        this.addRules([f]);
        added++;
      }
    }
    return added;
  }

  /** 某条规则是否适用于这次请求（域名/第三方/资源类型选项） */
  private optionsOk(f: NetworkFilter, pageHost: string, isThirdParty: boolean, type: ResourceType): boolean {
    if (f.thirdParty !== null && f.thirdParty !== isThirdParty) {
      return false;
    }
    if (f.types.length > 0 && !f.types.includes(type)) {
      return false;
    }
    if (f.notTypes.includes(type)) {
      return false;
    }
    if (f.domains.length > 0) {
      let ok: boolean = false;
      for (const d of f.domains) {
        if (domainMatches(pageHost, d)) {
          ok = true;
          break;
        }
      }
      if (!ok) {
        return false;
      }
    }
    for (const d of f.notDomains) {
      if (domainMatches(pageHost, d)) {
        return false;
      }
    }
    return true;
  }

  /** 某条规则的模式是否命中请求 URL。lowerUrl/lowerPath 由 match
   * 算一次传入（r942：旧口径每候选 url.toLowerCase() + 路径重切，
   * 一页几百请求 × 上千候选就是主线程大头）。 */
  private patternOk(f: NetworkFilter, url: string, host: string,
    lowerUrl: string, lowerPath: string): boolean {
    if (f.simpleDomain.length > 0) {
      // ||域名^ 或 ||域名/路径：host 是该域或其子域，且路径前缀对得上
      if (!domainMatches(host, f.simpleDomain)) {
        return false;
      }
      if (f.simplePath.length === 0) {
        return true;
      }
      return lowerPath.startsWith(f.simplePath);
    }
    if (f.regexSource.length > 0) {
      if (f.mustContain.length > 0 && !lowerUrl.includes(f.mustContain)) {
        return false;
      }
      if (!f.regex) {
        // 快照恢复的规则 regex 为空，首次命中候选时才编译
        try {
          f.regex = new RegExp(f.regexSource, 'i');
        } catch (e) {
          return false;
        }
      }
      return f.regex.test(url);
    }
    return false;
  }

  /**
   * 匹配一次请求。返回 null 表示无规则命中；命中例外返回 allow；
   * 命中拦截返回 block，带 $redirect 的返回 redirect。
   * 优先级：@@ 例外 > 拦截（含 $redirect）。
   */
  match(requestUrl: string, pageUrl: string, type: ResourceType): FilterMatch | null {
    const host: string = hostOf(requestUrl);
    if (host.length === 0) {
      return null;
    }
    const pageHost: string = hostOf(pageUrl);
    const isThirdParty: boolean = pageHost.length > 0 && registrableOf(host) !== registrableOf(pageHost);
    // r942：lowerUrl/lowerPath 全程只算一次，gram 索引与 patternOk 共用
    const lowerUrl: string = requestUrl.toLowerCase();
    const schemeIdx: number = lowerUrl.indexOf('://');
    const pathIdx: number = schemeIdx >= 0 ? lowerUrl.indexOf('/', schemeIdx + 3) : -1;
    const lowerPath: string = pathIdx >= 0 ? lowerUrl.substring(pathIdx) : '/';
    // 候选规则：锚点域名索引（host 及各级父域）+ 通用规则
    const candidates: NetworkFilter[] = [];
    let rest: string = host;
    while (rest.length > 0) {
      const arr: NetworkFilter[] | undefined = this.byDomain.get(rest);
      if (arr) {
        for (const r of arr) {
          candidates.push(r);
        }
      }
      const dot: number = rest.indexOf('.');
      if (dot < 0) {
        break;
      }
      rest = rest.substring(dot + 1);
    }
    for (const r of this.generic) {
      candidates.push(r);
    }
    // gram 索引的通用规则：只取 URL（小写）里实际出现的 4-gram 对应规则
    const seenGrams: Set<string> = new Set<string>();
    for (let i: number = 0; i + 4 <= lowerUrl.length; i++) {
      const gram: string = lowerUrl.substring(i, i + 4);
      if (seenGrams.has(gram)) {
        continue;
      }
      seenGrams.add(gram);
      const arr: NetworkFilter[] | undefined = this.genericByGram.get(gram);
      if (arr) {
        for (const r of arr) {
          candidates.push(r);
        }
      }
    }
    this.lastMatchCandidates = candidates.length;
    let blocked: NetworkFilter | null = null;
    for (const f of candidates) {
      // r942：已命中拦截后只剩例外能翻盘，非例外候选整条跳过
      // （旧口径把上千候选全跑完正则才返回）
      if (blocked !== null && !f.isException) {
        continue;
      }
      // r942：optionsOk（类型/第三方/域名集，纯查表）前置于 patternOk
      // （正则），不适用的候选不跑正则
      if (!this.optionsOk(f, pageHost, isThirdParty, type)) {
        continue;
      }
      if (!this.patternOk(f, requestUrl, host, lowerUrl, lowerPath)) {
        continue;
      }
      if (f.isException) {
        return { action: 'allow', redirect: '' };
      }
      if (!blocked) {
        blocked = f;
      }
    }
    if (blocked) {
      if (blocked.redirect.length > 0) {
        return { action: 'redirect', redirect: blocked.redirect };
      }
      return { action: 'block', redirect: '' };
    }
    return null;
  }
}

/**
 * $redirect 中性化资源（原创最小实现，不抄原版 assets/adblocker/ 的文件）：
 * 被拦的脚本/样式/图片换成无害的空内容，页面不会因为脚本 404/空响应而报错。
 * 只覆盖最常见的几个名字；没列出的 redirect 名返回空响应（安全兜底）。
 */
export class RedirectResources {
  /** 1x1 透明 GIF（43 字节，base64） */
  private static readonly GIF_1X1_B64: string = 'R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7';
  /** 1x1 透明 PNG（67 字节，base64） */
  private static readonly PNG_1X1_B64: string =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=';

  private static b64ToBuffer(b64: string): ArrayBuffer {
    const bytes: Uint8Array = new util.Base64Helper().decodeSync(b64);
    const buf: ArrayBuffer = new ArrayBuffer(bytes.length);
    new Uint8Array(buf).set(bytes);
    return buf;
  }

  private static textBuffer(s: string): ArrayBuffer {
    const buf: ArrayBuffer = new ArrayBuffer(s.length);
    const view: Uint8Array = new Uint8Array(buf);
    for (let i = 0; i < s.length; i++) {
      view[i] = s.charCodeAt(i) & 0xff;
    }
    return buf;
  }

  /**
   * 按 redirect 名返回 [数据, MIME]；不认识的名字返回 null（调用方改回空响应）。
   * 名字按 uBlock 的 redirect 资源名归一化（去 .js 后缀、去下划线/连字符差异）。
   */
  static resolve(name: string): [ArrayBuffer, string] | null {
    const n: string = name.toLowerCase().replace(/[-_]/g, '');
    // 先按完整资源名映射（noop.css→noopcss、1x1.png→1x1png），
    // 不提前删扩展名把 noop.css/noop.html 都压成 noop 返回 JS
    const full: string = n.replace(/\.(js|css|txt|html|xml|gif|png|mp3|mp4)$/, '$1');
    const hit: [ArrayBuffer, string] | null = RedirectResources.resolveAlias(full);
    if (hit) {
      return hit;
    }
    const stripped: string = n.replace(/\.js$/, '').replace(/\.css$/, '')
      .replace(/\.txt$/, '').replace(/\.html$/, '').replace(/\.xml$/, '').replace(/\.gif$/, '')
      .replace(/\.png$/, '').replace(/\.mp3$/, '').replace(/\.mp4$/, '');
    if (stripped !== full) {
      return RedirectResources.resolveAlias(stripped);
    }
    return null;
  }

  private static resolveAlias(n: string): [ArrayBuffer, string] | null {
    // 空脚本 / 空样式 / 空文本 / 空页面
    if (n === 'noop' || n === 'noopjs' || n === 'empty' || n === 'blank') {
      return [RedirectResources.textBuffer(''), 'text/javascript'];
    }
    if (n === 'noopcss' || n === 'noopstyle') {
      return [RedirectResources.textBuffer(''), 'text/css'];
    }
    if (n === 'nooptext' || n === 'nooptxt') {
      return [RedirectResources.textBuffer(''), 'text/plain'];
    }
    if (n === 'noophtml' || n === 'nooppage') {
      return [RedirectResources.textBuffer(''), 'text/html'];
    }
    // 1x1 占位图
    if (n === '1x1' || n === '1x1gif' || n === 'transparentgif' || n === '1x1transparentgif') {
      return [RedirectResources.b64ToBuffer(RedirectResources.GIF_1X1_B64), 'image/gif'];
    }
    if (n === '1x1png' || n === '2x2png' || n === '32x32png' || n === '3x2png' || n === '2x2' || n === '32x32' || n === '3x2') {
      return [RedirectResources.b64ToBuffer(RedirectResources.PNG_1X1_B64), 'image/png'];
    }
    // 常见追踪脚本的中性化桩：只定义同名空函数/空对象，页面调用不报错
    if (n === 'googleanalyticsga' || n === 'googleanalyticsanalytics' || n === 'googletagmanagergtm' ||
      n === 'googletagservicesgpt' || n === 'googlesyndicationadsbygoogle' || n === 'googletagmanager' ||
      n === 'googleanalytics' || n === 'googletagservices' || n === 'googlesyndication') {
      const stub: string = '(function(){window.ga=function(){};window.gtag=function(){};' +
        'window.dataLayer=window.dataLayer||[];window.googletag=window.googletag||{cmd:[]};' +
        'window.adsbygoogle=window.adsbygoogle||[];})();';
      return [RedirectResources.textBuffer(stub), 'text/javascript'];
    }
    if (n === 'amazonapstag' || n === 'amazonads') {
      return [RedirectResources.textBuffer('(function(){window.apstag={fetchBids:function(){},setDisplayBids:function(){}};})();'), 'text/javascript'];
    }
    if (n === 'addthiswidget') {
      return [RedirectResources.textBuffer('(function(){window.addthis={};})();'), 'text/javascript'];
    }
    if (n === 'chartbeat') {
      return [RedirectResources.textBuffer('(function(){window._sf_async_config={};})();'), 'text/javascript'];
    }
    if (n === 'scorecardresearchbeacon') {
      return [RedirectResources.textBuffer('(function(){window.COMSCORE={beacon:function(){}};})();'), 'text/javascript'];
    }
    if (n === 'disqusembed' || n === 'disqusforumsembed') {
      return [RedirectResources.textBuffer('(function(){window.DISQUS={};})();'), 'text/javascript'];
    }
    if (n === 'outbrainwidget') {
      return [RedirectResources.textBuffer('(function(){window.OUTBRAIN={};})();'), 'text/javascript'];
    }
    if (n === 'noopmp3' || n === 'noop01smp3') {
      return [RedirectResources.textBuffer(''), 'audio/mpeg'];
    }
    if (n === 'noop1smp4' || n === 'noopmp4') {
      return [RedirectResources.textBuffer(''), 'video/mp4'];
    }
    if (n === 'noopvast02xml' || n === 'noopvast03xml' || n === 'noopvmap01xml' || n === 'noopvmap10xml' ||
      n === 'noopxml' || n === 'noopvast' || n === 'noopvmap') {
      return [RedirectResources.textBuffer('<?xml version="1.0" encoding="UTF-8"?>'), 'text/xml'];
    }
    return null;
  }
}

/** 快照字段编码：含 %/Tab/换行才 encodeURIComponent，孤代理等异常退 %uXXXX */
function snapEnc(value: string): string {
  if (!value.includes('%') && !value.includes('\t') && !value.includes('\n')) {
    return value;
  }
  try {
    return encodeURIComponent(value);
  } catch (e) {
    let out: string = '';
    for (let i: number = 0; i < value.length; i++) {
      out += '%u' + ('0000' + value.charCodeAt(i).toString(16)).slice(-4);
    }
    return out;
  }
}

function snapDec(value: string): string {
  if (!value.includes('%')) {
    return value;
  }
  if (value.includes('%u')) {
    let out: string = '';
    let i: number = 0;
    while (i < value.length) {
      if (value.substring(i, i + 2) === '%u' && i + 6 <= value.length) {
        out += String.fromCharCode(parseInt(value.substring(i + 2, i + 6), 16));
        i += 6;
      } else {
        out += value.charAt(i);
        i++;
      }
    }
    return out;
  }
  try {
    return decodeURIComponent(value);
  } catch (e) {
    return value;
  }
}

function snapArr(values: string[]): string {
  return values.map((v: string) => snapEnc(v)).join(',');
}

function snapUnarr(value: string): string[] {
  if (value.length === 0) {
    return [];
  }
  return value.split(',').map((v: string) => snapDec(v));
}

/**
 * 过滤引擎编译缓存快照：一条规则一行、Tab 分隔 12 字段
 * （flags/simpleDomain/simplePath/anchorDomain/mustContain/regexSource/
 * redirect/domains/notDomains/types/notTypes/thirdPartyCode）。
 * regex 不序列化，恢复后 patternOk 懒编译；raw/pattern 不保存（匹配不用）。
 */
export class FilterEngineSnapshot {
  static lineOf(f: NetworkFilter): string {
    const flags: number = (f.isException ? 1 : 0) | (f.isRegex ? 2 : 0) |
      (f.isDocument ? 4 : 0) | (f.isPopup ? 8 : 0);
    const thirdPartyCode: number = f.thirdParty === null ? -1 : (f.thirdParty ? 1 : 0);
    const fields: string[] = [
      flags.toString(), snapEnc(f.simpleDomain), snapEnc(f.simplePath),
      snapEnc(f.anchorDomain), snapEnc(f.mustContain), snapEnc(f.regexSource),
      snapEnc(f.redirect), snapArr(f.domains), snapArr(f.notDomains),
      snapArr(f.types), snapArr(f.notTypes), thirdPartyCode.toString()
    ];
    return fields.join('\t');
  }

  static parseLine(line: string): NetworkFilter | null {
    const fields: string[] = line.split('\t');
    if (fields.length !== 12) {
      return null;
    }
    const flags: number = parseInt(fields[0], 10);
    const thirdPartyCode: number = parseInt(fields[11], 10);
    if (isNaN(flags) || isNaN(thirdPartyCode)) {
      return null;
    }
    return {
      raw: '', isException: (flags & 1) !== 0, pattern: '',
      isRegex: (flags & 2) !== 0, regex: null, regexSource: snapDec(fields[5]),
      simpleDomain: snapDec(fields[1]), simplePath: snapDec(fields[2]),
      anchorDomain: snapDec(fields[3]), mustContain: snapDec(fields[4]),
      domains: snapUnarr(fields[7]), notDomains: snapUnarr(fields[8]),
      thirdParty: thirdPartyCode < 0 ? null : thirdPartyCode === 1,
      types: snapUnarr(fields[9]), notTypes: snapUnarr(fields[10]),
      redirect: snapDec(fields[6]), isDocument: (flags & 4) !== 0,
      isPopup: (flags & 8) !== 0
    };
  }

  static serialize(engine: FilterEngine): string {
    const lines: string[] = [];
    for (const f of engine.allRules()) {
      lines.push(FilterEngineSnapshot.lineOf(f));
    }
    return lines.join('\n');
  }
}
