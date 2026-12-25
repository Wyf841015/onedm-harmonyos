/**
 * r955：声明式网页解析规则本地执行器——规则由 SniffRuleManager 云端
 * 下发（siteParsers），适配新站只改云端规则递增 version，不用更新
 * 软件。无任意脚本：域名+URL 正则抠 id、https 接口/页面模板取数、
 * JSON 路径/内嵌 JSON/HTML 正则提取候选。模板只许 https 公网地址，
 * 私网/localhost 拒绝，跨源重定向剥敏感头，候选去重封顶。
 */
import http from '@ohos.net.http';
import { ShareCandidate, ShareParseResult } from './ShareParser';
import {
  SniffRuleManager, SniffSiteCandidateRule, SniffSiteParser
} from './SniffRuleManager';
import { logInfo, logWarn, redactUrlForLog } from '../utils/Logger';
import { hostnameOf } from '../utils/UrlUtils';

const DESKTOP_UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
const MAX_CANDIDATES: number = 100;
const MAX_BODY_CHARS: number = 4 * 1024 * 1024;

class FetchOutcome {
  code: number = 0;
  body: string = '';
  finalUrl: string = '';
}

export class GenericSiteParser {
  /** URL 是否有声明式规则命中（不取数） */
  static hasRule(url: string): boolean {
    return SniffRuleManager.getInstance().matchSiteParsers(url).length > 0;
  }

  /**
   * 按命中规则逐个试解析，首个出候选的交付；无规则/全失败返回 null
   * （调用方落原有通用流程，不静默吞错）。
   */
  static async tryParse(url: string): Promise<ShareParseResult | null> {
    const parsers: SniffSiteParser[] =
      SniffRuleManager.getInstance().matchSiteParsers(url);
    for (const parser of parsers) {
      try {
        const result: ShareParseResult | null =
          await GenericSiteParser.runParser(parser, url);
        if (result !== null && result.candidates.length > 0) {
          logInfo(`[r955] site-rule hit name=${parser.name} ` +
            `candidates=${result.candidates.length} host=${hostnameOf(url)}`);
          return result;
        }
        logInfo(`[r955] site-rule miss name=${parser.name} host=${hostnameOf(url)}`);
      } catch (e) {
        logWarn(`[r955] site-rule fail name=${parser.name} ` +
          `msg=${(e as Error).message.substring(0, 80)}`);
      }
    }
    return null;
  }

