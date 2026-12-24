/**
 * 百度网盘分享链接解析（r881 新增）。
 * 通用嗅探在提取码页加载失败、0 候选；本适配器走分享页同款接口：
 * share/verify 验提取码 → 分享页 locals-data 取 shareid/share_uk →
 * share/list 递归列文件先出候选（名称/大小精确）→ 勾选后
 * gettemplatevariable 取 sign + api/sharedownload 懒取直链。
 * 2026-12-22 本地实测：免登录可验码、列目录（该分享 1 文件
 * NANA Vol_01.pdf 464,284,252 字节）；取直链匿名不行——
 * gettemplatevariable errno=-6、sharedownload errno=2/113，
 * 必须先在浏览器登录百度网盘（BDUSS），未登录明确提示不假装。
 * Cookie/randsk/直链只在内存，日志只记计数/文件名/大小/errno。
 */
import util from '@ohos.util';
import webview from '@ohos.web.webview';
import { HttpClient, RawHttpResponse } from '../utils/HttpClient';
import { formatSize } from '../utils/UrlUtils';
import { logInfo, logWarn } from '../utils/Logger';
import { LOGIN_HINT_BAIDU, logLoginHint } from '../utils/LoginHints';
import { PageMediaCandidate, PageMediaResult } from './PageMediaProbe';
import { QualityOption } from './QualityProbe';

function asRecord(v: Object | undefined): Record<string, Object> | null {
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}
function asString(v: Object | undefined): string {
  if (typeof v === 'string') {
    return v;
  }
  if (typeof v === 'number' && Number.isFinite(v)) {
    return `${v}`;
  }
  return '';
}
function asNumber(v: Object | undefined): number {
  if (typeof v === 'number' && Number.isFinite(v)) {
    return v;
  }
  if (typeof v === 'string') {
    const n: number = parseFloat(v);
    return Number.isFinite(n) ? n : 0;
  }
  return 0;
}
function bodyText(resp: RawHttpResponse): string {
  try {
    return new util.TextDecoder().decodeToString(new Uint8Array(resp.body));
  } catch (e) {
    return '';
  }
}
function bodyJson(resp: RawHttpResponse): Record<string, Object> | null {
  try {
    return asRecord(JSON.parse(bodyText(resp)) as Object);
  } catch (e) {
    return null;
  }
}
/** 百度 sign 解密（分享页同款 RC4 变体）：sign3 用 sign1 解后 base64 */
function decryptSign(sign3: string, sign1: string): string {
  const p: number[] = [];
  for (let q: number = 0; q < 256; q++) {
    p.push(q);
  }
  let o: number = 0;
  for (let q: number = 0; q < 256; q++) {
    o = (o + p[q] + sign1.charCodeAt(q % sign1.length)) % 256;
    const t: number = p[q];
    p[q] = p[o];
    p[o] = t;
  }
  let j: number = 0;
  o = 0;
  const bytes: number[] = [];
  for (let q: number = 0; q < sign3.length; q++) {
    j = (j + 1) % 256;
    o = (o + p[j]) % 256;
    const t: number = p[j];
    p[j] = p[o];
    p[o] = t;
    bytes.push((sign3.charCodeAt(q) ^ p[(p[j] + p[o]) % 256]) & 0xff);
  }
  return new util.Base64Helper().encodeToStringSync(new Uint8Array(bytes));
}

const UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';
const HOST: string = 'https://pan.baidu.com';
const COMMON_Q: string = 'channel=chunlei&web=1&app_id=250528&clienttype=0';

class QueueItem {
  dir: string = '';
  depth: number = 0;
  prefix: string = '';
}

export class BaiduShare {
  static isShareHost(host: string): boolean {
    const h: string = (host ?? '').toLowerCase();
    return h === 'pan.baidu.com' || h.endsWith('.pan.baidu.com');
  }

  private surl: string = '';
  private pwd: string = '';
  private shareId: string = '';
  private shareUk: string = '';
  private randsk: string = '';
  /** 会话 Cookie（name=value 只在内存，含浏览器登录态 BDUSS 若有） */
  private cookies: Map<string, string> = new Map<string, string>();
  lastError: string = '';

  private static sessions: Map<string, BaiduShare> = new Map<string, BaiduShare>();

  static isLazyUrl(url: string): boolean {
    return url.startsWith('baidu://share/');
  }

  private cookieHeader(): string {
    const parts: string[] = [];
    this.cookies.forEach((v: string, k: string) => {
      parts.push(`${k}=${v}`);
    });
    return parts.join('; ');
  }

