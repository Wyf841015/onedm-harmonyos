/**
 * 规则源持久化文本的纯解析（r751 恢复，零依赖，可在 TaskPool 线程跑）。
 * 从 FilterSourceStore 拆出：大订阅列表 JSON 解析+校验不阻塞主线程，
 * 结果以普通对象回传（domainsDerivable 表示 domains 可由 rules 派生，
 * 调用方据此决定是否省存 domains）。
 */

/** 解析后的单个规则源（普通对象，可跨线程回传） */
export class ParsedFilterSource {
  url: string = '';
  name: string = '';
  enabled: boolean = true;
  lastUpdated: number = 0;
  ruleCount: number = 0;
  domains: string[] = [];
  /** domains 是否为 rules 的子集（可派生则不必单独持久化） */
  domainsDerivable: boolean = true;
  rules: string[] = [];
  cosmetic: string[] = [];
  /** r868：跨线程回传改整串（\n 连接），避免 20 万条字符串逐条反序列化占主线程出 67ms 峰值；
   * 主线程分片扫描拆回数组。worker 只填这三串、数组留空。 */
  rulesText: string = '';
  domainsText: string = '';
  cosmeticText: string = '';
}

/** 解析结果：失败不抛错，err 带原因、sources 为空 */
export class FilterSourceParseResult {
  ok: boolean = false;
  err: string = '';
  sources: ParsedFilterSource[] = [];
}

function checkStrings(values: Array<string | null>): string[] {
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

/** 从规则原文派生域名集（||域名^ 与纯域名两种格式，Set 去重）。 */
function deriveDomains(rules: string[]): string[] {
  const seen: Set<string> = new Set<string>();
  const domains: string[] = [];
  for (const rule of rules) {
    const r: string = rule.trim();
    let domain: string = '';
    if (r.startsWith('||')) {
      const rest: string = r.substring(2);
      const end: number = rest.search(/[\^\/\$]/);
      domain = end >= 0 ? rest.substring(0, end) : rest;
    } else if (/^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$/.test(r)) {
      domain = r;
    }
    domain = domain.toLowerCase().trim();
    if (domain.length > 0 && !domain.includes('*') && !seen.has(domain)) {
      seen.add(domain);
      domains.push(domain);
    }
  }
  return domains;
}

/**
 * 解析持久化的规则源 JSON 文本。字段校验与 FilterSourceStore 原口径一致：
 * 必填 url 非空；可选字段缺失用默认值、类型不对整表判失败。
 * domains 为空时用 rules 派生填充。
 */
export function parseFilterSourcesText(text: string): FilterSourceParseResult {
  const result: FilterSourceParseResult = new FilterSourceParseResult();
  try {
    const arr: Array<ParsedFilterSource | null> =
      JSON.parse(text) as Array<ParsedFilterSource | null>;
    if (!Array.isArray(arr)) {
      throw new Error('规则源列表不是数组');
    }
    const sources: ParsedFilterSource[] = [];
    for (const o of arr) {
      if (o === null || typeof o !== 'object' || Array.isArray(o) ||
        typeof o.url !== 'string' || o.url.trim().length === 0 ||
        (o.name !== undefined && typeof o.name !== 'string') ||
        (o.enabled !== undefined && typeof o.enabled !== 'boolean') ||
        (o.lastUpdated !== undefined && !Number.isFinite(o.lastUpdated)) ||
        (o.ruleCount !== undefined && !Number.isFinite(o.ruleCount))) {
        throw new Error('规则源元素或字段异常');
      }
      const rules: string[] = o.rules === undefined ? [] : checkStrings(o.rules);
      const domains: string[] = o.domains === undefined ? [] : checkStrings(o.domains);
      const derived: string[] = deriveDomains(rules);
      const derivedSet: Set<string> = new Set<string>(derived);
      let domainsDerivable: boolean = true;
      for (const d of domains) {
        if (!derivedSet.has(d)) {
          domainsDerivable = false;
          break;
        }
      }
      const s: ParsedFilterSource = new ParsedFilterSource();
      s.url = o.url;
      s.name = o.name ?? '';
      s.enabled = o.enabled ?? true;
      s.lastUpdated = o.lastUpdated ?? 0;
      s.ruleCount = o.ruleCount ?? 0;
      s.domains = [];
      s.domainsDerivable = domainsDerivable;
      // r868：domains 在 worker 内已派生好，整串回传，主线程不再重派生
      s.domainsText = (domainsDerivable ? derived : domains).join('\n');
      s.rules = [];
      s.rulesText = rules.join('\n');
      s.cosmetic = [];
      s.cosmeticText = (o.cosmetic === undefined ? [] : checkStrings(o.cosmetic)).join('\n');
      sources.push(s);
    }
    result.ok = true;
    result.err = '';
    result.sources = sources;
    return result;
  } catch (e) {
    result.ok = false;
    result.err = (e as Error).message;
    result.sources = [];
    return result;
  }
}