  private static async runParser(parser: SniffSiteParser,
    pageUrl: string): Promise<ShareParseResult | null> {
    const m: RegExpExecArray | null =
      new RegExp(parser.urlPattern, 'i').exec(pageUrl);
    if (!m) {
      return null;
    }
    const groups: string[] = [];
    for (let i: number = 0; i < m.length; i++) {
      groups.push(m[i] ?? '');
    }
    const fetchUrl: string = parser.fetchUrlTemplate.length > 0 ?
      GenericSiteParser.expand(parser.fetchUrlTemplate, groups, '') : pageUrl;
    if (!GenericSiteParser.isPublicHttps(fetchUrl)) {
      logWarn(`[r955] site-rule fetch rejected name=${parser.name} ` +
        `url=${redactUrlForLog(fetchUrl)}`);
      return null;
    }
    const referer: string = parser.refererTemplate.length > 0 ?
      GenericSiteParser.expand(parser.refererTemplate, groups, '') : pageUrl;
    const fetched: FetchOutcome = await GenericSiteParser.fetchText(
      fetchUrl, parser.fetchHeaders, referer);
    if (fetched.code !== 200 || fetched.body.length === 0) {
      return null;
    }
    const body: string = fetched.body.length > MAX_BODY_CHARS ?
      fetched.body.substring(0, MAX_BODY_CHARS) : fetched.body;
    let root: Object | null = null;
    if (parser.extractType === 'json') {
      try {
        root = JSON.parse(body) as Object;
      } catch (e) {
        return null;
      }
    } else if (parser.extractType === 'embeddedJson') {
      root = GenericSiteParser.embeddedJson(body, parser.embeddedVar);
      if (root === null) {
        return null;
      }
    }
    let title: string = '';
    if (root !== null && parser.titlePath.length > 0) {
      const titles: Object[] =
        GenericSiteParser.evalPath(root, parser.titlePath);
      for (const t of titles) {
        if (typeof t === 'string' && (t as string).trim().length > 0) {
          title = (t as string).trim();
          break;
        }
      }
    }
    if (title.length === 0 && parser.titleRegex.length > 0) {
      const tm: RegExpExecArray | null =
        new RegExp(parser.titleRegex, 'i').exec(body);
      if (tm && tm[1]) {
        title = GenericSiteParser.stripTags(tm[1]).trim();
      }
    }
    if (title.length === 0) {
      title = parser.name;
    }
    const result: ShareParseResult = new ShareParseResult();
    result.platform = parser.name;
    result.title = title;
    result.referer = referer;
    const seen: Set<string> = new Set<string>();
    for (const rule of parser.candidates) {
      const values: string[] = [];
      if (rule.path.length > 0 && root !== null) {
        for (const v of GenericSiteParser.evalPath(root, rule.path)) {
          const u: string = GenericSiteParser.urlOfValue(v);
          if (u.length > 0) {
            values.push(u);
          }
        }
      }
      if (rule.regex.length > 0) {
        const re: RegExp = new RegExp(rule.regex, 'gi');
        let rm: RegExpExecArray | null = re.exec(body);
        let guard: number = 0;
        while (rm !== null && guard < 500) {
          guard++;
          const raw: string = rm[1] ?? rm[0];
          if (raw && raw.length > 0) {
            values.push(GenericSiteParser.unescapeUrl(raw));
          }
          if (rm[0].length === 0) {
            re.lastIndex++;
          }
          rm = re.exec(body);
        }
      }
      let thumb: string = '';
      if (rule.thumbnailPath.length > 0 && root !== null) {
        for (const v of GenericSiteParser.evalPath(root, rule.thumbnailPath)) {
          thumb = GenericSiteParser.urlOfValue(v);
          if (thumb.length > 0) {
            break;
          }
        }
      }
      let idx: number = 0;
      for (const value of values) {
        if (result.candidates.length >= MAX_CANDIDATES) {
          break;
        }
        if (rule.valueRegex.length > 0 &&
          !new RegExp(rule.valueRegex, 'i').test(value)) {
          continue;
        }
        let url: string = rule.urlTemplate.length > 0 ?
          GenericSiteParser.expand(rule.urlTemplate, groups, value) : value;
        if (rule.urlReplaceFrom.length > 0) {
          url = url.split(rule.urlReplaceFrom).join(rule.urlReplaceTo);
        }
        url = GenericSiteParser.resolveRelative(url, fetched.finalUrl);
        if (!url.startsWith('http://') && !url.startsWith('https://')) {
          continue;
        }
        if (seen.has(url)) {
          continue;
        }
        seen.add(url);
        idx++;
        const c: ShareCandidate = new ShareCandidate();
        c.kind = rule.kind === 'file' ? 'video' : rule.kind;
        c.url = url;
        const baseLabel: string = rule.label.length > 0 ? rule.label :
          (rule.kind === 'image' ? '图片' :
            (rule.kind === 'audio' ? '音频' : '视频'));
        c.label = values.length > 1 ? `${baseLabel} ${idx}` : baseLabel;
        const ext: string = rule.ext.length > 0 ? rule.ext :
          GenericSiteParser.extOf(url, rule.kind);
        c.fileName = `${GenericSiteParser.fileBase(title)}` +
          `${values.length > 1 ? `_${idx}` : ''}.${ext}`;
        c.platform = parser.name;
        c.referer = referer;
        c.thumbnailUrl = thumb;
        result.candidates.push(c);
      }
    }
    return result.candidates.length > 0 ? result : null;
  }

  /** 模板展开：$1..$9 捕获组、$1e 编码版、{value} 候选原始值 */
  private static expand(template: string, groups: string[],
    value: string): string {
    let out: string = template.split('{value}').join(value);
    for (let i: number = 9; i >= 1; i--) {
      const g: string = i < groups.length ? groups[i] : '';
      out = out.split(`$${i}e`).join(encodeURIComponent(g));
      out = out.split(`$${i}`).join(g);
    }
    return out;
  }

  /** 只许 https 公网：拒 localhost/私网 IP/.local */
  private static isPublicHttps(url: string): boolean {
    if (!url.toLowerCase().startsWith('https://')) {
      return false;
    }
    const host: string = hostnameOf(url).toLowerCase();
    if (host.length === 0 || host === 'localhost' ||
      host.endsWith('.local') || host.indexOf(':') >= 0) {
      return false;
    }
    const m: RegExpExecArray | null =
      /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(host);
    if (m) {
      const a: number = Number(m[1]);
      const b: number = Number(m[2]);
      if (a === 10 || a === 127 || a === 0 ||
        (a === 192 && b === 168) || (a === 172 && b >= 16 && b <= 31) ||
        (a === 169 && b === 254)) {
        return false;
      }
    }
    return true;
  }