  private headers(form: boolean = false): Record<string, string> {
    const h: Record<string, string> = {
      'User-Agent': UA,
      'Referer': `${HOST}/s/1${this.surl}`
    };
    const cookie: string = this.cookieHeader();
    if (cookie.length > 0) {
      h['Cookie'] = cookie;
    }
    if (form) {
      h['Content-Type'] = 'application/x-www-form-urlencoded';
    }
    return h;
  }

  private absorbCookies(resp: RawHttpResponse): void {
    for (const key of Object.keys(resp.headers)) {
      if (key.toLowerCase() !== 'set-cookie') {
        continue;
      }
      // 多个 Set-Cookie 可能被合并，逐段取 name=value 首段
      const raw: string = resp.headers[key];
      const re: RegExp = /(?:^|,\s*)([A-Za-z0-9_]+)=([^;,]*)/g;
      let m: RegExpExecArray | null = re.exec(raw);
      while (m !== null) {
        if (m[2].length > 0) {
          this.cookies.set(m[1], m[2]);
        }
        m = re.exec(raw);
      }
    }
  }

  private async get(url: string): Promise<RawHttpResponse> {
    const resp: RawHttpResponse = await HttpClient.fetchRaw(
      url, 'GET', this.headers(), '', 5);
    this.absorbCookies(resp);
    return resp;
  }

  private async postForm(url: string, body: string): Promise<RawHttpResponse> {
    const resp: RawHttpResponse = await HttpClient.fetchRaw(
      url, 'POST', this.headers(true), body, 0);
    this.absorbCookies(resp);
    return resp;
  }

  /** 验提取码 + 读分享页 locals-data 拿 shareid/share_uk */
  private async openShare(): Promise<boolean> {
    // 浏览器里已登录百度网盘时带上登录态（取直链必需），只在内存
    try {
      const webCookie: string =
        webview.WebCookieManager.fetchCookieSync(`${HOST}/`) || '';
      for (const part of webCookie.split(';')) {
        const eq: number = part.indexOf('=');
        if (eq > 0) {
          this.cookies.set(part.substring(0, eq).trim(),
            part.substring(eq + 1).trim());
        }
      }
    } catch (e) { /* 无登录态继续匿名列目录 */ }
    await this.get(`${HOST}/s/1${this.surl}` +
      (this.pwd.length > 0 ? `?pwd=${encodeURIComponent(this.pwd)}` : ''));
    if (this.pwd.length > 0) {
      const resp: RawHttpResponse = await this.postForm(
        `${HOST}/share/verify?surl=${encodeURIComponent(this.surl)}&${COMMON_Q}`,
        `pwd=${encodeURIComponent(this.pwd)}&vcode=&vcode_str=`);
      const data: Record<string, Object> | null = bodyJson(resp);
      const errno: number = data !== null ? asNumber(data['errno']) : -1;
      this.randsk = data !== null ? asString(data['randsk']) : '';
      if (errno !== 0) {
        logWarn(`[r881] baidu verify failed errno=${errno}`);
        this.lastError = '百度网盘提取码不正确或分享已失效，请确认链接后重试';
        return false;
      }
    }
    const page: RawHttpResponse = await this.get(`${HOST}/s/1${this.surl}`);
    const html: string = bodyText(page);
    const m: RegExpExecArray | null =
      /id="locals-data"[^>]*>\s*(\{[\s\S]*?\})\s*<\/script>/.exec(html);
    let locals: Record<string, Object> | null = null;
    if (m !== null) {
      try {
        locals = asRecord(JSON.parse(m[1]) as Object);
      } catch (e) {
        locals = null;
      }
    }
    if (locals !== null) {
      this.shareId = asString(locals['shareid']);
      this.shareUk = asString(locals['share_uk']);
    }
    if (this.shareId.length === 0 || this.shareUk.length === 0) {
      logWarn('[r881] baidu locals missing shareid/share_uk');
      this.lastError = this.pwd.length === 0 ?
        '该百度分享需要提取码，请把提取码加到链接后重试（如链接后加 ?pwd=提取码）' :
        '百度网盘分享解析失败：链接可能已失效';
      return false;
    }
    return true;
  }