  /** GET 取数：手动跟跳至多 5 跳，https 降级不跟，跨源剥敏感头 */
  private static async fetchText(url: string,
    extraHeaders: Record<string, string>,
    referer: string): Promise<FetchOutcome> {
    let header: Record<string, string> = {
      'User-Agent': DESKTOP_UA,
      'Referer': referer
    };
    for (const k of Object.keys(extraHeaders)) {
      header[k] = extraHeaders[k];
    }
    let current: string = url;
    for (let hop: number = 0; hop <= 5; hop++) {
      const request: http.HttpRequest = http.createHttp();
      let code: number = 0;
      let body: string = '';
      let loc: string = '';
      try {
        const options: http.HttpRequestOptions = {
          method: http.RequestMethod.GET,
          header: header,
          expectDataType: http.HttpDataType.STRING,
          connectTimeout: 10000,
          readTimeout: 10000,
          maxRedirects: 0
        };
        const response: http.HttpResponse =
          await request.request(current, options);
        code = response.responseCode;
        body = typeof response.result === 'string' ?
          response.result as string : '';
        const headers: Record<string, string> =
          response.header as Record<string, string>;
        if (headers) {
          for (const k of Object.keys(headers)) {
            if (k.toLowerCase() === 'location') {
              loc = `${headers[k]}`;
            }
          }
        }
      } finally {
        request.destroy();
      }
      if ((code === 301 || code === 302 || code === 303 ||
        code === 307 || code === 308) && loc.length > 0 && hop < 5) {
        const next: string = GenericSiteParser.resolveRelative(loc, current);
        if (!GenericSiteParser.isPublicHttps(next)) {
          break;
        }
        if (hostnameOf(next) !== hostnameOf(current)) {
          const stripped: Record<string, string> = {};
          for (const k of Object.keys(header)) {
            const lk: string = k.toLowerCase();
            if (lk !== 'cookie' && lk !== 'authorization') {
              stripped[k] = header[k];
            }
          }
          header = stripped;
        }
        current = next;
        continue;
      }
      const out: FetchOutcome = new FetchOutcome();
      out.code = code;
      out.body = body;
      out.finalUrl = current;
      return out;
    }
    const out: FetchOutcome = new FetchOutcome();
    out.finalUrl = current;
    return out;
  }

  /** 内嵌 JSON：varName = {...} 或 id="varName">...</script> 平衡括号截取 */
  private static embeddedJson(body: string, varName: string): Object | null {
    const names: string[] = varName.length > 0 ? [varName] :
      ['__INITIAL_STATE__', '__NEXT_DATA__', '_ROUTER_DATA', 'RENDER_DATA'];
    for (const name of names) {
      let at: number = body.indexOf(name);
      while (at >= 0) {
        const brace: number = body.indexOf('{', at + name.length);
        if (brace < 0 || brace - at > 200) {
          break;
        }
        const jsonText: string =
          GenericSiteParser.balancedJson(body, brace);
        if (jsonText.length > 0) {
          try {
            return JSON.parse(jsonText) as Object;
          } catch (e) {
            // 继续找下一处
          }
        }
        at = body.indexOf(name, at + name.length);
      }
    }
    return null;
  }

  private static balancedJson(body: string, start: number): string {
    let depth: number = 0;
    let inStr: boolean = false;
    let esc: boolean = false;
    for (let i: number = start; i < body.length && i < start + MAX_BODY_CHARS; i++) {
      const ch: string = body.charAt(i);
      if (inStr) {
        if (esc) {
          esc = false;
        } else if (ch === '\\') {
          esc = true;
        } else if (ch === '"') {
          inStr = false;
        }
        continue;
      }
      if (ch === '"') {
        inStr = true;
      } else if (ch === '{' || ch === '[') {
        depth++;
      } else if (ch === '}' || ch === ']') {
        depth--;
        if (depth === 0) {
          return body.substring(start, i + 1);
        }
      }
    }
    return '';
  }