  private async listDir(dir: string, root: boolean):
    Promise<Record<string, Object>[] | null> {
    const q: string = `uk=${encodeURIComponent(this.shareUk)}` +
      `&shareid=${encodeURIComponent(this.shareId)}` +
      (root ? '&root=1' : `&dir=${encodeURIComponent(dir)}`) +
      `&web=1&page=1&num=100&order=time&desc=1&${COMMON_Q}`;
    const resp: RawHttpResponse = await this.get(`${HOST}/share/list?${q}`);
    const data: Record<string, Object> | null = bodyJson(resp);
    const errno: number = data !== null ? asNumber(data['errno']) : -1;
    if (data === null || errno !== 0) {
      logWarn(`[r881] baidu list failed HTTP ${resp.code} errno=${errno}`);
      return null;
    }
    const listRaw: Object | undefined = data['list'];
    const list: Object[] = Array.isArray(listRaw) ? listRaw as Object[] : [];
    const out: Record<string, Object>[] = [];
    for (const raw of list) {
      const rec: Record<string, Object> | null = asRecord(raw);
      if (rec !== null) {
        out.push(rec);
      }
    }
    return out;
  }

  static async resolve(shareUrl: string,
    isCancelled: () => boolean = (): boolean => false): Promise<PageMediaResult | null> {
    const m: RegExpExecArray | null = /\/s\/1?([A-Za-z0-9_-]+)/.exec(shareUrl);
    if (m === null) {
      return null;
    }
    const pwdMatch: RegExpExecArray | null = /[?&]pwd=([^&#]+)/.exec(shareUrl);
    const self: BaiduShare = new BaiduShare();
    self.surl = m[1];
    self.pwd = pwdMatch !== null ? decodeURIComponent(pwdMatch[1]) : '';
    try {
      if (!await self.openShare()) {
        const failed: PageMediaResult = new PageMediaResult();
        failed.pageUrl = shareUrl;
        failed.noteText = self.lastError;
        return failed;
      }
      const result: PageMediaResult = new PageMediaResult();
      result.pageUrl = shareUrl;
      const queue: QueueItem[] = [new QueueItem()];
      let requests: number = 0;
      let scanned: number = 0;
      while (!isCancelled() && queue.length > 0 && requests < 60 &&
        scanned < 2000 && result.candidates.length < 200) {
        const current: QueueItem = queue.shift() as QueueItem;
        requests++;
        const list: Record<string, Object>[] | null =
          await self.listDir(current.dir, current.depth === 0);
        if (list === null) {
          return result.candidates.length > 0 ? result : null;
        }
        for (const file of list) {
          scanned++;
          const fsId: string = asString(file['fs_id']);
          const name: string = asString(file['server_filename']);
          if (fsId.length === 0 || name.length === 0) {
            continue;
          }
          if (asNumber(file['isdir']) === 1) {
            if (current.depth < 5) {
              const sub: QueueItem = new QueueItem();
              sub.dir = asString(file['path']);
              sub.depth = current.depth + 1;
              sub.prefix = `${current.prefix}${name}/`;
              if (sub.dir.length > 0) {
                queue.push(sub);
              }
            }
            continue;
          }
          if (result.candidates.length < 200) {
            BaiduShare.pushCandidate(file, self.surl, current.prefix, result);
          }
        }
      }
      if (isCancelled()) {
        logWarn('[r881] baidu resolve cancelled, discard');
        return null;
      }
      BaiduShare.sessions.set(self.surl, self);
      if (result.candidates.length === 0) {
        logWarn(`[r881] baidu no candidates scanned=${scanned}`);
        const failed: PageMediaResult = new PageMediaResult();
        failed.pageUrl = shareUrl;
        failed.noteText = '百度分享里没有可下载文件（可能已失效）';
        return failed;
      }
      result.title = '百度网盘';
      logInfo(`[r881] baidu ok candidates=${result.candidates.length} ` +
        `scanned=${scanned} requests=${requests}`);
      return result;
    } catch (e) {
      logWarn(`[r881] baidu failed: ${(e as Error).message}`);
      return null;
    }
  }

  private static pushCandidate(file: Record<string, Object>, surl: string,
    prefix: string, result: PageMediaResult): void {
    const fsId: string = asString(file['fs_id']);
    const name: string = asString(file['server_filename']);
    const size: number = asNumber(file['size']);
    const dot: number = name.lastIndexOf('.');
    const ext: string = dot > 0 ? name.substring(dot + 1).toLowerCase() : '';
    const candidate: PageMediaCandidate = new PageMediaCandidate();
    candidate.url = `baidu://share/${surl}/${fsId}`;
    candidate.fileName = name;
    candidate.title = name;
    candidate.format = ext;
    candidate.estimatedBytes = size;
    candidate.sizeExact = size > 0;
    candidate.mainVideo = ['mp4', 'mkv', 'mov', 'webm', 'avi', 'flv', 'ts', 'm4v']
      .includes(ext);
    candidate.isAudio = ['mp3', 'm4a', 'aac', 'flac', 'wav', 'ogg', 'opus']
      .includes(ext);
    candidate.kind = candidate.mainVideo ? 'video' :
      (candidate.isAudio ? 'audio' : '');
    const option: QualityOption = new QualityOption();
    option.key = `${result.candidates.length}`;
    option.groupKey = `baidu:${fsId}`;
    option.estimatedBytes = size;
    option.label = prefix + name;
    option.subLabel = `${ext.length > 0 ? ext.toUpperCase() + ' · ' : ''}` +
      `${size > 0 ? formatSize(size) : '大小待下载时确认'}`;
    result.candidates.push(candidate);
    result.options.push(option);
  }

  /**
   * 勾选后懒取直链：gettemplatevariable 取 sign（需浏览器已登录百度，
   * 匿名 errno=-6）→ api/sharedownload 取 dlink。未登录明确失败，
   * 上层提示先在浏览器登录百度网盘，不假装成功。
   */
  static async fetchDirectLink(candidate: PageMediaCandidate): Promise<boolean> {
    const m: RegExpExecArray | null =
      /^baidu:\/\/share\/([A-Za-z0-9_-]+)\/(\d+)$/.exec(candidate.url);
    if (m === null) {
      return candidate.url.startsWith('https://');
    }
    const surl: string = m[1];
    const fsId: string = m[2];
    let self: BaiduShare | undefined = BaiduShare.sessions.get(surl);
    if (self === undefined || self.shareId.length === 0) {
      const rebuilt: PageMediaResult | null =
        await BaiduShare.resolve(`${HOST}/s/1${surl}`);
      self = BaiduShare.sessions.get(surl);
      if (rebuilt === null || self === undefined) {
        logWarn(`[r881] baidu lazy session rebuild failed name=${candidate.fileName}`);
        return false;
      }
    }
    const fields: string = encodeURIComponent('["sign1","sign3","timestamp"]');
    const tpl: RawHttpResponse = await self.get(
      `${HOST}/api/gettemplatevariable?fields=${fields}&bdstoken=&${COMMON_Q}`);
    const tplData: Record<string, Object> | null = bodyJson(tpl);
    const tplErrno: number = tplData !== null ? asNumber(tplData['errno']) : -1;
    const tplResult: Record<string, Object> | null =
      tplData !== null ? asRecord(tplData['result']) : null;
    const sign1: string = tplResult !== null ? asString(tplResult['sign1']) : '';
    const sign3: string = tplResult !== null ? asString(tplResult['sign3']) : '';
    const timestamp: string = tplResult !== null ?
      asString(tplResult['timestamp']) : '';
    if (tplErrno !== 0 || sign1.length === 0 || sign3.length === 0) {
      logWarn(`[r881] baidu lazy need login errno=${tplErrno} name=${candidate.fileName}`);
        logLoginHint(LOGIN_HINT_BAIDU);
      return false;
    }
    const sign: string = decryptSign(sign3, sign1);
    const sekey: string = self.cookies.get('BDCLND') ?? self.randsk;
    const extra: string = JSON.stringify({ sekey: decodeURIComponent(sekey) });
    const body: string = 'encrypt=0&product=share' +
      `&uk=${encodeURIComponent(self.shareUk)}` +
      `&primaryid=${encodeURIComponent(self.shareId)}` +
      `&fid_list=${encodeURIComponent(`[${fsId}]`)}` +
      `&extra=${encodeURIComponent(extra)}`;
    const resp: RawHttpResponse = await self.postForm(
      `${HOST}/api/sharedownload?sign=${encodeURIComponent(sign)}` +
      `&timestamp=${encodeURIComponent(timestamp)}&bdstoken=&${COMMON_Q}`, body);
    const data: Record<string, Object> | null = bodyJson(resp);
    const errno: number = data !== null ? asNumber(data['errno']) : -1;
    const listRaw: Object | undefined = data !== null ? data['list'] : undefined;
    const list: Object[] = Array.isArray(listRaw) ? listRaw as Object[] : [];
    const first: Record<string, Object> | null =
      list.length > 0 ? asRecord(list[0]) : null;
    const dlink: string = first !== null ? asString(first['dlink']) : '';
    if (errno !== 0 || !dlink.startsWith('https://')) {
      logWarn(`[r881] baidu lazy no link errno=${errno} name=${candidate.fileName}`);
      return false;
    }
    candidate.url = dlink;
    candidate.referer = `${HOST}/`;
    // 直链下载须带登录 Cookie，只在内存透传给下载器
    candidate.cookies = self.cookieHeader();
    logInfo(`[r881] baidu lazy ok name=${candidate.fileName} size=${candidate.estimatedBytes}`);
    return true;
  }
}