  /** JSON 路径求值：a.b[].c / a.*.b / a[0].b，| 分隔备选路径 */
  private static evalPath(root: Object, path: string): Object[] {
    const out: Object[] = [];
    for (const alt of path.split('|')) {
      const trimmed: string = alt.trim();
      if (trimmed.length === 0) {
        continue;
      }
      let current: Object[] = [root];
      for (const segRaw of trimmed.split('.')) {
        const seg: string = segRaw.trim();
        if (seg.length === 0) {
          continue;
        }
        const next: Object[] = [];
        const bracket: number = seg.indexOf('[');
        const key: string = bracket >= 0 ? seg.substring(0, bracket) : seg;
        const indexPart: string = bracket >= 0 ?
          seg.substring(bracket + 1, seg.length - 1) : '';
        for (const node of current) {
          let values: Object[] = [node];
          if (key === '*') {
            values = [];
            if (typeof node === 'object' && node !== null &&
              !Array.isArray(node)) {
              const rec: Record<string, Object> =
                node as Record<string, Object>;
              for (const k of Object.keys(rec)) {
                values.push(rec[k]);
              }
            } else if (Array.isArray(node)) {
              for (const v of node as Object[]) {
                values.push(v);
              }
            }
          } else if (key.length > 0) {
            values = [];
            if (typeof node === 'object' && node !== null &&
              !Array.isArray(node)) {
              const rec: Record<string, Object> =
                node as Record<string, Object>;
              if (rec[key] !== undefined && rec[key] !== null) {
                values.push(rec[key]);
              }
            }
          }
          for (const v of values) {
            if (bracket < 0) {
              next.push(v);
            } else if (indexPart.length === 0) {
              if (Array.isArray(v)) {
                for (const item of v as Object[]) {
                  next.push(item);
                }
              } else {
                next.push(v);
              }
            } else {
              const idx: number = Number(indexPart);
              if (Array.isArray(v) && idx >= 0 &&
                idx < (v as Object[]).length) {
                next.push((v as Object[])[idx]);
              }
            }
          }
        }
        current = next;
        if (current.length === 0) {
          break;
        }
      }
      for (const v of current) {
        out.push(v);
      }
      if (out.length > 0) {
        break;
      }
    }
    return out;
  }

  /** 候选值取 URL：字符串直取，对象按常见字段探（url_list 优先非跳转） */
  private static urlOfValue(value: Object): string {
    if (typeof value === 'string') {
      return GenericSiteParser.unescapeUrl(value as string);
    }
    if (typeof value !== 'object' || value === null) {
      return '';
    }
    if (Array.isArray(value)) {
      for (const item of value as Object[]) {
        const u: string = GenericSiteParser.urlOfValue(item);
        if (u.length > 0) {
          return u;
        }
      }
      return '';
    }
    const rec: Record<string, Object> = value as Record<string, Object>;
    const keys: string[] = ['url', 'src', 'href', 'masterUrl', 'master_url',
      'playUrl', 'play_url', 'downloadUrl', 'download_url', 'uri', 'name'];
    for (const k of keys) {
      const v: Object | undefined = rec[k];
      if (typeof v === 'string' && (v as string).length > 0) {
        return GenericSiteParser.unescapeUrl(v as string);
      }
      if (typeof v === 'object' && v !== null) {
        const u: string = GenericSiteParser.urlOfValue(v);
        if (u.length > 0) {
          return u;
        }
      }
    }
    const list: Object | undefined = rec['url_list'];
    if (Array.isArray(list)) {
      let fallback: string = '';
      for (const item of list as Object[]) {
        if (typeof item === 'string' && (item as string).startsWith('http')) {
          if ((item as string).indexOf('/aweme/v1/play') < 0) {
            return item as string;
          }
          if (fallback.length === 0) {
            fallback = item as string;
          }
        }
      }
      return fallback;
    }
    for (const k of ['play_addr', 'download_addr', 'video', 'stream']) {
      const v: Object | undefined = rec[k];
      if (typeof v === 'object' && v !== null) {
        const u: string = GenericSiteParser.urlOfValue(v);
        if (u.length > 0) {
          return u;
        }
      }
    }
    return '';
  }

  private static unescapeUrl(raw: string): string {
    let u: string = raw.trim();
    u = u.split('\\/').join('/').split('\\u002f').join('/')
      .split('\\u002F').join('/').split('&amp;').join('&');
    return u;
  }

  private static resolveRelative(url: string, base: string): string {
    if (url.startsWith('http://') || url.startsWith('https://')) {
      return url;
    }
    if (url.startsWith('//')) {
      return `https:${url}`;
    }
    const host: string = hostnameOf(base);
    if (host.length === 0) {
      return url;
    }
    if (url.startsWith('/')) {
      return `https://${host}${url}`;
    }
    const slash: number = base.lastIndexOf('/');
    return slash > 8 ? `${base.substring(0, slash + 1)}${url}` : url;
  }

  private static stripTags(text: string): string {
    return text.replace(/<[^>]*>/g, '')
      .split('&amp;').join('&').split('&quot;').join('"')
      .split('&#39;').join('\'');
  }

  private static extOf(url: string, kind: string): string {
    const path: string = url.split('?')[0].split('#')[0].toLowerCase();
    const dot: number = path.lastIndexOf('.');
    if (dot > 0 && path.length - dot <= 6) {
      const ext: string = path.substring(dot + 1);
      if (/^[a-z0-9]+$/.test(ext)) {
        return ext;
      }
    }
    return kind === 'image' ? 'jpg' : (kind === 'audio' ? 'mp3' : 'mp4');
  }

  private static fileBase(title: string): string {
    const clean: string = title.replace(/[\\/:*?"<>|]/g, ' ').trim();
    return clean.length > 0 ? clean.substring(0, 80) : '网页作品';
  }
}
