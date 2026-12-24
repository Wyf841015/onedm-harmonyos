/**
 * 简化浏览器（原创实现）
 * 复刻原 1DM 内置浏览器的核心：地址栏 + 标签页 + 视频嗅探 + 抓取下载。
 *
 * 关键教训（v1 血泪史，写死在这里别再犯）：
 * - Web 的 src 必须直接读独立的 @State 字符串 currentUrl，绝不能读一个可能返回
 *   undefined 的 getter（currentTab.url 在挂载求值时崩过，TypeError 杀死进程）。
 * - 所有按 currentTabId 查 tab 的地方都要 findIndex + guard idx < 0。
 * - JS 桥回调可能不在 UI 线程，直接改 @State 会闪退，先记到普通字段再 setTimeout 推到主线程。
 *
 * 嗅探（1DM 的做法）：JS hook 不只传 URL，还传页面原请求头和响应正文——
 * XHR 在 load 时把 responseText（m3u8 清单正文）传给原生，fetch 包住 response.text() 拿正文；
 * 原生拿到清单正文后下载时直接用，不用重新拉清单（清单那一跳最容易被 CDN 403）。
 * 再加 onInterceptRequest 网络层拦截（原生 HLS 不走 XHR/fetch）和 video 标签复查。
 */
import { uiMaterial } from '@kit.ArkUI';
import webview from '@ohos.web.webview';
import window from '@ohos.window';
import promptAction from '@ohos.promptAction';
import pasteboard from '@ohos.pasteboard';
import preferences from '@ohos.data.preferences';
import common from '@ohos.app.ability.common';
import media from '@ohos.multimedia.media';
import { Grabber, GrabbedLink } from '../services/Grabber';
import { sanitizeGrabQueueLinks, GrabQueueSanitizeResult, isCaptureNoiseUrl } from '../services/GrabQueueSanitizer';
import { SettingsStore, SEARCH_ENGINES, SearchEngine } from '../services/SettingsStore';
import { AdBlocker } from '../services/AdBlocker';
import { FilterMatch, ResourceType, isExtendedCosmeticSelector } from '../services/FilterEngine';
import { FilterSourceStore } from '../services/FilterSourceStore';
import { PasswordStore } from '../services/PasswordStore';
import { CapturedLinksStore } from '../services/CapturedLinksStore';
import { HistoryStore } from '../services/HistoryStore';
import { SiteSettingsStore, SiteSettings } from '../services/SiteSettingsStore';
import { UrlAppMappingStore, UrlAppMapping } from '../services/UrlAppMappingStore';
import { ShortcutStore, ShortcutItem } from '../services/ShortcutStore';
import { BookmarkStore } from '../services/BookmarkStore';
import { MediaHelper } from '../services/MediaHelper';
import { Theme } from '../services/Theme';
import { NavStore } from '../services/NavStore';
import { HttpClient, RawHttpResponse, ERR_MAIN_DOC_ABORTED } from '../utils/HttpClient';
import { SniffRuleManager, SniffSiteOverride } from '../services/SniffRuleManager';
import { tryRouteShareUrl } from '../services/ShareRoute';
import { ShareParser, ShareParseResult } from '../services/ShareParser';
import { ShareParseSession, getHostYtExtractor } from '../services/ShareParseSession';
import { ShareCandidateDispatcher } from '../services/ShareCandidateDispatcher';
import { ShareParseDialog, ShareResultDialog } from '../components/TaskDialogs';
import { GlassConfirmDialog } from '../components/GlassDialog';
import { StrongSniffStore } from '../services/StrongSniff';
import { DouyuLive, DouyuRateCandidate } from '../services/DouyuLive';
import { HuyaLive, HuyaRateInfo } from '../services/HuyaLive';
import { WebViewFetcher } from '../services/WebViewFetcher';
import { BrowserGateHosts } from '../services/BrowserGateHosts';
import { NavWebFetcher } from '../services/NavWebFetcher';
import { formatSize, isHashLikeName, isGenericMediaName, fallbackMediaName, guessFileName, hostOf, registrableDomain, redirectorTarget, sameUrl, isMediaContentType, isM3u8ContentType, encodeUrlForLoad, isHlsTechName, hlsTitleFileName, titleAsPrefix, isStubMediaName, hostnameOf } from '../utils/UrlUtils';
import { logInfo, logWarn, redactUrlForLog } from '../utils/Logger';
import { LOGIN_HINT_YOUTUBE_AGE, logLoginHint } from '../utils/LoginHints';
import { calcMenuWidth } from '../utils/MenuWidth';
import { MountTrace } from '../utils/MountTrace';
import { Immersive, AvoidAreaSize } from '../services/Immersive';

/** 安全 DNS（DoH）服务器：阿里公共 DoH，国内可达、无需账号 */
const DOH_SERVER: string = 'https://dns.alidns.com/dns-query';

/**
 * r633：主文档 CSP 剥离第一道防线——媒体/二进制/非 HTML 文档扩展名黑名单。
 * 地址栏直点 .mp4/.zip 时 isMainFrame 也为 true，强力嗅探开着绝不能把大文件
 * 当主文档代发拉进内存：判定阶段命中即返回 null 放行内核/下载器（返回响应后
 * 无法再放行，必须在判定阶段挡）。剥 Query/Fragment 后匹配路径后缀。
 */
const MAIN_DOC_BLOCKED_EXTS: string[] = [
  '.mp4', '.mkv', '.webm', '.avi', '.mov', '.flv', '.wmv', '.m4v', '.3gp',
  '.ts', '.m2ts', '.mts', '.m3u8', '.mpd',
  '.mp3', '.flac', '.wav', '.ogg', '.m4a', '.aac', '.opus',
  '.zip', '.rar', '.7z', '.tar', '.gz', '.bz2', '.xz', '.tgz',
  '.apk', '.hap', '.exe', '.msi', '.dmg', '.pkg', '.iso', '.img', '.bin',
  '.deb', '.rpm', '.pdf', '.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx', '.epub',
  '.jpg', '.jpeg', '.png', '.gif', '.webp', '.avif', '.svg', '.ico', '.bmp',
  '.woff', '.woff2', '.ttf', '.otf', '.eot',
  '.json', '.xml', '.txt', '.css', '.js', '.wasm'
];

/** r633：主文档代发正文上限 5MB（第二道防线，流式累计超限立即 destroy） */
const MAIN_DOC_MAX_BODY_BYTES: number = 5 * 1024 * 1024;

/**
 * r716④：广告源头拦截的高置信域名表（默认关，受 sniffAdSourceBlock 控制）。
 * 只放"确定是广告、绝不可能是视频源"的域名，避免误拦正片。不含任何视频 CDN。
 */
const AD_SOURCE_HOSTS: string[] = [
  'googlesyndication.com', 'doubleclick.net', 'googleadservices.com',
  'adservice.google.com', 'pagead2.googlesyndication.com', 'amazon-adsystem.com',
  'adnxs.com', 'criteo.com', 'taboola.com', 'outbrain.com', 'scorecardresearch.com',
  'googletagmanager.com', 'google-analytics.com', 'ads-twitter.com', 'ads.facebook.com'
];

/**
 * 注入页面的嗅探脚本：hook XHR/fetch + 扫描 video 标签。
 * 1DM 的做法：包住 setRequestHeader，把页面给视频请求加的头记下来；
 * 响应回来时把 m3u8 清单正文（responseText / response.text()）也传给原生，
 * 这样下载时直接用浏览器拉到的清单，不用重新拉（最容易 403 的那一跳就省了）。
 * fetch 的 init.headers 也记下来，一起传给原生，下载时原样带上。
 */
interface PageProbeVideo {
  d: number;
  w: number;
  h: number;
  s: string;
  /** readyState：0=没有数据，1=有元数据，2=能播放当前帧…（一直 0 就是数据/清单没拿到） */
  r: number;
  /** MediaError.code：1=中止 2=网络错 3=解码错 4=格式/源不支持（4 多为编解码或 CORS） */
  e: number;
}

interface PageProbeInfo {
  t: string;
  b: string;
  u: string[];
  v: PageProbeVideo[];
}

const SNIFF_SCRIPT: string = `(function () {
  if (window.__onedmHooked) return;
  // r88：Cloudflare 验证页不装钩子。验证要靠原生 fetch/XHR 把结果发回服务端，
  // 改过的函数会被机器人检测认出来，验证发不出去就一直卡在“验证成功、等响应”。
  // 验证页本来也没有视频可嗅。注意：不设 __onedmHooked，这样验证通过后
  // 若是同文档切回正片内容、脚本被重新注入时还能再装钩子。
  try {
    var _ct = document.title || '';
    var _cb = '';
    // r942：innerText 强制布局改 textContent 截断（只用前 2000 字判验证页）
    try { _cb = ((document.body && document.body.textContent) || '').substring(0, 2000); } catch (e) {}
    if (!_cb) { try { _cb = ((document.documentElement && document.documentElement.textContent) || '').substring(0, 2000); } catch (e2) {} }
    // B-M10：正文仅出现 Cloudflare 字样（如页脚）不算验证页，须与验证特征同现；
    // 标题命中或正文强特征（正在进行安全验证/Checking your browser 等）才跳过钩子。
    var _cbf = _cb.substring(0, 2000);
    var _isCf = _ct.indexOf('安全验证') >= 0 ||
      _ct.indexOf('Just a moment') >= 0 || _ct.indexOf('Attention Required') >= 0 ||
      _cbf.indexOf('正在进行安全验证') >= 0 ||
      _cbf.indexOf('Checking your browser') >= 0 ||
      _cbf.indexOf('验证您不是自动程序') >= 0 ||
      (_cbf.indexOf('Cloudflare') >= 0 &&
        (_cbf.indexOf('Ray ID') >= 0 || _cbf.indexOf('Just a moment') >= 0 ||
         _cbf.indexOf('Attention Required') >= 0));
    if (_isCf) return;
  } catch (e) {}
  window.__onedmHooked = true;
  // r944 B站登录风控/极验会指纹检测被改过的 fetch/XHR/Worker（同 r88
  // Cloudflare 口径）：bilibili.com 页不装网络钩子，只留 DOM 视频扫描
  // 与 WebFetch；抓取靠 onInterceptRequest 网络层 + DOM，候选不丢。
  var __onedmBili = false;
  try { __onedmBili = /(^|\.)bilibili\.com$/i.test(location.hostname || ''); } catch (e) {}
  var __onedmFetchAborts = {};
  // 报一次浏览器真实 UA 给下载器（备份：onPageEnd 的 runJavaScript 万一抓不到，这里还有一道）
  try { if (navigator.userAgent) { JSInterface.onUserAgent(navigator.userAgent); } } catch (e) {}
  var reported = {};
  // B-M13：嗅探缓存上限 256 条 FIFO 淘汰，直播长开不再无限累积请求头/清单正文。
  var reportedKeys = [];
  function headersToJson(h) {
    try {
      if (!h) return '';
      if (typeof h === 'string') return h;
      if (typeof Headers !== 'undefined' && h instanceof Headers) {
        var o = {};
        h.forEach(function (v, k) { o[k] = v; });
        return JSON.stringify(o);
      }
      if (Array.isArray(h)) {
        var o2 = {};
        h.forEach(function (pair) { if (pair && pair.length >= 2) o2[pair[0]] = pair[1]; });
        return JSON.stringify(o2);
      }
      return JSON.stringify(h);
    } catch (e) { return ''; }
  }
  // r716①：对齐 1DM 的扩展名表（原 4 种 → 17 种），让 flv/mkv/m4v/3gp/ts/m4s 等直链也上报。
  // .ts/.m4s 作为分片不在 JS 层逐片上报（分片地址由原生层按清单展开处理，避免刷屏）。
  function isMediaUrl(url) {
    if (typeof url !== 'string') return false;
    if (!/\\.(m3u8|mpd|mp4|webm|mov|m4v|flv|mkv|3gp|3g2|mpg|mpeg|avi|wmv|ts|m4s|mp3|m4a|aac|flac|ogg|wav|vtt|srt|ass)(\\?|#|$)/i.test(url)) return false;
    // 分片上报层排除（r583 收紧）：.ts/.m4s 只在带明确分片特征时才挡——
    // 文件名含 seg/segment/chunk/frag/part+数字、纯数字主名、主名以 -数字/_数字 结尾、
    // 或路径含 segments/chunks 目录。整文件 .ts（如 movie.ts、video2024.ts）照常上报，
    // 拿不准的保留（宁可候选多一条，不误杀整片）。
    if (/\\.(ts|m4s)(\\?|#|$)/i.test(url)) {
      var _path = url.split('?')[0].split('#')[0].toLowerCase();
      var _base = _path.substring(_path.lastIndexOf('/') + 1);
      var _stem = _base.replace(/\\.(ts|m4s)$/, '');
      // B-M11：seg001/chunk12/part01 等无分隔符分片名同样排除；词首锚定
      // （行首或 -/_ 后）防 depart1 类整文件误伤，video2024.ts 仍上报。
      if (/(^|[-_])(seg|segment|chunk|frag|fragment|part)[-_]\\d+/.test(_stem) ||
          /(^|[-_])(seg|segment|chunk|frag|fragment|part)\\d+([-_]|$)/.test(_stem) ||
          /^\\d+$/.test(_stem) ||
          /[-_]\\d{1,6}$/.test(_stem) ||
          _path.indexOf('/segments/') >= 0 || _path.indexOf('/chunks/') >= 0) return false;
    }
    return true;
  }
  function report(url, headersJson, playlistText) {
    // 正文是 #EXTM3U 清单就是 HLS，哪怕地址里不带 .m3u8 后缀也要认：
    // 有些站的流地址是无后缀的干净地址（带签名的动态地址），只看后缀会把正片漏掉，
    // 只嗅到带后缀的预览片。没正文时仍按后缀认，避免把所有请求都报上来。
    // 593第7批B(原185)：非空内容变化才重报，保留未随本次请求传入的旧字段。
    headersJson = headersJson || '';
    playlistText = playlistText || '';
    var prev = reported[url];
    var isPlaylist = typeof playlistText === 'string' && playlistText.trim().indexOf('#EXTM3U') === 0;
    var wasPlaylist = prev && typeof prev.p === 'string' && prev.p.trim().indexOf('#EXTM3U') === 0;
    if (!isMediaUrl(url) && !isPlaylist && !wasPlaylist) return;
    if (prev) {
      // B-M12：只发送本次真正变化的字段——仅请求头更新时不再重报旧清单
      // 正文（原生侧非空才合并，空串不覆盖已有值）；type 仍按缓存清单判定。
      var sendHeaders = '';
      var sendPlaylist = '';
      if (headersJson.length > 0 && headersJson !== prev.h) {
        prev.h = headersJson;
        sendHeaders = headersJson;
      }
      if (playlistText.length > 0 && playlistText !== prev.p) {
        prev.p = playlistText;
        sendPlaylist = playlistText;
      }
      if (!sendHeaders && !sendPlaylist) return;
      headersJson = sendHeaders;
      playlistText = sendPlaylist;
    } else {
      reported[url] = { h: headersJson, p: playlistText };
      reportedKeys.push(url);
      while (reportedKeys.length > 256) {
        var evicted = reportedKeys.shift();
        if (evicted !== url) delete reported[evicted];
      }
    }
    try {
      // B-L3：.M3U8 大写扩展名同样判 HLS（与 isMediaUrl 的 i 标志一致）
      var knownPlaylist = playlistText || (prev ? prev.p : '');
      var type = (/\\.m3u8(\\?|#|$)/i.test(url) || (typeof knownPlaylist === 'string' && knownPlaylist.trim().indexOf('#EXTM3U') === 0)) ? 'm3u8' : 'video';
      if (type === 'm3u8' || url.split('?')[0].toLowerCase().indexOf('.mpd') >= 0) { window.__onedmSawManifest = true; }
      JSInterface.onMediaFound(url, type, headersJson, playlistText);
    } catch (e) {}
  }
  // video 标签的 src 直接报给原生，不走 report() 的后缀检查：原生 HLS 的流地址
  // 可能无后缀，report() 没正文会直接丢掉。blob:/data: 不是可下载地址，跳过。
  // 报上去后抓取时再拉正文认是不是清单（r81 的 needPlaylist 已含无后缀候选）。
  // 小尺寸的 video（广告缩略图，如页面下方并排的 LIVE）不报：主播放器接近满宽，
  // 缩略图只有一两百宽；报上来会把广告当主视频抓下来。
  function reportVideoSrc(url, el) {
    if (!url || url.indexOf('blob:') === 0 || url.indexOf('data:') === 0) return;
    try {
      if (el) {
        // B-M17：source 元素自身宽度恒 0，按所属 video 判定小尺寸。
        var owner = el;
        try {
          if (el.tagName === 'SOURCE' && el.parentElement) owner = el.parentElement;
        } catch (eOwner) {}
        var w = 0;
        try { w = owner.getBoundingClientRect ? owner.getBoundingClientRect().width : (owner.clientWidth || 0); } catch (e) {}
        // B-M14：窄布局主播放器（宽视口下不足 1/3 但绝对宽度不小）不再误杀；
        // 仅相对窄且绝对宽 <200 的缩略播放器才丢，未布局 w=0 照常上报。
        if (w > 0 && w < 200 && window.innerWidth > 0 && w < window.innerWidth * 0.33) return;
      }
    } catch (e) {}
    // r537：type 报 'domvideo' 带上来源——这是 <video> 元素真正在用的源，
    // 原生侧据此打 domVideo 标记（清单探测放行、列表页广告降权的判据之一）
    try { JSInterface.onMediaFound(url, 'domvideo', '', ''); } catch (e) {}
  }
  // r716②：对齐 1DM「所有 XHR/fetch 响应正文过筛」——JSON/HTML 里嵌的流地址提前挖出来。
  // 只挖 http(s) 直链且后缀是媒体格式（含无后缀 .m3u8 内容另走 isPlaylist 判定），
  // 去重后逐条走 report()，天然继承 report 的后缀/清单检查与原生侧去重节流。
  var minedSeen = {};
  var minedSeenKeys = [];
  // r637：深度嗅探——仅文本/JSON 类 Content-Type 才扫描（图片/字体/视频二进制
  // 绝不转字符串扫，防卡顿）；无 CT 时靠下方 NUL 检测兜底。正则来自规则库
  // bodyScanRegex（注入时替换占位符），编译失败回退内置式；try-catch+次数上限防 ReDoS。
  // r691-28：正文挖出的地址仅同源时完整继承原请求头
  // r691-28：不同协议、主机、端口均按跨源处理，同站子域不再豁免
  // r691-28：复用 scopedFinalHeaders 的敏感头过滤规则，解析异常返回空串
  function scopedMinedHeaders(headersJson, sourceUrl, targetUrl) {
    try {
      if (!headersJson ||
          typeof sourceUrl !== 'string' ||
          typeof targetUrl !== 'string' ||
          !sourceUrl.trim() ||
          !targetUrl.trim()) {
        return '';
      }
      var src = new URL(sourceUrl, location.href);
      var dst = new URL(targetUrl, src.href);
      // r691-28：拒绝不透明源，避免两个 null origin 被误判为同源
      if (!src.origin || !dst.origin ||
          src.origin === 'null' || dst.origin === 'null') {
        return '';
      }
      return scopedFinalHeaders(headersJson, src.href, dst.href);
    } catch (e) {
      return '';
    }
  }
  // 自检修复A组：跨源重定向必须剥敏感头，即使同站也不能把原请求凭据错绑到新目标。
  function scopedFinalHeaders(headersJson, origUrl, finalUrl) {
    try {
      if (!headersJson) return '';
      if (!finalUrl || finalUrl === origUrl) return headersJson;
      var src = new URL(origUrl, location.href);
      var dst = new URL(finalUrl, src.href);
      if (src.origin === dst.origin) return headersJson;
      var obj = JSON.parse(headersJson);
      if (!obj || typeof obj !== 'object' || Array.isArray(obj)) return '';
      var out = Object.create(null);
      Object.keys(obj).forEach(function (k) {
        var n = k.trim().toLowerCase();
        var sensitive = n === 'cookie' || n === 'authorization' ||
          n === 'proxy-authorization' || n.indexOf('token') >= 0 ||
          n.indexOf('secret') >= 0 || n.indexOf('password') >= 0 ||
          n.indexOf('api-key') >= 0 || n.indexOf('auth') >= 0;
        if (!sensitive) out[k] = obj[k];
      });
      return JSON.stringify(out);
    } catch (e) { return ''; }
  }
  // B-M23：有界提取 JSON 字符串叶子供挖 URL——限深/限节点/限长，
  // 不再对大嵌套对象全量 JSON.stringify 后才截断。
  function boundedJsonText(data) {
    var parts = [];
    var total = 0;
    var budget = 2000;
    function walk(val, depth) {
      if (budget <= 0 || total > 131072 || depth > 6 || val === null || val === undefined) return;
      budget--;
      if (typeof val === 'string') {
        var t = val.length > 4096 ? val.substring(0, 4096) : val;
        parts.push(t);
        total += t.length + 1;
        return;
      }
      if (typeof val !== 'object') return;
      if (Array.isArray(val)) {
        for (var i = 0; i < val.length && budget > 0; i++) walk(val[i], depth + 1);
        return;
      }
      var seen = 0;
      for (var k in val) {
        if (budget <= 0 || seen >= 200) break;
        seen++;
        if (k.length <= 4096) { parts.push(k); total += k.length + 1; }
        walk(val[k], depth + 1);
      }
    }
    try { walk(data, 0); } catch (e) {}
    var out = parts.join(' ');
    return out.length > 131072 ? out.substring(0, 131072) : out;
  }
  function mineBodyUrls(text, headersJson, contentType, sourceUrl) {
    if (!__BODY_MINE__ || typeof text !== 'string' || text.length < 8) return;
    var ct = String(contentType || '').split(';')[0].trim().toLowerCase();
    if (ct && ct.indexOf('json') < 0 && ct.indexOf('text/') !== 0 &&
        ct.indexOf('javascript') < 0 && ct.indexOf('xml') < 0 &&
        ct.indexOf('xhtml') < 0) return;
    // r942：上限 512KB -> 128KB，且不再同步整段扫描——32KB 切片经
    // requestIdleCallback（无则 setTimeout 0）逐片挖，页面主线程
    // 每片只付一小段正则+反转义，滚动/播放不再被接口响应堵住。
    var body = text.length > 131072 ? text.substring(0, 131072) : text;
    // 二进制响应跳过（含大量 NUL 字节的不是文本接口）
    var nul = 0;
    for (var i = 0; i < body.length && i < 4096; i++) { if (body.charCodeAt(i) === 0) nul++; }
    if (nul > 8) return;
    var state = { pos: 0, count: 0, iter: 0 };
    function schedule() {
      if (typeof requestIdleCallback === 'function') {
        requestIdleCallback(scanChunk, { timeout: 500 });
      } else {
        setTimeout(scanChunk, 0);
      }
    }
    function scanChunk() {
      try {
        var end = Math.min(state.pos + 32768, body.length);
        var chunk = body.substring(state.pos, end);
        // r638 深度反转义：Unicode 转义、反斜杠转义、&amp; 先还原再匹配，
        // 否则藏在 JSON 接口里的转义播放地址挖不到。反斜杠一律用
        // String.fromCharCode(92) 拼装、源码零反斜杠字面量（模板字符串
        // 会吃掉一层转义）。占位符只出现一次赋局部变量，云端
        // bodyScanRegex 真实生效。
        var BS = String.fromCharCode(92);
        chunk = chunk.replace(new RegExp(BS + BS + 'u([0-9a-fA-F]{4})', 'g'), function (mm, hex) {
          return String.fromCharCode(parseInt(hex, 16));
        }).split(BS + '/').join('/').replace(/&amp;/g, '&');
        var re = null;
        var scanReSrc = __BODY_SCAN_REGEX__;
        try {
          if (scanReSrc) re = new RegExp(scanReSrc, 'gi');
        } catch (eRe) { re = null; }
        if (!re) {
          re = /https?:\\/\\/[^\\s"'<>\\\\]+?\\.(m3u8|mpd|mp4|flv|m4s)(?:\\?[^\\s"'<>\\\\]*)?/gi;
        }
        var m;
        while ((m = re.exec(chunk)) !== null && state.count < 8 && state.iter < 64) {
          var u = m[0];
          if (!u) { re.lastIndex++; continue; }
          // B-M15：去重记已报请求头签名——后到接口带更新的头时重报，
          // 不再被首次无头上报永久挡住；同头重复仍去重（切片重叠区
          // 的重复命中也靠这里挡掉，不计入 iter 配额）。
          var minedHeaders = scopedMinedHeaders(headersJson || '', sourceUrl || '', u);
          if (minedSeen[u] !== undefined &&
              (!minedHeaders || minedSeen[u] === minedHeaders)) continue;
          state.iter++;
          if (minedSeen[u] === undefined) {
            minedSeenKeys.push(u);
            while (minedSeenKeys.length > 512) delete minedSeen[minedSeenKeys.shift()];
          }
          minedSeen[u] = minedHeaders;
          state.count++;
          // 带原请求头上报：签名站挖出的地址没头容易 403
          report(u, minedHeaders, '');
        }
        if (end < body.length && state.count < 8 && state.iter < 64) {
          // 下一片回退 2KB 重叠，跨界 URL/转义序列在下一片完整出现
          state.pos = Math.max(0, end - 2048);
          schedule();
        }
      } catch (e) {}
    }
    schedule();
  }
  // r86 原版 1DM 的做法：响应一到就按 Content-Type 认媒体，不等 body 被读成 text。
  // 播放器用 arrayBuffer() 读清单时 text() 不会被调，无后缀地址靠正文认不到；
  // 但响应的 Content-Type（application/vnd.apple.mpegurl、video/* 等）一到就能认。
  // 直接报给原生（带 contentType），不走 report() 的后缀/正文检查。
  function isMediaContentType(ct) {
    if (!ct) return false;
    var c = String(ct).split(';')[0].trim().toLowerCase();
    if (c.indexOf('video/') === 0 || c.indexOf('audio/') === 0) return true;
    return c === 'application/vnd.apple.mpegurl' || c === 'application/x-mpegurl' ||
      c === 'application/vnd.apple.mpegurl.audio' || c === 'video/x-mpegurl' ||
      c === 'audio/x-mpegurl' || c === 'audio/mpegurl' || c === 'application/mpegurl' ||
      c === 'application/octet-stream-m3u8' || c === 'application/dash+xml' ||
      c === 'video/vnd.mpeg.dash.mpd' || c === 'audio/vnd.mpeg.dash.mpd' ||
      c === 'video/vnd.3gpp.mpd' || c === 'audio/vnd.3gpp.mpd';
  }
  function reportMedia(url, contentType, headersJson) {
    if (!url || !isMediaContentType(contentType)) return;
    // B-M16：按 MIME 上报同样过分片过滤——video/mp2t 的 .ts/.m4s 分片
    // 不再逐片调原生桥（与 report/isMediaUrl 同口径）。
    if (/\\.(ts|m4s)(\\?|#|$)/i.test(url) && !isMediaUrl(url)) return;
    try {
      var t = String(contentType).toLowerCase().indexOf('mpegurl') >= 0 || /\\.m3u8(\\?|#|$)/i.test(url) ? 'm3u8' : 'video';
      if (t === 'm3u8' || String(contentType).toLowerCase().indexOf('dash') >= 0 ||
          url.split('?')[0].toLowerCase().indexOf('.mpd') >= 0) { window.__onedmSawManifest = true; }
      JSInterface.onMediaFound(url, t, headersJson || '', '', contentType);
    } catch (e) {}
  }
  // r587：无后缀直链——Content-Disposition attachment，或 >1MB 的二进制/媒体
  // MIME（排除 html/json/js/css/图片），提取文件名上报候选。响应头只能从
  // XHR/fetch 钩子拿（onInterceptRequest 只有请求），故只走这两路。
  var attachSeen = {};
  function reportAttachment(url, cd, ct, len, headersJson) {
    try {
      if (!url || attachSeen[url]) return;
      var c = String(ct || '').split(';')[0].trim().toLowerCase();
      var isAttach = /attachment/i.test(cd || '');
      var binaryMime = c.indexOf('video/') === 0 || c.indexOf('audio/') === 0 ||
        c === 'application/octet-stream' || c === 'application/zip' ||
        c === 'application/x-zip-compressed' || c === 'application/pdf' ||
        c === 'application/x-rar-compressed' || c === 'application/x-7z-compressed' ||
        c === 'application/x-tar' || c === 'application/gzip';
      if (!isAttach && !(binaryMime && len > 1048576)) return;
      if (!isAttach && (c.indexOf('text/') === 0 || c.indexOf('image/') === 0)) return;
      // 593第7批B(原305)：模板字符串中的正则反斜杠双重转义。
      var fileName = '';
      var mStar = /filename\\*\\s*=\\s*[^']*'[^']*'([^;]+)/i.exec(cd || '');
      // B-L4：引号内的分号是文件名的一部分（filename="part;01.zip"），先认带引号形式并反转义
      var mQuoted = /filename\\s*=\\s*"((?:\\\\.|[^"\\\\])*)"/i.exec(cd || '');
      var mPlain = /filename\\s*=\\s*([^";]+)/i.exec(cd || '');
      if (mStar) { try { fileName = decodeURIComponent(mStar[1].trim()); } catch (e) { fileName = mStar[1].trim(); } }
      else if (mQuoted) { fileName = mQuoted[1].replace(/\\\\(.)/g, '$1').trim(); }
      else if (mPlain) { fileName = mPlain[1].trim(); }
      attachSeen[url] = 1;
      JSInterface.onAttachmentFound(url, fileName, headersJson || '', c, len || 0);
    } catch (e) {}
  }
  function scanVideos() {
    try {
      document.querySelectorAll('video source, video').forEach(function (el) {
        var s = el.currentSrc || el.src;
        if (s) reportVideoSrc(s, el);
      });
    } catch (e) {}
  }
  try {
    if (!__onedmBili) {
    var origSetHeader = XMLHttpRequest.prototype.setRequestHeader;
    XMLHttpRequest.prototype.setRequestHeader = function (header, value) {
      try {
        if (!this.headers) this.headers = {};
        // B-M18：同名请求头（大小写不敏感）按浏览器实际发送口径逗号合并，
        // 不再只保留最后一次值。
        var existingKey = null;
        for (var hk in this.headers) {
          if (hk.toLowerCase() === String(header).toLowerCase()) { existingKey = hk; break; }
        }
        if (existingKey !== null) {
          this.headers[existingKey] = this.headers[existingKey] + ', ' + value;
        } else {
          this.headers[header] = value;
        }
      } catch (e) {}
      return origSetHeader.apply(this, arguments);
    };
    var origOpen = XMLHttpRequest.prototype.open;
    XMLHttpRequest.prototype.open = function (method, url) {
      try {
        var self = this;
        var u0 = typeof url === 'string' ? url : String(url);
        report(u0, '', '');
        // 593第3批B(337)：同一 XHR 复用 open 时先摘旧监听、清旧请求头，
        // 代次隔离响应，避免正文/头与历史 URL 错绑。
        if (this.__onedmLoadHandler) {
          try { this.removeEventListener('load', this.__onedmLoadHandler); } catch (e) {}
        }
        this.headers = {};
        var xhrGen = (this.__onedmGen || 0) + 1;
        this.__onedmGen = xhrGen;
        // 响应回来时请求头已齐全，还能拿到清单正文，再报一次
        this.__onedmLoadHandler = function () {
          if (self.__onedmGen !== xhrGen) return;
          try {
            // 593第5批C(B368)：原始地址在相对请求或重定向后会导致清单分片解析错基。
            var finalUrl = u0;
            try { finalUrl = self.responseURL || u0; } catch (eUrl) {}
            var h = self.headers ? JSON.stringify(self.headers) : '';
            // 自检修复A组：XHR 响应上报统一使用与最终地址匹配的请求头。
            var hFinal = scopedFinalHeaders(h, u0, finalUrl);
            var text = '';
            var bodyText = '';
            try {
              // responseType 为 ''/'text' 时 responseText 才是文本；arraybuffer/blob 时读它会抛错
              if (!self.responseType || self.responseType === 'text') {
                var rt = self.responseText;
                if (typeof rt === 'string') {
                  bodyText = rt;
                  if (rt.trim().indexOf('#EXTM3U') === 0) {
                    text = rt;
                  }
                }
              }
            } catch (e2) {}
            // responseText 拿不到（播放器用 arraybuffer 读清单）：从 response 的头里认 #EXTM3U 再解码
            if (!text) {
              try {
                var resp = self.response;
                if (resp && resp instanceof ArrayBuffer && resp.byteLength >= 7) {
                  // B-M20：跳过 UTF-8 BOM（EF BB BF）再认 #EXTM3U 头
                  var _bom = (resp.byteLength >= 10 && new Uint8Array(resp, 0, 3)[0] === 0xEF &&
                    new Uint8Array(resp, 0, 3)[1] === 0xBB && new Uint8Array(resp, 0, 3)[2] === 0xBF) ? 3 : 0;
                  var headBytes = new Uint8Array(resp, _bom, 7);
                  var head = '';
                  for (var i = 0; i < 7; i++) { head += String.fromCharCode(headBytes[i]); }
                  if (head === '#EXTM3U') {
                    text = new TextDecoder().decode(resp);
                  }
                }
              } catch (e3) {}
            }
            report(finalUrl, hFinal, text);
            // r716②+r583：正文过筛——传全量 responseText（JSON/HTML 接口），
            // 此前只传清单正文、JSON 响应传的是空串，等于没挖。清单正文已 report 过，不重复挖。
            if (bodyText && bodyText !== text) mineBodyUrls(bodyText, hFinal, (function () { try { return self.getResponseHeader('content-type') || ''; } catch (eCt) { return ''; } })(), finalUrl);
            // B-M19：responseType=json 时 responseText 不可用，序列化 response 对象再挖；
            // 数组先截前 2000 项防大对象全量序列化（与 fetch json() 同口径）。
            if (self.responseType === 'json' && self.response) {
              try {
                mineBodyUrls(boundedJsonText(self.response), hFinal, 'application/json', finalUrl);
              } catch (eJson) {}
            }
            // r86：响应一到就按 Content-Type 报（不等正文），无后缀清单靠它认
            try {
              var ct0 = '';
              try { ct0 = self.getResponseHeader('content-type') || ''; } catch (e4) {}
              if (ct0) reportMedia(finalUrl, ct0, hFinal);
              var cd0 = ''; var cl0 = 0;
              try { cd0 = self.getResponseHeader('content-disposition') || ''; } catch (e6) {}
              try { cl0 = parseInt(self.getResponseHeader('content-length') || '0', 10) || 0; } catch (e7) {}
              reportAttachment(finalUrl, cd0, ct0, cl0, hFinal);
            } catch (e5) {}
          } catch (e) {}
        };
        this.addEventListener('load', this.__onedmLoadHandler);
      } catch (e) {}
      return origOpen.apply(this, arguments);
    };
    var origFetch = window.fetch;
    window.__onedmOrigFetch = origFetch;
    window.fetch = async function (resource, init) {
      var u = '';
      var h = '';
      try {
        // 593第5批C(B392)：旧逻辑漏取 URL 对象地址和 Request 自带请求头。
        if (typeof resource === 'string') {
          u = resource;
        } else if (typeof URL !== 'undefined' && resource instanceof URL) {
          u = resource.href;
        } else {
          u = resource && resource.url ? resource.url : '';
        }
        if (init && init.headers) {
          h = headersToJson(init.headers);
        } else if (resource && resource.headers) {
          h = headersToJson(resource.headers);
        }
        // B-M21：请求前不上报——404/取消的地址不成候选，响应 ok 后再报。
      } catch (e) {}
      // 自检修复A组：等待响应前保存原地址，跨源重定向后剥敏感头。
      var origU = u;
      var response = await origFetch.apply(this, arguments);
      // 593第5批C(B368)：原始地址可能错基，响应上报和正文闭包统一使用最终地址。
      try { u = (response && response.url) || u; } catch (eUrl) {}
      var hFinal = scopedFinalHeaders(h, origU, u);
      // B-M21：仅 2xx 响应上报媒体地址（最终 URL + 按最终地址过滤的头）
      try {
        if (response && response.ok) report(u, hFinal, '');
      } catch (eOk) {}
      // r86：响应一到就按 Content-Type 报（不等 body 被读），无后缀清单靠它认
      try {
        if (response && response.ok && response.headers && response.headers.get) {
          var ctf = response.headers.get('content-type') || '';
          if (ctf) reportMedia(u, ctf, hFinal);
          reportAttachment(u, response.headers.get('content-disposition') || '', ctf,
            parseInt(response.headers.get('content-length') || '0', 10) || 0, hFinal);
        }
      } catch (e3) {}
      try {
        if (response && !response._onedmWrapped) {
          var origText = response.text.bind(response);
          response.text = async function () {
            var textData = await origText();
            try {
              if (typeof textData === 'string' && textData.trim().indexOf('#EXTM3U') === 0) {
                report(u, hFinal, textData);
              } else {
                // B-M22：清单正文不再挖掘，清单内分片不当独立媒体上报
                // r716②：正文过筛——从 fetch 响应正文挖嵌着的流直链
                mineBodyUrls(textData, hFinal, ctf, u);
              }
            } catch (e2) {}
            return textData;
          };
          // r583：页面用 json() 消费接口时 text() 不触发，补包 json()。
          // 不额外消费 body：调用原 json() 拿到对象后序列化再挖，原样返回对象。
          var origJson = response.json.bind(response);
          response.json = async function () {
            var data = await origJson();
            // 593第8批B(原426行)：关闭正文挖掘时跳过序列化，大数组仅挖掘前2000项
            if (!__BODY_MINE__) {
              return data;
            }
            try {
              mineBodyUrls(boundedJsonText(data), hFinal, 'application/json', u);
            } catch (e2) {}
            return data;
          };
          // 播放器用 arrayBuffer() 读清单时 text() 不会被调，正文就拿不到：也包上 arrayBuffer()
          var origArrayBuffer = response.arrayBuffer.bind(response);
          response.arrayBuffer = async function () {
            var buf = await origArrayBuffer();
            try {
              if (buf && buf.byteLength >= 7) {
                // B-M24：跳过 UTF-8 BOM 再认 #EXTM3U 头（同 B-M20）
                var _fbom = (buf.byteLength >= 10 && new Uint8Array(buf, 0, 3)[0] === 0xEF &&
                  new Uint8Array(buf, 0, 3)[1] === 0xBB && new Uint8Array(buf, 0, 3)[2] === 0xBF) ? 3 : 0;
                var headBytes = new Uint8Array(buf, _fbom, 7);
                var head = '';
                for (var i = 0; i < 7; i++) { head += String.fromCharCode(headBytes[i]); }
                if (head === '#EXTM3U') {
                  report(u, hFinal, new TextDecoder().decode(buf));
                } else if (buf.byteLength <= 131072) {
                  // r716②+r583：arrayBuffer 读 JSON 接口时补正文过筛；只解码文本类
                  // Content-Type（或无 CT 时靠 mineBodyUrls 的 NUL 检测兜底），
                  // 图片/音视频等二进制不全量解码，防卡顿。
                  var ctab = '';
                  try { ctab = (response.headers && response.headers.get('content-type')) || ''; } catch (e5) {}
                  var ctl = String(ctab).toLowerCase();
                  if (!ctl || ctl.indexOf('json') >= 0 || ctl.indexOf('text/') === 0 ||
                      ctl.indexOf('javascript') >= 0 || ctl.indexOf('xml') >= 0) {
                    mineBodyUrls(new TextDecoder().decode(buf), hFinal, ctab, u);
                  }
                }
              }
            } catch (e2) {}
            return buf;
          };
          Object.defineProperty(response, '_onedmWrapped', { value: true });
        }
      } catch (e2) {}
      return response;
    };
    // r587：MSE 检测——hook addSourceBuffer 记录 mime；6 秒后仍没嗅到明文
    // m3u8/mpd 清单才发信号（加密 MSE 流常见形态），原生侧提示会话旁听。
    // 只提示不碰解密/密钥。同页只发一次。
    try {
      if (__MSE_HINT__ && window.MediaSource && MediaSource.prototype.addSourceBuffer &&
          !MediaSource.prototype.__onedmHooked) {
        var origAddSourceBuffer = MediaSource.prototype.addSourceBuffer;
        MediaSource.prototype.addSourceBuffer = function (mimeType) {
          // B-L5：原调用成功后才记录 MSE 状态——不支持的 MIME 抛错时不误报、不起提示定时器
          var result = origAddSourceBuffer.apply(this, arguments);
          try {
            if (!window.__onedmMseSeen) {
              window.__onedmMseSeen = true;
              var mime = String(mimeType || '');
              setTimeout(function () {
                try {
                  if (!window.__onedmSawManifest) {
                    JSInterface.onMseDetected(mime);
                  }
                } catch (e) {}
              }, 6000);
            }
          } catch (e) {}
          return result;
        };
        MediaSource.prototype.__onedmHooked = true;
      }
    } catch (e) {}
    // r598 Phase6：Web Worker 穿透——包装 window.Worker/SharedWorker，捕获脚本
    // URL 与 postMessage/onmessage 里的流媒体线索。严格 CSP/只读属性覆写失败
    // 全路径 try-catch 静默跳过，不抛错、不影响页面与 onInterceptRequest 兜底。
    try {
      if (__WORKER_HINT__ && !window.__onedmWorkerHooked) {
        window.__onedmWorkerHooked = true;
        var workerClueSeen = {};
        var scanWorkerValue = function (val, depth, budget) {
          try {
            if (budget.n <= 0 || depth > 4 || val === null || val === undefined) return;
            budget.n--;
            if (typeof val === 'string') {
              if (val.length > 4096) val = val.substring(0, 4096);
              var wre = /https?:\\/\\/[^\\s"'<>\\\\]+?\\.(m3u8|mpd|mp4|m4v|webm|mov|mkv|flv)(?:\\?[^\\s"'<>\\\\]*)?/gi;
              var wm;
              var wcount = 0;
              while ((wm = wre.exec(val)) !== null && wcount < 8) {
                wcount++;
                if (!workerClueSeen[wm[0]]) {
                  workerClueSeen[wm[0]] = 1;
                  try { JSInterface.onWorkerClue(wm[0], 'message'); } catch (e) {}
                }
              }
              return;
            }
            if (typeof val === 'object') {
              if (val instanceof ArrayBuffer || (typeof ArrayBuffer !== 'undefined' && ArrayBuffer.isView && ArrayBuffer.isView(val))) return;
              if (Array.isArray(val)) {
                for (var wi = 0; wi < val.length && wi < 32; wi++) scanWorkerValue(val[wi], depth + 1, budget);
              } else {
                var wkeys = Object.keys(val);
                for (var wk = 0; wk < wkeys.length && wk < 32; wk++) scanWorkerValue(val[wkeys[wk]], depth + 1, budget);
              }
            }
          } catch (e) {}
        };
        var scanWorkerMsg = function (data) { scanWorkerValue(data, 0, { n: 200 }); };
        var reportWorkerScript = function (scriptUrl) {
          try {
            var su = typeof scriptUrl === 'string' ? scriptUrl : String(scriptUrl || '');
            if (su.indexOf('blob:') === 0 || su.indexOf('data:') === 0) {
              try { JSInterface.onWorkerClue('', su.indexOf('blob:') === 0 ? 'script-blob' : 'script-data'); } catch (e) {}
              return;
            }
            var abs = su;
            try { abs = new URL(su, location.href).href; } catch (e) {}
            if (isMediaUrl(abs) && !workerClueSeen[abs]) {
              workerClueSeen[abs] = 1;
              try { JSInterface.onWorkerClue(abs, 'script'); } catch (e) {}
            }
          } catch (e) {}
        };
        var wrapWorkerInstance = function (inst) {
          try {
            var origPost = inst.postMessage;
            inst.postMessage = function (msg) {
              try { scanWorkerMsg(msg); } catch (e) {}
              return origPost.apply(inst, arguments);
            };
          } catch (e) {}
          try {
            inst.addEventListener('message', function (ev) {
              try { scanWorkerMsg(ev && ev.data); } catch (e) {}
            });
          } catch (e) {}
          return inst;
        };
        try {
          if (typeof window.Worker === 'function') {
            var OrigWorker = window.Worker;
            var OneDMWorker = function (scriptUrl, options) {
              var inst = new OrigWorker(scriptUrl, options);
              try { reportWorkerScript(scriptUrl); } catch (e) {}
              return wrapWorkerInstance(inst);
            };
            try { OneDMWorker.prototype = OrigWorker.prototype; } catch (e) {}
            try { Object.setPrototypeOf(OneDMWorker, OrigWorker); } catch (e) {}
            try { window.Worker = OneDMWorker; } catch (e) {}
            // 覆写没生效（只读/CSP 受限）静默放弃，页面照常
            if (window.Worker !== OneDMWorker) { /* 降级：无 Worker 穿透 */ }
          }
        } catch (e) {}
        try {
          if (typeof window.SharedWorker === 'function') {
            var OrigSharedWorker = window.SharedWorker;
            var OneDMSharedWorker = function (scriptUrl, options) {
              var inst = new OrigSharedWorker(scriptUrl, options);
              try { reportWorkerScript(scriptUrl); } catch (e) {}
              try {
                if (inst.port) {
                  var origPortPost = inst.port.postMessage;
                  inst.port.postMessage = function (msg) {
                    try { scanWorkerMsg(msg); } catch (e) {}
                    return origPortPost.apply(inst.port, arguments);
                  };
                  inst.port.addEventListener('message', function (ev) {
                    try { scanWorkerMsg(ev && ev.data); } catch (e) {}
                  });
                }
              } catch (e) {}
              return inst;
            };
            try { OneDMSharedWorker.prototype = OrigSharedWorker.prototype; } catch (e) {}
            try { window.SharedWorker = OneDMSharedWorker; } catch (e) {}
          }
        } catch (e) {}
      }
    } catch (e) {}
    } // r944 bili-lite 网络钩子结束
    scanVideos();
    // 播放器可能在注入之后才设置 video.src，定时复查；播放开始时也立即查一次。
    // 5 秒（原来是 2 秒）并且页面不可见时跳过：视频页上这个定时器会一直陪着耗电，
    // 而真正需要“立刻发现”的场景已经由 play 事件和 onInterceptRequest 覆盖了。
    setInterval(function () {
      try {
        if (document.hidden) return;
        scanVideos();
      } catch (e) {}
    }, 5000);
    document.addEventListener('play', function (e) {
      try {
        var t = e.target;
        if (t && t.tagName === 'VIDEO') {
          var s = t.currentSrc || t.src;
          if (s) reportVideoSrc(s, t);
        }
      } catch (err) {}
    }, true);
    // WebView 拉流：原生 HttpClient 被 CDN 按 TLS 指纹拦（403）时，改走浏览器自己的 fetch。
    // 用未被包装过的原生 fetch，ArrayBuffer 转 base64，约 43KB 一截经 JSInterface.onWebFetchChunk 推回原生；出错走 onWebFetchError。
    // 注意：这里用 origFetch（未包装），不走上面包过的 window.fetch，避免 report() 把分片地址重复上报。
    // credentials 用 same-origin（默认）：跨站不带 Cookie——播放器本身就是裸拉签名地址；写 include 会要求
    // CDN 回 Access-Control-Allow-Credentials，视频 CDN 一般不回，浏览器直接以 CORS 失败拒掉（Failed to fetch）。
    // 带头拉失败时再裸拉一次（自定义头可能触发 CORS 预检被拒，裸拉没有预检）。
    // 593修复第9批：分片和错误回调原样透传请求令牌，由 WebViewFetcher 统一校验。
    var __onedmWebFetchFn = function (id, token, url, headersJson) {
      var headers = {};
      try { headers = JSON.parse(headersJson); } catch (e) {}
      var doFetch = window.__onedmOrigFetch || window.fetch;
      /* B-M280：AbortController 注册表（重复注入不重置），原生超时/清理时按 id 终止。 */
      if (!__onedmFetchAborts) { __onedmFetchAborts = {}; }
      var abortCtrl = null;
      try { abortCtrl = new AbortController(); } catch (e) {}
      if (abortCtrl) { __onedmFetchAborts[id] = abortCtrl; }
      function tryFetch(hdrs) {
        var opts = { headers: hdrs, credentials: 'same-origin' };
        if (abortCtrl) { opts.signal = abortCtrl.signal; }
        return doFetch(url, opts);
      }
      /* B-M275：裸重试只保留 Range/If-Range，保字节区间语义，其余头丢弃绕 CORS 预检。 */
      function rangeOnlyHeaders() {
        var kept = {};
        for (var k in headers) {
          var lk = String(k).toLowerCase();
          if (lk === 'range' || lk === 'if-range') { kept[k] = headers[k]; }
        }
        return kept;
      }
      // r692-B：跨 chunk 嗅探响应开头，跳过 UTF-8 BOM 与前导空白，不依赖 Content-Type。
      var sniffPos = 0;
      var sniffHead = '';
      function checkWebFetchHead(bytes, reader) {
        var bom = [239, 187, 191];
        for (var i = 0; i < bytes.length; i++) {
          var b = bytes[i];
          var pos = sniffPos++;
          if (pos === 0 && b === bom[0]) { continue; }
          if (pos > 0 && pos < 3 && sniffHead.length === 0 && bytesBomPending) {
            if (b !== bom[pos]) { return true; }
            if (pos === 2) { bytesBomPending = false; }
            continue;
          }
          bytesBomPending = false;
          if (sniffHead.length === 0) {
            if (b === 32 || (b >= 9 && b <= 13)) { continue; }
            if (b !== 60) { return true; }
          }
          sniffHead += String.fromCharCode(b >= 65 && b <= 90 ? b + 32 : b);
          var isXml = sniffHead.indexOf('<?xml') === 0;
          if (sniffHead.indexOf('<!doctype html') === 0 ||
              sniffHead.indexOf('<html') === 0 ||
              sniffHead.indexOf('<head') === 0 ||
              sniffHead.indexOf('<body') === 0 ||
              sniffHead.indexOf('<title') === 0 ||
              (isXml && sniffPos <= 512 && sniffHead.indexOf('<html') >= 0)) {
            if (reader) {
              try { reader.cancel().catch(function () {}); } catch (e) {}
            }
            throw new Error('WEBFETCH_HTML_LANDING');
          }
          // r692-B：普通标志扣至 16 字节，XML 扣至响应前 512 字节，短前缀继续等待。
          if (isXml ? sniffPos >= 512 : sniffHead.length >= 16) {
            return true;
          }
        }
        return false;
      }
      var bytesBomPending = true;
      /* 593修复⑩：流式读响应体分块回传 + 累计字节上限（旧口径 arrayBuffer
         整文件入内存，大文件可耗尽渲染进程）；getReader 不可用时才回落
         arrayBuffer 且限 8MB（Content-Length 预检 + 实际长度复核）。 */
      var MAX_WEBFETCH_BYTES = 134217728;
      function sendBytes(bytes, isLast) {
        var CHUNK = 32768;
        if (bytes.length === 0) {
          if (isLast) { JSInterface.onWebFetchChunk(id, token, '', true); }
          return;
        }
        for (var i = 0; i < bytes.length; i += CHUNK) {
          var end = Math.min(i + CHUNK, bytes.length);
          var slice = bytes.subarray(i, end);
          var binary = '';
          var APPLY = 0x8000;
          for (var k = 0; k < slice.length; k += APPLY) {
            binary += String.fromCharCode.apply(null, slice.subarray(k, Math.min(k + APPLY, slice.length)));
          }
          var b64 = btoa(binary);
          // 593第3批B(653)：分块桥接失败必须抛错走 onWebFetchError，
          // 不得吞掉后仍发成功结束标记造成静默损坏。
          JSInterface.onWebFetchChunk(id, token, b64, isLast && end >= bytes.length);
        }
      }
      tryFetch(headers)
        .catch(function (e) {
          /* B-M275/M280：已 abort 不得重试（否则终止反而启动第二次请求）。 */
          if (abortCtrl && abortCtrl.signal.aborted) { throw e; }
          return tryFetch(rangeOnlyHeaders());
        })
        .then(function (r) {
          if (!r.ok) { throw new Error('HTTP ' + r.status); }
          // r691-23：严格解析 Content-Length，缺失、非法、NaN、溢出均视为未知
          var declared = -1;
          try {
            var cl = r.headers && r.headers.get ? r.headers.get('content-length') : null;
            if (typeof cl === 'string') {
              cl = cl.trim();
              if (/^[0-9]+$/.test(cl)) {
                var parsedLength = Number(cl);
                if (Number.isSafeInteger(parsedLength) && parsedLength >= 0) {
                  declared = parsedLength;
                }
              }
            }
          } catch (e) {
            declared = -1;
          }
          // r692-B：明确声明空响应时直接报错，不发送成功结束标记。
          if (declared === 0) {
            throw new Error('WEBFETCH_EMPTY');
          }
          // r691-23：无流式读取能力时，必须先确认声明长度已知且不超过 8MB
          var canStream = !!(r.body && typeof r.body.getReader === 'function');
          var fallbackLimit = 8388608;
          if (!canStream && (declared < 0 || declared > fallbackLimit)) {
            throw new Error('WEBFETCH_STREAM_UNSUPPORTED: ' + declared);
          }
          // r691-23：保留全局响应大小限制
          if (declared > MAX_WEBFETCH_BYTES) {
            throw new Error('WEBFETCH_SIZE_LIMIT: ' + declared);
          }
          if (canStream) {
            var reader = r.body.getReader();
            var total = 0;
            // r692-B：首部判定完成前扣住所有非空 chunk，避免短前缀提前回传。
            var headChecked = false;
            var pending = [];
            function flushPending() {
              for (var j = 0; j < pending.length; j++) {
                sendBytes(pending[j], false);
              }
              pending = [];
              headChecked = true;
            }
            var pump = function () {
              return reader.read().then(function (res) {
                if (res.done) {
                  // r692-B：空流报错；非空短流未命中完整 HTML 标志才放行。
                  if (total === 0) {
                    throw new Error('WEBFETCH_EMPTY');
                  }
                  if (!headChecked) { flushPending(); }
                  JSInterface.onWebFetchChunk(id, token, '', true);
                  return;
                }
                var value = res.value;
                total += value.byteLength;
                if (total > MAX_WEBFETCH_BYTES) {
                  try { reader.cancel(); } catch (e) {}
                  throw new Error('WEBFETCH_SIZE_LIMIT: ' + total);
                }
                if (value.byteLength === 0) { return pump(); }
                var bytes = new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
                if (!headChecked) {
                  pending.push(bytes);
                  if (checkWebFetchHead(bytes, reader)) {
                    flushPending();
                  }
                } else {
                  sendBytes(bytes, false);
                }
                return pump();
              });
            };
            // B-M25：分块桥接抛错也要取消 reader（cancel 的异步拒绝一并吞掉，
            // 不掩盖原始错误），否则流连接悬着继续下载。
            return pump().catch(function (e) {
              try {
                var cancelPromise = reader.cancel();
                if (cancelPromise && cancelPromise.catch) { cancelPromise.catch(function () {}); }
              } catch (e2) {}
              throw e;
            });
          }
          // r691-23：非流式回退二次守卫，未知长度绝不调用 arrayBuffer
          if (!Number.isSafeInteger(declared) ||
              declared < 0 ||
              declared > fallbackLimit) {
            throw new Error('WEBFETCH_STREAM_UNSUPPORTED: ' + declared);
          }
          return r.arrayBuffer().then(function (buf) {
            // r691-23：声明长度可能偏小，发送前按实际字节数复核
            var actual = buf.byteLength;
            if (actual > fallbackLimit || actual > MAX_WEBFETCH_BYTES) {
              throw new Error('WEBFETCH_SIZE_LIMIT: ' + actual);
            }
            // r692-B：非流式空响应报错，首部嗅探通过后才允许回传。
            if (actual === 0) {
              throw new Error('WEBFETCH_EMPTY');
            }
            var bytes = new Uint8Array(buf);
            checkWebFetchHead(bytes, null);
            sendBytes(bytes, false);
            JSInterface.onWebFetchChunk(id, token, '', true);
          });
        })
        .catch(function (e) {
          try { JSInterface.onWebFetchError(id, token, (e && e.message) ? e.message : String(e)); } catch (e2) {}
        })
        .then(function () {
          /* B-M280：结算后删 abort 注册，防注册表累积。 */
          try { delete __onedmFetchAborts[id]; } catch (e) {}
        });
    };
  } catch (e) {}
  try { Object.defineProperty(window, '__onedmWebFetch', { value: __onedmWebFetchFn, writable: false, configurable: false, enumerable: false }); } catch (e) {}
})();`;

/** 密码检测脚本：监听表单提交，抓到账号密码后通过 JS 桥问用户是否保存 */
const PASSWORD_SCRIPT: string = `(function () {
  if (window.__onedmPwdHooked) return;
  window.__onedmPwdHooked = true;
  document.addEventListener('submit', function (e) {
    try {
      var form = e.target;
      if (!form || form.tagName !== 'FORM') return;
      var pwd = form.querySelector('input[type="password"]');
      if (!pwd || !pwd.value) return;
      // B-L6：账号框分级打分选，不按 DOM 序取首个文本框（验证码框排前面会被误认成账号）。
      // autocomplete 语义最准，其次 email 类型/账号语义字段；验证码类字段排除
      // （code/verify 仅在无账号语义时排除，不误伤 userCode 类字段）；同分优先密码框之前最近者。
      var inputs = form.querySelectorAll('input');
      var pwdIdx = -1;
      for (var i = 0; i < inputs.length; i++) {
        if (inputs[i] === pwd) { pwdIdx = i; break; }
      }
      var user = null;
      var bestScore = -1;
      for (var j = 0; j < inputs.length; j++) {
        var el = inputs[j];
        var type = String(el.type || 'text').toLowerCase();
        if (type !== 'text' && type !== 'email' && type !== 'tel' && type !== '') continue;
        if (!el.value) continue;
        var ac = String(el.getAttribute('autocomplete') || '').toLowerCase();
        var hint = (String(el.name || '') + ' ' + String(el.id || '') + ' ' +
          String(el.placeholder || '')).toLowerCase();
        var score = 10;
        if (ac === 'username') score = 100;
        else if (ac === 'email') score = 90;
        else if (type === 'email') score = 80;
        else if (/(^|[^a-z])(user|username|account|login|email|mail|phone|mobile)([^a-z]|$)/.test(hint) ||
          hint.indexOf('账号') >= 0 || hint.indexOf('邮箱') >= 0 || hint.indexOf('手机') >= 0) score = 70;
        else if (type === 'tel') score = 40;
        var isCode = hint.indexOf('captcha') >= 0 || hint.indexOf('otp') >= 0 ||
          hint.indexOf('验证码') >= 0 ||
          (/(^|[^a-z])(code|verify|verification|sms)([^a-z]|$)/.test(hint) && score < 70);
        if (isCode && score < 90) continue;
        if (pwdIdx >= 0 && j < pwdIdx) score += 5 - Math.min(4, (pwdIdx - j) * 0.1);
        if (score > bestScore) { bestScore = score; user = el; }
      }
      var username = user ? user.value : '';
      if (username.length === 0) return;
      JSInterface.onLoginForm(location.hostname, username, pwd.value);
    } catch (err) {}
  }, true);
})();`;

/** r179 M-14：页内查找 JS。__onedmFind(q) 清旧高亮、找全部匹配并用 <mark> 高亮，返回总数；
 * __onedmFindNav(dir) 上一个/下一个（当前项橙色、其余黄色，滚动到中间），返回“当前/总数”；
 * __onedmFindClear() 清除全部高亮。每次操作前重新注入一次定义（页面跳转后函数会丢），
 * 所以 runJavaScript 时把“定义 + 调用”拼成一段发过去。 */
const FIND_SCRIPT: string = `(function () {
  function __onedmClearFind() {
    var marks = document.querySelectorAll('mark.__onedm-find');
    for (var i = 0; i < marks.length; i++) {
      var m = marks[i];
      var parent = m.parentNode;
      if (parent) {
        parent.replaceChild(document.createTextNode(m.textContent), m);
        parent.normalize();
      }
    }
  }
  window.__onedmFind = function (q) {
    __onedmClearFind();
    window.__onedmFindTotal = 0;
    window.__onedmFindCurrent = -1;
    if (!q) return 0;
    // B-L7：用不区分大小写的字面量正则直接匹配原文并取原始下标，不再用
    // toLowerCase() 后的下标切原文（İ 等字符小写后长度变化会高亮错位/越界）。
    var query = String(q);
    var esc = '';
    var specials = '.*+?^$()|[]{}';
    for (var k = 0; k < query.length; k++) {
      var ch = query.charAt(k);
      if (specials.indexOf(ch) >= 0 || ch === String.fromCharCode(92)) {
        esc += String.fromCharCode(92);
      }
      esc += ch;
    }
    var re = new RegExp(esc, 'gi');
    var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
      acceptNode: function (node) {
        if (!node.nodeValue) return NodeFilter.FILTER_REJECT;
        var p = node.parentNode;
        if (p && (p.tagName === 'SCRIPT' || p.tagName === 'STYLE' || p.tagName === 'TEXTAREA' || p.tagName === 'INPUT')) return NodeFilter.FILTER_REJECT;
        re.lastIndex = 0;
        if (!re.test(node.nodeValue)) return NodeFilter.FILTER_REJECT;
        return NodeFilter.FILTER_ACCEPT;
      }
    });
    var nodes = [];
    var n;
    while ((n = walker.nextNode())) nodes.push(n);
    var count = 0;
    for (var i = nodes.length - 1; i >= 0; i--) {
      var node = nodes[i];
      var text = node.nodeValue;
      var matches = [];
      var mm;
      re.lastIndex = 0;
      while ((mm = re.exec(text)) !== null) {
        if (mm[0].length === 0) { re.lastIndex++; continue; }
        matches.push([mm.index, mm[0].length]);
      }
      // 从后往前切分，前面的匹配下标不受切分影响
      for (var mi = matches.length - 1; mi >= 0; mi--) {
        var mark = document.createElement('mark');
        mark.className = '__onedm-find';
        mark.style.backgroundColor = '#FFEB3B';
        mark.style.color = '#000000';
        var mid = node.splitText(matches[mi][0]);
        var rest = mid.splitText(matches[mi][1]);
        mid.parentNode.replaceChild(mark, mid);
        mark.appendChild(mid);
        count++;
      }
    }
    window.__onedmFindTotal = count;
    if (count > 0) {
      window.__onedmFindCurrent = 0;
      var marks = document.querySelectorAll('mark.__onedm-find');
      if (marks.length > 0) {
        marks[0].style.backgroundColor = '#FF9800';
        marks[0].scrollIntoView({ block: 'center' });
      }
    }
    return count;
  };
  window.__onedmFindNav = function (dir) {
    var marks = document.querySelectorAll('mark.__onedm-find');
    if (marks.length === 0) return '0/0';
    var cur = window.__onedmFindCurrent;
    if (typeof cur !== 'number' || cur < 0) cur = 0;
    cur = (cur + dir + marks.length) % marks.length;
    window.__onedmFindCurrent = cur;
    for (var i = 0; i < marks.length; i++) marks[i].style.backgroundColor = '#FFEB3B';
    var el = marks[cur];
    el.style.backgroundColor = '#FF9800';
    el.scrollIntoView({ block: 'center' });
    return (cur + 1) + '/' + marks.length;
  };
  window.__onedmFindClear = function () {
    __onedmClearFind();
    window.__onedmFindTotal = 0;
    window.__onedmFindCurrent = -1;
  };
})();`;

/** r180 M-06：化妆品过滤器内置规则——常见广告元素的 CSS 选择器（通用规则，全站生效）。
 * 注入后生成一条 `选择器1,选择器2,...{display:none !important;}` 的 <style>，
 * 后加载的广告元素也会被 CSS 藏掉。用户自定义规则（SettingsStore.customCosmeticRules）追加在后面。 */
const COSMETIC_BUILTIN_SELECTORS: string[] = [
  '[id*="google_ads"]',
  '[id*="advertisement"]',
  '[class*="advertisement"]',
  '[id*="adsbygoogle"]',
  '[class*="adsbygoogle"]',
  '[id*="ad-container"]',
  '[class*="ad-container"]',
  '[id*="ad-banner"]',
  '[class*="ad-banner"]',
  '[id*="banner-ad"]',
  '[class*="banner-ad"]',
  '[id*="ad-wrapper"]',
  '[class*="ad-wrapper"]',
  '[id*="ad-slot"]',
  '[class*="ad-slot"]',
  '[id*="sponsored"]',
  '[class*="sponsored"]',
  '[id*="advert"]',
  '[class*="advert"]',
  '[id*="popup-ad"]',
  '[class*="popup-ad"]',
  '[id*="ad-unit"]',
  '[class*="ad-unit"]',
  '[id*="adbox"]',
  '[class*="adbox"]',
  'iframe[src*="doubleclick"]',
  'iframe[src*="googlesyndication"]'
];

/** r182 M-24：允许复制粘贴选择（全局）。强制允许文字选择与右键菜单：
 * 注一个 <style> 把 user-select 全改成 text，再把页面禁用的 onselectstart/oncontextmenu/oncopy/oncut/onpaste 钩子清掉。
 * 只在设置开着时注入（页面加载完调一次）。 */
const SELECTION_SCRIPT: string = `(function () {
  if (window.__onedmSelectionHooked) return;
  window.__onedmSelectionHooked = true;
  var st = document.createElement('style');
  st.id = '__onedm-selection';
  if ('__SEL__' === '1') { st.textContent = '*{-webkit-user-select:text !important;user-select:text !important;}'; }
  (document.head || document.documentElement).appendChild(st);
  if ('__SEL__' === '1') {
    document.onselectstart = null; document.oncopy = null;
    document.oncut = null; document.onpaste = null;
    document.addEventListener('selectstart', function (e) { e.stopPropagation(); }, true);
    document.addEventListener('copy', function (e) { e.stopPropagation(); }, true);
  }
  if ('__CTX__' === '1') {
    document.oncontextmenu = null;
    document.addEventListener('contextmenu', function (e) { e.stopPropagation(); }, true);
  }
})();`;

/** 抓取项：链接 + 是否勾选 + 探测到的元信息 */
class GrabItem {
  link: GrabbedLink;
  selected: boolean = false;
  /** 第二行显示的元信息，如“MP4 视频 · 12.5 MB”或“查询中…” */
  meta: string = '查询中…';
  /** r787：DASH 估算大小缓存（按 playlistText 长度失效，防逐帧解析 MPD） */
  private dashBytesCache: number = -1;
  private dashPlaylistCache: string = '';

  constructor(link: GrabbedLink, selected: boolean = false) {
    this.link = link;
    this.selected = selected;
    // r226：格式从 URL 当场就能定（MP4/HLS…），不用等探测完才显示——
    // 之前一律先写“查询中…”，标题又全都一样，用户根本分不出哪条是 MP4。
    // 只有 URL 上看不出格式的（返回“文件”）才留“查询中…”，等探测定类型。
    const t: string = typeLabelOf(link.url, '');
    if (t !== '文件') {
      this.meta = t;
    }
  }

  /** 从文件名/URL/清单解析清晰度，如 720P。
   * r712：优先取文件名里的画质（变体定稿名如 1080p.h264.mp4.ts 带各自画质档），
   * 取不到再看 URL/清单里的最高画质。旧版只取 URL 第一个 (\d{3,4})p，
   * xhamster 的 multi=...144p,...,1080p 会被读成 144P，三条变体全标 144P。 */
  get qualityLabel(): string {
    let q: number = qualityNumOf(this.link.fileName);
    if (q === 0) {
      q = primaryQualityOf(this.link);
    }
    return q > 0 ? `${q}P` : '';
  }

  /** 第二行文案：主视频标 ★；r713 起所有站点统一显示“时长 · 大小”——
   * m3u8 时长取清单、直链取页面正片时长；单位为“X小时X分X秒”，大小 HLS 估算、直链探测。 */
  metaLabel(isPrimary: boolean): string {
    const star: string = isPrimary ? '★ 主视频 · ' : '';
    const ad: string = this.link.adLike ? '广告/预览 · ' : '';
    // r713：时长对所有站点生效——HLS 用清单时长，MP4 直链用页面正片时长（pageDurationSec）
    const durSec: number = this.link.durationSec > 0 ? this.link.durationSec : this.link.pageDurationSec;
    const dur: string = durSec > 0 ? ` · ${formatDurationLabel(durSec)}` : '';
    if (this.link.isMpd) {
      // r787：DASH 同 HLS 标估算大小（清单时长×最高视频+音频码率，标约）
      const dashBytes: number = this.dashEstimatedBytes();
      const dashSize: string = dashBytes > 0 ? ` · 约 ${formatSize(dashBytes)}` : '';
      return `${star}${ad}DASH 视频${dur}${dashSize}`;
    }
    if (this.link.isM3u8) {
      const q: string = this.qualityLabel;
      // r712：显示估算文件大小（HLS 用码率×时长估，清单带 BANDWIDTH 时更准）
      const bytes: number = estimateHlsBytes(this.link);
      const sizeText: string = bytes > 0 ? ` · 约 ${formatSize(bytes)}` : '';
      return `${star}${ad}HLS 视频${q.length > 0 ? ` · ${q}` : ''}${dur}${sizeText}`;
    }
    // 直链：meta 探测后形如“MP4 视频 · 12.5 MB”，拆成“类型 · 时长 · 大小”统一顺序
    const sep: number = this.meta.indexOf(' · ');
    let typePart: string = this.meta;
    let sizePart: string = '';
    if (sep > 0) {
      typePart = this.meta.substring(0, sep);
      sizePart = this.meta.substring(sep); // 含前导“ · ”
    }
    return `${star}${ad}${typePart}${dur}${sizePart}`;
  }

  /** r787：MPD 正文估算成品大小——mediaPresentationDuration ×
   * (最高视频 Representation bandwidth + 最高音频 bandwidth)/8。
   * bandwidth 为清单声明码率（偏峰值），故只作「约」估算；正文
   * 未抓到/时长缺失返回 -1 不标大小。结果按正文长度缓存。 */
  private dashEstimatedBytes(): number {
    const text: string = this.link.playlistText ?? '';
    if (this.dashPlaylistCache === text && text.length > 0) {
      return this.dashBytesCache;
    }
    this.dashPlaylistCache = text;
    this.dashBytesCache = -1;
    if (text.length === 0 || text.indexOf('<MPD') < 0) {
      return -1;
    }
    const durMatch: RegExpExecArray | null =
      /mediaPresentationDuration="PT(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?"/.exec(text);
    if (!durMatch) {
      return -1;
    }
    const durSec: number = Number(durMatch[1] ?? 0) * 3600 +
      Number(durMatch[2] ?? 0) * 60 + Number(durMatch[3] ?? 0);
    if (!Number.isFinite(durSec) || durSec <= 0) {
      return -1;
    }
    let videoBps: number = 0;
    let audioBps: number = 0;
    // 只算第一个 Period（与 MpdParser 选轨口径一致，多 Period 不叠加虚高）；
    // 抓取下载默认最高视频+最高音频轨，估算按该组合标「约」
    const periodParts: string[] = text.split('<Period');
    const firstPeriod: string = periodParts.length > 1 ? periodParts[1] : text;
    const sets: string[] = firstPeriod.split('<AdaptationSet');
    for (let i: number = 1; i < sets.length; i++) {
      const block: string = sets[i];
      const head: string = block.substring(0, Math.min(block.length, 600)).toLowerCase();
      const isAudio: boolean = head.indexOf('audio') >= 0 ||
        head.indexOf('mp4a') >= 0 || head.indexOf('opus') >= 0;
      const bwRe: RegExp = /bandwidth="(\d+)"/g;
      let m: RegExpExecArray | null = bwRe.exec(block);
      while (m !== null) {
        const bw: number = parseInt(m[1], 10);
        if (Number.isFinite(bw) && bw > 0) {
          if (isAudio) {
            if (bw > audioBps) { audioBps = bw; }
          } else if (bw > videoBps) {
            videoBps = bw;
          }
        }
        m = bwRe.exec(block);
      }
    }
    if (videoBps <= 0) {
      return -1;
    }
    this.dashBytesCache = Math.round((videoBps + audioBps) * durSec / 8);
    return this.dashBytesCache;
  }
}

/** 等主线程处理的嗅探结果：单条 pending 会丢——正片和预览前后脚报上来，后到的会覆盖先到的。 */
interface PendingMedia {
  url: string;
  type: string;
  headers: string;
  playlist: string;
  contentType: string;
  /** r253：来自 DOM 的 <video> 源地址（播放器正在用的主视频） */
  domVideo: boolean;
  /** r469：入队时的嗅探页面代次（见 BrowserLite.sniffGeneration）；冲刷时
   * 代次已变的整条丢弃，防止上一页迟到的上报串进新页列表 */
  gen: number;
}


class PlaylistFetchTask { link: GrabbedLink | null = null; resolve: (() => void) | null = null; }
class ProbeQueueEntry { item: GrabItem | null = null; generation: number = 0; }
class PendingPasswordSnapshot { host: string = ''; username: string = ''; password: string = ''; generation: number = 0; }
class GrabSourceSnapshot { tabId: number = 0; url: string = ''; sniffGeneration: number = 0; grabGeneration: number = 0; }
function normalizedStreamKey(url: string): string {
  let u: string = (url ?? '').split('#')[0]; const q: number = u.indexOf('?');
  if (q >= 0) { u = u.substring(0, q); }
  return u.toLowerCase().replace(/[-_](\d{3,4}p|\d+x\d+|4k|2k|hd|sd|uhd)(?=\.|$)/g, '');
}
function isMirrorStreamUrl(a: string, b: string): boolean { return a.length > 0 && b.length > 0 && normalizedStreamKey(a) === normalizedStreamKey(b); }
function imageFormatOf(url: string): string {
  const path: string = (url ?? '').split('?')[0].split('#')[0].toLowerCase();
  const m: RegExpMatchArray | null = path.match(/\.(jpg|jpeg|png|gif|webp|avif|bmp|svg)$/);
  return m ? m[1] : '';
}
function isImageLink(url: string, contentType: string = ''): boolean { return imageFormatOf(url).length > 0 || (contentType ?? '').toLowerCase().startsWith('image/'); }
function isExcludedImageUrl(url: string): boolean { const u: string = (url ?? '').toLowerCase(); return u.includes('favicon') || u.includes('/icon') || u.includes('sprite') || u.includes('avatar') || u.includes('logo'); }
function normalizeTwitterImageUrl(url: string): string {
  if (!hostnameOf(url).endsWith('twimg.com')) { return url; }
  return url.replace(/([?&]name=)[^&]*/i, '$1orig').replace(/:(small|medium|large|thumb)(?=($|[?#]))/i, ':orig');
}
function imageDedupKey(url: string): string { return normalizedStreamKey(normalizeTwitterImageUrl(url)); }
function fragmentOf(url: string): string { const i: number = (url ?? '').indexOf('#'); return i >= 0 ? url.substring(i + 1) : ''; }
function identityQuerySuffix(url: string): string {
  const q: string = (url ?? '').split('#')[0].split('?')[1] ?? ''; const keep: string[] = [];
  for (const part of q.split('&')) { const k: string = part.split('=')[0].toLowerCase(); if (k === 'id' || k === 'vid' || k === 'video_id' || k === 'room_id') { keep.push(part); } }
  return keep.length > 0 ? '?' + keep.join('&') : '';
}

/** JS 桥：页面 JS 通过 JSInterface 回调到 ArkTS */
class JsBridge {
  handler: ((url: string, type: string, headersJson: string, playlistText: string, contentType: string) => void) | null = null;
  loginHandler: ((host: string, username: string, password: string) => void) | null = null;
  themeHandler: ((isDark: boolean, bgCss: string) => void) | null = null;
  linkClickHandler: ((href: string) => void) | null = null;
  userAgentHandler: ((ua: string) => void) | null = null;
  webFetchChunkHandler: ((id: number, token: string, b64: string, isLast: boolean) => void) | null = null;
  webFetchErrorHandler: ((id: number, token: string, msg: string) => void) | null = null;
  widthReportHandler: ((json: string) => void) | null = null;
  mseHandler: ((mime: string) => void) | null = null;
  attachmentHandler: ((url: string, fileName: string, headersJson: string, contentType: string, size: number) => void) | null = null;
  workerClueHandler: ((url: string, kind: string) => void) | null = null;

  onMediaFound(url: string, type: string, headersJson?: string, playlistText?: string, contentType?: string): void {
    if (this.handler) {
      this.handler(url, type, headersJson ?? '', playlistText ?? '', contentType ?? '');
    }
  }

  onLoginForm(host: string, username: string, password: string): void {
    if (this.loginHandler) {
      this.loginHandler(host, username, password);
    }
  }

  onPageThemeDetected(isDark: boolean, bgCss: string): void {
    if (this.themeHandler) {
      this.themeHandler(isDark, bgCss);
    }
  }

  onLinkClick(href: string): void {
    if (this.linkClickHandler) {
      this.linkClickHandler(href);
    }
  }

  onUserAgent(ua: string): void {
    if (this.userAgentHandler) {
      this.userAgentHandler(ua);
    }
  }

  onWebFetchChunk(id: number, token: string, b64: string, isLast: boolean): void {
    if (this.webFetchChunkHandler) {
      this.webFetchChunkHandler(id, token, b64, isLast);
    }
  }

  onWebFetchError(id: number, token: string, msg: string): void {
    if (this.webFetchErrorHandler) {
      this.webFetchErrorHandler(id, token, msg);
    }
  }

  onWidthReport(json: string): void {
    if (this.widthReportHandler) {
      this.widthReportHandler(json);
    }
  }

  onMseDetected(mime: string): void {
    if (this.mseHandler) {
      this.mseHandler(mime);
    }
  }

  onAttachmentFound(url: string, fileName: string, headersJson?: string, contentType?: string, size?: number): void {
    if (this.attachmentHandler) {
      this.attachmentHandler(url, fileName, headersJson ?? '', contentType ?? '', size ?? 0);
    }
  }

  onWorkerClue(url: string, kind?: string): void {
    if (this.workerClueHandler) {
      this.workerClueHandler(url, kind ?? '');
    }
  }
}

/** 标签页 */
class TabInfo {
  id: number = 0;
  url: string = '';
  title: string = '';
  // 本标签的返回栈：每进一个新地址，把旧地址压进来。Web 原生 accessBackward()
  // 在 MissAV 这类跳转/单页导航上经常认不出有历史，侧滑就直接退到下载列表，
  // 用这个栈兜底，侧滑先回上一个网页。
  history: string[] = [];

  constructor(id: number, url: string) {
    this.id = id;
    this.url = url;
    this.title = url;
  }
}
/** 落盘的标签页：当前地址 + 返回栈。r217 之前只存地址，重启后返回栈是空的，
 * 侧滑直接回下载列表（百度 → 维基百科 → 划掉重开 → 侧滑应该回百度，却回了下载列表）。 */
interface SavedTab {
  url: string;
  history: string[];
}


/**
 * 已知的广告/弹窗联盟域名（实机日志里抓到的：LIVE 广告位、smartpop、banner 都是这些域）。
 * 它们也会发真 m3u8，光靠“时长/清晰度”分不出主视频，按域名直接判广告最省事。
 */
const AD_MEDIA_HOSTS: string[] = [
  // sabtpledge / myavlive / mayzaent / greentrafsa / gasipedibexide：LIVE 广告位与 smartpop
  'sabtpledge.com', 'myavlive.com', 'mayzaent.com', 'greentrafsa.com', 'gasipedibexide.com',
  'whitetrafsa.com', 'magsrv.com', 'tsyndicate.com', 'recombee.com', 'strpst.com',
  'stripchat.mov', 'doppiocdn.com', 'dopiocdn.com', 'doppiostreams.com', 'snaptrckr.fun',
  // 第二轮日志新增（这些也在发 m3u8，之前漏了 → 抓取结果里冒出 21 条“视频”）
  'growcdnssedge.com', 'es344.com', 'rallytrck.website', 'topcams.tv',
  'exoclick.com', 'juicyads.com', 'trafficjunky.com', 'adsterra.com', 'propellerads.com', 'popads.net',
  // r221 广告视频 CDN（实机日志里成批的广告 mp4，走这些域；主视频 CDN 不在此列）
  'bkcdn.net', 'bxcdn.net'
];

/** 这个地址是不是已知广告域 */
function isKnownAdHost(url: string): boolean {
  const host: string = hostnameOf(url).toLowerCase().replace(/\.$/, '');
  if (host.length === 0) { return false; }
  for (const d of AD_MEDIA_HOSTS) {
    if (host === d || host.endsWith('.' + d)) { return true; }
  }
  return false;
}

/**
 * r537：广告素材的路径特征词（通用词，不靠域名）：正站 CDN 上的广告目录
 * 域名干净、路径露馅——实证 evtubescms.phncdn.com/pre_videos/.../mp4_720.mp4
 * 是 outstream 广告（域名是正片 CDN 的兄弟域，域名表拦不住，路径里
 * pre_videos + 广告联盟名 adroll 才是特征）。全部小写子串匹配整条 URL；
 * 词都带明确广告语义，正片路径不会含。
 */
const AD_PATH_RES: RegExp[] = [
  /(^|\/)ads?(\/|$)/,
  /(^|[^a-z0-9])(pre_videos|prerolls?|pre-rolls?|adroll|outstreaming|outstreams?|ads_batch|vast|vpaid|adserv|adservers?|adserving)([^a-z0-9]|$)/,
  /(^|[^a-z0-9])(advert|adverts|advertisements?|advertising)([^a-z0-9]|$)/
];
function isAdMediaPath(url: string): boolean {
  const path: string = (url ?? '').split('?')[0].split('#')[0].toLowerCase();
  for (const re of AD_PATH_RES) { if (re.test(path)) { return true; } }
  return false;
}

/**
 * r710：URL 级广告判定（域名 + 路径特征，纯地址、不依赖页面时长）。
 * 嗅探入库当帧就能判——广告联盟域（growcdnssedge / doppiocdn 等）和
 * 正站 CDN 广告目录（pre_videos / preroll 等）都在这里认。
 * 注意：不含“页面在播正片、候选时长过短”那类判定——那类要等后台拿到页面时长
 * 才能判，仍在抓取完成路径（见下方 pageDur 分支）做，别挪进来。
 */
function isAdByUrl(url: string): boolean {
  return isKnownAdHost(url) || isAdMediaPath(url);
}

/**
 * r537：列表/搜索类页面的路径段特征（整段匹配）：这类页面按定义没有正片，
 * 页面上在播的 <video> 只会是广告位或列表预览。整段匹配不误伤正片页：
 * /watch/<id>、/videos/<id> 这类路径的段都不在表里。
 */
const LIST_PAGE_SEGMENTS: string[] = [
  'search', 'list', 'lists', 'category', 'categories', 'tag', 'tags',
  'browse', 'results', 'channel', 'channels'
];

/** 页面地址是不是列表/搜索类页面（路径段整段命中特征词） */
function isListPageUrl(url: string): boolean {
  const segs: string[] = (url ?? '').split('?')[0].split('#')[0].toLowerCase()
    .split('/').filter((s: string) => s.length > 0);
  // segs[0] 是协议（https:）、segs[1] 是域名，从 segs[2] 起才是路径段
  for (let i = 2; i < segs.length; i++) {
    if (LIST_PAGE_SEGMENTS.includes(segs[i])) {
      return true;
    }
  }
  return false;
}

/** .ts/.m4s 是否带明确 HLS 分片特征（与 JS 层 isMediaUrl 同口径，r583）：
 *  seg/segment/chunk/frag/part+数字、纯数字主名、主名以 -数字/_数字 结尾、
 *  路径含 segments/chunks 目录。整文件 .ts（movie.ts）不命中。 */
function isSegmentLikeTs(url: string): boolean {
  const path: string = url.split('?')[0].split('#')[0].toLowerCase();
  const base: string = path.substring(path.lastIndexOf('/') + 1);
  const stem: string = base.replace(/\.(ts|m4s)$/, '');
  return /(seg|segment|chunk|frag|part)[-_]\d+/.test(stem) || /^(seg|segment|chunk|frag|part)\d+$/.test(stem) ||
    /^\d+$/.test(stem) ||
    /[-_]\d{1,6}$/.test(stem) ||
    path.includes('/segments/') || path.includes('/chunks/');
}

/** 是否为视频链接（m3u8 或视频扩展名） */
function isVideoLink(link: GrabbedLink): boolean {
  if (/\.(ts|m4s)(\?|#|$)/i.test(link.url) && isSegmentLikeTs(link.url)) { return false; }
  if (link.isM3u8 || link.isMpd) { return true; }
  if (isMediaContentType(link.contentType)) { return true; }
  if (/\.(ts|m4s)(\?|#|$)/i.test(link.url)) { return !isSegmentLikeTs(link.url); }
  return /\.(mp4|webm|mov|mkv|avi|m4v|flv|3gp|3g2|mpg|mpeg|wmv)(\?|#|$)/i.test(link.url);
}

/** r192 M-53：是否为字幕文件（.vtt/.srt/.ass） */
function isSubtitleLink(link: GrabbedLink): boolean {
  return /\.(vtt|srt|ass)(\?|#|$)/i.test(link.url);
}

/** r192 M-53：字幕文件的扩展名（.vtt/.srt/.ass，带点；认不出来返回 ''） */
function subtitleExtOf(url: string): string {
  const m: RegExpExecArray | null = /\.(vtt|srt|ass)(\?|#|$)/i.exec(url);
  return m ? `.${m[1].toLowerCase()}` : '';
}

/** r524：故事板型 VTT 判据——命中返回文件名（去查询串后的 basename），未命中返回 ''。
 *  这类文件是播放器进度条预览的故事板（与 preview.jpg 精灵图配套，内容是图片
 *  切片引用，不是对白字幕），下下来无用、普通链还永远失败。判据用通用命名
 *  约定：扩展名 .vtt 且主名为 preview 或含 storyboard/thumb。 */
function storyboardVttName(url: string): string {
  const path: string = url.split('?')[0].split('#')[0];
  const slash: number = path.lastIndexOf('/');
  const base: string = slash >= 0 ? path.substring(slash + 1) : path;
  if (!/\.vtt$/i.test(base)) {
    return '';
  }
  const stem: string = base.substring(0, base.length - 4).toLowerCase();
  if (stem === 'preview' || stem.includes('storyboard') || stem.includes('thumb')) {
    return base;
  }
  return '';
}

/** 是否为 HLS 初始化分片：init-*.mp4 / init.mp4（fMP4 清单的初始化分片，只含编码器信息，几 KB），
 *  不是能播的视频，抓取结果里不要出现它。 */
function isHlsInitSegment(link: GrabbedLink): boolean {
  const path: string = link.url.split('?')[0].split('#')[0];
  const slash: number = path.lastIndexOf('/');
  const base: string = slash >= 0 ? path.substring(slash + 1) : path;
  return /^init(?:[-_]?(?:\d+p?|\d+x\d+|[va]\d*|audio|video|stream\d*)(?:[-_](?:\d+p?|\d+x\d+|audio|video))?)?\.(?:mp4|m4s|m4v)$/i.test(base);
}

/** 同一视频的归一 key：取路径里最后一段纯数字（≥5 位，如视频 ID），没有就取文件名开头的数字，再没有就用 URL 本身 */
/**
 * HLS 清单总时长（秒）：把所有 #EXTINF:<秒>, 加起来。主清单（#EXT-X-STREAM-INF）
 * 没有 #EXTINF，返回 0——主清单靠 master 加分，不靠时长。
 */
function playlistDurationSeconds(playlistText: string): number {
  if (!playlistText || playlistText.length === 0) {
    return 0;
  }
  let total = 0;
  const re: RegExp = /#EXTINF:([0-9]+(?:\.[0-9]+)?)/g;
  let m: RegExpExecArray | null = null;
  while ((m = re.exec(playlistText)) !== null) {
    const v: number = parseFloat(m[1]);
    if (!isNaN(v) && v > 0) {
      total += v;
    }
  }
  return Math.round(total);
}

function grabVideoKey(url: string): string {
  try {
    const path: string = url.split('?')[0].split('#')[0];
    const parts: string[] = path.split('/').filter((p: string) => p.length > 0);
    // 路径里有 UUID 的（surrit.com/<uuid>/playlist.m3u8 与 <uuid>/640x360/video.m3u8）
    // 视为同一个视频的主清单与变体：归成一组，只留最优那条（主清单优先），
    // 否则两条会各占一个候选、还互相压分。
    for (const part of parts) {
      if (/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(part)) {
        return part;
      }
    }
    for (let i = parts.length - 1; i >= 0; i--) {
      if (/^\d{5,}$/.test(parts[i])) {
        return parts[i];
      }
    }
    const name: string = parts.length > 0 ? parts[parts.length - 1] : '';
    const m: RegExpExecArray | null = /^(\d{5,})/.exec(name);
    if (m) {
      return m[1];
    }
    const stem: string = name.replace(/\.[a-z0-9]+$/i, '')
      .replace(/[-_]\d{3,4}p$/i, '').replace(/^\d{3,4}p$/i, '').replace(/^\d+x\d+$/i, '');
    if (stem.length > 0 && stem !== name) { return normalizedStreamKey(url); }
  } catch (e) {
    // 忽略
  }
  return normalizedStreamKey(url) + identityQuerySuffix(url);
}

/** 视频链接的优劣分：master 清单最优，其次最高清晰度，m3u8 优先于 mp4 */
function grabVideoScore(link: GrabbedLink): number {
  let score = 0;
  const lower: string = link.url.toLowerCase();
  // 主清单：master.m3u8 之外，master_720p.m3u8、master-720.m3u8 也算（以前只认 'master.m3u8'
  // 整个子串，带清晰度后缀的主清单拿不到 10 万分，就被 30 秒短片 MP4 挤到后面，★ 主视频标错地方）；
  // index.m3u8（恰好叫 index 的主清单）也算，但 index-v1-a1.m3u8 是变体清单不算。
  const isMaster: boolean = /(^|\/)master[^\/]*\.m3u8/i.test(lower) || /(^|\/)master[^\/]*\.mpd/i.test(lower) ||
    /(^|\/)index\.m3u8/i.test(lower) || /(^|\/)playlist\.m3u8/i.test(lower) ||
    link.playlistText.includes('#EXT-X-STREAM-INF');
  if (isMaster) {
    // master 加分从 10 万降到 5 万：以前 10 万太大，30 秒预览只要地址里带 master
    // 就能压过 2 小时主视频；时长（秒 x1000）现在才是主因子
    score += 50000;
  }
  const m: RegExpExecArray | null = /(\d{3,4})[pP]/.exec(link.url);
  if (m) {
    score += parseInt(m[1], 10);
  }
  if (link.isM3u8 || link.isMpd) {
    score += 500;
  }
  // 时长当主因子：r60 要的是“时间最长的那个”，以前只看 URL 猜，30 秒预览只要
  // 地址里带 master 或清晰度高就能把主视频挤掉。清单里有 #EXTINF 就按实际秒数 x1000 加分
  // （2 小时主视频 +7200000，30 秒预览 +30000）。主清单没 #EXTINF，时长算 0，
  // 但主清单就是主视频，按 1 小时（3600 秒）算兜底，不然会被几分钟的预告片压过。
  let dur: number = playlistDurationSeconds(link.playlistText);
  if (isMaster && dur === 0) {
    dur = 3600;
  }
  score += dur * 1000;
  return score;
}

/** 地址里的画质数值（如 1080），取不到返回 0。
 * r712：URL 里画质标记可能多处出现（如 xhamster 的 multi=256x144:144p,...,1920x1080:1080p），
 * 旧版只取第一个匹配会把 1080p 清单读成 144p、让高画质变体比不过低画质——
 * 改为扫全部匹配取最高档。 */
function qualityNumOf(url: string): number {
  const re: RegExp = /(\d{3,4})[pP]/g;
  let best: number = 0;
  let m: RegExpExecArray | null = re.exec(url);
  while (m !== null) {
    const v: number = parseInt(m[1], 10);
    if (v > best) {
      best = v;
    }
    m = re.exec(url);
  }
  return best;
}

/** r712：清单正文里 #EXT-X-STREAM-INF 的最高画质档（按 RESOLUTION 的“高”取最大值），
 * 用于给一个含多画质的 HLS 条目定“它实际能达到的最高画质”，做主文件比较。
 * 与 masterVariantQuality(按带宽选档) 口径不同：这里只要最高分辨率数字。 */
function playlistMaxQualityNum(playlistText: string): number {
  if (!playlistText || playlistText.length === 0) {
    return 0;
  }
  let best: number = 0;
  const lines: string[] = playlistText.split('\n');
  for (const raw of lines) {
    const line: string = raw.trim();
    if (!line.startsWith('#EXT-X-STREAM-INF')) {
      continue;
    }
    const res: RegExpExecArray | null = /RESOLUTION=\d+x(\d+)/.exec(line);
    if (res) {
      const h: number = parseInt(res[1], 10);
      if (h > best) {
        best = h;
      }
    }
  }
  // 清单没给 RESOLUTION 时退回 URL 已有的画质标记（在调用处合并，这里返回 0）
  return best;
}

/** r712：一条候选的“主选画质分”——URL 画质与清单里最高画质取较大者。
 * 主清单 URL 常只带 144p 之类首档，真实最高画质写在清单 #EXT-X-STREAM-INF 里，
 * 合起来才能让 1080p 变体压过 144p 清单。 */
function primaryQualityOf(link: GrabbedLink): number {
  // r714：变体自身的画质档最准——xhamster 每条变体（144p/720p/1080p）挂的都是
  // 含全档的 master 清单，旧版取三者最大值会把它们全判成 1080p、区分不出，只能比
  // 波动的时长，导致 ★ 主视频在 144p/720p 之间乱跳。改为：文件名画质优先；
  // 只有文件名没带画质（纯 master）时才退回 URL→清单，让变体各归各档。
  const fromName: number = qualityNumOf(link.fileName);
  if (fromName > 0) {
    return fromName;
  }
  return Math.max(qualityNumOf(link.url), playlistMaxQualityNum(link.playlistText));
}

/**
 * r464：HLS 候选之间的主选规则（用户定版）：先比真实时长（长者胜出，正片靠这个
 * 压过短预览/广告），时长相同再比画质（高者胜出），最后才比既有评分。
 * 主清单没有 #EXTINF、真实时长按 0 算——不再吃 grabVideoScore 里给主清单的
 * 3600 秒兜底，所以同一视频里最高画质的变体能压过主清单当 ★ 主视频。
 * 返回正数 = a 胜出，负数 = b 胜出，0 = 全平。
 * 只用在 HLS 候选彼此之间（去重保优、组内排序、命名定主），非 HLS 的判定不走这里。
 */
function hlsPrimaryCompare(a: GrabbedLink, b: GrabbedLink): number {
  const durA: number = playlistDurationSeconds(a.playlistText);
  const durB: number = playlistDurationSeconds(b.playlistText);
  if (durA !== durB) {
    return durA - durB;
  }
  const qA: number = primaryQualityOf(a);
  const qB: number = primaryQualityOf(b);
  if (qA !== qB) {
    return qA - qB;
  }
  return grabVideoScore(a) - grabVideoScore(b);
}

/** r713：把秒数按“X小时X分X秒”显示（用户要求时分秒都要有，秒不能再被四舍五入掉）。
 * 高位为 0 的单位自动省略：3725s→“1小时2分5秒”，125s→“2分5秒”，45s→“45秒”。 */
function formatDurationLabel(sec: number): string {
  if (sec <= 0) {
    return '';
  }
  const total: number = Math.round(sec);
  const hours: number = Math.floor(total / 3600);
  const minutes: number = Math.floor((total % 3600) / 60);
  const seconds: number = total % 60;
  let out: string = '';
  if (hours > 0) {
    out += `${hours}小时`;
  }
  if (hours > 0 || minutes > 0) {
    out += `${minutes}分`;
  }
  out += `${seconds}秒`;
  return out;
}

/** r712：HLS 条目估算视频大小（字节）——清单里带 BANDWIDTH(bps) 就用最高档×时长，
 * 否则按画质给经验码率×时长。返回 -1 表示估不出（清单无时长）。
 * HLS 探测 HEAD 只能拿到清单文本大小（几 KB），不是视频大小，故必须按码率估。 */
function estimateHlsBytes(link: GrabbedLink): number {
  const dur: number = link.durationSec;
  if (dur <= 0) {
    return -1;
  }
  // r714：变体自身画质档（文件名最准）。xhamster 每条变体挂的都是含全档的 master
  // 清单，旧版取所有 BANDWIDTH 最大值 → 144p/720p/1080p 全按 1080p 码率算、大小一样。
  // 改为按自身画质档匹配清单里 RESOLUTION 对应的 BANDWIDTH，各档各算各的。
  const selfQ: number = primaryQualityOf(link);
  let bps: number = 0;
  let avgBps: number = 0;
  const lines: string[] = (link.playlistText ?? '').split('\n');
  let maxBps: number = 0;
  let maxAvgBps: number = 0;
  for (const raw of lines) {
    const line: string = raw.trim();
    if (!line.startsWith('#EXT-X-STREAM-INF')) {
      continue;
    }
    const rm: RegExpExecArray | null = /RESOLUTION=\d+x(\d+)/.exec(line);
    const selfMatch: boolean = selfQ > 0 && rm !== null &&
      parseInt(rm[1], 10) === selfQ;
    // r787：AVERAGE-BANDWIDTH 是真实平均码率优先，BANDWIDTH 为峰值，
    // 按峰值估大小可虚高数倍（与 HlsDownloader r785 口径一致）
    const am: RegExpExecArray | null = /AVERAGE-BANDWIDTH=(\d+)/.exec(line);
    if (am) {
      const abw: number = parseInt(am[1], 10);
      if (abw > maxAvgBps) {
        maxAvgBps = abw;
      }
      if (selfMatch && abw > avgBps) {
        avgBps = abw;
      }
    }
    const bm: RegExpExecArray | null = /(?:^|[,:\\s])BANDWIDTH=(\d+)/.exec(line);
    if (!bm) {
      continue;
    }
    const bw: number = parseInt(bm[1], 10);
    if (bw > maxBps) {
      maxBps = bw;
    }
    if (selfMatch && bw > bps) {
      bps = bw;
    }
  }
  if (avgBps > 0) {
    bps = avgBps;
  }
  if (bps <= 0) {
    // 没匹配到该档带宽：按自身画质给经验码率（通用经验值，非针对特定站）
    if (selfQ >= 1080) {
      bps = 3000000;
    } else if (selfQ >= 720) {
      bps = 1800000;
    } else if (selfQ >= 480) {
      bps = 1000000;
    } else if (selfQ >= 360) {
      bps = 650000;
    } else if (selfQ >= 240) {
      bps = 400000;
    } else if (selfQ > 0) {
      bps = 250000;
    } else {
      // 纯 master、连自身画质都没有：退回清单最大平均码率，无则峰值
      bps = maxAvgBps > 0 ? maxAvgBps : maxBps;
    }
  }
  return bps > 0 ? Math.round(bps * dur / 8) : -1;
}

/** r712：抓取列表最终排序用的通用比较——HLS 之间按“真实时长→最高画质→评分”
 * （hlsPrimaryCompare），非 HLS 仍按原评分。返回正数 = a 排前。
 * 之所以 HLS 不能再用 grabVideoScore：它给无时长 master 清单兜底 3600 秒（360 万分），
 * 会把显示 144P、无时长的主清单顶成 ★，而 323 秒的 1080p 正片变体反被压后面。 */
function grabPrimaryCompare(a: GrabbedLink, b: GrabbedLink): number {
  const durA: number = playlistDurationSeconds(a.playlistText);
  const durB: number = playlistDurationSeconds(b.playlistText);
  const keyA: number = (isFinite(durA) ? durA : 0) * 100000 + primaryQualityOf(a) * 10 + (a.isM3u8 ? 5 : 0);
  const keyB: number = (isFinite(durB) ? durB : 0) * 100000 + primaryQualityOf(b) * 10 + (b.isM3u8 ? 5 : 0);
  if (keyA !== keyB) { return keyA - keyB; }
  return grabVideoScore(a) - grabVideoScore(b);
}

/** 清理抓取显示的文件名：去掉 CDN 地址开头的 (m=...)(mh=...) 参数段 */
function cleanGrabDisplayName(name: string): string {
  let cleaned: string = name;
  while (cleaned.startsWith('(')) {
    const end: number = cleaned.indexOf(')');
    if (end < 0) {
      break;
    }
    cleaned = cleaned.substring(end + 1);
  }
  return cleaned.length > 0 ? cleaned : name;
}

/** 按扩展名/类型给抓取项定类型文案：格式要写具体（MP4/HLS/WebM…），不能只写“视频”——
 * r226：用户反馈抓取列表里所有条目标题都一样、根本分不出哪条是 MP4 哪条是 HLS。
 * 标题是页面标题截出来的，全都相同；只有第二行的类型能区分，所以必须把格式写明。 */
function typeLabelOf(url: string, contentType: string): string {
  const lower: string = url.split('?')[0].toLowerCase();
  if (lower.endsWith('.m3u8')) {
    return 'HLS 视频';
  }
  if (lower.endsWith('.mpd')) {
    return 'DASH 视频';
  }
  if (lower.endsWith('.mp4')) {
    return 'MP4 视频';
  }
  if (lower.endsWith('.webm')) {
    return 'WebM 视频';
  }
  if (lower.endsWith('.mov')) {
    return 'MOV 视频';
  }
  if (lower.endsWith('.mkv')) {
    return 'MKV 视频';
  }
  if (lower.endsWith('.avi')) {
    return 'AVI 视频';
  }
  if (lower.endsWith('.m4v')) {
    return 'M4V 视频';
  }
  if (/\.(mp3|m4a|wav|flac|aac)$/.test(lower)) {
    return '音频';
  }
  if (/\.(jpg|jpeg|png|gif|webp|bmp|svg|ico)$/.test(lower)) {
    return '图片';
  }
  const ct: string = contentType.toLowerCase();
  if (ct.startsWith('video/')) {
    return '视频';
  }
  if (ct.startsWith('audio/')) {
    return '音频';
  }
  if (ct.startsWith('image/')) {
    return '图片';
  }
  return '文件';
}

@CustomDialog
struct SearchEngineDialog {
  controller?: CustomDialogController;
  current: string = 'Google';
  onPick: (name: string) => void = () => {};
  onDismiss: () => void = () => {};
  @State local: string = 'Google';

  aboutToAppear(): void {
    this.local = this.current;
  }

  aboutToDisappear(): void {
    this.onDismiss();
  }

  build() {
    Column({ space: 0 }) {
      ForEach(SEARCH_ENGINES, (engine: SearchEngine) => {
        Row() {
          Text(engine.name).fontSize(16).layoutWeight(1).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .fontColor(this.local === engine.name ? '#007AFF' : Theme.text())
          if (this.local === engine.name) {
            SymbolGlyph($r('sys.symbol.checkmark')).fontSize(16).fontColor(['#007AFF'])
          }
        }.width('100%').height(44).padding({ left: 14, right: 14 }).borderRadius(12)
        .backgroundColor(this.local === engine.name ? (Theme.isDark() ? 'rgba(10,132,255,0.24)' : 'rgba(0,122,255,0.12)') : Color.Transparent)
        .onClick(() => { this.local = engine.name; this.onPick(engine.name); })
      })
    }.padding(6).width('100%')
  }
}

/** “更多”菜单——真正的系统弹窗（CustomDialogController）。
 * 沉浸光感配在 Controller 的 systemMaterial 字段上（不是内容 Column 上）；
 * 内容外层 Column 保持透明，宽/圆角由 Controller 的 width/cornerRadius 控，材质边界和面板严格对齐。
 * 按钮去掉实心品牌蓝，改用低透明度玻璃色块，透出底层光感。 */
@CustomDialog
struct MoreMenuDialog {
  controller?: CustomDialogController;
  incognito: boolean = false;
  tabsCount: number = 0;
  /** r254：当前页是否已收藏（点开菜单时算一次的快照） */
  bookmarked: boolean = false;
  onPrivacy: () => void = () => {};
  onTabs: () => void = () => {};
  onHistory: () => void = () => {};
  onSiteSettings: () => void = () => {};
  onSavePage: () => void = () => {};
  onCaptured: () => void = () => {};
  onFind: () => void = () => {};
  onSettings: () => void = () => {};
  onBookmark: () => void = () => {};
  onCopyLink: () => void = () => {};
  onRefresh: () => void = () => {};
  onDismiss: () => void = () => {};

  aboutToAppear(): void {
  }

  aboutToDisappear(): void {
    this.onDismiss();
  }


  /** r254：底部菜单网格的一格：图标 + 文字；选中态（已收藏）为蓝色 */
  @Builder
  private gridCell(icon: Resource, label: string, active: boolean, action: () => void) {
    Column({ space: 6 }) {
      SymbolGlyph(icon).fontSize(26).fontColor([active ? '#007AFF' : $r('sys.color.font_primary')])
      Text(label).fontSize(12).fontColor(active ? '#007AFF' : $r('sys.color.font_primary'))
    }.layoutWeight(1).padding({ top: 10, bottom: 10 }).margin({ left: 4, right: 4 }).borderRadius(16).backgroundColor(Theme.glass()) // r861 按钮底色按菜单面板背景
    .onClick(() => {
      this.controller?.close();
      action();
    })
  }

  /**
   * r256：SVG 图片版菜单格（与 gridCell 同尺寸同取色）。
   * 实心填充 SVG：刷新（fillColor 换色，取色逻辑与 SymbolGlyph 完全一致；
   * fillColor 会替换 SVG 内全部填充色，透明底 rect 不受影响）。
   */
  @Builder
  private gridCellImage(icon: Resource, label: string, active: boolean, action: () => void, tint: boolean = true) {
    Column({ space: 6 }) {
      if (tint) {
        Image(icon).width(26).height(26)
          .fillColor(active ? '#007AFF' : $r('sys.color.font_primary'))
      } else {
        Image(icon).width(26).height(26)
      }
      Text(label).fontSize(12).fontColor(active ? '#007AFF' : $r('sys.color.font_primary'))
    }.layoutWeight(1).padding({ top: 10, bottom: 10 }).margin({ left: 4, right: 4 }).borderRadius(16).backgroundColor(Theme.glass()) // r861 按钮底色按菜单面板背景
    .onClick(() => {
      this.controller?.close();
      action();
    })
  }

  build() {
    Column({ space: 8 }) {
      // r263：底部菜单只剩一行 4 个操作（历史/收藏/复制/刷新）；无图/分享/外置已按用户要求删除。
      // “桌面”（添加到系统桌面）本 SDK 没有对应能力，按“不留假按钮”的要求不放进菜单。
      Row({ space: 0 }) {
        this.gridCell($r('sys.symbol.clock_fill'), '历史', false, this.onHistory)
        this.gridCell($r('sys.symbol.star_fill'), this.bookmarked ? '已收藏' : '收藏', this.bookmarked, this.onBookmark)
        this.gridCell($r('sys.symbol.doc_plaintext_fill'), '复制', false, this.onCopyLink)
        // r256：刷新改官方填充 SVG（fillColor 换色）
        this.gridCellImage($r('app.media.ic_refresh'), '刷新', false, this.onRefresh)
      }.width('100%')

      // r265：下方 7 项（隐私/标签/本站设置/已捕获/查找页内/设置/保存网页）改成与上方一致的图标+文字格，
      // 图标为 Material Design Icons（Templarian/MaterialDesign，Apache 2.0）实心 SVG，fillColor 换色。
      Row({ space: 0 }) {
        this.gridCellImage($r('app.media.ic_privacy'), this.incognito ? '隐私●' : '隐私', this.incognito, this.onPrivacy)
        this.gridCellImage($r('app.media.ic_tabs'), `标签（${this.tabsCount}）`, false, this.onTabs)
        this.gridCellImage($r('app.media.ic_site_settings'), '本站设置', false, this.onSiteSettings)
        this.gridCellImage($r('app.media.ic_captured'), '已捕获', false, this.onCaptured)
      }.width('100%')

      Row({ space: 0 }) {
        this.gridCellImage($r('app.media.ic_find_in_page'), '查找页内', false, this.onFind)
        this.gridCellImage($r('app.media.ic_settings'), '设置', false, this.onSettings)
        this.gridCellImage($r('app.media.ic_save_page'), '保存网页', false, this.onSavePage)
        Column() {}.layoutWeight(1)
      }.width('100%')
    }
    .padding(16)
    .width('100%')
    // 注意：外层 Column 保持透明，不要再写 .systemMaterial 和 .width('72%')
  }
}

/**
 * 抓取结果弹窗。
 *
 * 为什么必须是 CustomDialog 而不是 Stack 里的自绘层：官方文档写明沉浸光感的生效范围只有
 * 「Navigation/NavDestination 标题栏」和「底部 Tabs 栏」，普通内容区拿不到材质；
 * 而**弹窗类组件**从 API 26 起可以在选项里带 `systemMaterial` —— 所以弹窗要用 CustomDialog 承载。
 *
 * 注意（r14 崩溃的教训）：不要把页面的 @Builder 传进弹窗，弹窗里 `this` 会变成弹窗自己；
 * 这里改成「数据快照 + 回调」：勾选状态由弹窗自己维护，确认时把选中的 URL 数组回传给页面。
 */
@CustomDialog
struct GrabListDialog {
  controller?: CustomDialogController;
  // 用 @Prop + @Watch：抓取结果回来时父组件只是替换了 grabItems，弹窗自动跟着刷新，
  // 不需要“关掉再打开”——之前那样会先弹一个空列表、一秒后又弹一次（真机反馈很难看）。
  @Prop @Watch('onItemsChanged') items: GrabItem[] = [];
  @Prop hint: string = '';
  @Prop loading: boolean = false;
  @Prop pageTitle: string = '';
  private selectionTouched: boolean = false;
  private knownKeys: Set<string> = new Set<string>();
  /** 确认：回传选中的链接对象（带请求头/清单正文/文件名）。以前只传 URL、页面再按 URL 回查 grabItems，
   * 后台抓回来一旦换了新签名地址就对不上、查不到报“没有选中任何链接”。直接传对象就不存在回查。 */
  onDownload: (links: GrabbedLink[]) => void = () => {};
  /** r181 M-09：预览视频（只对非 HLS 的直链视频显示，Video 组件不支持 m3u8） */
  onPreview: (link: GrabbedLink) => void = () => {};
  /** r181 M-09：是否显示预览按钮（跟设置里的 previewVideo 开关） */
  previewEnabled: boolean = true;
  /** r588：展开诊断时回调页面，对清单为空的候选补拉一次清单（尽量不靠播放就拿到时长） */
  onRefreshPlaylists: () => void = () => {};
  onDismiss: () => void = () => {};
  @State localItems: GrabItem[] = [];
  /** r584：诊断详情开关——展开后每条候选显示来源/请求头/清单/评分，便于定位哪条源没进来 */
  @State showDiagnostics: boolean = false;
  /** r768：预览钮点击时间戳，整行点击据此防冒泡误切换选中 */
  private previewTapAt: number = 0;

  aboutToAppear(): void {
    this.localItems = this.items.slice();
  }

  /** items 变化时触发（@Watch 挂在变量上，回调方法名写在括号里） */
  onItemsChanged(): void {
    const selectedKeys: Set<string> = new Set<string>();
    const unselectedKeys: Set<string> = new Set<string>();
    for (const it of this.localItems) {
      const k: string = normalizedStreamKey(it.link.url);
      if (it.selected) { selectedKeys.add(k); } else { unselectedKeys.add(k); }
    }
    this.localItems = this.items.map((it: GrabItem) => {
      const k: string = normalizedStreamKey(it.link.url);
      let sel: boolean = it.selected;
      if (this.knownKeys.has(k)) {
        sel = selectedKeys.has(k) && !unselectedKeys.has(k);
      } else if (this.selectionTouched && selectedKeys.size === 0) {
        sel = false;
      }
      this.knownKeys.add(k);
      const n: GrabItem = new GrabItem(it.link, sel);
      n.meta = it.meta;
      return n;
    });
  }

  aboutToDisappear(): void {
    this.onDismiss();
  }

  /** 显示名：还是哈希名就现场生成一个（防止旧数据/漏判） */
  private displayName(item: GrabItem): string {
    const n: string = item.link.fileName;
    if (isHashLikeName(n) || isGenericMediaName(n)) {
      return fallbackMediaName(item.link.url, item.link.isM3u8);
    }
    return cleanGrabDisplayName(n);
  }

  /** 主视频判定：排第一的视频，或 DOM 里播放器正在用的那个 <video> 源（非广告）。
   * r253：以前只认排第一的，HLS 分高时主视频 MP4 拿不到星标，用户以为 MP4 都是广告/预览。 */
  private isPrimary(item: GrabItem, index: number): boolean {
    // r710：广告/预览永不占 ★ 主视频位——快速填充路径刚打开时 adLike 可能还没被
    // 后台判定，这里再按 URL 特征兜一道，避免广告 master 靠高评分排第一就戴上主视频星标。
    if (item.link.adLike || isAdByUrl(item.link.url)) {
      return false;
    }
    if (index === 0 && isVideoLink(item.link)) {
      return true;
    }
    return item.link.domVideo;
  }

  /** r584/r588：诊断行——来源/请求头数/清单长度/时长/评分/主源标记，帮助定位哪条源没进来。
   *  r588：时长为 0 不再干巴巴写“0s”让人以为坏了，而是标注真实原因：
   *   - 主清单(#EXT-X-STREAM-INF 无 EXTINF)：必须等播放器请求子清单才有时长 → “主清单·待播放出时长”
   *   - 清单还没正文：→ “清单未取到”
   *   - 非 m3u8 直链：本来就没有 EXTINF → “直链无时长”
   */
  private diagnosticText(item: GrabItem, index: number): string {
    const l: GrabbedLink = item.link;
    const src: string = l.domVideo ? 'DOM播放器源' :
      (l.isM3u8 ? 'HLS清单' : (l.contentType.length > 0 ? `类型:${l.contentType}` : '网络嗅探'));
    let headerCount: number = 0;
    if (l.headersJson.length > 0) {
      try {
        const obj: object = JSON.parse(l.headersJson) as object;
        headerCount = Object.keys(obj).length;
      } catch (e) {
        headerCount = -1;
      }
    }
    const playlistLen: number = l.playlistText.length;
    const primary: string = this.isPrimary(item, index) ? '★主' : '';
    const ad: string = l.adLike ? ' · 广告' : '';
    // 时长状态：0 秒时说明原因，避免误读为诊断失效
    let durationLabel: string;
    if (l.durationSec > 0) {
      durationLabel = `${l.durationSec}s`;
    } else if (playlistLen === 0) {
      durationLabel = l.isM3u8 ? '清单未取到' : '直链无时长';
    } else if (l.playlistText.includes('#EXT-X-STREAM-INF')) {
      durationLabel = '主清单·待播放出时长';
    } else {
      durationLabel = '子清单无EXTINF';
    }
    return `${primary}${primary.length > 0 ? ' · ' : ''}来源:${src} · 头:${headerCount} · ` +
      `清单:${playlistLen} · 时长:${durationLabel} · 评分:${grabVideoScore(l)}${ad}`;
  }

  private selectedUrls(): string[] {
    return this.localItems.filter((it: GrabItem) => it.selected).map((it: GrabItem) => it.link.url);
  }

  private setAll(selected: boolean): void {
    this.selectionTouched = true;
    this.localItems = this.localItems.map((it: GrabItem) => {
      const n: GrabItem = new GrabItem(it.link, selected);
      n.meta = it.meta;
      return n;
    });
  }

  private toggle(index: number, selected: boolean): void {
    this.selectionTouched = true;
    const it: GrabItem | undefined = this.localItems[index];
    if (!it) {
      return;
    }
    const n: GrabItem = new GrabItem(it.link, selected);
    n.meta = it.meta;
    // r770：赋值新数组触发刷新（splice 原地改 @State 数组不通知，底部钮会冻）
    const next: GrabItem[] = this.localItems.slice();
    next.splice(index, 1, n);
    this.localItems = next;
  }

  build() {
    Column() {
      // r768：单标题+副行已选x/y左/全选胶囊右（与候选弹窗图二同款）
      Row({ space: 8 }) {
        Text('抓取结果').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text()).layoutWeight(1).textAlign(TextAlign.Start)
      }.width('100%').padding({ left: 16, right: 16, top: 16, bottom: 6 })
      if (this.localItems.length > 1) {
        Row({ space: 12 }) {
          Text(`已选 ${this.selectedUrls().length} / ${this.localItems.length}`)
            .fontSize(13).fontColor(Theme.muted()).layoutWeight(1)
          Button(this.localItems.length > 0 && this.selectedUrls().length >= this.localItems.length ? '全不选' : '全选')
            .border({ width: 1, color: Theme.controlBorder() })
            .systemMaterial(Theme.material()).padding({ left: 16, right: 16 })
            .height(36).borderRadius(18).fontSize(14)
            .backgroundColor(Theme.glass()).backgroundEffect(Theme.glassEffect())
            .fontColor(Theme.text()).focusable(false)
            .onClick(() => {
              this.setAll(!(this.localItems.length > 0 && this.selectedUrls().length >= this.localItems.length));
            })
        }.width('100%').padding({ left: 16, right: 38, bottom: 8 })
      }

      if (this.loading || this.hint.length > 0) {
        Row({ space: 8 }) {
          if (this.loading) {
            LoadingProgress().width(18).height(18)
          }
          Text(this.hint.length > 0 ? this.hint : '正在抓取…')
            .fontSize(12)
            .fontColor($r('sys.color.font_primary'))
            .opacity(0.7)
            .layoutWeight(1)
            .maxLines(3)
        }.width('100%').padding({ left: 16, right: 16, bottom: 8 })
      }

      List({ space: 4 }) {
        ForEach(this.localItems, (item: GrabItem, index: number) => {
          ListItem() {
            Row({ space: 8 }) {
              // r773：统一 56x56 缩略图槽 r878 与文件页一致对齐标题（图片真图，其余官方图标占位）
              Stack() {
                if (/\.(jpe?g|png|webp|gif|bmp|avif)(\?|#|$)/i.test(item.link.url)) {
                  Image(item.link.url).width(56).height(56).borderRadius(12)
                    .objectFit(ImageFit.Cover)
                } else {
                  Image(MediaHelper.fileTileIcon(item.link.fileName, '', item.link.url))
                    .width(56).height(56).objectFit(ImageFit.Cover)
                }
              }.width(56).height(56).borderRadius(12).clip(true).flexShrink(0)
              .backgroundColor('rgba(128,128,128,0.12)')
              .alignContent(Alignment.Center)
              Column() {
                Text(this.displayName(item))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .fontColor($r('sys.color.font_primary'))
                Text(item.metaLabel(this.isPrimary(item, index)))
                  .fontSize(12)
                  .fontColor($r('sys.color.font_primary'))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                if (this.showDiagnostics) {
                  // r588：诊断文字放大 + 深色胶囊底 + 高对比浅黄字，浅色毛玻璃背景下也看得清。
                  Text(this.diagnosticText(item, index))
                    .fontSize(12)
                    .fontColor('#FFE9A8')
                    .fontWeight(FontWeight.Medium)
                    .maxLines(3)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .backgroundColor('rgba(28, 26, 20, 0.82)')
                    .borderRadius(8)
                    .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                    .margin({ top: 2 })
                  Text(redactUrlForLog(item.link.url))
                    .fontSize(10)
                    .fontColor('#E8E8E8')
                    .backgroundColor('rgba(28, 26, 20, 0.72)')
                    .borderRadius(8)
                    .padding({ left: 8, right: 8, top: 2, bottom: 2 })
                    .maxLines(2)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .margin({ top: 2 })
                }
              }.layoutWeight(1).alignItems(HorizontalAlign.Start)
              // r181 M-09：预览按钮（只给非 HLS 的视频，Video 组件不支持 m3u8）；
              // r253：主视频那行不显示（星标已经说明它是主视频，“预览”按钮会让人以为它是预览片），广告/预览照旧
              if (this.previewEnabled && isVideoLink(item.link) && !this.isPrimary(item, index)) {
                Button('预览').border({ width: 1, color: Theme.controlBorder() }).systemMaterial(Theme.material()).padding({ left: 12, right: 12 }).height(32).fontSize(13)
                  .backgroundColor(Theme.glass()).fontColor($r('sys.color.font_primary')).borderRadius(16)
                  .onClick(() => {
                    this.previewTapAt = Date.now();
                    this.controller?.close();
                    this.onPreview(item.link);
                  })
              }
              // r773：勾选圆移尾部右端，去蓝底与「✓ 已选」文字，未选空心圆
              SymbolGlyph(item.selected ? $r('sys.symbol.checkmark_circle_fill') :
                $r('sys.symbol.circle')).fontSize(24)
                .fontColor([item.selected ? '#007AFF' : Theme.muted()]).flexShrink(0)
            }.padding({ left: 12, right: 14, top: 8, bottom: 8 })
              .borderRadius(16)
              .backgroundColor(Theme.rowBg())
              .onClick(() => {
                if (Date.now() - this.previewTapAt > 350) {
                  this.toggle(index, !item.selected);
                }
              })
          }
        })
      }.layoutWeight(1).padding({ left: 16, right: 24 }).scrollBarWidth(4)
      // r779：无取消钮点空白/侧滑关；展开诊断移到底部左侧与下载等宽，右上角不再放
      Row({ space: 12 }) {
        Button(this.showDiagnostics ? '收起诊断' : '展开诊断')
          .border({ width: 1, color: Theme.controlBorder() })
          .layoutWeight(1).height(48).borderRadius(24).fontSize(15)
          .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */
          .fontColor(Theme.text()).focusable(false)
          .onClick(() => {
            this.showDiagnostics = !this.showDiagnostics;
            if (this.showDiagnostics) {
              this.onRefreshPlaylists();
            }
          })
        Button('下载')
          .border({ width: 1, color: Theme.controlBorder() })
          .layoutWeight(1).height(48).borderRadius(24).fontSize(15)
          .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */
          // r771：取消勾选也不变灰；未选点按提示先勾选
          .fontColor(Theme.text()).focusable(false)
          .onClick(() => {
            const picked: GrabItem[] = this.localItems.filter((it: GrabItem) => it.selected);
            if (picked.length === 0) {
              promptAction.showToast({ message: '请先勾选' });
              return;
            }
            this.onDownload(picked.map((it: GrabItem) => it.link));
          })
      }.width('100%').padding({ left: 16, right: 16, top: 10, bottom: 16 })
    }
    .width('100%')
    .height(520)
  }
}

/** 保存密码弹窗（独立结构 + 回调，r49）：旧的 @BuilderParam 写法里内容读到的 this 是弹窗自己，
 * 不是浏览器页，保存按了没反应。host/username 走 props，保存走 onSave 回调。 */
@CustomDialog
struct SavePasswordDialog {
  controller?: CustomDialogController;
  host: string = '';
  username: string = '';
  onSave: () => void = () => {};
  onCancel: () => void = () => {};
  onDismiss: () => void = () => {};

  aboutToDisappear(): void {
    this.onDismiss();
  }

  build() {
    Column() {
      Text(`保存 ${this.host} 的密码？`).fontSize(18).fontWeight(FontWeight.Bold).fontColor($r('sys.color.font_primary')).width('100%').textAlign(TextAlign.Start)
      Text(`账号：${this.username}`).fontSize(14).fontColor($r('sys.color.font_primary'))
      Row({ space: 12 }) {
        Button('保存').border({ width: 1, color: Theme.controlBorder() }).layoutWeight(1).height(48).borderRadius(24).fontSize(15)
          .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */ // r820 真材质不叠自绘
          .fontColor(Theme.text()).focusable(false)
          .onClick(() => {
            this.onSave();
          })
      }.width('100%').padding({ top: 12 })
    }
    .width('100%')
    .padding(16)
  }
}

/** 标签页管理弹窗（独立结构 + 回调，r49）：旧的 @BuilderParam 写法里 this.tabs 是 undefined，
 * 一渲染读 .length 就闪退（23:20 崩溃日志 BrowserLite.ets:895）。标签列表走 @Prop + @Watch，
 * 页里关/移标签后要重赋 this.tabs（slice 一份新的）才触发 @Watch；切换/新建走回调，关弹窗由页里做。 */
@CustomDialog
struct TabsManagerDialog {
  controller?: CustomDialogController;
  @Prop @Watch('onTabsChanged') tabs: TabInfo[] = [];
  @Prop @Watch('onTabsChanged') currentTabId: number = 0;
  onSwitch: (tabId: number) => void = () => {};
  onCloseTab: (index: number) => void = () => {};
  // r178 M-01：标签拖拽排序后，把新顺序回传给页面（页面写回 this.tabs 并保存）
  onReorder: (tabs: TabInfo[]) => void = () => {};
  onNew: () => void = () => {};
  onCopyAll: () => void = () => {};
  onClose: () => void = () => {};
  onDismiss: () => void = () => {};
  @State localTabs: TabInfo[] = [];
  @State localCurrentTabId: number = 0;

  aboutToAppear(): void {
    this.localTabs = this.tabs.slice();
    this.localCurrentTabId = this.currentTabId;
  }

  onTabsChanged(): void {
    this.localTabs = this.tabs.slice();
    this.localCurrentTabId = this.currentTabId;
  }

  // r178 M-05：当前标签在列表里的序号（0 起，找不到时按 0 算）
  private currentTabIndex(): number {
    const idx: number = this.localTabs.findIndex((t: TabInfo) => t.id === this.localCurrentTabId);
    return idx < 0 ? 0 : idx;
  }

  aboutToDisappear(): void {
    this.onDismiss();
  }

  build() {
    Column() {
      Row() {
        // r178 M-05：标题栏显示“当前序号/总数”，如“标签页（2/5）”
        Text(`标签页（${this.localTabs.length > 0 ? this.currentTabIndex() + 1 : 0}/${this.localTabs.length}）`).fontSize(18).fontWeight(FontWeight.Bold).fontColor($r('sys.color.font_primary')).width('100%').textAlign(TextAlign.Start)
        // r290：「关闭」按钮已按用户要求删除（与「取消」同属关闭类；宿主 onClose 仅关弹窗），
        // 关弹窗走点外侧/侧滑（宿主 autoCancel: true）
      }.padding({ left: 16, right: 16, top: 12, bottom: 12 })
      List({ space: 4 }) {
        ForEach(this.localTabs, (tab: TabInfo, index: number) => {
          // r178 M-01：长按拖动这一行可重排标签顺序
          ListItem() {
            Row({ space: 8 }) {
              // r178 M-05：每行前面显示序号（1 起）
              Text(`${index + 1}`)
                .fontSize(13)
                .fontColor($r('sys.color.font_primary'))
                .opacity(0.55)
                .width(22)
                .textAlign(TextAlign.Center)
              Text(tab.id === this.localCurrentTabId ? '● ' : '○ ')
                .fontSize(14)
                .fontColor($r('sys.color.font_primary'))
              // 点标题/网址文字就切换到这个标签（r51：r50 把 onClick 挂在整列上，
              // 容器级点按手势抢了旁边 × 的点击，× 按了没反应；改成挂在两行文字上，× 是平级按钮不再被抢）
              Column() {
                Text(tab.title.length > 0 ? tab.title : tab.url)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .fontSize(14)
                  .fontColor($r('sys.color.font_primary'))
                  .onClick(() => {
                    this.onSwitch(tab.id);
                  })
                Text(tab.url)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .fontSize(12)
                  .fontColor($r('sys.color.font_primary'))
                  .onClick(() => {
                    this.onSwitch(tab.id);
                  })
              }.layoutWeight(1)
              Button('×').border({ width: 1, color: Theme.controlBorder() }).width(32).height(32).fontSize(16).padding(0).margin({ left: 4 })
                .backgroundColor(Theme.glass()).fontColor($r('sys.color.font_primary')).borderRadius(16).onClick(() => {
                  this.onCloseTab(index);
                }).systemMaterial(Theme.material())
            }.padding(8)
          }.draggable(true)
        })
      }
      .layoutWeight(1).padding({ left: 16, right: 24 }).scrollBarWidth(4) // r778：滑轨槽拉开不贴行/×钮
      // r178 M-01：拖拽排序——拖动时实时换位（返回 true 才允许落下），松手后把新顺序回传给页面保存
      .onItemMove((from: number, to: number) => {
        if (from < 0 || to < 0 || from >= this.localTabs.length || to >= this.localTabs.length || from === to) {
          return false;
        }
        const moved: TabInfo = this.localTabs[from];
        this.localTabs.splice(from, 1);
        this.localTabs.splice(to, 0, moved);
        this.localTabs = this.localTabs.slice();
        return true;
      })
      .onItemDrop((event: ItemDragInfo, itemIndex: number, insertIndex: number, isSuccess: boolean) => {
        if (isSuccess) {
          this.onReorder(this.localTabs.slice());
        }
      })
      Row({ space: 8 }) {
        Button('新标签').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(48).borderRadius(24).fontSize(15)
          .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */.fontColor($r('sys.color.font_primary')).borderRadius(20)
          .onClick(() => {
            this.onNew();
          }).systemMaterial(Theme.material())
        Button('复制全部标签链接').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(48).borderRadius(24).fontSize(15)
          .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */.fontColor($r('sys.color.font_primary')).borderRadius(20)
          .onClick(() => {
            this.onCopyAll();
          }).systemMaterial(Theme.material())
      }.padding({ left: 16, right: 16, top: 12, bottom: 12 })
    }
    .width('92%')
    .height('72%')
  }
}

/** 域名→App 映射提示（独立结构 + 回调，r49）：同上，@BuilderParam 里 this 指错对象。 */
@CustomDialog
struct UrlMappingDialog {
  controller?: CustomDialogController;
  packages: string = '';
  url: string = '';
  onOpenInApp: () => void = () => {};
  onCancel: () => void = () => {};
  onDismiss: () => void = () => {};

  aboutToDisappear(): void {
    this.onDismiss();
  }

  build() {
    Column() {
      Text('用其他应用打开？').fontSize(18).fontWeight(FontWeight.Bold).fontColor($r('sys.color.font_primary')).width('100%').textAlign(TextAlign.Start)
      Text(`该域名已映射到应用（${this.packages}），是否用对应应用打开？`)
        .fontSize(14).fontColor($r('sys.color.font_primary'))
      Text(this.url).fontSize(12).fontColor($r('sys.color.font_primary')).maxLines(1)
      // r308：原写法两个按钮按文字固有宽度排（7 字 + 8 字 ×15fp + 各 36vp 内边距 ≈ 305vp），
      // 超过弹窗内宽（85% 屏宽 − 32vp 内边距 ≈ 279vp），右按钮被挤出弹窗右缘、文字截断。
      // 改 Row 满宽 + 两按钮 layoutWeight(1) 等分、内边距收窄，文字 maxLines(1) 居中兜底省略。
      Row({ space: 8 }) {
        Button('用其他应用打开').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 6, right: 6 }).height(48).borderRadius(24).fontSize(15)
          .layoutWeight(1).labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */.fontColor($r('sys.color.font_primary')).borderRadius(20)
          .onClick(() => {
            this.onOpenInApp();
          }).systemMaterial(Theme.material())
        Button('继续在浏览器打开').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 6, right: 6 }).height(48).borderRadius(24).fontSize(15)
          .layoutWeight(1).labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */.fontColor($r('sys.color.font_primary')).borderRadius(20)
          .onClick(() => {
            this.onCancel();
          }).systemMaterial(Theme.material())
      }.width('100%')
    }
    .padding(16)
    .width('92%')
  }
}

/** 本站设置弹窗（独立结构 + 回调，r49）：旧的 @BuilderParam 写法里 this.siteAdblock 这些在弹窗上不存在，
 * 开关按了没反应（图一）。6 项开关走 props 进、本地 @State 改，保存时一次性 onSave 回传；
 * 取消按钮已删（r49），关弹窗走统一的侧滑返回 / 点遮罩，不保存就丢弃。 */
@CustomDialog
struct SiteSettingsDialog {
  controller?: CustomDialogController;
  host: string = '';
  adblock: boolean | null = null;
  desktop: boolean | null = null;
  javascript: boolean | null = null;
  popupBlock: boolean | null = null;
  capture: boolean | null = null;
  blockWebsite: boolean | null = null;
  // r183 M-25：新增的按站点 9 项里可接线的 7 项（ignoreSslErrors 平台不支持、thirdPartyCookies 无 Web API，不暴露）
  forceZoom: boolean | null = null;
  forceTextSelection: boolean | null = null;
  forceContextMenu: boolean | null = null;
  saveData: boolean | null = null;
  doNotTrack: boolean | null = null;
  removeIdentifyingHeaders: boolean | null = null;
  userAgent: string = '';
  onSave: (adblock: boolean | null, desktop: boolean | null, javascript: boolean | null, popupBlock: boolean | null, capture: boolean | null, blockWebsite: boolean | null, forceZoom: boolean | null, forceTextSelection: boolean | null, forceContextMenu: boolean | null, saveData: boolean | null, doNotTrack: boolean | null, removeIdentifyingHeaders: boolean | null, userAgent: string) => void = () => {};
  onDismiss: () => void = () => {};
  @State localAdblock: boolean | null = null;
  @State localDesktop: boolean | null = null;
  @State localJavascript: boolean | null = null;
  @State localPopupBlock: boolean | null = null;
  @State localCapture: boolean | null = null;
  @State localBlockWebsite: boolean | null = null;
  @State localForceZoom: boolean | null = null;
  @State localForceTextSelection: boolean | null = null;
  @State localForceContextMenu: boolean | null = null;
  @State localSaveData: boolean | null = null;
  @State localDoNotTrack: boolean | null = null;
  @State localRemoveIdentifyingHeaders: boolean | null = null;
  @State localUserAgent: string = '';

  aboutToAppear(): void {
    this.localAdblock = this.adblock;
    this.localDesktop = this.desktop;
    this.localJavascript = this.javascript;
    this.localPopupBlock = this.popupBlock;
    this.localCapture = this.capture;
    this.localBlockWebsite = this.blockWebsite;
    this.localForceZoom = this.forceZoom;
    this.localForceTextSelection = this.forceTextSelection;
    this.localForceContextMenu = this.forceContextMenu;
    this.localSaveData = this.saveData;
    this.localDoNotTrack = this.doNotTrack;
    this.localRemoveIdentifyingHeaders = this.removeIdentifyingHeaders;
    this.localUserAgent = this.userAgent;
  }

  aboutToDisappear(): void {
    this.onDismiss();
  }

  private nextTriState(v: boolean | null): boolean | null { return v === null ? true : v === true ? false : null; }
  private triStateText(v: boolean | null): string { return v === null ? '跟随全局' : v ? '开' : '关'; }
  build() {
    Column() {
      Text(`本站设置：${this.host}`)
        .fontSize(17)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text('点右侧按钮在 跟随全局 / 开 / 关 之间切换')
        .fontSize(12)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')
        .margin({ top: 6, bottom: 12 })
      // 12 项三态行 + UA 行总高超过弹窗可用高：中间区滚动，标题与保存按钮固定，
      // 否则底部行被裁、保存按钮够不着（截图实证）
      Scroll() {
        Column() {
      Row() {
        Text('广告拦截')
          .fontSize(15)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
          .margin({ right: 8 })
        Button(this.triStateText(this.localAdblock)).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 8, right: 8 })
          .height(40)
          .fontSize(14)
          .width(104).flexShrink(0)
          .backgroundColor(Theme.glass()) // r818 平灰填充→通透玻璃
          .fontColor($r('sys.color.font_primary'))
          .borderRadius(20)
          .onClick(() => {
            this.localAdblock = this.nextTriState(this.localAdblock);
          })
          .systemMaterial(Theme.material())
      }
      .width('100%')
      .constraintSize({ minHeight: 46 })
      .padding({ top: 3, bottom: 3 })
      .justifyContent(FlexAlign.SpaceBetween)
      .alignItems(VerticalAlign.Center)
      Row() {
        Text('桌面模式')
          .fontSize(15)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
          .margin({ right: 8 })
        Button(this.triStateText(this.localDesktop)).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 8, right: 8 })
          .height(40)
          .fontSize(14)
          .width(104).flexShrink(0)
          .backgroundColor(Theme.glass()) // r818 平灰填充→通透玻璃
          .fontColor($r('sys.color.font_primary'))
          .borderRadius(20)
          .onClick(() => {
            this.localDesktop = this.nextTriState(this.localDesktop);
          })
          .systemMaterial(Theme.material())
      }
      .width('100%')
      .constraintSize({ minHeight: 46 })
      .padding({ top: 3, bottom: 3 })
      .justifyContent(FlexAlign.SpaceBetween)
      .alignItems(VerticalAlign.Center)
      Row() {
        Text('JavaScript')
          .fontSize(15)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
          .margin({ right: 8 })
        Button(this.triStateText(this.localJavascript)).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 8, right: 8 })
          .height(40)
          .fontSize(14)
          .width(104).flexShrink(0)
          .backgroundColor(Theme.glass()) // r818 平灰填充→通透玻璃
          .fontColor($r('sys.color.font_primary'))
          .borderRadius(20)
          .onClick(() => {
            this.localJavascript = this.nextTriState(this.localJavascript);
          })
          .systemMaterial(Theme.material())
      }
      .width('100%')
      .constraintSize({ minHeight: 46 })
      .padding({ top: 3, bottom: 3 })
      .justifyContent(FlexAlign.SpaceBetween)
      .alignItems(VerticalAlign.Center)
      Row() {
        Text('弹窗拦截')
          .fontSize(15)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
          .margin({ right: 8 })
        Button(this.triStateText(this.localPopupBlock)).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 8, right: 8 })
          .height(40)
          .fontSize(14)
          .width(104).flexShrink(0)
          .backgroundColor(Theme.glass()) // r818 平灰填充→通透玻璃
          .fontColor($r('sys.color.font_primary'))
          .borderRadius(20)
          .onClick(() => {
            this.localPopupBlock = this.nextTriState(this.localPopupBlock);
          })
          .systemMaterial(Theme.material())
      }
      .width('100%')
      .constraintSize({ minHeight: 46 })
      .padding({ top: 3, bottom: 3 })
      .justifyContent(FlexAlign.SpaceBetween)
      .alignItems(VerticalAlign.Center)
      Row() {
        Text('捕获音视频')
          .fontSize(15)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
          .margin({ right: 8 })
        Button(this.triStateText(this.localCapture)).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 8, right: 8 })
          .height(40)
          .fontSize(14)
          .width(104).flexShrink(0)
          .backgroundColor(Theme.glass()) // r818 平灰填充→通透玻璃
          .fontColor($r('sys.color.font_primary'))
          .borderRadius(20)
          .onClick(() => {
            this.localCapture = this.nextTriState(this.localCapture);
          })
          .systemMaterial(Theme.material())
      }
      .width('100%')
      .constraintSize({ minHeight: 46 })
      .padding({ top: 3, bottom: 3 })
      .justifyContent(FlexAlign.SpaceBetween)
      .alignItems(VerticalAlign.Center)
      Row() {
        Text('屏蔽整个网站')
          .fontSize(15)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
          .margin({ right: 8 })
        Button(this.triStateText(this.localBlockWebsite)).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 8, right: 8 })
          .height(40)
          .fontSize(14)
          .width(104).flexShrink(0)
          .backgroundColor(Theme.glass()) // r818 平灰填充→通透玻璃
          .fontColor($r('sys.color.font_primary'))
          .borderRadius(20)
          .onClick(() => {
            this.localBlockWebsite = this.nextTriState(this.localBlockWebsite);
          })
          .systemMaterial(Theme.material())
      }
      .width('100%')
      .constraintSize({ minHeight: 46 })
      .padding({ top: 3, bottom: 3 })
      .justifyContent(FlexAlign.SpaceBetween)
      .alignItems(VerticalAlign.Center)
      // r183 M-25：新增的按站点项（ignoreSslErrors 平台不支持、thirdPartyCookies 无 Web API，不暴露）
      Row() {
        Text('强制允许缩放')
          .fontSize(15)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
          .margin({ right: 8 })
        Button(this.triStateText(this.localForceZoom)).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 8, right: 8 })
          .height(40)
          .fontSize(14)
          .width(104).flexShrink(0)
          .backgroundColor(Theme.glass())
          .fontColor($r('sys.color.font_primary'))
          .borderRadius(20)
          .onClick(() => {
            this.localForceZoom = this.nextTriState(this.localForceZoom);
          })
          .systemMaterial(Theme.material())
      }
      .width('100%')
      .constraintSize({ minHeight: 46 })
      .padding({ top: 3, bottom: 3 })
      .justifyContent(FlexAlign.SpaceBetween)
      .alignItems(VerticalAlign.Center)
      Row() {
        Text('强制允许文本选择')
          .fontSize(15)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
          .margin({ right: 8 })
        Button(this.triStateText(this.localForceTextSelection)).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 8, right: 8 })
          .height(40)
          .fontSize(14)
          .width(104).flexShrink(0)
          .backgroundColor(Theme.glass())
          .fontColor($r('sys.color.font_primary'))
          .borderRadius(20)
          .onClick(() => {
            this.localForceTextSelection = this.nextTriState(this.localForceTextSelection);
          })
          .systemMaterial(Theme.material())
      }
      .width('100%')
      .constraintSize({ minHeight: 46 })
      .padding({ top: 3, bottom: 3 })
      .justifyContent(FlexAlign.SpaceBetween)
      .alignItems(VerticalAlign.Center)
      Row() {
        Text('强制允许右键菜单')
          .fontSize(15)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
          .margin({ right: 8 })
        Button(this.triStateText(this.localForceContextMenu)).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 8, right: 8 })
          .height(40)
          .fontSize(14)
          .width(104).flexShrink(0)
          .backgroundColor(Theme.glass())
          .fontColor($r('sys.color.font_primary'))
          .borderRadius(20)
          .onClick(() => {
            this.localForceContextMenu = this.nextTriState(this.localForceContextMenu);
          })
          .systemMaterial(Theme.material())
      }
      .width('100%')
      .constraintSize({ minHeight: 46 })
      .padding({ top: 3, bottom: 3 })
      .justifyContent(FlexAlign.SpaceBetween)
      .alignItems(VerticalAlign.Center)
      Row() {
        Text('省流量（本站不加载图片）')
          .fontSize(15)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
          .margin({ right: 8 })
        Button(this.triStateText(this.localSaveData)).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 8, right: 8 })
          .height(40)
          .fontSize(14)
          .width(104).flexShrink(0)
          .backgroundColor(Theme.glass())
          .fontColor($r('sys.color.font_primary'))
          .borderRadius(20)
          .onClick(() => {
            this.localSaveData = this.nextTriState(this.localSaveData);
          })
          .systemMaterial(Theme.material())
      }
      .width('100%')
      .constraintSize({ minHeight: 46 })
      .padding({ top: 3, bottom: 3 })
      .justifyContent(FlexAlign.SpaceBetween)
      .alignItems(VerticalAlign.Center)
      Row() {
        Text('发送 Do Not Track（仅下载请求）')
          .fontSize(15)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
          .margin({ right: 8 })
        Button(this.triStateText(this.localDoNotTrack)).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 8, right: 8 })
          .height(40)
          .fontSize(14)
          .width(104).flexShrink(0)
          .backgroundColor(Theme.glass())
          .fontColor($r('sys.color.font_primary'))
          .borderRadius(20)
          .onClick(() => {
            this.localDoNotTrack = this.nextTriState(this.localDoNotTrack);
          })
          .systemMaterial(Theme.material())
      }
      .width('100%')
      .constraintSize({ minHeight: 46 })
      .padding({ top: 3, bottom: 3 })
      .justifyContent(FlexAlign.SpaceBetween)
      .alignItems(VerticalAlign.Center)
      Row() {
        Text('移除识别头（仅下载请求）')
          .fontSize(15)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
          .margin({ right: 8 })
        Button(this.triStateText(this.localRemoveIdentifyingHeaders)).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 8, right: 8 })
          .height(40)
          .fontSize(14)
          .width(104).flexShrink(0)
          .backgroundColor(Theme.glass())
          .fontColor($r('sys.color.font_primary'))
          .borderRadius(20)
          .onClick(() => {
            this.localRemoveIdentifyingHeaders = this.nextTriState(this.localRemoveIdentifyingHeaders);
          })
          .systemMaterial(Theme.material())
      }
      .width('100%')
      .constraintSize({ minHeight: 46 })
      .padding({ top: 3, bottom: 3 })
      .justifyContent(FlexAlign.SpaceBetween)
      .alignItems(VerticalAlign.Center)
      Row() {
        Text('自定义 UA')
          .fontSize(15)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
          .margin({ right: 8 })
        TextInput({ text: this.localUserAgent, placeholder: '留空 = 跟随全局' }).backgroundColor(Theme.inputBg())
          .height(40)
          .fontSize(13)
          .layoutWeight(2)
          .borderRadius(20)
          .onChange((v: string) => {
            this.localUserAgent = v;
          })
      }
      .width('100%')
      .constraintSize({ minHeight: 46 })
      .padding({ top: 3, bottom: 3 })
      .justifyContent(FlexAlign.SpaceBetween)
      .alignItems(VerticalAlign.Center)
        }.width('100%').alignItems(HorizontalAlign.Start)
          // 右侧留滚动条位：滑轨不再压住「跟随全局」按钮右缘（真机截图）
          .padding({ right: 14 })
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
      Row({ space: 12 }) {
        Button('保存').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 })
          .layoutWeight(1)
          .height(48)
          .fontSize(15)
          .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */ // r818 平灰填充→通透玻璃
          .fontColor($r('sys.color.font_primary'))
          .borderRadius(20)
          .onClick(() => {
            this.onSave(this.localAdblock, this.localDesktop, this.localJavascript, this.localPopupBlock, this.localCapture, this.localBlockWebsite, this.localForceZoom, this.localForceTextSelection, this.localForceContextMenu, this.localSaveData, this.localDoNotTrack, this.localRemoveIdentifyingHeaders, this.localUserAgent);
          }).systemMaterial(Theme.material())
      }
      .width('100%')
      .margin({ top: 14 })
    }
    .padding({ left: 20, right: 20, top: 18, bottom: 18 })
    .width('88%')
    .height('86%')
    .alignItems(HorizontalAlign.Start)
  }
}

/**
 * r288 A6：浏览器页是 HdsNavigation 的目标页（自带完整浏览器 chrome，宿主隐藏原生
 * 标题栏，页面内部一切保持原样），不再是 @Entry 路由页。导航衔接三件事：
 * ① 进页参数（url/incognito/bookmarklet）由宿主包装组件经下面三个 @Prop 传入
 *    （原 router.getParams，aboutToAppear 里经 routeParams() 还原成同样的记录读）；
 * ② 返回键：宿主目标页的 onBackPressed 经 backHandlerSink 桥接到本组件的
 *    onBackPress()（原 @Entry 页面回调，逻辑一字未动）；
 * ③ 回到本页时的刷新（原 onPageShow）：宿主在目标页 onShown 时递增 shownTick，
 *    本组件 @Watch 到变化后调 onPageShow()，时机与旧版一致（首次打开也触发一次）。
 */
@Component
export struct BrowserLite {
  /** 宿主传入：初始地址（从书签/历史/Drive/首页带过来） */
  @Prop navUrl: string = '';
  /** 宿主传入：一次性无痕（'1' = 开） */
  @Prop navIncognito: string = '';
  /** 宿主传入：书签小脚本（从书签页点 bookmarklet 进来时有值） */
  @Prop navBookmarklet: string = '';
  /** r469：宿主传入：↓ 回程重开时要恢复的滚动位置（vp，字符串传参；
   * 空/0 = 不恢复）。只有 MainTabs 消费 ↓ 交接时才带，其余入口恒空 */
  @Prop navScrollY: string = '';
  /** r471：宿主传入：↓ 回程重开时要带回的网页内历史链（JSON 串，URL
   * 数组、旧→新，最后一项为落地页）。只有 MainTabs 消费 ↓ 交接时才带，
   * 其余入口恒空；恢复实例据它在真实历史耗尽后逐级回退（见 onBackPress） */
  @Prop navChain: string = '';
  /** 宿主在目标页每次 onShown 时递增；@Watch 触发后走原 onPageShow 的回页刷新 */
  @Prop @Watch('onDestShown') shownTick: number = 0;
  /** 宿主包装组件给的回注口：aboutToAppear 里把本组件的 onBackPress 闭包交回去 */
  backHandlerSink: (handler: () => boolean) => void = () => {};
  @State tabs: TabInfo[] = [new TabInfo(1, 'about:blank')];
  /** r220：标签只在首次挂载算一次。aboutToAppear 每次回到本页都会跑，之前每次都重算标签，
   * 会把正在看的标签用偏好里可能滞后的旧数据覆盖掉。 */
  private hasRestoredTabs: boolean = false;
  @State currentTabId: number = 1;
  @State addressText: string = 'about:blank';
  @State addressToggleOn: boolean = false; // r825 地址栏 Toggle 真材质宿主
  @State findBarToggleOn: boolean = false;
  /** 当前搜索引擎（顶部按钮显示它的图标，点开可切换） */
  @State searchEngineName: string = 'Google';
  /** 当前引擎的本地图标（切换引擎时同步换掉，不用退出重进） */
  @State engineIcon: Resource = $r('app.media.engine_google');
  /** 当前页地址（独立 @State 字符串）：Web 的 src 直接读它，绝不读可能 undefined 的 getter */
  @State currentUrl: string = 'about:blank';
  // 应用主动 loadUrl 的时间（onLoadIntercept 保险用，见 loadUrlApp）
  private appNavAt: number = 0;
  // 正在回退导航（onBackPress 用返回栈回上一页时置 true，syncCurrentUrl 见到就不压栈）
  private isGoingBack: boolean = false;
  // 最近点的链接（JS click 监听上报）：onLoadIntercept 拿导航目标和它对一下，
  // 对上就是用户点的链接，放行；对不上才是广告跳转
  private lastLinkClickHref: string = '';
  private lastLinkClickAt: number = 0;
  @State canGoBack: boolean = false;
  @State canGoForward: boolean = false;
  /** Web 懒加载开关：诊断证明 Web 在首帧创建会闪退，延后 300ms 再挂载 */
  @State webReady: boolean = false;
  /** r192 M-70：当前生效的文字大小（@State 绑定 .textZoomRatio()，设置页改完回来 onPageShow 同步，Web 自动重应用） */
  @State appliedTextSize: number = 100;
  /** 抓取结果（可勾选） */
  @State grabItems: GrabItem[] = [];
  @State showGrabDialog: boolean = false;
  /** 正在抓取（窗口先开、内容后台填） */
  @State grabLoading: boolean = false;
  /** r560：本轮抓取开始时间与代次。loading 只靠异步 finally 清除时，
   * 弹窗创建抛错或异步永不返回会让按钮永久静默；代次用来隔离被判定
   * 过期后重开的新一轮，旧一轮迟到结果不得覆盖新列表或清新 loading。 */
  private grabStartedAt: number = 0;
  private grabGeneration: number = 0;
  /** r580：抓取候选探测并发闸（最多 4 路，余下排队） */
  private probeQueue: ProbeQueueEntry[] = [];
  private probeInFlight: Map<string, Promise<void>> = new Map<string, Promise<void>>();
  private probeRunning: number = 0;
  /** 抓取窗口里的提示行（抓取中/没抓到/失败原因） */
  @State grabHint: string = '';
  /** 隐私模式（Web 的 incognitoMode，不保存历史/Cookie） */
  @State incognito: boolean = false;
  /** r371：上次已应用的“无痕模式默认开启”设置值。浏览器组件常驻不销毁，
   * aboutToAppear 只在首次挂载读一次默认值——设置页改完回来靠 onPageShow
   * 比对这个字段，变过才同步，避免每次回页都重挂 Web */
  private lastIncognitoDefault: boolean = false;
  /** r371：本会话由带参 incognito=1 一次性强制无痕：默认开关的回页同步
   * 只许把它打开、不许关掉（一次性语义优先于默认值） */
  private incognitoParamForced: boolean = false;
  /** r372：上次已应用的“默认桌面模式”设置值（与 lastIncognitoDefault 同款：
   * 本组件常驻，默认值只在首次挂载读一次，onPageShow 靠比对它同步新值） */
  private lastDesktopModeDefault: boolean = false;
  /** r373：地址栏下置的当前生效布局（true = 地址栏停靠底部工具栏上方，
   * 顶部只剩状态栏占位行；false = 现行顶部地址栏，布局逐像素不变）。
   * 设置值 bottomAddressBar 此前只落盘无人读，本版接上消费端。 */
  @State addressBarAtBottom: boolean = false;
  /** r373：上次已应用的“地址栏放底部”设置值（同 lastIncognitoDefault 款：
   * onPageShow 比对它做回页同步，改完设置不用重启应用） */
  private lastBottomAddressBar: boolean = false;
  /** r254：无图模式（底部菜单开关，会话内有效；关掉当前站的图片加载） */
  @State noImageMode: boolean = false;
  /** r254：网页加载进度（0–100，WebView onProgressChange 驱动；0 或 100 时进度条隐藏） */
  @State pageProgress: number = 0;
  /** 桌面模式（桌面版 UA + 桌面版页面） */
  @State desktopMode: boolean = false;
  /** 阅读模式（正文提取后的干净阅读页） */
  @State readingMode: boolean = false;
  @State readingContent: string = '';
  /** 保存密码提示 */
  @State showPasswordPrompt: boolean = false;
  /** 标签页管理弹窗 */
  @State showTabsDialog: boolean = false;
  /** r178 M-04：关闭标签撤销条（5 秒内可撤销） */
  @State showUndoBar: boolean = false;
  @State undoBarText: string = '';
  /** r179 M-14：页内查找——查找条显隐、关键词、结果文案（如“3/12”） */
  @State showFindBar: boolean = false;
  @State findQuery: string = '';
  @State findResult: string = '';
  /** r181 M-09：页内视频预览——预览层显隐、预览的视频地址 */
  @State showVideoPreview: boolean = false;
  @State previewVideoUrl: string = '';
  @State previewAvPlaying: boolean = false;
  @State previewUseAvPlayer: boolean = false;
  private previewAvPlayer: media.AVPlayer | null = null;
  /** r181 M-09：视频预览控制器（关闭时停播） */
  private previewVideoController: VideoController = new VideoController();
  private lastClosedTab: TabInfo | null = null;
  private lastClosedTabIndex: number = -1;
  private lastClosedWasCurrent: boolean = false;
  private undoTimerId: number = 0;
  /** r178 M-03：边缘滑动切标签——Web 宽度（右边缘判定用）、触摸起点、是否已触发 */
  private webWidthVp: number = 0;
  private edgeTouchStartX: number = -1;
  private edgeTouchStartY: number = -1;
  private edgeSwipeDone: boolean = false;
  private edgeSwipeHandled: boolean = false;
  @State showMoreMenu: boolean = false;
  /** 主题刷新触发器：光感切主题时自增，build 读到它就重画（根背景色里引用） */
  @State themeTick: number = 0;
  private themeListener: () => void = () => {
    this.themeTick++;
  };
  /** 当前网页是否深色（= 网页深色模式开关）：底栏图标与状态栏时间都盖在网页上，按网页深浅反色，不按系统主题 */
  @State isPageDark: boolean = SettingsStore.getInstance().webDarkMode;
  /** 顶部状态栏实底色：默认主题底色（实色、不透明）；detectPageTheme 上报网页顶栏实测色后跟它走，顶部不再透出网页图。 */
  @State topShieldColor: string = Theme.background();
  /** 标题栏随滚动隐藏：下滑藏、上滑现（与底部栏同一套逻辑） */
  @State titleBarHiddenByScroll: boolean = false;
  /** 顶部条的“滚动联动”进度：0 = 在页顶（更透），1 = 已下滑一段（实色）。对应沉浸光感最佳实践里标题栏的渐变模糊思路 */
  @State topBarScroll: number = 0;
  /** 本站设置弹窗 */
  @State showSiteSettings: boolean = false;
  @State siteSettingsTick: number = 0; // r937 保存本站设置后强制 Web 属性重算
  private lastSiteSettingsChangedTick: number = 0;
  @State siteAdblock: boolean | null = null;
  @State siteDesktop: boolean | null = null;
  @State siteJavascript: boolean | null = null;
  @State sitePopupBlock: boolean | null = null;
  @State siteCapture: boolean | null = null;
  @State siteBlockWebsite: boolean | null = null;
  // r183 M-25：按站点新增项
  @State siteForceZoom: boolean | null = null;
  @State siteForceTextSelection: boolean | null = null;
  @State siteForceContextMenu: boolean | null = null;
  @State siteSaveData: boolean | null = null;
  @State siteDoNotTrack: boolean | null = null;
  @State siteRemoveIdentifyingHeaders: boolean | null = null;
  @State siteUserAgent: string = '';
  /** 快捷方式条 */
  @State shortcuts: ShortcutItem[] = [];
  /** 域名→App 映射提示 */
  @State showUrlMappingPrompt: boolean = false;
  @State pendingMappingUrl: string = '';
  @State pendingMappingPackages: string = '';
  /** 搜索建议 */
  @State suggestions: string[] = [];
  @State showSuggestions: boolean = false;
  private suggestGen: number = 0;
  private suggestTimer: number = -1;

  private webController: webview.WebviewController = new webview.WebviewController();
  /** r236：隐藏的取流 WebView 控制器——只给 NavWebFetcher 用真实导航拉 HLS 清单，
   * 不显示、不参与浏览；挂上后 NavWebFetcher 才能走导航取流。 */
  private navWebController: webview.WebviewController = new webview.WebviewController();
  private jsBridge: JsBridge = new JsBridge();
  /** 上次弹过映射提示的地址（同一地址只提示一次） */
  private lastMappingPromptUrl: string = '';
  private inputController: TextInputController = new TextInputController();
  private nextTabId: number = 2;
  /** JS 桥回调可能不在 UI 线程：先只记到普通字段，推迟到主线程再处理 */
  private pendingPasswordQueue: PendingPasswordSnapshot[] = [];
  private activePasswordSnapshot: PendingPasswordSnapshot | null = null;
  private passwordGeneration: number = 0;
  private pendingBookmarklet: string = '';
  private pendingBookmarkletUrl: string = '';
  private normalSessionTabs: TabInfo[] = [];
  private normalSessionCurrentTabId: number = 1;
  private normalSessionUrl: string = '';
  private shareSession: ShareParseSession = new ShareParseSession();
  private shareResult: ShareParseResult | null = null;
  /** r772：分享解析代次，取消/新一轮递增，迟到结果丢弃 */
  private shareParseGen: number = 0;
  private shareParseController: CustomDialogController | null = null;
  private localYtExtractor: ((url: string, quality?: number, estSize?: number) => Promise<ShareParseResult>) | null = null;
  private shareResultController: CustomDialogController | null = null;
  private douyuRateLabel: string = '';
  private huyaRateLabel: string = '';
  private liveRateGeneration: number = 0;
  private dnsAutoRetryTimer: number = -1;
  private grabSource: GrabSourceSnapshot | null = null;
  private pendingMediaQueue: PendingMedia[] = [];
  private mediaDialogScheduled: boolean = false;
  /** r716①：本页是否已在导航早段补注过嗅探 Hook（换页清零，避免每帧进度回调重复注入） */
  private sniffEarlyInjectedThisPage: boolean = false;
  /** 嗅探到的视频地址（已去重）：抓取列表打开时合并进去，静态抓取拿不到 XHR 加载的 m3u8；
   * 换页面时清掉；数量显示在“抓取本页”按钮上 */
  @State foundMediaLinks: GrabbedLink[] = [];

  /** 避让区高度（vp）：按官方文档在 aboutToAppear 里量，存 @State 触发重渲染。默认 48/20 是兜底（Mate 80 Pro 状态栏比 32vp 高，32 兜不住），量到真值就替换，量不到也不重叠。 */
  /** 顶部/底部避让高度（vp）：读 AppStorage，横竖屏切换自动刷新 */
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  @StorageProp('bottomInsetVp') bottomInsetVp: number = 20;

  /** 底部栏滚动隐藏：向下滚时隐藏，向上滚时恢复（Web onScroll 驱动，animateTo 做平移动画） */
  @State bottomBarHidden: boolean = false;
  /** r576：栏显隐防抖定时器与待应用状态。标题栏在布局流里 56↔0 变高会让
   * Web 视口在滚动手势中途 resize、打断手势（真机「有时候滑动不了」）；
   * 显隐改为滚动停稳 300ms 后才应用，手势期间布局恒定。 */
  private barToggleTimer: number = -1;
  private pendingBarsHidden: boolean = false;
  /** r577：最后一次 onScroll 时刻与栏切换待应用时刻——定时器只挂一次、
   * 到期自查是否停稳，旧口径每个 onScroll 事件 clear+重挂定时器，滚动热路径 churn */
  private lastScrollEventAt: number = 0;
  /** r576：浏览页触摸诊断计数（节流打点，判触摸是否到达 Web） */
  private touchDownCount: number = 0;
  private touchMoveCount: number = 0;
  private lastTouchLogAt: number = 0;
  /** r469：当前页面的最新滚动偏移（vp）——与底栏隐藏共用 onScroll 的
   * yOffset 逐次记下（scrollDirAnchorY 带 8vp 死区、值会滞后，故另记原始
   * 最新值）；点 ↓ 回首页时随页面 URL 一并交接，回来时滚回此处 */
  private lastScrollY: number = 0;
  /** r469：本实例要恢复的滚动位置（vp）：仅 ↓ 回程重开的实例由 navScrollY
   * 带入，首次 onPageEnd 后 scrollTo 一次即清零，之后不再干预 */
  private pendingRestoreScrollY: number = 0;
  /** r471：↓ 回程恢复实例的虚拟历史链（URL 数组，旧→新）与当前指针：
   * ptr 指向链中「当前页」那一项（初始 = 最后一项 = 落地页），返回时
   * 逐级往小走；ptr < 0 表示本实例没有虚拟链（普通实例恒 -1，返回行为
   * 与既有口径逐字一致）。仅恢复实例由 navChain 在 aboutToAppear 记入 */
  private restoreChain: string[] = [];
  private restorePtr: number = -1;
  /** r471：虚拟链回退步刚发出的目标 URL：这步的 onPageEnd 落地后据它清
   * WebView 真实历史（见 onPageEnd 的 r471 段）；非链步恒空 */
  private chainStepTarget: string = '';
  /** 滚动方向锚点与当前认定方向：yOffset 单次波动很小（回弹/舍入/标题栏收起引起的视口变化），
   * 直接拿当前 y 跟上一次 y 比大小，会在一次滑动里反复翻转方向，标题栏高度动画被反复打断重播，
   * 看着就是顶部抖动。改成锚点 + 8vp 死区：只有朝反方向滚出 8vp 以上，才改认方向。 */
  private scrollDirAnchorY: number = 0;
  private scrollDirDown: boolean = true;

  /** 底部 TabBar 的一格：图标 + 可选的数量角标，透明底，材质从 TabBar 透出来。
   * 点击直接挂在格子 Row 的 onClick 上，不走 Tabs 的 onTabBarClick/onChange——
   * onTabBarClick 跟 Tabs 选中态联动，每次点按除了报点的那个 index，还会再报一次 0 把下载页顶上来；
   * 格子自己的 onClick 只触发一次，点哪个就是哪个。 */
  @Builder
  /**
   * r256：isImage=true 时图标走 SVG 图片（Image.fillColor 换色，取色逻辑与 SymbolGlyph 完全一致：
   * 网页深色模式开=#007AFF 蓝，否则 #18181B；实心填充 SVG 的 fill 会被 fillColor 整体替换）。
   */
  private bottomTabItem(icon: Resource, countText: string, actionIndex: number, isImage: boolean = false) {
    Row({ space: 4 }) {
      if (isImage) {
        Image(icon).width(28).height(28)
          .fillColor(this.isPageDark ? '#007AFF' : '#18181B')
      } else {
        SymbolGlyph(icon).fontSize(28).fontColor([this.isPageDark ? '#007AFF' : '#18181B'])
      }
      if (countText !== '') {
        Text(countText).fontSize(14).fontColor(this.isPageDark ? '#007AFF' : '#18181B')
      }
      // 格子定高 64vp：Tabs 不再设固定高，高度由这格子撑开（和原来胶囊一样高）
      // 图标上移 5vp：浮动 TabBar 比格子略高，格子在里面贴底放，图标会比胶囊中心低约 5vp，整体上移对齐光学中心
    }.justifyContent(FlexAlign.Center).width('100%').height(64).translate({ y: -5 })
    .onClick(() => {
      this.handleBottomTabAction(actionIndex);
    })
  }

  /**
   * r471：快照「当前页之前的后退链」（旧→新，最后一项 = 当前页），给 ↓
   * 交接用。两段来源：
   * - 虚拟段：本实例本身是 ↓ 回程恢复实例时，手里还有没退完的虚拟链
   *   restoreChain[0..restorePtr]（最后一项是当初的落地页）；
   * - 真实段：webController.getBackForwardEntries() 的 entries[0..
   *   currentIndex]（同步 API；控制器未就绪等异常时整段取不到）。
   * 合并规则：有虚拟段时，在真实段里找虚拟段最后一项（锚点）的最后一次
   * 出现，真实段只取锚点之后的部分拼上——恢复后新点开的页面靠这部分接
   * 上；链步回退会在真实段里留下「锚点页 + 倒序的链页」，锚点定位能把
   * 倒序部分整段排除，不把链越接越错。无虚拟段时真实段即全链。真实段
   * 取不到时退回虚拟段（恢复实例）或 [当前页]（普通实例）。
   * 收尾不变式：最后一项必须是当前页（标签切换等场景真实段末项可能对
   * 不上，补当前页）；相邻重复折叠（重定向/重载会留同址连排条目，留着
   * 会让一次返回看起来没反应）；全链截断到最近 50 条（与自维护返回栈
   * 同口径）。
   */
  private snapshotBackChain(): string[] {
    let virtualSeg: string[] = [];
    if (this.restorePtr >= 0 && this.restoreChain.length > 0) {
      virtualSeg = this.restoreChain.slice(0, this.restorePtr + 1);
    }
    let realSeg: string[] = [];
    try {
      const list: webview.BackForwardList = this.webController.getBackForwardEntries();
      const upto: number = Math.min(list.currentIndex, list.size - 1);
      for (let i = 0; i <= upto; i++) {
        const item: webview.HistoryItem = list.getItemAtIndex(i);
        // 条目地址字段是 historyUrl（已提交地址，与 currentUrl 同源）；
        // 为空时退回 historyRawUrl（原始请求地址）
        const u: string = item.historyUrl && item.historyUrl.length > 0 ? item.historyUrl : item.historyRawUrl;
        if (u && u.length > 0 && u !== 'about:blank') {
          realSeg.push(u);
        }
      }
    } catch (e) {
      // 控制器未就绪等：真实段取不到，按只有虚拟段/当前页处理
    }
    let merged: string[] = [];
    if (virtualSeg.length > 0 && realSeg.length > 0) {
      const anchor: string = virtualSeg[virtualSeg.length - 1];
      let cut: number = -1;
      for (let i = realSeg.length - 1; i >= 0; i--) {
        if (realSeg[i] === anchor) {
          cut = i;
          break;
        }
      }
      merged = virtualSeg.concat(cut >= 0 ? realSeg.slice(cut + 1) : realSeg);
    } else if (realSeg.length > 0) {
      merged = realSeg;
    } else {
      merged = virtualSeg;
    }
    if (this.currentUrl !== 'about:blank' &&
      (merged.length === 0 || merged[merged.length - 1] !== this.currentUrl)) {
      merged.push(this.currentUrl);
    }
    const folded: string[] = [];
    for (const u of merged) {
      if (folded.length === 0 || folded[folded.length - 1] !== u) {
        folded.push(u);
      }
    }
    return folded.length > 50 ? folded.slice(folded.length - 50) : folded;
  }

  /** 底部四个页签的动作（r54：书签换成标签，插在 更多 前面） */
  private handleBottomTabAction(index: number): void {
    if (index === 0) {
      // r469：先把“离开时正在看的页面”交接出去——当前页 URL + 滚动位置
      // （vp）。本实例随后的 popToRoot 会被销毁，r468 的回程只切回浏览
      // 页签（起始页），用户得重新搜索；交接值由 MainTabs 在回程消费时
      // 读走、按它重压一个 BrowserLite 直接回到这一页（消费见
      // MainTabs.handleRootBack）。无痕模式不留交接（隐私优先，回程只
      // 切页签）；空白页同样不交接。必须写在 popToRoot 之前，与信号同理。
      const backUrl: string = (!this.incognito && this.currentUrl !== 'about:blank') ? this.currentUrl : '';
      AppStorage.setOrCreate<string>('returnBrowserUrl', backUrl);
      AppStorage.setOrCreate<number>('returnBrowserScrollY', backUrl.length > 0 ? Math.round(this.lastScrollY) : 0);
      // r471：网页内历史链一并交接（恢复实例据它逐级回退，见
      // snapshotBackChain）；无交接（无痕/空白页）时写空串防陈值残留。
      // r472：浏览设置「回程带回历史链」关时同样写空串、不快照——恢复侧
      // 拿到空链自然不启用虚拟链段，等同 r470（只回当前页）
      AppStorage.setOrCreate<string>('returnBrowserChain',
        backUrl.length > 0 && SettingsStore.getInstance().browserReturnChain ?
          JSON.stringify(this.snapshotBackChain()) : '');
      // r468：回首页前先自增 'goHomeDownloadsSignal' 武装一次性回程——
      // MainTabs 消费信号后置 returnToBrowserArmed，用户在首页再侧滑
      // 一下即切回浏览页签（消费链见 MainTabs.consumeGoHomeSignal）。
      // 信号须写在 popToRoot 之前：压栈场景靠 Home 目标页 onShown 直读，
      // 写晚了 onShown 会读到旧水位
      const homeSignal: number = AppStorage.get<number>('goHomeDownloadsSignal') ?? 0;
      AppStorage.setOrCreate<number>('goHomeDownloadsSignal', homeSignal + 1);
      NavStore.popToRoot();
    } else if (index === 1) {
      this.startGrab();
    } else if (index === 2) {
      this.openTabsDialog();
    } else if (index === 3) {
      this.openMoreMenu();
    }
  }

  /** “更多”菜单控制器：每次打开新建一个，把当下的隐私/桌面/标签数传进去（状态会变，不能只建一次复用）。 */
  private moreMenuController: CustomDialogController | null = null;
  private mseHintController: CustomDialogController | null = null; // r824 真材质确认窗

  private openMoreMenu(): void {
    this.moreMenuController = new CustomDialogController({
      builder: MoreMenuDialog({
        incognito: this.incognito,
        tabsCount: this.tabs.length,
        bookmarked: BookmarkStore.getInstance().getAll().some((b) => b.url === this.currentUrl),
        onPrivacy: () => { this.showMoreMenu = false; this.toggleIncognito(); },
        onTabs: () => { this.showMoreMenu = false; this.openTabsDialog(); },
        onHistory: () => { this.showMoreMenu = false; NavStore.push('History'); },
        onSiteSettings: () => { this.showMoreMenu = false; this.openSiteSettings(); },
        onSavePage: () => { this.showMoreMenu = false; this.saveWebPage(); },
        onCaptured: () => { this.showMoreMenu = false; NavStore.push('CapturedLinks'); },
        onFind: () => { this.showMoreMenu = false; this.openFindBar(); },
        onSettings: () => { this.showMoreMenu = false; NavStore.push('Settings'); },
        // r263：底部菜单只剩一行 4 个操作（历史/收藏/复制/刷新）
        onBookmark: () => { this.showMoreMenu = false; this.toggleBookmarkCurrentPage(); },
        onCopyLink: () => { this.showMoreMenu = false; this.copyCurrentLink(); },
        onRefresh: () => { this.showMoreMenu = false; this.webController.refresh(); },
        onDismiss: () => { this.showMoreMenu = false; }
      }),
      alignment: DialogAlignment.Bottom, // r819 用户定：更多菜单改到底部悬浮卡（同加号底表）
      // r823 间距减小（r822 真机间距过大）：系统弹窗 Bottom 对齐已自带
      // 安全区上抬，再叠 max(bottomInsetVp,28) 是双算避让。只补胶囊本体：
      // 底边距 8 + 胶囊高 64 + 间距 8，inset 不足 28 时补差；地址栏在
      // 底部时整组多一行 56 同步上移。
      offset: { dx: 0, dy: -(Math.max(28 - this.bottomInsetVp, 0) + 8 + 64 + 8 + (this.addressBarAtBottom ? 56 : 0)) },
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true, // 点空白关闭
      customStyle: false, // 关键：必须设为 false，系统背板才会渲染出整块圆角玻璃材质！
      // 与首页弹窗同宽悬浮卡（左右各约16vp、底部上抬16vp），不贴屏幕边框
      width: '92%',
      cornerRadius: 24,
      backgroundColor: Color.Transparent, // 防止系统默认实心白/黑背景盖住光感
      maskColor: 'rgba(0, 0, 0, 0.22)',
      // 核心：系统弹窗的沉浸光感必须配在 Controller 的 systemMaterial 字段上！
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback() // r819 统一弹窗档位/阴影跟设置
    });
    this.showMoreMenu = true;
    this.moreMenuController.open();
  }

  /** 5 张沉浸光感弹窗的控制器（关闭时用） */
  private passwordDialogController: CustomDialogController | null = null;
  private tabsDialogController: CustomDialogController | null = null;
  private urlMappingDialogController: CustomDialogController | null = null;
  private siteSettingsDialogController: CustomDialogController | null = null;

  /** 搜索引擎 → 本地图标（resources/base/media/engine_*.png，160×160 手绘） */
  private iconForEngine(name: string): Resource {
    if (name === 'Bing') {
      return $r('app.media.engine_bing');
    }
    if (name === 'DuckDuckGo') {
      return $r('app.media.engine_duckduckgo');
    }
    if (name === '百度') {
      return $r('app.media.engine_baidu');
    }
    if (name === 'Yandex') {
      return $r('app.media.engine_yandex');
    }
    if (name === 'Brave') {
      return $r('app.media.engine_brave');
    }
    if (name === 'Startpage') {
      return $r('app.media.engine_startpage');
    }
    if (name === '雅虎') {
      return $r('app.media.engine_yahoo');
    }
    return $r('app.media.engine_google');
  }

  /** 搜索引擎选择弹窗的控制器 */
  private engineDialogController: CustomDialogController | null = null;
  private engineAnchor: number[] = []; // r780：[x,y,w,h]

  /** 打开“切换搜索引擎”弹窗（顶栏那个按钮触发） */
  private openEngineDialog(): void {
    const a: number[] = this.engineAnchor;
    const anchored: boolean = a.length === 4;
    const menuW: number = calcMenuWidth(SEARCH_ENGINES.map((e: SearchEngine): string => e.name), true); // r781
    this.engineDialogController = new CustomDialogController({
      builder: SearchEngineDialog({
        current: this.searchEngineName,
        onPick: (name: string) => {
          this.searchEngineName = name;
          // 同步换图标：以前是按名字现取 favicon，切换后不重建、要退出重进才更新
          this.engineIcon = this.iconForEngine(name);
          try {
            const s: SettingsStore = SettingsStore.getInstance();
            s.searchEngineName = name;
            s.save().catch(() => {
              // 存不下也不影响本次
            });
          } catch (e) {
            // 忽略
          }
          this.engineDialogController?.close();
          promptAction.showToast({ message: `搜索引擎：${name}` });
        },
        onDismiss: () => {
          // 关闭时不做额外处理
        }
      }),
      alignment: anchored ? DialogAlignment.TopStart : DialogAlignment.Center,
      offset: anchored ? { dx: Math.max(8, a[0] + a[2] - menuW), dy: a[1] + a[3] + 8 - this.topInsetVp } : { dx: 0, dy: 0 },
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true, // r778：纯菜单/单选无取消钮，点空白关闭
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 16,
      width: menuW, // r781：按文字自适应宽
      maskColor: 'rgba(0, 0, 0, 0.25)',
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.engineDialogController.open();
  }

  /** 打开保存密码弹窗（沉浸光感） */
  private openPasswordPrompt(): void {
    this.passwordDialogController = new CustomDialogController({
      builder: SavePasswordDialog({
        host: this.activePasswordSnapshot ? this.activePasswordSnapshot.host : '',
        username: this.activePasswordSnapshot ? this.activePasswordSnapshot.username : '',
        onSave: () => { this.passwordDialogController?.close(); this.savePendingPassword(); },
        onCancel: () => { this.passwordDialogController?.close(); },
        onDismiss: () => { this.showPasswordPrompt = false; this.clearPendingPassword(false); }
      }),
      alignment: DialogAlignment.Center,
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } }, // r778：侧滑/返回关闭，点空白不关
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback() // r819 统一弹窗档位/阴影跟设置
    });
    this.showPasswordPrompt = true;
    this.passwordDialogController.open();
  }

  /** 打开标签页管理弹窗（沉浸光感） */
  private openTabsDialog(): void {
    this.tabsDialogController = new CustomDialogController({
      builder: TabsManagerDialog({
        tabs: this.tabs,
        currentTabId: this.currentTabId,
        onSwitch: (tabId: number) => {
          this.grabGeneration++; this.clearPendingPassword(true);
          const tab: TabInfo | undefined = this.tabs.find((t: TabInfo) => t.id === tabId);
          if (tab) {
            this.currentTabId = tab.id;
            this.currentUrl = tab.url;
            this.addressText = tab.url;
            try {
              this.loadUrlApp(tab.url);
            } catch (e) {
              // 忽略
            }
          }
          this.tabsDialogController?.close();
        },
        onCloseTab: (index: number) => { this.closeTab(index); },
        // r178 M-01：拖拽排序后更新标签顺序并保存
        onReorder: (newTabs: TabInfo[]) => {
          this.tabs = newTabs;
          this.saveTabs();
        },
        onNew: () => { this.newTab(); this.tabsDialogController?.close(); },
        onCopyAll: async () => {
          const urls: string = this.tabs.map((t: TabInfo) => t.url).join('\n');
          try {
            const data: pasteboard.PasteData =
              pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, urls);
            await pasteboard.getSystemPasteboard().setData(data);
            promptAction.showToast({ message: `已复制 ${this.tabs.length} 个标签链接` });
          } catch (e) {
            promptAction.showToast({ message: `复制失败: ${(e as Error).message}` });
          }
        },
        onClose: () => { this.tabsDialogController?.close(); },
        onDismiss: () => { this.showTabsDialog = false; }
      }),
      alignment: DialogAlignment.Center,
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } }, // r778：侧滑/返回关闭，点空白不关
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback() // r819 统一弹窗档位/阴影跟设置
    });
    this.showTabsDialog = true;
    this.tabsDialogController.open();
  }

  /** 打开域名→App 映射提示（沉浸光感） */
  private openUrlMappingPrompt(): void {
    this.urlMappingDialogController = new CustomDialogController({
      builder: UrlMappingDialog({
        packages: this.pendingMappingPackages,
        url: this.pendingMappingUrl,
        onOpenInApp: () => { this.urlMappingDialogController?.close(); this.openInMappedApp(); },
        onCancel: () => { this.urlMappingDialogController?.close(); },
        onDismiss: () => { this.showUrlMappingPrompt = false; }
      }),
      alignment: DialogAlignment.Center,
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } }, // r778：侧滑/返回关闭，点空白不关
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback() // r819 统一弹窗档位/阴影跟设置
    });
    this.showUrlMappingPrompt = true;
    this.urlMappingDialogController.open();
  }

  /** 打开本站设置弹窗（沉浸光感） */
  private openSiteSettingsDialog(): void {
    this.siteSettingsDialogController = new CustomDialogController({
      builder: SiteSettingsDialog({
        host: BrowserLite.hostOf(this.currentUrl),
        adblock: this.siteAdblock,
        desktop: this.siteDesktop,
        javascript: this.siteJavascript,
        popupBlock: this.sitePopupBlock,
        capture: this.siteCapture,
        blockWebsite: this.siteBlockWebsite,
        forceZoom: this.siteForceZoom,
        forceTextSelection: this.siteForceTextSelection,
        forceContextMenu: this.siteForceContextMenu,
        saveData: this.siteSaveData,
        doNotTrack: this.siteDoNotTrack,
        removeIdentifyingHeaders: this.siteRemoveIdentifyingHeaders,
        userAgent: this.siteUserAgent,
        onSave: (adblock: boolean | null, desktop: boolean | null, javascript: boolean | null, popupBlock: boolean | null, capture: boolean | null, blockWebsite: boolean | null, forceZoom: boolean | null, forceTextSelection: boolean | null, forceContextMenu: boolean | null, saveData: boolean | null, doNotTrack: boolean | null, removeIdentifyingHeaders: boolean | null, userAgent: string) => {
          this.siteAdblock = adblock;
          this.siteDesktop = desktop;
          this.siteJavascript = javascript;
          this.sitePopupBlock = popupBlock;
          this.siteCapture = capture;
          this.siteBlockWebsite = blockWebsite;
          this.siteForceZoom = forceZoom;
          this.siteForceTextSelection = forceTextSelection;
          this.siteForceContextMenu = forceContextMenu;
          this.siteSaveData = saveData;
          this.siteDoNotTrack = doNotTrack;
          this.siteRemoveIdentifyingHeaders = removeIdentifyingHeaders;
          this.siteUserAgent = userAgent;
          this.siteSettingsDialogController?.close();
          this.saveSiteSettings();
          // 本站 UA / 缩放 / 图片开关变了就立即应用
          this.applyUserAgent(true);
        },
        onDismiss: () => { this.showSiteSettings = false; }
      }),
      alignment: DialogAlignment.Center,
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } }, // r778：侧滑/返回关闭，点空白不关
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback() // r819 统一弹窗档位/阴影跟设置
    });
    this.showSiteSettings = true;
    this.siteSettingsDialogController.open();
  }

  /** r288 A6：把宿主经 @Prop 传进来的三个参数还原成旧版 router.getParams() 的记录形状，
   * 下面两处读取点（无痕、初始地址/书签脚本）的判断逻辑与旧版逐字一致 */
  private routeParams(): Record<string, string> | undefined {
    const p: Record<string, string> = {};
    if (this.navUrl.length > 0) {
      p.url = this.navUrl;
    }
    if (this.navIncognito.length > 0) {
      p.incognito = this.navIncognito;
    }
    if (this.navBookmarklet.length > 0) {
      p.bookmarklet = this.navBookmarklet;
    }
    return p;
  }

  /** r288 A6：宿主目标页 onShown → shownTick 变化 → 走原 onPageShow 的回页刷新 */
  private onDestShown(): void {
    this.onPageShow();
  }

  aboutToAppear(): void {
    // r143 临时诊断：挂载里程碑（写文件，闪退后下次启动能看到走到了哪一步）
    MountTrace.append('aboutToAppear 开始');
    // r288 A6：把返回键处理闭包回注给宿主目标页（它的 onBackPressed 调本组件的 onBackPress）
    this.backHandlerSink(() => this.onBackPress());
    // r469：↓ 回程重开的实例经 navScrollY 带回滚动位置（vp）：先记下，
    // 首次 onPageEnd 后滚回去一次（见 onPageEnd 的恢复段）；普通入口恒空
    const restoreY: number = parseInt(this.navScrollY, 10);
    if (!isNaN(restoreY) && restoreY > 0) {
      this.pendingRestoreScrollY = restoreY;
    }
    // r471：↓ 回程重开的实例经 navChain 带回网页内历史链（JSON URL 数组，
    // 旧→新）：记下链、指针初始指向最后一项（落地页）；真实历史耗尽后
    // 返回按链逐级退（见 onBackPress 的虚拟链段）。解析失败当没有——
    // 返回行为退回 r470 口径（侧滑直接回首页）
    if (this.navChain.length > 0) {
      try {
        const chain: string[] = JSON.parse(this.navChain) as string[];
        if (Array.isArray(chain) && chain.length > 0) {
          this.restoreChain = chain;
          this.restorePtr = chain.length - 1;
        }
      } catch (e) {
        // 忽略：链坏了就不带链
      }
    }
    // 顶栏的搜索引擎按钮显示当前引擎（设置页已不再放引擎选择）
    try {
      this.searchEngineName = SettingsStore.getInstance().searchEngineName;
    } catch (e) {
      this.searchEngineName = 'Google';
    }
    this.engineIcon = this.iconForEngine(this.searchEngineName);
    Theme.onThemeChanged(this.themeListener);
    const settings: SettingsStore = SettingsStore.getInstance();
    // 全屏布局是沉浸光感生效的前提（API 文档：只在全屏布局下展示），浏览器这页保持全屏；
    // 顶部避让按官方做法在 aboutToAppear 里量（窗口已布局，这时量才准），量到就替换兜底值。
    Immersive.measureAvoidArea(getContext(this) as common.UIAbilityContext).then((r: AvoidAreaSize) => {
      // 写进 AppStorage（本页的 topInsetVp/bottomInsetVp 是 @StorageProp，读 AppStorage 自动刷新；直接赋值只改本地副本）
      if (r.top > 0) {
        AppStorage.setOrCreate('topInsetVp', r.top);
      }
      if (r.bottom > 0) {
        AppStorage.setOrCreate('bottomInsetVp', r.bottom);
      }
    });
    // 每次回到浏览器页，同步一次网页深浅与状态栏图标反色：状态栏盖在网页上，只按网页深色模式反色（系统深色 + 网页浅色时图标变黑）
    this.isPageDark = SettingsStore.getInstance().webDarkMode;
    this.syncStatusBarIcons();
    this.incognito = settings.incognitoDefault;
    // r371：记下本次已应用的默认值，回页同步（onPageShow）以它为基准比对
    this.lastIncognitoDefault = settings.incognitoDefault;
    // r254：浏览页 ⋮ 菜单“无痕模式”带参进来（incognito=1）时一次性开无痕，不改默认设置；
    // Web 的 incognitoMode 本来就不存 Cookie/存储，历史也在下面按 incognito 门控不记。
    try {
      const incognitoParam = this.routeParams();
      if (incognitoParam && incognitoParam.incognito === '1') {
        this.incognito = true;
        this.incognitoParamForced = true;
      }
    } catch (e) {
      // 忽略
    }
    this.desktopMode = settings.desktopModeDefault;
    // r372：记下本次已应用的默认值，回页同步（onPageShow）以它为基准比对
    this.lastDesktopModeDefault = settings.desktopModeDefault;
    // r373：地址栏下置按存储值在首次挂载即应用，回页同步基准一并记下
    this.addressBarAtBottom = settings.bottomAddressBar;
    this.lastBottomAddressBar = settings.bottomAddressBar;
    MountTrace.append('设置已读，开始算标签');
    // 从其他页面带过来的初始地址（如 Drive 授权链接、书签、历史）
    try {
      const params = this.routeParams();
      // r220：标签只在首次挂载算一次。aboutToAppear 每次回到本页都会跑，之前每次都重算标签，
      // 会把正在看的标签用偏好里可能滞后的旧数据覆盖掉（上一轮 xnxx，重开却回百度就是这么来的）。
      if (!this.hasRestoredTabs) {
        this.hasRestoredTabs = true;
        if (params && params.url && params.url.length > 0) {
          const url: string = params.url;
          this.tabs = [new TabInfo(1, url)];
          this.currentTabId = 1;
          this.currentUrl = url;
          this.addressText = url;
        } else if (settings.restoreTabsOnStart) {
          // 启动时恢复上次打开的标签页（存在偏好里），返回栈一起还原，侧滑才能回上一页
          const saved: SavedTab[] = this.loadSavedTabs();
          if (saved.length > 0) {
            this.tabs = saved.map((s: SavedTab, i: number) => {
              const t: TabInfo = new TabInfo(i + 1, s.url);
              t.history = s.history.slice();
              return t;
            });
            this.nextTabId = saved.length + 1;
            // r219：回到存的那个标签（不是永远第一个）；存的 id 找不到就回第一个
            let curIdx: number = 0;
            try {
              const context: Context = getContext(this) as Context;
              const prefs = preferences.getPreferencesSync(context, { name: 'onedm_lite_tabs' });
              const savedId: number = prefs.getSync('saved_current_tab_id', 1) as number;
              const found: number = this.tabs.findIndex((t: TabInfo) => t.id === savedId);
              if (found >= 0) {
                curIdx = found;
              }
            } catch (e) {
              // 忽略，回第一个
            }
            this.currentTabId = this.tabs[curIdx].id;
            this.currentUrl = this.tabs[curIdx].url;
            this.addressText = this.tabs[curIdx].url;
            logInfo(`恢复标签: 共 ${this.tabs.length} 个，回到第 ${curIdx + 1} 个 ${this.urlForLog(this.currentUrl)}，返回栈 ${this.tabs[curIdx].history.length} 条`);
          }
        } else {
          // 默认打开主页
          const home: string = settings.homepageUrl;
          this.tabs = [new TabInfo(1, home)];
          this.currentTabId = 1;
          this.currentUrl = home;
          this.addressText = home;
        }
        // r141 诊断：记下这次要加载的初始标签（恢复开关 + 地址），再看闪退时到底在开哪个页面
        logInfo(`浏览器启动标签: ${this.urlForLog(this.currentUrl)}（共 ${this.tabs.length} 个，恢复开关 ${settings.restoreTabsOnStart ? '开' : '关'}）`);
      }
      // 空白页（about:blank）实际渲染出来是白的：直接按浅色算，不等 JS 检测
      if (this.currentUrl === 'about:blank') {
        this.isPageDark = false;
        this.topShieldColor = '#FFFFFF';
        this.syncStatusBarIcons();
      }
      if (params && params.bookmarklet && params.bookmarklet.length > 0) {
        this.pendingBookmarklet = params.bookmarklet;
        this.pendingBookmarkletUrl = this.currentUrl;
      }
    } catch (e) {
      // 没有参数就按默认首页
    }
    MountTrace.append(`标签已算 host=${hostnameOf(this.currentUrl)} 共${this.tabs.length}个`);
    this.shortcuts = ShortcutStore.getInstance().getAll();
    if (!settings.sniffEnabled) {
      logInfo('视频嗅探已在设置中关闭');
    }
    // UA 不在这里设：controller 未挂载时调用有风险，改在 onControllerAttached 里设
    this.jsBridge.handler = (url: string, type: string, headersJson: string, playlistText: string, contentType: string) => {
      this.onMediaFound(url, type, headersJson, playlistText, contentType);
    };
    this.jsBridge.loginHandler = (host: string, username: string, password: string) => {
      this.onLoginForm(host, username, password);
    };
    this.jsBridge.themeHandler = (isDark: boolean, bgCss: string) => {
      this.onPageThemeDetected(isDark, bgCss);
    };
    this.jsBridge.linkClickHandler = (href: string) => {
      this.lastLinkClickHref = href;
      this.lastLinkClickAt = Date.now();
    };
    this.jsBridge.userAgentHandler = (ua: string) => {
      // 每次都跟着更新：切了桌面模式 / 改了“浏览器用系统 UA”之后，
      // 下载器必须发和浏览器当前一致的 UA，否则会话对不上、CDN 回 403。
      if (ua.length > 0) {
        HttpClient.webUserAgent = ua;
      }
    };
    this.jsBridge.webFetchChunkHandler = (id: number, token: string, b64: string, isLast: boolean) => {
      WebViewFetcher.onWebFetchChunk(id, token, b64, isLast);
    };
    this.jsBridge.webFetchErrorHandler = (id: number, token: string, msg: string) => {
      WebViewFetcher.onWebFetchError(id, token, msg);
    };
    this.jsBridge.widthReportHandler = (json: string) => {
      logInfo(`页面宽度诊断: ${json}`);
    };
    this.jsBridge.mseHandler = (mime: string) => {
      this.onMseDetected(mime);
    };
    this.jsBridge.attachmentHandler = (url: string, fileName: string, headersJson: string,
      contentType: string, size: number) => {
      this.onAttachmentFound(url, fileName, headersJson, contentType, size);
    };
    this.jsBridge.workerClueHandler = (url: string, kind: string) => {
      this.onWorkerClue(url, kind);
    };
    try {
      StrongSniffStore.getInstance().init(getContext(this) as Context).catch(() => {});
    } catch (e) {}
    MountTrace.append('aboutToAppear 完成');
    // r192 M-70：文字大小初值（设置页改完回来由 onPageShow 同步）
    this.appliedTextSize = SettingsStore.getInstance().textSizePercent;
    // 延后挂载 Web，避开首帧创建 ArkWeb 导致的闪退。
    // r146：300ms 改 800ms（假设，待验证）——r145 日志证明闪退停在 aboutToAppear 完成之后、webReady 之前，
    // 这台设备算力层级 0，首帧渲染慢，300ms 的定时器可能撞上还没画完的首帧、触发重入渲染。先放宽到 800ms，
    // 让首帧画完再挂 Web；打开浏览器只慢 0.5 秒，感觉不到。
    setTimeout(() => {
      MountTrace.append('webReady=true，Web 将挂载');
      this.webReady = true;
    }, 800);
  }

  onPageShow(): void {
    // r192 M-70：从设置页回来时同步文字大小（改了就触发 Web 重应用，不用刷新页面）
    const curTextSize: number = SettingsStore.getInstance().textSizePercent;
    if (curTextSize !== this.appliedTextSize) {
      this.appliedTextSize = curTextSize;
    }
    // r371：从设置页回来时同步“无痕模式默认开启”（本组件常驻，aboutToAppear
    // 只在首次挂载读一次，不同步的话改完设置必须重启应用才生效）。仅在设置值
    // 变过时才动，且生效方式与页内隐私开关 toggleIncognito 一致（重挂 Web）；
    // 带参一次性无痕的会话不被默认值关掉。
    const incognitoDefNow: boolean = SettingsStore.getInstance().incognitoDefault;
    if (incognitoDefNow !== this.lastIncognitoDefault) {
      this.lastIncognitoDefault = incognitoDefNow;
      if ((incognitoDefNow || !this.incognitoParamForced) && this.incognito !== incognitoDefNow) {
        this.setIncognitoMode(incognitoDefNow);
      }
    }
    // r146 临时诊断：里程碑（闪退停在 aboutToAppear 完成之后、webReady 之前，补这一环定位是渲染还是定时器）
    MountTrace.append('onPageShow');
    // 从快捷方式管理页回来时刷新快捷条
    this.shortcuts = ShortcutStore.getInstance().getAll();
    MountTrace.append('onPageShow: 快捷条已刷');
    // 从设置页回来时把“安全 DNS（DoH）”的新选择应用上（改了才生效，没改就直接返回）。
    // r148：挂载时（controller 还没挂上）先不调——WebviewController.setHttpDns 是作用到整个 ArkWeb 内核的静态调用，
    // 旧 WebView 刚销毁、新 WebView 还没创建的空窗期调它，可能撞上内核状态不稳而闪退。
    // onControllerAttached 里也会调一次，挂载后由它来应用，不会漏；从设置页回来时 controller 已挂上，照常应用。
    if (this.controllerReady) {
      this.applySecureDns();
      MountTrace.append('onPageShow: DoH 已应用');
      // r180 M-06：从设置页回来时把化妆品过滤器的新选择应用上（改了才生效）
      this.injectCosmeticFilter();
    }
    // 切回页面时窗口已布局完，再量一次避让区：如果 aboutToAppear 那次量早了（量到 0、回落到兜底值），这里能拿到真值补上
    Immersive.measureAvoidArea(getContext(this) as common.UIAbilityContext).then((r: AvoidAreaSize) => {
      // 写进 AppStorage（本页的 topInsetVp/bottomInsetVp 是 @StorageProp，读 AppStorage 自动刷新；直接赋值只改本地副本）
      if (r.top > 0) {
        AppStorage.setOrCreate('topInsetVp', r.top);
      }
      if (r.bottom > 0) {
        AppStorage.setOrCreate('bottomInsetVp', r.bottom);
      }
    });
    // 每次回到浏览器页，同步一次网页深浅与状态栏图标反色：状态栏盖在网页上，只按网页深色模式反色（系统深色 + 网页浅色时图标变黑）
    this.isPageDark = SettingsStore.getInstance().webDarkMode;
    // 空白页（about:blank）实际渲染出来是白的：直接按浅色算，不用网页深色模式
    if (this.currentUrl === 'about:blank') {
      this.isPageDark = false;
      this.topShieldColor = '#FFFFFF';
    }
    this.syncStatusBarIcons();
    MountTrace.append('onPageShow: 状态栏已同步');
    // r372 开关普查：“默认桌面模式”此前只在 aboutToAppear 读一次，本组件常驻，
    // 设置页改完必须重启应用才生效（与 r371 修的无痕默认同病）。设置值变过时
    // 先同步会话模式，下面的 applyUserAgent 才会按新模式重设 UA。
    const desktopDefNow: boolean = SettingsStore.getInstance().desktopModeDefault;
    if (desktopDefNow !== this.lastDesktopModeDefault) {
      this.lastDesktopModeDefault = desktopDefNow;
      this.desktopMode = desktopDefNow;
    }
    // r373：“地址栏放底部”回页同步（与上方两项同款）。@State 翻转后 build
    // 按新布局重排：地址行从顶部标题区移到顶部工具栏上方的底部 chrome 里
    // （或反向移回），Web 与避让几何随 Column 自然重排，不用重启应用。
    const bottomAddrNow: boolean = SettingsStore.getInstance().bottomAddressBar;
    if (bottomAddrNow !== this.lastBottomAddressBar) {
      this.lastBottomAddressBar = bottomAddrNow;
      this.addressBarAtBottom = bottomAddrNow;
    }
    this.applyUserAgent();
    // r938 站点列表页保存/删除后回浏览器重载当前页生效
    const tickObj: Object | undefined = AppStorage.get('siteSettingsChangedTick');
    const tick: number = typeof tickObj === 'number' ? tickObj : 0;
    if (tick > 0 && tick !== this.lastSiteSettingsChangedTick) {
      this.lastSiteSettingsChangedTick = tick;
      this.siteSettingsTick++;
      if (this.isBlockedUrl(this.currentUrl)) {
        this.currentUrl = 'about:blank'; this.addressText = 'about:blank';
        try { this.webController.loadUrl('about:blank'); } catch (e) {}
      } else if (this.currentUrl !== 'about:blank') {
        try { this.loadUrlApp(this.currentUrl); } catch (e) {}
      }
    }
    // r147 临时诊断：onPageShow 体内做完才到这里（区分卡在 onPageShow 体内还是之后）
    MountTrace.append('onPageShow 完成');
  }

  aboutToDisappear(): void {
    if (this.uaFlushTimer !== -1) { clearTimeout(this.uaFlushTimer); this.uaFlushTimer = -1; }
    Theme.offThemeChanged(this.themeListener);
    this.restoreDnsAfterAutoRetry();
    this.clearPendingPassword(true);
    this.pendingBookmarklet = '';
    this.pendingBookmarkletUrl = '';
    this.grabGeneration++;
    this.releasePreviewAvPlayer();
    // r576：清栏显隐防抖定时器，防销毁后回调改状态
    if (this.barToggleTimer !== -1) {
      clearTimeout(this.barToggleTimer);
      this.barToggleTimer = -1;
    }
  }

  /** 官方系统返回回调（左边缘侧滑 / 返回键都会走这里，仅 @Entry 页面生效）。
   * 顺序：先关弹窗 → 再回上一个网页（网页自己的历史）→ 最后才回上一级（下载列表）。
   * 返回 true = 自己处理了，系统不再默认返回；返回 false = 用系统默认返回（回下载列表）。 */
  onBackPress(): boolean {
    // r178 M-03：刚用边缘滑动切了标签，这次返回直接消费，不再回退
    if (this.edgeSwipeHandled) {
      this.edgeSwipeHandled = false;
      return true;
    }
    if (this.closeTopDialog()) {
      return true;
    }
    // r217：controller 没挂上之前别碰 webController——点进浏览器立马侧滑返回时，
    // Web 还在 800ms 延后挂载里，accessBackward() 会直接闪退（APP_CRASH）。
    // 没挂上就跳过原生历史，走下面的返回栈 / 默认返回。
    if (this.controllerReady && this.webController.accessBackward()) {
      this.isGoingBack = true;
      const idxB: number = this.tabs.findIndex((t: TabInfo) => t.id === this.currentTabId);
      if (idxB >= 0 && this.tabs[idxB].history.length > 0) { this.tabs[idxB].history.pop(); }
      try {
        this.webController.backward();
      } catch (e) {
        this.isGoingBack = false;
        return false;
      }
      setTimeout(() => { this.isGoingBack = false; }, 3000);
      return true;
    }
    // 原生历史认不出来（MissAV 这类跳转/单页导航）：用自己的返回栈回上一页，
    // 再没有才回下载列表
    const idx: number = this.tabs.findIndex((t: TabInfo) => t.id === this.currentTabId);
    if (idx >= 0) {
      const tab: TabInfo = this.tabs[idx];
      const prev: string | undefined = tab.history[tab.history.length - 1];
      if (prev && prev.length > 0) {
        tab.history.pop();
        this.isGoingBack = true;
        this.loadUrlApp(prev);
        return true;
      }
    }
    // r471：↓ 回程恢复实例的虚拟历史链——真实历史（原生 + 上面的自维护
    // 返回栈）都耗尽后，按链指针逐级回链上的前一页（新鲜 loadUrl 加载，
    // 滚动位置不恢复）；指针到 0 才放行默认返回（pop 回首页，r470 往返
    // 语义不变）。普通实例 restorePtr 恒 -1，不进此段。isGoingBack 与
    // 返回栈回退同口径（防这次回退导航把离开的页面又压进返回栈）；
    // chainStepTarget 记下目标，这步的 onPageEnd 落地后清 WebView 真实
    // 历史——loadUrl 是新导航，不清的话刚离开的链页留在真实历史里，
    // 下一次返回会被 accessBackward 抢先弹回它、链上来回跳
    if (this.restorePtr > 0) {
      this.restorePtr--;
      this.isGoingBack = true;
      this.chainStepTarget = this.restoreChain[this.restorePtr];
      this.loadUrlApp(this.chainStepTarget);
      return true;
    }
    return false;
  }

  /** 页面级错误提示去重：同一条消息 5 秒内只弹一次 */
  private lastPageErrorMsg: string = '';
  private lastPageErrorAt: number = 0;
  /** 渲染进程重载节流（避免崩溃→重载→再崩溃的死循环） */
  private lastRenderReloadAt: number = 0;

  private toastPageError(msg: string): void {
    const now: number = Date.now();
    if (msg === this.lastPageErrorMsg && now - this.lastPageErrorAt < 5000) {
      return;
    }
    this.lastPageErrorMsg = msg;
    this.lastPageErrorAt = now;
    promptAction.showToast({ message: msg });
  }

  /** 关掉最上层打开的弹窗/阅读模式/搜索建议；返回是否关掉了一个 */
  private closeTopDialog(): boolean {
    // r290：视频预览层与页内查找条的 ✕ 已删，侧滑返回在这里接原 ✕ 的同一回调关掉它们（两层都在最上层，先于其他弹窗判断）
    if (this.showVideoPreview) { this.closeVideoPreview(); return true; }
    if (this.showFindBar) { this.closeFindBar(); return true; }
    if (this.showUrlMappingPrompt) { this.showUrlMappingPrompt = false; this.urlMappingDialogController?.close(); return true; }
    if (this.showSiteSettings) { this.showSiteSettings = false; this.siteSettingsDialogController?.close(); return true; }
    if (this.showPasswordPrompt) { this.showPasswordPrompt = false; this.passwordDialogController?.close(); this.clearPendingPassword(false); return true; }
    if (this.shareResultController) { this.shareResultController.close(); this.shareResultController = null; return true; }
    if (this.shareParseController) { this.shareParseController.close(); this.shareParseController = null; return true; }
    if (this.showGrabDialog) { this.closeGrabDialog(); return true; }
    if (this.showTabsDialog) { this.showTabsDialog = false; this.tabsDialogController?.close(); return true; }
    if (this.showMoreMenu) {
      this.showMoreMenu = false;
      this.moreMenuController?.close();
      return true;
    }
    if (this.showSuggestions) { this.showSuggestions = false; return true; }
    if (this.readingMode) { this.readingMode = false; return true; }
    return false;
  }

  /** r938 搜索建议真实现：开关开+引擎有建议地址才拉，防抖250ms，迟到丢弃 */
  private refreshSuggestions(value: string): void {
    const q: string = value.trim();
    if (this.suggestTimer !== -1) { clearTimeout(this.suggestTimer); this.suggestTimer = -1; }
    const settings: SettingsStore = SettingsStore.getInstance();
    if (!settings.searchSuggestions || q.length === 0 || q.includes('://') || q.includes('.')) {
      this.suggestions = []; this.showSuggestions = false; return;
    }
    const engine = settings.getSearchEngine();
    if (engine.suggestUrl.length === 0) { this.suggestions = []; this.showSuggestions = false; return; }
    const gen: number = ++this.suggestGen;
    this.suggestTimer = setTimeout(() => {
      this.suggestTimer = -1;
      HttpClient.fetchText(engine.suggestUrl.replace('%s', encodeURIComponent(q)), {}).then((text: string) => {
        if (gen !== this.suggestGen) { return; }
        const out: string[] = [];
        try {
          const m: RegExpMatchArray | null = text.match(/\[\s*("[^"]*"(?:\s*,\s*"[^"]*")*)\s*\]/g);
          const parsed: Object = JSON.parse(text.substring(text.indexOf('['), text.lastIndexOf(']') + 1)) as Object;
          const arr: Object[] = parsed as Object[];
          const list: Object = arr.length > 1 ? arr[1] : arr[0];
          if (Array.isArray(list)) {
            for (const item of list as Object[]) {
              if (typeof item === 'string' && item.length > 0) { out.push(item); }
              if (out.length >= 8) { break; }
            }
          }
        } catch (e) {
          const re: RegExp = /"s":\s*"([^"]+)"/g;
          let mm: RegExpExecArray | null = re.exec(text);
          while (mm !== null && out.length < 8) { out.push(mm[1]); mm = re.exec(text); }
        }
        this.suggestions = out;
        this.showSuggestions = out.length > 0;
      }).catch(() => {});
    }, 250);
  }

  /** r373：地址行本体（搜索框 + 搜索引擎按钮 + 搜索按钮），顶部标题区与
   * 底部 chrome 共用同一构建器——同一个 TextInput 实例形态、同一套回调与
   * 横滑切标签手势，两处行为逐项一致。atBottom=true 时停靠底部：高度恒 56
   * （不吃 titleBarHiddenByScroll 的收起动画，隐藏改由底部 chrome 整组的
   * bottomBarHidden 平移/淡出承担，与工具栏同进同出）；
   * atBottom=false 时与原顶部形态逐像素一致（随滚动 0/56 高度动画）。 */
  @Builder
  private addressBarRow(atBottom: boolean) {
    Row({ space: 8 }) {
      // 搜索框（r45）：输网址直达，输词按当前搜索引擎搜索；空白页时显示占位
      Toggle({ type: ToggleType.Button, isOn: $$this.addressToggleOn }) {
        TextInput({ placeholder: '搜索或输入网址', text: this.addressText === 'about:blank' ? '' : this.addressText, controller: this.inputController })
          .placeholderColor('#8E8E93')
          .fontSize(15)
          .fontColor(this.isPageDark ? '#007AFF' : '#18181B')
          .backgroundColor(Color.Transparent).border({ width: 0 })
          .borderRadius(20)
          .height(40)
          .width('100%')
          .selectAll(true)
          .onChange((value: string) => {
            this.addressText = value;
            this.refreshSuggestions(value);
          })
          .onSubmit(() => {
            this.showSuggestions = false;
            this.goToAddress(this.addressText);
          })
      }.layoutWeight(1).height(40).borderRadius(20)
      .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
      .systemMaterial(Theme.barMaterial())
      .onChange(() => { this.addressToggleOn = false; })
      // 搜索引擎按钮（r115）：从设置页挪过来，点一下就切；显示当前引擎的前两个字符
      Row() {
        // 本地打包的图标：不联网、首帧就有、也不会因为 favicon 只有 16px 而发虚
        Image(this.engineIcon)
          .width(22)
          .height(22)
          .objectFit(ImageFit.Contain)
          .draggable(false)
      }
      .width(40)
      .height(40)
      .borderRadius(20)
      .backgroundColor(this.isPageDark ? 'rgba(255,255,255,0.14)' : 'rgba(0,0,0,0.07)')
      .justifyContent(FlexAlign.Center)
      .onClick(() => {
        this.openEngineDialog();
      })
      .onAreaChange((oldArea: Area, newArea: Area) => {
        const pos: Position | undefined = newArea.globalPosition;
        if (pos) { this.engineAnchor = [Number(pos.x) || 0, Number(pos.y) || 0, Number(newArea.width) || 0, Number(newArea.height) || 0]; }
      })
      // 搜索按钮（r47）：点一下按当前输入搜 / 打开网址，和回车键一样
      Row() {
        SymbolGlyph($r('sys.symbol.magnifyingglass'))
          .fontSize(20)
          .fontColor([this.isPageDark ? '#007AFF' : '#18181B'])
      }
      .width(40)
      .height(40)
      .borderRadius(20)
      .backgroundColor(this.isPageDark ? 'rgba(255,255,255,0.14)' : 'rgba(0,0,0,0.07)')
      .justifyContent(FlexAlign.Center)
      .onClick(() => {
        this.goToAddress(this.addressText);
      })
    }
    .width('100%')
    .height(56) // r578：高度恒定，显隐改悬浮层平移/淡出，不再改变 Web 视口高度
    .clip(true)
    .alignItems(VerticalAlign.Center)
    .padding({ left: 16, right: 16 })
    // r178 M-02：顶栏左右滑动切换标签（左滑→下一个，右滑→上一个；点按仍可聚焦搜索框）
    .gesture(
      PanGesture({ direction: PanDirection.Horizontal, distance: 30 })
        .onActionEnd((event: GestureEvent) => {
          if (event.offsetX < -60) {
            this.switchTab(1);
          } else if (event.offsetX > 60) {
            this.switchTab(-1);
          }
        })
    )
  }

  build(): void {
    // alignContent 用 Bottom：底部栏直接贴底（不再靠一个整屏 Transparent 容器去“推”它），
    // 顶部护盾与快捷条用 position 绝对定位到各自的位置，网页占满整层。
    Stack() {
      // 主层：Web 直接占满全屏（真沉浸），状态栏/手势条区由 expandSafeArea 扩展；
      // 包裹 Web 的外层 Column 和顶部 Blank 占位条已删（死板白条的来源）；
      // 网页顶部避让改由 JS 注入（injectTopInset：给 body 加 padding-top + MutationObserver 持久监听），上滑时内容流过状态栏下方。
      if (this.webReady) {
        // 自绘标题栏（r44）：r39–r43 用的 HdsNavigation 在本页从没渲染出标题栏
        // （NavPathStack 从没 push 过目的地；r43 真机确认顶上只剩白，占位条 104vp 全空），
        // 改回 ArkUI 原生组件——搜索框 + 搜索按钮（r45，r46 删掉返回按钮，返回统一走侧滑；r47 加搜索按钮），自适应顶色，随滚动收起。
        // 标题栏占状态栏高度 + 56vp，Web 只占剩下的区域。
        // r578：标题栏改悬浮覆盖层（见下方 Stack 内 addressBarRow 覆盖层），
        // 不再占布局流。旧口径标题栏高度 56<->0 动画直接改变 Web 组件高度，
        // 视口 resize 触发页面滚动位置重算，滑动中/惯性期页面跳变、不跟手。
        // 现在 Web 高度恒定（状态栏占位 + 剩余区域），栏显隐只平移/淡出覆盖层。
        Stack() {
        Column() {
          Column() {
            Row()
              .width('100%')
              .height(Math.max(this.topInsetVp, 36))
          }
          .width('100%')
          .backgroundColor(this.topShieldColor)
          Column() {
        Web({ src: this.currentUrl, controller: this.webController, incognitoMode: this.incognito })
          // r152：总览模式关掉，改成跟原版 1DM 一样。原版 LightningView 默认
          // setUseWideViewPort(false) + setLoadWithOverviewMode(false)（读不到设置时默认值都是 false），
          // 只有切桌面 UA 时才临时把两个都开成 true。之前这里是 overviewModeAccess(true)，
          // 相当于一直开着“宽视口 + 缩放适配”，meta 里的 width=device-width 被顶掉，布局视口卡在 1024。
          // r151 只加 metaViewport(true) 不够——总览模式还开着，视口照样 1024。
          // r845：r837 overview(true)+r838 initialScale(76) 真机证伪且把视频画面
          // 纵向压扁（用户确认画面变窄），改回 r152 原口径 overview 关、initialScale
          // 100；真正起作用的是 meta 改写（iw 480→366）+广告位塌陷+控件常驻。
          .overviewModeAccess(false)
          .initialScale(100)
          .layoutMode(WebLayoutMode.NONE)
          // r151：强制解析页面的 viewport meta（华为官方文档 web.d.ts metaViewport：
          // UA 不含 Mobile 时 meta 里的 viewport 默认不解析、走 1024 默认布局，显式设 true 可覆盖）。
          .metaViewport(true)
          .javaScriptProxy({
            object: this.jsBridge,
            name: 'JSInterface',
            methodList: ['onMediaFound', 'onLoginForm', 'onPageThemeDetected', 'onLinkClick', 'onUserAgent', 'onWebFetchChunk', 'onWebFetchError', 'onWidthReport', 'onMseDetected', 'onAttachmentFound', 'onWorkerClue'],
            controller: this.webController
          })
          .onControllerAttached(() => {
            MountTrace.append('onControllerAttached');
            // controller 已挂载：交给 WebViewFetcher，原生 HttpClient 被 CDN 按 TLS 指纹 403 时走 WebView 拉流
            WebViewFetcher.setWebController(this.webController);
            // r940：挂载时恢复标签的导航已在途，此时 setCustomUserAgent 会
            // Reload 并撞导航重入守卫崩溃。新 Web 继承应用级 UA，先记为已
            // 下发基线；目标 UA 不同只排队，等 onPageEnd 页面稳定后再切。
            this.controllerReady = true;
            this.appliedUa = SettingsStore.getInstance().getEffectiveUserAgent(false);
            this.uaApplied = true;
            this.uaNavInFlight = this.currentUrl.length > 0 && this.currentUrl !== 'about:blank';
            this.applyUserAgent();
            this.applySecureDns();
            // r182 M-27：Cookie 开关关着时清掉全部 Cookie
            this.applyCookieSetting();
          })
          .onFirstContentfulPaint(() => {
            // r145：首绘就注入（r138 的办法，r139 误撤、r140 整版回退时也没恢复）——
            // r137 的注入只在 onPageEnd（load 事件）才进，页面 3 秒左右就已经按 2 倍宽渲染出来了，
            // 守卫进场太晚。首绘进场，宽修复在内容画出来之前就位。
            // 闪退已排除是首绘注入的问题（r139 撤掉它照样闪、r140 整版回退照样闪、r143/r144 正常），放心重上。
            this.injectTopInset();
          })
          .onRenderExited((event: OnRenderExitedEvent) => {
            // r141 诊断：渲染进程异常退出时记一条，区分“渲染进程挂了”还是 App 进程挂了；
            // 原因：0=异常终止 / 1=被杀 / 2=崩溃 / 3=内存不足 / 4=其他
            logWarn(`渲染进程异常退出，原因: ${event.renderExitReason}`);
          })
          .onInterceptRequest((event: OnInterceptRequestEvent) => {
            try {
              const reqUrl: string = event.request.getRequestUrl();
              // r944 登录链路诊断：passport/api/geetest 请求进拦截层就记一行
              if (!this.incognito && /(passport|api|account)\.bilibili\.com|geetest\.(com|cn)/i.test(reqUrl)) {
                logInfo(`[r944] 登录请求到达拦截层 ${redactUrlForLog(reqUrl)}`);
              }
              // r632：主文档异步 CSP 剥离——仅主框 GET 且命中已启用强力嗅探
              // 代发并剔除 CSP/X-Frame-Options；其余（子资源/POST/未命中）一律 null 走原生通道。
              const stripped: WebResourceResponse | null = this.maybeStripMainDocument(event, reqUrl);
              if (stripped) {
                return stripped;
              }
              // 文档请求（Accept: text/html）一律不拦：广告拦截只该拦脚本/图片/埋点这类资源，
              // 连 iframe 的文档一起拦掉，播放器 iframe 就成了空白——表现就是“播放器一直在缓冲、
              // 主视频永远 00:00”，页面上只剩自动播的广告被嗅到。
              let isDocumentRequest: boolean = false;
              let isMediaRequest: boolean = false;
              let acceptValue: string = '';
              try {
                // getRequestHeader() 返回的是 Array<Header>（{ headerKey, headerValue }），不是 Map。
                // 类型不显式写 Array<Header>：让编译器从接口签名推断，避免不同 SDK 里 Header 导出路径差异。
                const reqHeaders = event.request.getRequestHeader();
                for (const h of reqHeaders) {
                  if (h.headerKey.toLowerCase() !== 'accept') {
                    continue;
                  }
                  acceptValue = h.headerValue.toLowerCase();
                  if (acceptValue.includes('text/html')) {
                    isDocumentRequest = true;
                  }
                  // 播放器拉清单/分片时的 Accept：mpegurl / video / audio / dash / octet-stream。
                  // 很多 CDN 的清单地址不带 .m3u8 后缀（带签名），只按后缀豁免会把这些请求当广告拦掉，
                  // 表现就是“播放器一直缓冲、主视频永远 00:00”，而页面上只剩自动播的广告被嗅到。
                  if (acceptValue.includes('mpegurl') || acceptValue.includes('video/') ||
                    acceptValue.includes('audio/') || acceptValue.includes('dash+xml') ||
                    acceptValue.includes('octet-stream')) {
                    isMediaRequest = true;
                  }
                  break;
                }
              } catch (e) {
                // 取不到请求头就按老路走
              }
              // r716④：广告源头拦截（默认关）——只拦高置信广告域名，且媒体/文档请求一律豁免。
              // 与嗅探同源：在请求发出前就掐掉，候选池更干净。用严格 host 匹配（域名相等或子域），
              // 不碰任何视频 CDN，避免误拦正片。
              if (SettingsStore.getInstance().sniffAdSourceBlock && !isDocumentRequest && !isMediaRequest) {
                try {
                  const adHost: string = hostOf(reqUrl).toLowerCase();
                  const hit: boolean = AD_SOURCE_HOSTS.some((h: string) => adHost === h || adHost.endsWith('.' + h));
                  if (hit) {
                    this.adBlockCount++;
                    return AdBlocker.emptyResponse();
                  }
                } catch (e) {
                  // URL 解析失败就跳过源头拦截，按后面的常规规则走
                }
              }
              // 广告拦截：命中规则且当前站不在白名单里，返回空响应或 $redirect 替换响应
              // 文档请求（text/html）与媒体请求（清单/分片）除外——拦了就直接是黑屏/一直缓冲。
              if (!isDocumentRequest && !isMediaRequest) {
                const decision: FilterMatch | null = AdBlocker.getInstance().checkRequest(
                  reqUrl, this.currentUrl, BrowserLite.resourceTypeOf(reqUrl, acceptValue));
                if (decision && decision.action !== 'allow') {
                  this.adBlockCount++;
                  if (this.adBlockLogged < 10) {
                    this.adBlockLogged++;
                    if (!this.incognito) { logWarn(`广告拦截: ${redactUrlForLog(reqUrl)}`); }
                    if (this.adBlockLogged === 10) {
                      logWarn('本页广告拦截日志已记满 10 条，后续只计数');
                    }
                  }
                  if (decision.action === 'redirect' && decision.redirect.length > 0) {
                    const resp: WebResourceResponse | null = AdBlocker.redirectResponse(decision.redirect);
                    if (resp) {
                      return resp;
                    }
                  }
                  return AdBlocker.emptyResponse();
                }
              }
              // r87：主框页面本身不是视频，不要报成嗅探候选；Cloudflare 验证流量
              //（/cdn-cgi/、challenges.cloudflare.com）也不要碰——验证页验证通过后
              // 等源站响应时被嗅探管线干扰会卡住，验证流程要完全不受干扰地走完。
              try {
                if (event.request.isMainFrame()) {
                  return null;
                }
              } catch (e) {
                // 取不到就按老路走
              }
              const lowerReqEarly: string = reqUrl.toLowerCase();
              if (lowerReqEarly.includes('/cdn-cgi/') || lowerReqEarly.includes('challenges.cloudflare.com') ||
                lowerReqEarly.includes('cloudflare.com')) {
                return null;
              }
              // 网络层拦截：原生 HLS（video.src 直接是 m3u8）不走 XHR/fetch，JS hook 看不到，
              // 这里能抓到所有 m3u8/mp4 请求。只记地址，不碰 @State（可能不在 UI 线程）。
              // 无后缀的也报：播放器可能在跨域 iframe 里（页面 JS 钩子看不到它），流地址又无后缀，
              // 只认后缀就全漏了。静态资源（css/js/图片/字体/html/json）排除，避免把所有请求都报上来；
              // 报上来后抓取时拉正文认是不是清单（r81 的 needPlaylist），不是清单的自然拿不到时长、不会被当主视频。
              const hasMediaExt: boolean = /\.(m3u8|mp4|webm|mov)(\?|#|$)/i.test(reqUrl);
              const hasStaticExt: boolean =
                /\.(css|js|mjs|png|jpg|jpeg|gif|webp|svg|ico|woff|woff2|ttf|otf|html|htm|json|xml|map)(\?|#|$)/i.test(reqUrl);
              // 明显不是媒体的接口/统计/埋点不报，避免把已捕获列表和抓取候选灌满
              const lowerReq: string = reqUrl.toLowerCase();
              const isNonMediaEndpoint: boolean = lowerReq.includes('/api/') || lowerReq.includes('/ajax/') ||
                lowerReq.includes('/track') || lowerReq.includes('/analytics') ||
                lowerReq.includes('/beacon') || lowerReq.includes('/collect') ||
                lowerReq.includes('google-analytics') || lowerReq.includes('googletagmanager') ||
                lowerReq.includes('/pixel');
              // r560：文档请求（Accept: text/html）是主框/iframe 页面本身，
              // 不是媒体。此前只用它做广告拦截豁免、没用它抑制嗅探上报，
              // 无扩展名的播放器 iframe 文档被报成 video 候选，入队后探测
              // 为网页并建成 ERR_PAGE_NO_MEDIA 死任务。媒体 Accept 则作为
              // 无后缀真流的证据透传，避免入队过滤误杀。
              if (!isDocumentRequest && !isNonMediaEndpoint && (hasMediaExt || isMediaRequest || lowerReq.includes('m3u8') || lowerReq.includes('.mpd'))) { // r941 无后缀接口不再全报，桌面页接口洪流堵主线程
                const mediaContentType: string = acceptValue.includes('mpegurl')
                  ? 'application/vnd.apple.mpegurl'
                  : (isMediaRequest ? 'video/*' : '');
                this.onMediaFound(reqUrl, reqUrl.indexOf('.m3u8') >= 0 ? 'm3u8' : 'video', '', '',
                  mediaContentType);
              }
              // 字幕捕获：视频的字幕文件（.vtt/.srt）也记下来，方便一起下载
              if (/\.(vtt|srt|ass)(\?|#|$)/i.test(reqUrl)) {
                this.onMediaFound(reqUrl, 'subtitle', '', '');
              }
            } catch (e) {
              // 忽略
            }
            return null;
          })
          .onLoadIntercept((event: OnLoadInterceptEvent) => {
            try {
              const req: WebResourceRequest = event.data;
              if (!req.isMainFrame()) {
                return false;
              }
              const target: string = req.getRequestUrl();
              // r940：passport 需桌面 UA 时先拦下这次导航，切完 UA 再延时打开，
              // 避免移动版首载报错、也避免切 UA 与导航同帧撞重入守卫
              if (BrowserLite.hostOf(target) === 'passport.bilibili.com' &&
                this.ensureUserAgentFor(target)) {
                this.uaPendingNavUrl = target;
                this.scheduleUaFlush(60);
                return true;
              }
              this.ensureUserAgentFor(target);
              if (this.isBlockedUrl(target)) { promptAction.showToast({ message: '该网站已被屏蔽（按站点设置）' }); this.restoreAfterBlock(target); return true; }
              // r197：按原版 1DM（LightningWebClient.shouldOverrideLoading）改导航拦截。
              // 原版只有一道关：问广告拦截器这条导航该不该拦（getLoadUrlResponse），拦就提示并停掉，
              // 不拦就放行。原版没有跨站拦截——页面主框可以跳到任何域。移植版之前是 blanket 跨站拦截
              // + 返回栈/visitedHosts/手势/点击记录/跳转器解包一堆放行层，r86–r112 一路在修 Google
              // 误拦、Pornhub 退回 Google 被拦，都是这套自创规则造成的。本版按原版：只拦广告拦截器
              // 命中的导航，其余全部放行（那些放行层不再需要）。
              if (AdBlocker.getInstance().shouldBlock(target, this.currentUrl)) {
                if (!this.incognito) { logInfo(`广告拦截器拦下导航: ${redactUrlForLog(target)}`); }
                promptAction.showToast({ message: '已拦截广告跳转' });
                this.restoreAfterBlock(target);
                return true;
              }
              // 原版：magnet:? 交给下载监听（本版无 BT，按 M-69 的做法提示并复制链接）
              if (target.toLowerCase().startsWith('magnet:?')) {
                try {
                  const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, target);
                  pasteboard.getSystemPasteboard().setData(data);
                  promptAction.showToast({ message: '磁力链接需要 BT 下载，当前版本不支持；链接已复制到剪贴板' });
                } catch (e) {
                  promptAction.showToast({ message: '磁力链接需要 BT 下载，当前版本不支持' });
                }
                return true;
              }
              // 原版：非 http(s) 的外部协议（mailto:/tel:/sms:/intent:/market: 等）交给外部应用打开
              // （isMailOrIntent）。blob:/data:/about:/javascript: 是页内用的，放行。
              const lowerTarget: string = target.toLowerCase();
              if (!lowerTarget.startsWith('http://') && !lowerTarget.startsWith('https://') &&
                !lowerTarget.startsWith('blob:') && !lowerTarget.startsWith('data:') &&
                !lowerTarget.startsWith('about:') && !lowerTarget.startsWith('javascript:')) {
                if (lowerTarget.startsWith('mailto:') || lowerTarget.startsWith('tel:') ||
                  lowerTarget.startsWith('sms:') || lowerTarget.startsWith('smsto:') ||
                  lowerTarget.startsWith('intent:') || lowerTarget.startsWith('market:')) {
                  try {
                    const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
                    context.startAbility({
                      action: 'ohos.want.action.viewData',
                      uri: target
                    }).catch((e: Error) => {
                      promptAction.showToast({ message: '没有应用可以打开这个链接' });
                    });
                  } catch (e) {
                    promptAction.showToast({ message: '没有应用可以打开这个链接' });
                  }
                  return true;
                }
                return false;
              }
            } catch (e) {
              // 忽略
            }
            return false;
          })
          .onWindowNew((event: OnWindowNewEvent) => {
            try {
              const target: string = event.targetUrl;
              const targetDomain: string = registrableDomain(hostOf(target));
              const pageDomain: string = registrableDomain(hostOf(this.currentUrl));
              const popupSite: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(this.currentUrl);
              const popupBlockOn: boolean = popupSite && popupSite.popupBlock !== null ?
                popupSite.popupBlock : SettingsStore.getInstance().blockPopups;
              if (popupBlockOn && targetDomain.length > 0 && pageDomain.length > 0 && targetDomain !== pageDomain) {
                // 跨站新窗口（广告弹窗）：不建窗口
                try {
                  event.handler.setWebController(null);
                } catch (e) {
                  // 忽略
                }
                if (!this.incognito) { logInfo(`拦截跨站新窗口: ${redactUrlForLog(target)}`); }
                promptAction.showToast({ message: '已拦截弹窗到 ' + hostOf(target) });
                return;
              }
              // 同站新窗口：不建新窗口，在当前页打开。
              // 但如果是站内广告跳转器（/pop?url=…），不要真的打开它：
              // 它只会先过一次人机验证、再跳外站，最后卡在“验证成功，正在等待响应”。
              if (BrowserLite.isAdRedirectorUrl(target)) {
                try {
                  event.handler.setWebController(null);
                } catch (e) {
                  // 忽略
                }
                const inner: string = redirectorTarget(target);
                const innerDomain: string = registrableDomain(hostOf(inner));
                const pageDomain2: string = registrableDomain(hostOf(this.currentUrl));
                if (inner.length > 0 && innerDomain.length > 0 && pageDomain2.length > 0 &&
                  innerDomain === pageDomain2) {
                  // 内层是同站真实页面：直接打开它
                  if (!this.incognito) { logInfo(`弹窗跳转器直接解到内层: ${redactUrlForLog(inner)}`); }
                  this.loadUrlApp(inner);
                } else {
                  if (!this.incognito) { logInfo(`忽略广告跳转器弹窗: ${redactUrlForLog(target)}`); }
                  promptAction.showToast({ message: '已拦截广告跳转' });
                }
                return;
              }
              try {
                event.handler.setWebController(null);
              } catch (e) {
                // 忽略
              }
              if (target.length > 0) {
                // r179 M-18：允许新窗口开着时，同站新窗口在新标签页打开；关着时在当前页打开（原行为）
                if (SettingsStore.getInstance().allowNewWindow) {
                  this.openInNewTab(target);
                } else {
                  this.loadUrlApp(target);
                }
              }
            } catch (e) {
              // 忽略
            }
          })
          .onPageBegin((event: OnPageBeginEvent) => {
            this.uaNavInFlight = true;
            if (event.url && event.url.length > 0) { NavWebFetcher.onPageBegin(event.url); }
            // r716①：对齐 1DM「页面开始就注入」——在文档开始加载时尽早装上 XHR/fetch Hook，
            // 避免播放器在 onPageEnd 之前就把流地址请求完导致漏嗅。脚本自带 __onedmHooked
            // 幂等守卫，重复注入安全；受 sniffEarlyInject 开关控制（默认开）。
            if (SettingsStore.getInstance().sniffEarlyInject) {
              this.injectSniffScript();
            }
            // r254：新导航开始，网页加载进度复位到 0（进度条从头走）
            this.pageProgress = 0;
            // r469：导航一开始就清上一页嗅探结果（口径与时机见 resetSniffForPage）；
            // 原先只在 onPageEnd 清，新页加载期间角标与抓取列表全是旧页文件
            if (event.url && event.url.length > 0) {
              this.resetSniffForPage(event.url);
            }
            // r400pre：自动重试期间用户转去别的页面了，别让内核一直停在临时 DoH 上；
            // 重试自己的那次导航（地址相同）不恢复
            if (this.dnsAutoRetryActive && event.url !== this.dnsAutoRetryUrl) {
              this.restoreDnsAfterAutoRetry();
            }
          })
          .onProgressChange((event: OnProgressChangeEvent) => {
            // r254：WebView 真实加载进度驱动进度条；到 100 自动隐藏
            // r942：5% 步进赋值——进度回调一页几十次，每次 @State 赋值
            // 整树重建；步进后至多 20 次，进度条视觉无差别
            const stepped: number = event.newProgress >= 100 ? 100 :
              Math.floor(event.newProgress / 5) * 5;
            if (stepped !== this.pageProgress) {
              this.pageProgress = stepped;
            }
            // r716①：导航进度早段（约 10–30%）再补注一次 Hook。onPageBegin 时文档上下文
            // 可能还没就绪导致注入失败，这里文档已开始解析、补注一次抢在播放器拉流之前。
            // 脚本幂等，重复注入无副作用；只在早段触发一次，别每次进度回调都注。
            if (SettingsStore.getInstance().sniffEarlyInject &&
              event.newProgress >= 10 && event.newProgress <= 30 && !this.sniffEarlyInjectedThisPage) {
              this.sniffEarlyInjectedThisPage = true;
              this.injectSniffScript();
            }
          })
          .onPageEnd((event: OnPageEndEvent) => {
            this.uaNavInFlight = false;
            this.scheduleUaFlush(400);
            if (event.url && event.url.length > 0) { NavWebFetcher.onPageEnd(event.url); }
            MountTrace.append('onPageEnd');
            // r254：页面加载完，进度条走满后隐藏（补 onProgressChange 万一没报 100 的情况）
            this.pageProgress = 100;
            this.syncCurrentUrl();
            // r469：↓ 回程重开的页面：首次加载完滚回离开时的位置（vp，
            // 与 onScroll 的 yOffset 同单位，scrollTo 直传）；先清零再滚，
            // 只恢复这一次。页面重载后内容高度可能变（图片/广告迟到），
            // 落点按当时的可滚范围钳制，大致位置而非像素级还原
            if (this.pendingRestoreScrollY > 0) {
              const restoreTargetY: number = this.pendingRestoreScrollY;
              this.pendingRestoreScrollY = 0;
              try {
                this.webController.scrollTo(0, restoreTargetY);
              } catch (e) {
                // 忽略：控制器未挂载等，恢复失败不影响浏览
              }
            }
            // r471：虚拟链回退步落地后清 WebView 真实历史（防下一次返回
            // 被 accessBackward 弹回刚离开的链页，见 onBackPress 的虚拟
            // 链段）。标记只认紧接着的这一次 pageEnd：落地地址与目标对得
            // 上才清；对不上（链页重定向改址、或用户中途改去别页）就不
            // 清、标记一并作废，退回真实历史优先的既有口径
            if (this.chainStepTarget.length > 0) {
              const stepTarget: string = this.chainStepTarget;
              this.chainStepTarget = '';
              if (sameUrl(this.currentUrl, stepTarget)) {
                try {
                  this.webController.clearHistory();
                } catch (e) {
                  // 忽略：清不掉不影响本次页面显示
                }
              }
            }
            // r400pre：自动重试的页面打开成功了，悄悄把内核 DNS 恢复成用户设置（不弹提示）
            if (this.dnsAutoRetryActive && this.currentUrl === this.dnsAutoRetryUrl) {
              this.restoreDnsAfterAutoRetry();
            }
            // r179 M-14：查找条开着时，页面加载完按当前关键词重查一遍（跳转后高亮不丢、计数不陈旧）
            if (this.showFindBar && this.findQuery.trim().length > 0) {
              this.runFind(this.findQuery);
            }
            // r180 M-06：化妆品过滤器——页面加载完注入隐藏规则
            // r942：新文档强制注入；onPageShow 回页走同页守卫不重注
            this.injectCosmeticFilter(true);
            this.runBookmarklet();
            this.startDouyuEarly();
            this.startHuyaRateLabel();
            // r637：规则库 siteOverrides customJs（播放触发等），独立 IIFE+try-catch
            this.runSiteCustomJs();
            // r182 M-24：允许复制粘贴选择——设置开着时注入强制选择脚本
            // r938 文本选择/右键分开三态：本站关压全局
            if (this.effectiveForceTextSelection() || this.effectiveForceContextMenu()) {
              try {
                const sel: string = this.effectiveForceTextSelection() ? '1' : '0';
                const ctx: string = this.effectiveForceContextMenu() ? '1' : '0';
                this.webController.runJavaScript(
                  SELECTION_SCRIPT.replace('__SEL__', sel).replace('__CTX__', ctx)).catch(() => {});
              } catch (e) {
                // 忽略
              }
            }
            // 抓浏览器真实 UA 给下载器：下载必须发和浏览器一样的 UA，不然会话对不上、CDN 回 403。
            // 这里每次都取（不再只取第一次）：切桌面模式 / 改 UA 设置后，下载器的 UA 要跟着变。
            try {
              this.webController.runJavaScript('navigator.userAgent').then((r: string) => {
                const ua: string = (r ?? '').replace(/^"|"$/g, '');
                if (ua.length > 0 && ua !== HttpClient.webUserAgent) {
                  HttpClient.webUserAgent = ua;
                  logInfo(`浏览器 UA 已同步给下载器: ${ua.substring(0, 60)}`);
                }
              }).catch(() => {
                // 抓不到就用默认 UA
              });
            } catch (e) {
              // 忽略
            }
            // 页面加载完再探一次：标题/正文认“验证页 / 浏览器不受支持”，
            // 同时把 performance 里已经拉过的 m3u8/mp4 补进嗅探结果（钩子注入前播放器已经拉过的那些）
            this.probePageAfterLoad();
            // 真沉浸：顶部安全区注入（持久化监听方案，见 injectTopInset），SPA 跳转也不会丢；上滑时内容流过状态栏下方
            this.injectTopInset();
            // 本站被屏蔽（按站点设置）：直接拦掉，不加载
            if (this.isSiteBlocked()) {
              promptAction.showToast({ message: '该网站已被屏蔽（按站点设置）' });
              try {
                this.loadUrlApp('about:blank');
              } catch (e) {
                // 忽略
              }
              return;
            }
            // 域名→App 映射：提示用对应 App 打开
            this.checkUrlMapping();
            if (!this.challengePage) {
              // 验证页上什么脚本都别注：挑战脚本要靠原生 fetch/XHR 把结果发回服务端，
              // 被改过的函数会被指纹检测认出来（r88 的结论），弹窗拦截/密码脚本同理不掺和。
              this.injectSniffScript();
              // r252：延时从 DOM 读 <video> 源（播放器 JS 设 src 要时间，立刻读是空的）
              this.scheduleDomVideoCollect();
              this.collectDomImageSources();
              this.injectHelperScripts();
            }
            // 记历史（隐私模式不记）
            if (!this.incognito) {
              const idx: number = this.tabs.findIndex((t: TabInfo) => t.id === this.currentTabId);
              const title: string = idx >= 0 ? this.tabs[idx].title : '';
              HistoryStore.getInstance().add(this.currentUrl, title);
              // 保存标签页（下次启动恢复用）
              this.saveTabs();
            }
            // 本页汇总：子资源失败 / 广告拦截只在这里出现一条，别再逐条刷屏
            if (this.subFailCount > 0 || this.adBlockCount > 0) {
              logInfo(`本页统计: 广告拦截 ${this.adBlockCount} 条，子资源加载失败 ${this.subFailCount} 个（多为被拦广告/埋点/404，不影响页面）`);
            }
          })
          .onErrorReceive((event: OnErrorReceiveEvent) => {
            // 只对“主文档”失败提示用户。
            // 之前是所有请求都弹 toast，结果视频站/资讯站上随便一个广告、埋点、
            // 被拦截规则挡掉的第三方资源失败都会弹一次（ERR_FAILED 最常见的来源），
            // 页面其实好好的，却看着像“网页加载失败”。
            try {
              const info: string = event.error ? event.error.getErrorInfo() : '';
              const code: number = event.error ? event.error.getErrorCode() : 0;
              const isMain: boolean = event.request ? event.request.isMainFrame() : false;
              if (isMain) { try { NavWebFetcher.onNavError(code, info, event.request.getRequestUrl()); } catch (eNav) {} }
              if (!isMain) {
                this.subFailCount++;
                // r944 登录域子资源失败单独记错误码（二维码/验证码接口）
                try {
                  const subUrl: string = event.request ? event.request.getRequestUrl() : '';
                  if (!this.incognito && /(passport|api|account)\.bilibili\.com|geetest\.(com|cn)/i.test(subUrl)) {
                    logWarn(`[r944] 登录子资源失败(${code}): ${info} ${redactUrlForLog(subUrl)}`);
                  }
                } catch (eSub) {}
                return;
              }
              // 打印“真正失败的那条地址”：导航在 onPageBegin 之前就挂了时，
              // this.currentUrl 还是上一页，日志里就会把 A 站的失败记成 B 站（查错时被坑过）。
              let failUrl: string = this.currentUrl;
              try {
                const reqUrl: string = event.request ? event.request.getRequestUrl() : '';
                if (reqUrl.length > 0) {
                  failUrl = reqUrl;
                }
              } catch (e3) {
                // 取不到就用当前地址
              }
              if (!this.incognito) { logWarn(`主文档加载失败(${code}): ${info} ${redactUrlForLog(failUrl)}`); }
              // r254：主文档加载失败，加载已结束，进度条隐藏，不滞留
              this.pageProgress = 0;
              // r400pre：DNS 拦截类失败（-102 连接被拒绝 / -105 域名解析失败）且用户的安全 DNS
              // 本来关着时，临时在内核层打开 DoH 自动重试一次——只改内核状态、不写用户设置；
              // 重试成功（onPageEnd）、重试又失败（再次进到这里）、用户转去别页（onPageBegin）
              // 三条路都会把内核 DNS 恢复成用户原来的设置。设置本来开着时 DoH 已在用，不重试。
              if ((code === -102 || code === -105) && !SettingsStore.getInstance().secureDns) {
                if (!this.dnsAutoRetryActive) {
                  this.dnsAutoRetryActive = true;
                  this.dnsAutoRetryUrl = failUrl;
                  try {
                    webview.WebviewController.setHttpDns(webview.SecureDnsMode.AUTO, DOH_SERVER);
                    this.secureDnsApplied = true;
                    this.appliedSecureDns = DOH_SERVER;
                  } catch (eDns) {
                    logWarn(`安全 DNS 自动重试开启失败: ${(eDns as Error).message}`);
                    this.restoreDnsAfterAutoRetry();
                    return;
                  }
                  this.armDnsAutoRetryTimeout();
                  if (!this.incognito) { logInfo(`安全 DNS 自动重试: ${redactUrlForLog(failUrl)}（错误 ${code}）`); }
                  this.toastPageError('域名被拦，已用安全 DNS 自动重试…');
                  try {
                    this.loadUrlApp(failUrl);
                  } catch (eLoad) {
                    this.restoreDnsAfterAutoRetry();
                  }
                  return;
                }
                // 正在重试中又失败了：先恢复内核 DNS，再走下面原有的失败提示（真实原因）
                this.restoreDnsAfterAutoRetry();
              }
              if (info.length > 0) {
                // -102 连接被拒绝 / -105 域名解析失败：多半是域名被网络、运营商或系统风险库拦了，
                // 不是 App 拦的（App 拦会打印“拦截跨站导航/拦截跳转器页”）。给出能操作的下一步。
                let hint: string = '';
                if (code === -102) {
                  hint = '（连接被拒绝：域名可能被网络或系统风险库拦截，换个网络重试，或到设置里打开“安全 DNS（DoH）”）';
                } else if (code === -105) {
                  hint = '（域名解析失败：到设置里打开“安全 DNS（DoH）”再试）';
                } else if (code === -6 || code === -7) {
                  hint = '（连接超时：换个网络或等一会儿重试）';
                }
                this.toastPageError(`网页打开失败：${info}${hint}`);
              }
            } catch (e) {
              // 忽略：错误回调本身出错不该影响浏览
            }
          })
          .onHttpErrorReceive((event: OnHttpErrorReceiveEvent) => {
            // 同样只看主文档：页面里的图片/脚本 404 不该弹窗
            try {
              const isMain: boolean = event.request ? event.request.isMainFrame() : false;
              const code: number = event.response ? event.response.getResponseCode() : 0;
              if (isMain) { try { NavWebFetcher.onHttpError(code, event.request.getRequestUrl()); } catch (eNav) {} }
              if (!isMain) {
                try {
                  const subUrl2: string = event.request ? event.request.getRequestUrl() : '';
                  if (!this.incognito && code >= 400 && /(passport|api|account)\.bilibili\.com|geetest\.(com|cn)/i.test(subUrl2)) {
                    logWarn(`[r944] 登录子资源 HTTP ${code}: ${redactUrlForLog(subUrl2)}`);
                  }
                } catch (eSub2) {}
                return;
              }
              if (code >= 400) {
                if (!this.incognito) { logWarn(`主文档返回 HTTP ${code}: ${redactUrlForLog(this.currentUrl)}`); }
                this.toastPageError(`网页返回 HTTP ${code}`);
              }
            } catch (e) {
              // 忽略
            }
          })
          .onSslErrorEventReceive((event: OnSslErrorEventReceiveEvent) => {
            // 证书有问题一律拒绝（不提供“继续访问”入口，避免被钓鱼站利用），但要给用户提示
            try {
              event.handler.handleCancel();
            } catch (e) {
              // 忽略
            }
            if (!this.incognito) { logWarn(`HTTPS 证书错误: ${redactUrlForLog(this.currentUrl)}`); }
            this.toastPageError('HTTPS 证书有问题，已阻止访问');
          })
          .onRenderExited(() => {
            // 渲染进程崩溃：之前是永久白屏。这里重载，但要做节流，否则崩溃→重载→再崩溃会转圈。
            // 不读事件里的字段（各 API 版本的字段名不一致，读错就是编译错误，这里没必要）
            logWarn('网页渲染进程退出，准备重新加载');
            const now: number = Date.now();
            if (now - this.lastRenderReloadAt < 8000) {
              return;
            }
            this.lastRenderReloadAt = now;
            this.toastPageError('网页渲染异常，正在重新加载');
            try {
              this.webController.refresh();
            } catch (e) {
              // 忽略
            }
          })
          .onRefreshAccessedHistory(() => {
            // r254：SPA 内部跳转不触发 onPageEnd，这里把进度复位并隐藏；
            // 真有文档加载时 onPageBegin 会重新从 0 走，不会假进度、不会滞留。
            this.pageProgress = 0;
            // SPA 内部跳转（Google 搜索、B站、GitHub 的 history.pushState）：页面不重载，onPageEnd 不触发，这里补一次顶部安全区注入
            this.injectTopInset();
            // r89：SPA 跳转也要同步地址、把旧地址压进返回栈，不然 Pornhub 点视频后
            // 返回栈里没有上一级，onBackPress 兜底拿不到上一页，侧滑就只剩刷新当前页。
            this.syncCurrentUrl();
          })
          .onTitleReceive((event: OnTitleReceiveEvent) => {
            // 按 currentTabId 查 tab，找不到就跳过（绝不能读可能 undefined 的 getter）
            const idx: number = this.tabs.findIndex((t: TabInfo) => t.id === this.currentTabId);
            if (idx < 0) {
              return;
            }
            const tab: TabInfo = this.tabs[idx];
            const updated: TabInfo = new TabInfo(tab.id, tab.url);
            updated.title = event.title;
            updated.history = tab.history.slice();
            this.tabs.splice(idx, 1, updated);
            // 人机验证页（Cloudflare “Just a moment…”）：验证期间不要拦导航、不要注入脚本，
            // 让挑战自己跑完；否则验证请求被拦/被干扰，页面就永远停在这一页。
            this.challengePage = BrowserLite.looksLikeChallengePage(event.title);
            // 标题本身就是“更新浏览器”这类拦截页时立刻处理（不依赖正文探测）
            const lowerTitle: string = (event.title ?? '').toLowerCase();
            if (lowerTitle.includes('更新浏览器') || lowerTitle.includes('不再受支持')) {
              this.autoFixUserAgent(event.title);
            }
          })
          .onScroll((event: OnScrollEvent) => {
            // OnScrollEvent 带 yOffset（vp）：变大=向下滚，变小=向上滚。
            // 方向带 8vp 死区（见 scrollDirAnchorY）：单次 y 波动很小，直接比大小会反复翻转。
            const y: number = event.yOffset;
            // r469：原始最新偏移逐次记下（↓ 回程交接用，见 lastScrollY）
            this.lastScrollY = y;
            if (this.scrollDirDown) {
              if (y < this.scrollDirAnchorY - 8) {
                this.scrollDirDown = false;
                this.scrollDirAnchorY = y;
              } else if (y > this.scrollDirAnchorY) {
                this.scrollDirAnchorY = y;
              }
            } else {
              if (y > this.scrollDirAnchorY + 8) {
                this.scrollDirDown = true;
                this.scrollDirAnchorY = y;
              } else if (y < this.scrollDirAnchorY) {
                this.scrollDirAnchorY = y;
              }
            }
            const scrollingDown: boolean = this.scrollDirDown;
            // 顶部条随滚动联动：页顶时更透（露出一点网页内容，接近“渐变模糊”的观感），
            // 下滑 120vp 后变实色（保证状态栏图标清晰）。只在变化超过 5% 时刷新，避免每帧重建。
            // r577：顶部条透明度改二值迟滞（页顶透/下滑实），animateTo 平滑过渡。
            // 旧口径 ratio 每变 5% 写一次 @State，本组件整树重建，滚动中反复抢主线程。
            const wantSolid: number = y > 60 ? 1 : (y < 10 ? 0 : this.topBarScroll);
            if (wantSolid !== this.topBarScroll) {
              animateTo({ duration: 250, curve: Curve.EaseOut }, () => {
                this.topBarScroll = wantSolid;
              });
            }
            // r576：栏显隐防抖——向下滚且滚出一段（>100vp）才隐藏、向上滚恢复，
            // 但只记待应用状态，滚动停稳 300ms 后才真正切换。标题栏变高会让
            // Web 视口 resize，滚动手势中途切换会打断手势（有时候滑动不了）。
            const wantHidden: boolean = scrollingDown && y > 100;
            this.lastScrollEventAt = Date.now();
            if (wantHidden !== this.bottomBarHidden || wantHidden !== this.titleBarHiddenByScroll) {
              this.pendingBarsHidden = wantHidden;
              // r577：定时器只挂一次，到期自查距最后滚动是否满 300ms，未停稳再续挂；
              // 旧口径每个 onScroll 事件 clear+重挂，滚动热路径上定时器 churn。
              if (this.barToggleTimer === -1) {
                const armBarTimer = (): void => {
                  this.barToggleTimer = setTimeout(() => {
                    if (Date.now() - this.lastScrollEventAt < 300) {
                      armBarTimer();
                      return;
                    }
                    this.barToggleTimer = -1;
                    animateTo({ duration: 250, curve: Curve.EaseOut }, () => {
                      this.bottomBarHidden = this.pendingBarsHidden;
                    });
                    this.titleBarHiddenByScroll = this.pendingBarsHidden;
                  }, 300);
                };
                armBarTimer();
              }
            } else if (this.barToggleTimer !== -1) {
              // 已回到当前状态：取消待应用切换
              clearTimeout(this.barToggleTimer);
              this.barToggleTimer = -1;
            }
          })
          // r181 M-10：视频全屏时按设置转横屏，退出全屏恢复竖屏
          .onFullScreenEnter((event: FullScreenEnterEvent) => {
            if (SettingsStore.getInstance().playVideoLandscape) {
              this.setVideoOrientation(true);
            }
          })
          .onFullScreenExit(() => {
            if (SettingsStore.getInstance().playVideoLandscape) {
              this.setVideoOrientation(false);
            }
          })
          .domStorageAccess(true)
          .databaseAccess(true)
          .mediaPlayGestureAccess(false)
          .javaScriptAccess(this.siteSettingsTick >= 0 && this.effectiveJavascript())
          .imageAccess(this.effectiveImageAccess())
          .zoomAccess(this.effectiveForceZoom() || this.effectiveDesktopMode()) // r939 桌面可捏合缩放
          .darkMode(SettingsStore.getInstance().webDarkMode ? WebDarkMode.On : WebDarkMode.Off)
          .textZoomRatio(this.appliedTextSize)
          // r179 M-07：文字重排（窄屏自动放大过小文字）
          .textAutosizing(SettingsStore.getInstance().textReflow)
          .width('100%').height('100%')
          // r178 M-03：记 Web 宽度（右边缘判定用）+ 边缘滑动切标签
          .onAreaChange((oldValue: Area, newValue: Area) => {
            const w: number = Number(newValue.width);
            if (!isNaN(w) && w > 0) {
              this.webWidthVp = w;
            }
          })
          .onTouch((event: TouchEvent) => {
            // r576：触摸诊断打点（节流 2 秒一行）——滑不动时导出日志，
            // 有 Down/Move 计数推进说明触摸到达 Web、问题在页面/手势层；
            // 无打点说明触摸被上层拦截。
            if (event.type === TouchType.Down) {
              this.touchDownCount++;
              const now: number = Date.now();
              if (now - this.lastTouchLogAt > 10000 && event.touches.length > 0) { // r577：诊断打点降频 2s→10s
                this.lastTouchLogAt = now;
                const t: TouchObject = event.touches[0];
                logInfo(`浏览触摸诊断: Down x=${Math.round(t.windowX)} y=${Math.round(t.windowY)} ` +
                  `累计Down=${this.touchDownCount} Move=${this.touchMoveCount} ` +
                  `底栏隐藏=${this.bottomBarHidden} 标题栏隐藏=${this.titleBarHiddenByScroll} ` +
                  `抓取弹窗=${this.showGrabDialog}`);
              }
            } else if (event.type === TouchType.Move) {
              this.touchMoveCount++;
            }
            this.handleEdgeSwipeTouch(event);
          })
          }
          .width('100%')
          .layoutWeight(1)
        }
        .width('100%')
        .height('100%')
        // 只向下扩展：内容从状态栏下方开始，不铺到状态栏下面（沉浸顶部已取消）
        .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT], [SafeAreaEdge.BOTTOM])
        // r578：顶部地址栏悬浮覆盖层——贴状态栏占位下方，显隐只平移/淡出，
        // Web 尺寸恒定、不触发视口 resize。隐藏态不吃触摸。
        if (!this.addressBarAtBottom) {
          Column() {
            this.addressBarRow(false)
          }
          .width('100%')
          .backgroundColor(this.topShieldColor)
          .position({ x: 0, y: Math.max(this.topInsetVp, 36) })
          .translate({ y: this.titleBarHiddenByScroll ? -56 : 0 })
          .opacity(this.titleBarHiddenByScroll ? 0 : 1)
          .hitTestBehavior(this.titleBarHiddenByScroll ? HitTestMode.None : HitTestMode.Default)
          .animation({ duration: 250, curve: Curve.EaseOut })
        }
        }
        .width('100%')
        .height('100%')
      } else {
        Text('浏览器加载中…')
          .width('100%').height('100%')
          .textAlign(TextAlign.Center)
          .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      }

      // r236：隐藏的取流 WebView——只给 NavWebFetcher 用真实导航拉 HLS 清单（loadUrl 带
      // Referer，走浏览器自己的网络栈，不走 CORS）。透明、不拦截触摸，不参与浏览；
      // onPageEnd 导航完成时通知 NavWebFetcher 读当前文档正文。挂不上时 HLS 清单退回
      // WebView fetch（CORS 时有时无）。
      // r238：1x1 不行——用户 11:21 日志里导航直接落在 arkweb-error://webdata/（错误页），
      // 1x1 的 WebView 渲染器起不来、导航失败。改成真尺寸（366x400）放左上角、透明，
      // 渲染器正常初始化；仍不拦截触摸。另加 onErrorReceive / onHttpErrorReceive，
      // 导航失败时把真实错误码记下来、正在等的取流立刻失败（不用等 30 秒超时）。
      Web({ src: 'about:blank', controller: this.navWebController })
        .width(366)
        .height(400)
        .opacity(0)
        .hitTestBehavior(HitTestMode.None)
        .position({ x: 0, y: 0 })
        .onControllerAttached(() => {
          NavWebFetcher.setController(this.navWebController);
        })
        .onPageBegin((event: OnPageBeginEvent) => {
          if (event.url && event.url.length > 0) { NavWebFetcher.onPageBegin(event.url); }
        })
        .onPageEnd((event: OnPageEndEvent) => {
          NavWebFetcher.onPageEnd(event.url ?? '');
        })
        .onErrorReceive((event: OnErrorReceiveEvent) => {
          try {
            if (!event.request.isMainFrame()) { return; }
            const url: string = event.request.getRequestUrl();
            const code: number = event.error.getErrorCode();
            const info: string = event.error.getErrorInfo();
            NavWebFetcher.onNavError(code, info, url);
          } catch (e) {
            // 读不到错误详情也不阻塞
          }
        })
        .onHttpErrorReceive((event: OnHttpErrorReceiveEvent) => {
          try {
            if (!event.request.isMainFrame()) { return; }
            const url: string = event.request.getRequestUrl();
            const code: number = event.response.getResponseCode();
            NavWebFetcher.onHttpError(code, url);
          } catch (e) {
            // 读不到也不阻塞
          }
        })



      // 快捷方式条（对应原 1DM 的快捷菜单条）
      if (this.currentUrl === 'about:blank' || this.currentUrl === SettingsStore.getInstance().homepageUrl) { // r939 快捷条只在空白/主页显示，不每页悬浮；零条也可加第一条
        Scroll() {
          Row({ space: 8 }) {
            ForEach(this.shortcuts, (item: ShortcutItem) => {
              Button(item.title).padding({ left: 18, right: 18 }).backgroundColor(item.color).height(32).fontSize(13).onClick(() => {
                this.goToAddress(item.url);
              }).systemMaterial(Theme.material())
            })
            Button() {
              SymbolGlyph($r('sys.symbol.plus')).fontSize(20).fontColor([Theme.text()])
            }.border({ width: 1, color: Theme.controlBorder() }).width(36).height(32).onClick(() => {
              this.addCurrentPageShortcut();
            }).backgroundColor(Color.Transparent).fontColor(Theme.text()).systemMaterial(Theme.material()) // r820 真材质不叠自绘
        Button() {
              SymbolGlyph($r('sys.symbol.gearshape')).fontSize(20).fontColor([Theme.text()])
            }.border({ width: 1, color: Theme.controlBorder() }).height(32).onClick(() => {
              NavStore.push('Shortcuts');
            }).backgroundColor(Color.Transparent).fontColor(Theme.text()).systemMaterial(Theme.material())
          }
        }.scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off).width('100%')
          .padding({ top: 8, bottom: 8, left: 16, right: 16 })
          // 这一条要吃掉点击：它是 Stack 的直接子节点，Default 会挡住下面的 Web，
          // 否则点快捷方式时网页也会收到同一笔点击
          .hitTestBehavior(HitTestMode.Default)
          .position({ x: 0, y: Math.max(this.topInsetVp, 36) + (this.addressBarAtBottom ? 0 : 56) }) // r578：避开顶部地址栏覆盖层
      }

      if (this.showSuggestions && this.suggestions.length > 0) {
        Column() {
          ForEach(this.suggestions, (item: string) => {
            Row() {
              SymbolGlyph($r('sys.symbol.magnifyingglass')).fontSize(16).fontColor([Theme.muted()])
              Text(item).fontSize(15).fontColor(Theme.text()).layoutWeight(1).maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis }).margin({ left: 10 })
            }.width('100%').height(44).padding({ left: 16, right: 16 })
            .onClick(() => {
              this.showSuggestions = false;
              this.addressText = item;
              this.goToAddress(item);
            })
          }, (item: string) => item)
        }.width('92%').borderRadius(20).backgroundColor(Theme.surface())
        .position({ x: '4%', y: Math.max(this.topInsetVp, 36) + (this.addressBarAtBottom ? 0 : 60) })
        .hitTestBehavior(HitTestMode.Default)
      }

      // 底部栏：原生 Tabs（barPosition: End）承载底栏，TabBar 用沉浸光感材质。
      // 这里刻意不再用“整屏 Column + hitTestBehavior(Transparent)”包住底栏：
      // Transparent 不阻塞兄弟节点，点底栏按钮时网页会同时收到点击——
      // 表现就是点放大镜除了抓取，还会顺带触发网页自己的订阅/登录浮层。
      // 现在底栏是 Stack 的直接子节点并设 Default，只在底栏范围内挡住网页，网页其余区域照常可点。
      // （r254 进度条：底栏外又包了一层 Column 装进度线，Column 才是 Stack 的直接子节点，Default 挂在 Column 上，拦截范围不变。）
      // r254（更正：进度条放底部）：网页加载进度条改贴底部工具栏上方边缘。
      // Column 包住进度线 + Tabs，Stack 的 alignContent(Bottom) 让整组贴底；
      // 进度线 3vp，轨道透明，蓝色填充，宽度 = onProgressChange 真实进度；0 或 100 时隐藏，不占位。
      // 滚动隐藏/淡出与点击拦截挂在 Column 上，进度线跟底栏一起滑出/淡出。
      // r373：地址栏放底部时，地址行作为本 Column 的第一行停靠在进度线与
      // 工具栏胶囊之上（Safari 式底部地址栏）：与顶部同款 topShieldColor
      // 底带（输入框内部配色本来就按 isPageDark 对着这块底色设计，不用改），
      // 整组共用 bottomBarHidden 的平移/淡出与 hitTest 拦截——滚动隐藏时
      // 地址行跟工具栏一起滑出，点按也不会穿透到下面的网页。
      Column() {
        if (this.addressBarAtBottom) {
          Column() {
            this.addressBarRow(true)
          }
          .width('100%')
          .backgroundColor(this.topShieldColor)
        }
        Row() {
          Row()
            .width(`${this.pageProgress}%`)
            .height(3)
            .backgroundColor('#007AFF')
        }.width('100%').height(3).backgroundColor(Color.Transparent)
        .visibility(this.pageProgress > 0 && this.pageProgress < 100 ? Visibility.Visible : Visibility.None)
        Tabs({ barPosition: BarPosition.End }) {
          TabContent() {
            Column() {}.width('100%').height('100%')
          }.tabBar(this.bottomTabItem($r('app.media.ic_download'), '', 0, true))
          TabContent() {
            Column() {}.width('100%').height('100%')
          }.tabBar(this.bottomTabItem($r('app.media.ic_search'), this.foundMediaLinks.length > 0 ? `${this.foundMediaLinks.length}` : '', 1, true))
          TabContent() {
            Column() {}.width('100%').height('100%')
          }.tabBar(this.bottomTabItem($r('sys.symbol.square_and_square'), this.tabs.length > 0 ? `${this.tabs.length}` : '', 2))
          TabContent() {
            Column() {}.width('100%').height('100%')
          }.tabBar(this.bottomTabItem($r('app.media.ic_hamburger'), '', 3, true))
        }
        .barOverlap(true)
        .barFloatingStyle({
          // 底部 TabBar 是少数“材质真正生效”的位置（官方 FAQ：只有 Navigation 标题栏和 barPosition=End 的 TabBar 会渲染材质）。
          // 强度跟设置里的“材质强度”联动；applyShadow 关掉，投影由胶囊自己控制。
          systemMaterial: Theme.barMaterial(),
          // 胶囊左右各留 24vp（约等于原来 92% 宽），不能用百分比
          barSideMargin: 24,
          // 胶囊离 Tabs 底边 = max(底部避让, 28) + 8vp，胶囊底部正好停在系统小横条上方 8vp，不掉出屏幕、不重叠
          barBottomMargin: Math.max(this.bottomInsetVp, 28) + 8,
          // 浮动栏自带的底部渐隐遮罩（mask）默认是白的，会蒙白胶囊下方的网页文字；设成透明关掉它
          maskColor: Color.Transparent
        })
        .width('100%')
        // 固定高：76（胶囊/底栏本身）+ max(底部避让, 28)（底部安全区），紧贴屏幕物理底边，不被挤出屏幕
        .height(76 + Math.max(this.bottomInsetVp, 28))
        .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 8 })) // r825 底栏横滑不带动网页
        }
        .width('100%')
        // 滚动隐藏：下移滑出屏幕 + 淡出；恢复时平滑回来（挂在外层 Column 上，进度线跟底栏一起动）
        // r373：地址栏放底部时整组高多出地址行 56vp，下移量同步加大（150→230），保证地址行也全滑出、不留边
        .translate({ y: this.bottomBarHidden ? (this.addressBarAtBottom ? 230 : 150) : 0 })
        .opacity(this.bottomBarHidden ? 0 : 1)
        // 底栏范围内吃掉点击，不传给下面的 Web；r576：隐藏态（透明+平移）
        // 必须 HitTestMode.None，否则不可见底栏区域继续拦截触摸、滑不动
        .hitTestBehavior(this.bottomBarHidden ? HitTestMode.None : HitTestMode.Default)

      // r178 M-04：关闭标签撤销条（5 秒内可点“撤销”恢复刚关的标签）
      if (this.showUndoBar) {
        Row({ space: 12 }) {
          Text(this.undoBarText)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .fontSize(14)
            .fontColor($r('sys.color.font_primary'))
            .layoutWeight(1)
          Button('撤销').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(32).fontSize(14)
            .backgroundColor(Theme.glass()).fontColor($r('sys.color.font_primary')).borderRadius(16)
            .onClick(() => {
              this.undoCloseTab();
            }).systemMaterial(Theme.material())
        }
        .width('92%')
        .height(48)
        .padding({ left: 16, right: 16 })
        .backgroundColor(Theme.background())
        .borderRadius(24)
        .align(Alignment.Bottom)
        // r373：地址栏放底部时底部 chrome 高多出地址行 56vp，撤销条同步上移避让，不被地址行盖住
        .margin({ bottom: 76 + Math.max(this.bottomInsetVp, 28) + 12 + (this.addressBarAtBottom ? 56 : 0) })
        .shadow({ radius: 12, color: 'rgba(0, 0, 0, 0.18)', offsetY: 4 })
      }

      // r179 M-14：页内查找条（贴在底栏上方，与撤销条同一位置）
      if (this.showFindBar) {
        Toggle({ type: ToggleType.Button, isOn: $$this.findBarToggleOn }) {
        Row({ space: 8 }) {
          TextInput({ placeholder: '查找页内', text: this.findQuery })
            .layoutWeight(1)
            .height(40)
            .fontSize(15)
            .backgroundColor('transparent')
            .onChange((v: string) => {
              this.findQuery = v;
              this.runFind(v);
            })
          // 结果为空时不占固定宽，把空间留给输入框与导航按钮
          if (this.findResult.length > 0) {
            Text(this.findResult)
              .fontSize(13)
              .fontColor(Theme.muted())
              .textAlign(TextAlign.Center)
          }
          // 原 ↑/↓ 字形在 40vp 宽 + Button 默认横向内边距下被挤成小点、几乎不可见；
          // 改文字按钮（深浅色都跟随 font_primary），不再依赖箭头字形渲染
          Button('上一个').border({ width: 1, color: Theme.controlBorder() }).systemMaterial(Theme.material()).padding({ left: 10, right: 10 }).height(36).fontSize(14)
            .backgroundColor(Theme.glass()).fontColor($r('sys.color.font_primary')).borderRadius(18)
            .flexShrink(0)
            .onClick(() => {
              this.findNav(-1);
            })
          Button('下一个').border({ width: 1, color: Theme.controlBorder() }).systemMaterial(Theme.material()).padding({ left: 10, right: 10 }).height(36).fontSize(14)
            .backgroundColor(Theme.glass()).fontColor($r('sys.color.font_primary')).borderRadius(18)
            .flexShrink(0)
            .onClick(() => {
              this.findNav(1);
            })
          // r290：查找条 ✕ 已按用户要求删除；关闭走侧滑返回（closeTopDialog 已接同一回调 closeFindBar）
        }
        .width('100%')
        .height(48)
        .padding({ left: 12, right: 12 })
        }.width('92%').height(48).borderRadius(24)
        .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
        .systemMaterial(Theme.barMaterial()) // r825 Toggle 真材质宿主，同底栏实例
        .onChange(() => { this.findBarToggleOn = false; })
        .align(Alignment.Bottom)
        // r373：同撤销条——地址栏放底部时上移 56vp 避让底部地址行
        .margin({ bottom: 76 + Math.max(this.bottomInsetVp, 28) + 12 + (this.addressBarAtBottom ? 56 : 0) })
        .shadow({ radius: 12, color: 'rgba(0, 0, 0, 0.18)', offsetY: 4 })
      }

      // r181 M-09：页内视频预览层（全屏，播嗅探到的视频地址，不下载）
      if (this.showVideoPreview) {
        Column() {
          Row() {
            Text('视频预览').fontSize(16).fontWeight(FontWeight.Bold)
              .fontColor($r('sys.color.font_primary')).layoutWeight(1)
            // r290：预览层 ✕ 已按用户要求删除；关闭走侧滑返回（closeTopDialog 已接同一回调 closeVideoPreview）
          }.width('100%').padding({ left: 16, right: 16, top: Math.max(this.topInsetVp, 36) + 12, bottom: 8 })
          Video({ src: this.previewVideoUrl, controller: this.previewVideoController })
            .autoPlay(true)
            .controls(true)
            .width('100%')
            .layoutWeight(1)
            .backgroundColor(Color.Black)
          if (this.previewUseAvPlayer) { Button(this.previewAvPlaying ? '暂停' : '播放').onClick(() => { this.togglePreviewAvPlayer(); }) }
          Text(redactUrlForLog(this.previewVideoUrl)).fontSize(12).fontColor(Theme.muted())
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%').padding({ left: 16, right: 16, top: 8, bottom: Math.max(this.bottomInsetVp, 28) + 16 })
        }
        .width('100%')
        .height('100%')
        .backgroundColor(Theme.background())
        .align(Alignment.Center)
      }


      // 阅读模式：干净的正文阅读页
      if (this.readingMode) {
        Column() {
          Row() {
            Text('阅读模式').fontSize(18).fontWeight(FontWeight.Bold)
            Blank()
            Button('关闭').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(32).fontSize(13)
              .backgroundColor(Theme.glass()).fontColor($r('sys.color.font_primary')).borderRadius(20)
              .onClick(() => {
              this.readingMode = false;
            }).systemMaterial(Theme.material())
          }.padding({ left: 16, right: 16, top: 12, bottom: 12 })
          Scroll() {
            Text(this.readingContent.length > 0 ? this.readingContent : '未提取到正文内容')
              .fontSize(16)
              .fontColor(Theme.text())
              .padding(16)
          }.layoutWeight(1)
        }
        .width('100%')
        .height('100%')
        // themeTick 在这里读到：光感切主题时自增，build 重画整页颜色
        .padding({ top: Immersive.statusBarHeightVp, bottom: Immersive.navBarHeightVp })
        .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
      }


    }
    // 底部对齐：底部栏直接贴底（不再靠整屏容器把它推到下面），网页仍占满整层
    .alignContent(Alignment.Bottom)
    .backgroundColor(Theme.background())
    // 根 Stack 也扩展安全区：只给内层 Web 加 expandSafeArea 不够，根容器不扩展，子组件仍会被卡在状态栏底边
      .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT], [SafeAreaEdge.BOTTOM])
  }


  private urlForLog(url: string): string { return this.incognito ? '[无痕]' : redactUrlForLog(url); }
  private trustedPageUrl(url: string): boolean {
    const u: string = (url ?? '').toLowerCase();
    return u.startsWith('http://') || u.startsWith('https://');
  }
  private isBlockedUrl(url: string): boolean {
    if (!this.trustedPageUrl(url)) { return false; }
    const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(url);
    return site !== null && site.blockWebsite === true;
  }
  private initialWebSrc(): string { return this.currentUrl; }
  private userAgentForUrl(url: string): string {
    // r938 passport 桌面 UA 优先于本站自定义 UA，首载即桌面版
    if (BrowserLite.hostOf(url) === 'passport.bilibili.com') {
      return SettingsStore.getInstance().getBrowserUserAgentFor(true, url);
    }
    const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(url);
    if (site && site.userAgent.length > 0) { return site.userAgent; }
    // r937：B站移动登录页 h5-app/passport/login 在 ArkWeb 报错
    // (Cannot read properties of null reading 'code')，passport 子域
    // 强制桌面 UA 走桌面登录页，登录 cookie 同域可被本地解析读到
    if (BrowserLite.hostOf(url) === 'passport.bilibili.com') {
      return SettingsStore.getInstance().getBrowserUserAgentFor(true, url);
    }
    return SettingsStore.getInstance().getBrowserUserAgentFor(this.desktopMode, url);
  }
  private runBookmarklet(): void {
    if (this.pendingBookmarklet.length === 0 || !this.controllerReady) { return; }
    if (this.pendingBookmarkletUrl.length > 0 && !sameUrl(this.currentUrl, this.pendingBookmarkletUrl)) {
      this.pendingBookmarklet = ''; this.pendingBookmarkletUrl = ''; return;
    }
    const script: string = this.pendingBookmarklet;
    this.pendingBookmarklet = ''; this.pendingBookmarkletUrl = '';
    this.webController.runJavaScript(script).catch(() => {});
  }
  private stashNormalSession(): void {
    this.normalSessionTabs = this.tabs.map((t: TabInfo) => { const n: TabInfo = new TabInfo(t.id, t.url); n.title = t.title; n.history = t.history.slice(); return n; });
    this.normalSessionCurrentTabId = this.currentTabId;
    this.normalSessionUrl = this.currentUrl;
  }
  private setIncognitoMode(on: boolean): void {
    if (this.incognito === on) { return; }
    this.clearPendingPassword(true);
    this.pendingBookmarklet = ''; this.pendingBookmarkletUrl = '';
    this.grabGeneration++;
    if (on) {
      this.stashNormalSession();
      this.incognito = true;
      const home: string = SettingsStore.getInstance().homepageUrl;
      this.tabs = [new TabInfo(1, home)]; this.currentTabId = 1; this.currentUrl = home; this.addressText = home;
    } else {
      this.incognito = false;
      if (this.normalSessionTabs.length > 0) {
        this.tabs = this.normalSessionTabs; this.currentTabId = this.normalSessionCurrentTabId;
        this.currentUrl = this.normalSessionUrl.length > 0 ? this.normalSessionUrl : this.tabs[0].url;
        this.addressText = this.currentUrl;
      }
    }
    this.foundMediaLinks = []; this.grabItems = [];
    // r940：Web 重挂载后 UA 基线作废，旧排队任务一并清掉防串到新 Web
    this.controllerReady = false;
    this.uaApplied = false;
    this.uaHasPending = false;
    this.uaPendingNavUrl = '';
    this.uaNavInFlight = false;
    if (this.uaFlushTimer !== -1) { clearTimeout(this.uaFlushTimer); this.uaFlushTimer = -1; }
    this.webReady = false;
    setTimeout(() => { this.webReady = true; }, 100);
  }
  private clearPendingPassword(all: boolean): void {
    if (this.activePasswordSnapshot) { this.activePasswordSnapshot.password = ''; this.activePasswordSnapshot = null; }
    if (all) {
      for (const snap of this.pendingPasswordQueue) { snap.password = ''; }
      this.pendingPasswordQueue = [];
      this.passwordGeneration++;
    } else {
      this.openNextPasswordPrompt();
    }
  }
  private openNextPasswordPrompt(): void {
    if (this.activePasswordSnapshot || this.pendingPasswordQueue.length === 0) { return; }
    const snap: PendingPasswordSnapshot | undefined = this.pendingPasswordQueue.shift();
    if (!snap) { return; }
    this.activePasswordSnapshot = snap;
    setTimeout(() => { if (this.activePasswordSnapshot === snap) { this.openPasswordPrompt(); } }, 0);
  }
  private trimFoundMediaLinks(): void {
    const max: number = 200;
    if (this.foundMediaLinks.length > max) {
      this.foundMediaLinks = this.foundMediaLinks.slice(this.foundMediaLinks.length - max);
    }
  }
  private hasDownloadableVideoCandidate(): boolean {
    return this.foundMediaLinks.some((l: GrabbedLink) => isVideoLink(l) && !l.adLike);
  }
  private showMseHint(mime: string): void {
    logInfo(`MSE 加密流检测: mime=${mime}，未嗅到明文清单，提示会话旁听`);
    // r824：改真材质确认窗（系统 showDialog 实底无沉浸光感）
    this.mseHintController?.close();
    this.mseHintController = new CustomDialogController({
      builder: GlassConfirmDialog({
        title: '检测到加密播放流',
        message: '本页用 MSE 加密流播放，没嗅到明文 m3u8/mpd 清单。保持播放，点“会话旁听下载”打开抓取列表，借浏览器会话旁听分片下载。',
        cancelText: '知道了',
        confirmText: '会话旁听下载',
        confirmColor: '#0A59F7',
        onConfirm: () => {
          this.startGrab();
        }
      }),
      alignment: DialogAlignment.Center,
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } },
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      backgroundBlurStyle: Theme.dialogBlurStyle(),
      systemMaterial: Theme.materialOrFallback()
    });
    this.mseHintController.open();
  }
  /** r942：DOM 图片整批收录——去重键集合只建一次、foundMediaLinks
   * 整批只赋一次值（旧口径每图 spread 赋值触发整树重建，一页 80 图
   * 就是 80 次；且每图 some() 全表重算 imageDedupKey 是 O(n²)） */
  private acceptDomImages(urls: string[]): void {
    const seenKeys: Set<string> = new Set<string>();
    for (const l of this.foundMediaLinks) {
      seenKeys.add(imageDedupKey(l.url));
    }
    const created: GrabbedLink[] = [];
    for (const url of urls) {
      const u: string = normalizeTwitterImageUrl(url);
      if (!isImageLink(u) || isExcludedImageUrl(u) || isAdByUrl(u)) { continue; }
      const key: string = imageDedupKey(u);
      if (seenKeys.has(key)) { continue; }
      seenKeys.add(key);
      created.push(new GrabbedLink(u, '', '', this.grabPageTitle(), 'image/' + imageFormatOf(u)));
    }
    if (created.length === 0) { return; }
    this.foundMediaLinks = [...this.foundMediaLinks, ...created];
    this.trimFoundMediaLinks();
    if (this.showGrabDialog) {
      for (const link of created) {
        this.addFoundMediaToGrabList(link.url, '', '', link.contentType, false);
      }
    }
  }
  private collectDomImageSources(): void {
    if (!SettingsStore.getInstance().sniffEnabled || !this.controllerReady) { return; }
    const urlAt: string = this.currentUrl;
    const js: string = `(function(){var out=[];var imgs=document.querySelectorAll('img');for(var i=0;i<imgs.length&&out.length<80;i++){var im=imgs[i];var s=im.currentSrc||im.src||'';if(s&&s.indexOf('http')===0&&(im.naturalWidth||im.width||0)>=200)out.push(s);}return JSON.stringify(out);})()`;
    this.webController.runJavaScript(js).then((raw: string) => {
      if (this.currentUrl !== urlAt) { return; }
      let payload: string = (raw ?? '').trim();
      if (payload.startsWith('"')) { try { payload = JSON.parse(payload) as string; } catch (e) { payload = ''; } }
      let urls: string[] = [];
      try { urls = JSON.parse(payload.length > 0 ? payload : '[]') as string[]; } catch (e) { urls = []; }
      this.acceptDomImages(urls);
    }).catch(() => {});
  }
  private startDouyuEarly(): void {
    if (!DouyuLive.isRoomUrl(this.currentUrl)) { this.douyuRateLabel = ''; return; }
    const gen: number = ++this.liveRateGeneration;
    const urlAt: string = this.currentUrl;
    // r950：别名房间先换数字号再拉档位
    DouyuLive.resolveRoomId(urlAt).then((roomId: string) => {
      if (roomId.length === 0 || gen !== this.liveRateGeneration ||
        this.currentUrl !== urlAt) { return; }
      DouyuLive.fetchRateCandidates(roomId).then((cands: DouyuRateCandidate[]) => {
      if (gen !== this.liveRateGeneration || this.currentUrl !== urlAt) { return; }
      for (const c of cands) {
        if (c.url.length === 0) { continue; }
        this.douyuRateLabel = c.rateName;
        // r751：斗鱼接口直链是 FLV 流（video/x-flv），不是 HLS——标 m3u8
        // 会让引擎走 probeLiveHls/HLS 点播管线，永远进不了 LiveRecorder.recordFlv
        const link: GrabbedLink = new GrabbedLink(c.url, '', '', this.grabPageTitle(), 'video/x-flv');
        if (c.quality > 0) { link.fileName = `${this.grabPageTitle() || '斗鱼直播'}-${c.quality}p.flv`; }
        if (!this.foundMediaLinks.some((l: GrabbedLink) => isMirrorStreamUrl(l.url, c.url))) {
          this.foundMediaLinks = [...this.foundMediaLinks, link]; this.trimFoundMediaLinks();
        }
        if (this.showGrabDialog) { this.addFoundMediaToGrabList(c.url, '', '', link.contentType, false); }
      }
      }).catch(() => {});
    }).catch(() => {});
  }
  private startHuyaRateLabel(): void {
    if (!HuyaLive.isRoomUrl(this.currentUrl)) { this.huyaRateLabel = ''; return; }
    const gen: number = ++this.liveRateGeneration;
    const urlAt: string = this.currentUrl;
    // r950：别名房间先换数字号再拉档位
    HuyaLive.resolveRoomId(urlAt).then((roomId: string) => {
      if (roomId.length === 0 || gen !== this.liveRateGeneration ||
        this.currentUrl !== urlAt) { return; }
      HuyaLive.fetchRateInfo(roomId).then((info: HuyaRateInfo) => {
      if (gen !== this.liveRateGeneration || this.currentUrl !== urlAt) { return; }
      this.huyaRateLabel = info.topName.length > 0 ? info.topName : (info.names.length > 0 ? info.names[0] : '');
      if (this.huyaRateLabel.length > 0) { this.grabHint = `虎牙最高画质：${this.huyaRateLabel}`; }
      }).catch(() => {});
    }).catch(() => {});
  }
  private grabSourceMatches(src: GrabSourceSnapshot | null): boolean {
    return src !== null && src.tabId === this.currentTabId && src.url === this.currentUrl &&
      src.sniffGeneration === this.sniffGeneration && src.grabGeneration === this.grabGeneration;
  }
  private grabSourceStillCurrent(generation: number): boolean {
    return generation === this.grabGeneration && this.grabSourceMatches(this.grabSource);
  }
  private startShareGrab(): boolean {
    if (!ShareParser.isContentUrl(this.currentUrl)) { return false; }
    // r929：B站本地无解析、靠解析服务器；服务器未配置时不劫持抓取，
    // 落回原页面嗅探抓取（其余平台本地可解析，口径不变）
    if (ShareParser.detectPlatform(this.currentUrl) === 'bilibili' &&
      SettingsStore.getInstance().parseServerBase().length === 0) { return false; }
    this.openShareGrabResult(this.currentUrl);
    return true;
  }
  private openShareGrabResult(text: string): void {
    // r785 P2：开新解析弹窗前关旧（防连点双弹窗；已有 grabLoading 守卫兜底）
    this.shareParseController?.close();
    this.shareParseController = null;
    const gen: number = ++this.shareParseGen;
    this.shareResult = null;
    this.shareSession = new ShareParseSession();
    // r785 P2：录制优先走 HomeTab 常驻宿主，弹窗关闭不中断录制
    const hostYt = getHostYtExtractor();
    if (hostYt !== null) {
      this.shareSession.ytExtractor = hostYt;
    }
    let controller: CustomDialogController | null = null;
    controller = new CustomDialogController({
      builder: ShareParseDialog({
        initialText: text,
        autoParse: true,
        onParse: async (input: string): Promise<boolean> => {
          try {
            const result: ShareParseResult = await this.shareSession.parse(input);
            if (gen !== this.shareParseGen) { return false; }
            if (result.candidates.length === 0) { return false; }
            this.shareResult = result;
            return true;
          } catch (e) { return false; }
        },
        registerWebExtractor: (fn: (url: string, quality?: number, estSize?: number) => Promise<ShareParseResult>) => { this.shareSession.webExtractor = fn; },
        registerXhsWebExtractor: (fn: (url: string) => Promise<ShareParseResult>) => { this.shareSession.xhsExtractor = fn; },
        registerTwWebExtractor: (fn: (url: string) => Promise<ShareParseResult>) => { this.shareSession.twExtractor = fn; },
        registerYtWebExtractor: (fn: (url: string, quality?: number, estSize?: number) => Promise<ShareParseResult>) => {
          // 本地兜底单独存；会话优先宿主，宿主注销后回退本地（不拿宿主快照当兜底）
          this.localYtExtractor = fn;
          this.shareSession.ytExtractor = getHostYtExtractor() ?? fn;
        },
        onCancelParse: () => {
          ++this.shareParseGen;
          this.shareResult = null;
          logInfo('分享解析已作废（用户取消，迟到结果丢弃）');
        },
        onDismiss: () => {
          if (this.shareParseController === controller) { this.shareParseController = null; }
          // 关净解析窗再开候选窗，防同帧关开重影（与 HomeTab 同口径）
          if (this.shareResult) { setTimeout(() => { this.openGrabDialogNow(); }, 150); }
        }
      }),
      alignment: DialogAlignment.Center, autoCancel: false, customStyle: false,
      onWillDismiss: (action: DismissDialogAction) => { // r778：侧滑/返回=取消（清理与取消钮同体），点空白不关
        if (action.reason === DismissReason.PRESS_BACK) { ++this.shareParseGen; this.shareResult = null; action.dismiss(); }
      },
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      backgroundColor: Color.Transparent, cornerRadius: 24, maskColor: 'rgba(0, 0, 0, 0.35)',
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.shareParseController = controller;
    controller.open();
  }
  private openGrabDialogNow(): void {
    const result: ShareParseResult | null = this.shareResult;
    if (!result) { return; }
    this.shareResultController?.close();
    this.shareResultController = null;
    let controller: CustomDialogController | null = null;
    controller = new CustomDialogController({
      builder: ShareResultDialog({
        result: result,
        defaultSelectedIndices: ShareCandidateDispatcher.shareDownloadAllIndices(result),
        onDownloadOne: (index: number): boolean => {
          if (index < 0 || index >= result.candidates.length) { return false; }
          // r759：录制选档候选——选了分辨率才开录，锁档按所选
          const rc = result.candidates[index];
          if (rc.recordQuality > 0) {
            const extractor = getHostYtExtractor() ?? this.localYtExtractor;
            if (extractor === null || rc.recordWatchUrl.length === 0) {
              promptAction.showToast({ message: '录制不可用，请重试' });
              return false;
            }
            if (!ShareParser.youtubeLoginPresent()) {
              logLoginHint(LOGIN_HINT_YOUTUBE_AGE);
              promptAction.showToast({ message: LOGIN_HINT_YOUTUBE_AGE });
              return false;
            }
            logInfo(`ShareParse youtube 用户选档录制 quality=${rc.recordQuality}p label=${rc.label}`);
            extractor(rc.recordWatchUrl, rc.recordQuality, rc.sizeBytes).then(() => {
              promptAction.showToast({ message: '录制完成' });
            }).catch((e: Error) => {
              if (e.message.length > 0) { promptAction.showToast({ message: e.message }); }
            });
            return true;
          }
          const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
          ShareCandidateDispatcher.createShareDownloadSnapshot(result, ctx).then((snap) => {
            return ShareCandidateDispatcher.downloadShareCandidate(result, index, false, snap, ctx);
          }).then((state: string) => {
            promptAction.showToast({ message: state === 'added' ? '已加入下载队列' : state === 'skipped' ? '已跳过重复任务' : '加入下载队列失败' });
          }).catch(() => { promptAction.showToast({ message: '加入下载队列失败' }); });
          return true;
        },
        onDownloadAll: (): boolean[] => ShareCandidateDispatcher.dispatchAllShareCandidates(result, getContext(this) as common.UIAbilityContext),
        onDownloadSelected: (indices: number[]): boolean[] => ShareCandidateDispatcher.dispatchAllShareCandidates(result, getContext(this) as common.UIAbilityContext, indices),
        onDismiss: () => { if (this.shareResultController === controller) { this.shareResultController = null; } this.shareResult = null; }
      }),
      alignment: DialogAlignment.Center, autoCancel: true, customStyle: false,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } }, // r778：侧滑/返回关闭，点空白不关
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      backgroundColor: Color.Transparent, cornerRadius: 24, maskColor: 'rgba(0, 0, 0, 0.35)',
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.shareResultController = controller;
    controller.open();
  }
  private armDnsAutoRetryTimeout(): void {
    if (this.dnsAutoRetryTimer !== -1) { clearTimeout(this.dnsAutoRetryTimer); }
    this.dnsAutoRetryTimer = setTimeout(() => { this.dnsAutoRetryTimer = -1; this.restoreDnsAfterAutoRetry(); }, 30000);
  }
  private currentFindMaterial(): uiMaterial.ImmersiveMaterial { return Theme.materialOrFallback(); }
  private findToggleOn(): boolean { return this.showFindBar; }

  /** 注入辅助脚本：弹窗拦截 + 密码检测 + 已保存密码自动填 */
  private injectHelperScripts(): void {
    const settings: SettingsStore = SettingsStore.getInstance();
    const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(this.currentUrl);
    const blockPopups: boolean = site && site.popupBlock !== null ? site.popupBlock : settings.blockPopups;
    try {
      if (blockPopups && !/(^|\.)bilibili\.com$/i.test(BrowserLite.hostOf(this.currentUrl))) { // r944 B站不封 window.open
        this.webController.runJavaScript(AdBlocker.popupBlockScript).catch(() => {
          // 忽略
        });
      }
      if (settings.savePasswords) {
        this.webController.runJavaScript(PASSWORD_SCRIPT).catch(() => {
          // 忽略
        });
        this.autofillSavedPassword();
      }
    } catch (e) {
      logWarn(`注入辅助脚本失败: ${(e as Error).message}`);
    }
  }

  /** 已保存密码自动填：有保存过的账号就填进登录框 */
  private autofillSavedPassword(): void {
    if (this.incognito) {
      return;
    }
    try {
      const host: string = hostnameOf(this.currentUrl);
      if (host.length === 0) {
        return;
      }
      const usernames: string[] = PasswordStore.getInstance().getUsernames(host);
      if (usernames.length === 0) {
        return;
      }
      const username: string = usernames[0];
      PasswordStore.getInstance().getPassword(host, username).then((password: string) => {
        if (password.length === 0) {
          return;
        }
        const script: string = `(function(){var u=${JSON.stringify(username)};var p=${JSON.stringify(password)};` +
          `var pwd=document.querySelector('input[type="password"]');if(!pwd)return;` +
          `var usr=document.querySelector('input[type="text"],input[type="email"],input[name*="user" i]');` +
          `if(usr)usr.value=u;pwd.value=p;})();`;
        this.webController.runJavaScript(script).catch(() => {
          // 忽略
        });
      });
    } catch (e) {
      // 忽略
    }
  }

  /** 登录表单提交：问用户是否保存密码（JS 桥回调不在 UI 线程，推迟到主线程处理） */
  private onLoginForm(host: string, username: string, password: string): void {
    if (!SettingsStore.getInstance().savePasswords || this.incognito) { return; }
    if (PasswordStore.getInstance().hasPassword(host, username)) { return; }
    const snap: PendingPasswordSnapshot = new PendingPasswordSnapshot();
    snap.host = host; snap.username = username; snap.password = password; snap.generation = this.passwordGeneration;
    this.pendingPasswordQueue.push(snap);
    this.openNextPasswordPrompt();
  }

  private savePendingPassword(): void {
    const snap: PendingPasswordSnapshot | null = this.activePasswordSnapshot;
    this.showPasswordPrompt = false;
    this.activePasswordSnapshot = null;
    if (!snap || snap.generation !== this.passwordGeneration) { this.openNextPasswordPrompt(); return; }
    const host: string = snap.host; const username: string = snap.username; const password: string = snap.password;
    snap.password = '';
    if (host.length === 0 || username.length === 0 || password.length === 0) { this.openNextPasswordPrompt(); return; }
    PasswordStore.getInstance().savePassword(host, username, password).then(() => {
      promptAction.showToast({ message: '密码已保存' });
    }).catch((e: Error) => { logWarn(`保存密码失败: ${e.message}`); }).finally(() => { this.openNextPasswordPrompt(); });
  }

  /** 切换隐私模式（重新挂载 Web 生效，当前页会重载） */
  private toggleIncognito(): void {
    this.setIncognitoMode(!this.incognito);
    promptAction.showToast({ message: this.incognito ? '已开启隐私模式' : '已关闭隐私模式' });
  }

  /** r254：收藏/取消收藏当前页（底部菜单“收藏”） */
  private async toggleBookmarkCurrentPage(): Promise<void> {
    const store: BookmarkStore = BookmarkStore.getInstance();
    const existing = store.getAll().find((b) => b.url === this.currentUrl);
    if (existing) {
      await store.remove(existing.id);
      promptAction.showToast({ message: '已取消收藏' });
      return;
    }
    const idx: number = this.tabs.findIndex((t: TabInfo) => t.id === this.currentTabId);
    const title: string = idx >= 0 && this.tabs[idx].title.length > 0
      ? this.tabs[idx].title : BrowserLite.hostOf(this.currentUrl);
    await store.add(title, this.currentUrl);
    promptAction.showToast({ message: '已收藏' });
  }

  /** r254：复制当前链接（底部菜单“复制”） */
  private async copyCurrentLink(): Promise<void> {
    try {
      const data: pasteboard.PasteData =
        pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.currentUrl);
      await pasteboard.getSystemPasteboard().setData(data);
      promptAction.showToast({ message: '已复制链接' });
    } catch (e) {
      promptAction.showToast({ message: '复制失败' });
    }
  }

  /** 切换桌面模式（换桌面 UA 并重载当前页） */
  private toggleDesktopMode(): void {
    this.desktopMode = !this.desktopMode;
    this.applyUserAgent();
    try {
      this.loadUrlApp(this.currentUrl);
    } catch (e) {
      // 忽略
    }
    promptAction.showToast({ message: this.desktopMode ? '已切换桌面版' : '已切换移动版' });
  }

  private static hostOf(url: string): string { return hostnameOf(url); }

  /**
   * r469：真正换到新页面时清掉上一页的嗅探结果（清哪些、什么口径不清与
   * r221 一致：广告跳转/跟踪中间页不清、与正在嗅探的页面同页不清）。
   * 调用点两个：onPageBegin（导航一开始就清——修“翻到新页后抓取列表/角标
   * 先显示上一页文件、等新页加载完才换过来”）与 syncCurrentUrl（onPageEnd /
   * SPA 的 onRefreshAccessedHistory 兜底，SPA 不触发 onPageBegin）。
   * 每清一次页面代次 +1：导航前已排进 pendingMediaQueue、还没冲刷的旧页
   * 上报按代次在冲刷时丢弃，不许串进新页列表。
   */
  private resetSniffForPage(url: string): void {
    if (BrowserLite.isAdHopUrl(url) || BrowserLite.samePageUrl(url, this.sniffPageUrl)) {
      return;
    }
    this.sniffGeneration++;
    this.foundMediaLinks = [];
    this.pageMaxVideoDuration = 0;
    this.sniffLogSeen.clear();
    this.domVideoSrcSeen.clear();
    this.sniffEarlyInjectedThisPage = false;
    this.sniffLogCount = 0;
    this.sniffSuppressedCount = 0;
    this.sniffSummaryLogged = false;
    this.captureNoiseCount = 0;
    this.subFailCount = 0;
    this.adBlockCount = 0;
    this.adBlockLogged = 0;
    this.sniffPageUrl = url;
    this.pendingBookmarklet = ''; this.pendingBookmarkletUrl = '';
    this.clearPendingPassword(true);
  }

  /** r562：入口噪声过滤命中——节流记日志（第 1 条 + 每 20 条），别逐条刷屏；
   * 只记被噪声规则拦下且无强证据的地址，真流不会走到这里。 */
  private noteCaptureNoise(url: string): void {
    this.captureNoiseCount++;
    if (this.captureNoiseCount === 1 || this.captureNoiseCount % 20 === 0) {
      if (!this.incognito) { logInfo(`嗅探噪声过滤：本页已拦 ${this.captureNoiseCount} 条（样例 ${redactUrlForLog(url)}）`); }
    }
  }

  /** 页面加载完后用控制器拿真实地址，同步地址栏和标签页（站内跳转后地址栏会变） */
  private syncCurrentUrl(): void {
    try {
      const url: string = this.webController.getUrl();
      if (url.length === 0 || url === 'about:blank' || url === this.currentUrl) {
        return;
      }
      const prevUrl: string = this.currentUrl;
      this.currentUrl = url;
      this.addressText = url;
      const idx: number = this.tabs.findIndex((t: TabInfo) => t.id === this.currentTabId);
      if (idx >= 0) {
        const tab: TabInfo = this.tabs[idx];
        const updated: TabInfo = new TabInfo(tab.id, url);
        updated.title = tab.title;
        // 返回栈：新地址是前进导航才压旧地址；回退导航（isGoingBack）不压，
        // 不然回退一次栈里又多一条，来回兜圈。旧地址为空/和新地址相同/和栈顶重复的不压。
        updated.history = tab.history.slice();
        if (!this.isGoingBack && prevUrl.length > 0 && prevUrl !== 'about:blank' &&
          prevUrl !== url && updated.history[updated.history.length - 1] !== prevUrl) {
          updated.history.push(prevUrl);
          if (updated.history.length > 50) {
            updated.history.splice(0, updated.history.length - 50);
          }
        }
        this.tabs.splice(idx, 1, updated);
      }
      this.isGoingBack = false;
      // r221 换页面了：广告跳转/跟踪中间页不清空嗅探记录（回到原站还能抓到主视频）；
      // 回到正在嗅探的那个页面也不清；真正换到别的页面才清（修 hotntubes 主视频被清掉）。
      // r469：清的动作抽到 resetSniffForPage 与 onPageBegin 共用（导航一开始
      // 就清，不再等本页 onPageEnd）；这里保留作 SPA 跳转等的兜底，口径不变。
      this.resetSniffForPage(url);
      // 记下访问过的 host（返回导航放行用）
      const visitedHost: string = hostOf(this.currentUrl);
      if (visitedHost.length > 0) {
        this.visitedHosts.add(visitedHost);
      }
      // 地址变了：目标站点需要的 UA 和当前下发的不一致就先换（Google ↔ Cloudflare 站点互跳时会用到）
      this.ensureUserAgentFor(this.currentUrl);
      // r219：地址一变立刻存标签（连返回栈一起），别等 onPageEnd——点进新页面后立刻划掉应用，
      // 页面还没加载完、onPageEnd 没触发，存的还是旧地址，恢复后没有返回栈，侧滑只能回下载列表。
      if (!this.incognito) { this.saveTabs(); }
    } catch (e) {
      logWarn(`同步地址失败: ${(e as Error).message}`);
    }
  }

  /**
   * r90：拦截导航后把页面拉回来。
   * onLoadIntercept 返回 true 只停了网络加载，文档在导航开始时已经卸掉——
   * 地址栏变成被拦的地址、页面一片空白（MissAV 点播放走 /pop?url=广告站就是这路）。
   * 100ms 后看地址栏是不是真变成了被拦的地址：是才恢复（没提交就不动，避免多余后退/重载）。
   * 先试 backward()（前进后退缓存恢复，保留播放状态），不行再整页重载 currentUrl。
   */
  private restoreAfterBlock(blockedUrl: string): void {
    setTimeout(() => {
      try {
        const now: string = this.webController.getUrl();
        if (now.length === 0 || !sameUrl(now, blockedUrl)) {
          return;
        }
        if (this.webController.accessBackward()) {
          // 回退导航：置位后 syncCurrentUrl 不把空白的 /pop 地址压进返回栈
          this.isGoingBack = true;
          this.webController.backward();
          return;
        }
      } catch (e) {
        // 忽略，走重载
      }
      if (this.currentUrl.length > 0 && this.currentUrl !== 'about:blank') {
        this.loadUrlApp(this.currentUrl);
      }
    }, 100);
  }

  /** 顶部安全区注入（持久化监听方案 + 贴顶固定元素避让 + 通用网页适配）：给 body 加 padding-top + box-sizing，
   * （3.1.73 起改回 body，避免部分网站根元素计算偏移；MutationObserver 同时监听 body 属性，SPA 改 body class/style 导致留白丢失时也能补回）；再挂一个轻量 MutationObserver，
   * 监听 head 子节点与根元素/body 属性，一旦 style 标签被移除或 padding 被重置就自动补上；apply() 里顺手清理旧版残留的实心护盾 div #onedm-top-shield（3.1.73 已删除该垫片，恢复真沉浸）。
   * 另有 adjustFixedHeaders()：扫描 position 为 fixed/sticky/absolute 的贴顶元素——顶边在状态栏区内（-2 ~ topPx-4）的可见块级元素都下移至状态栏正下方
   * （absolute 也纳入：很多站（如 pornhub 移动端 #mobileHeader）顶栏是 absolute;top:0，fixed/sticky 扫不到它，且 body padding-top 推不动它；absolute 另加防线——高超过半个视口的整屏层（如全屏遮罩/背景层）跳过，顶栏不会那么高；
   * 下移用独立的 CSS translate 属性（translate: 0 topPx px），不碰 transform——很多站用 transform 做顶栏显隐/滑动（如 pornhub 的 transition:transform），直接改 transform !important 会盖住它、导致顶栏藏不起来一直悬浮；data-hm-shifted="1" 标记防重复），不按标签名/宽度过滤；
   * focusin（输入框获焦）与 resize（输入法弹出视口变化）时各在 50ms/200ms 触发一次。
   * fixViewport()：缺 maximum-scale=1.0 时统一规范为 width=device-width, initial-scale=1.0, maximum-scale=1.0（forceZoom 开时不锁 maximum-scale，只补 width=device-width）；
   * style 标签另锁横向（html 宽 100vw、body 宽 100% 且 max-width 100vw、overflow-x:hidden）。
   * detectPageTheme()：读 body 与顶部导航栏的实际计算背景色判亮度（跳过透明元素，直到拿到不透明背景才停），经 JSInterface.onPageThemeDetected(isDark, bgHex) 上报，
   * 状态栏与底栏图标按网页实际深浅反色，顶部实底护盾同步染成顶栏实测色；MutationObserver 回调里 adjust/detect 走 100ms 节流，异步加载的深色顶栏也能及时反白。
   * 上滑时内容直接流过状态栏下方（padding 只顶住初始位置，滚动不受影响；无任何实心遮挡层）。onPageEnd 与 onRefreshAccessedHistory 都调它。 */
  /**
   * 注入的最小脚本：页面深浅检测（给状态栏图标反色）+ 宽页面纠正。
   *
   * 3.1.80-r25 起这里不再改页面布局：
   *  - 不再给 body 加 padding（会让页脚悬空、留白缝，点输入框还会把浮层挤没）；
   *  - 不再 translate 贴顶元素、不再改写 viewport；
   *  - 顶部沉浸交给 ArkUI：Web 铺满整屏，状态栏那条用 35% 的页面顶栏色薄纱压一下亮度。
   */
  private injectTopInset(): void {
    // r942：原生节流——同 URL+几何 2 秒内只注一次（首绘/onPageEnd/
    // SPA 历史回调常在同一秒连发三次，整段脚本重跑含全页扫描）；
    // 几何（避让高/地址栏位置/桌面模式）变了不受节流影响
    const throttleKey: string = this.currentUrl + '|' + this.topInsetVp + '|' +
      (this.addressBarAtBottom ? 'b' : 't') + '|' +
      (this.effectiveDesktopMode() ? 'd' : 'm');
    const nowMs: number = Date.now();
    if (throttleKey === this.lastTopInsetKey && nowMs - this.lastTopInsetAt < 2000) {
      return;
    }
    this.lastTopInsetKey = throttleKey;
    this.lastTopInsetAt = nowMs;
    this.topInsetInjectCount++;
    if (!this.incognito) {
      logInfo(`[r942] injectTopInset #${this.topInsetInjectCount} url=${redactUrlForLog(this.currentUrl)}`);
    }
    try {
      const script: string =
        `(function(){` +
        `var TOP=${this.topInsetVp};` +
        `window.__onedmTopPx=TOP;` +
        `window.__onedmDesktop=${this.effectiveDesktopMode() ? 'true' : 'false'};` + // r836：桌面模式不改写视口宽度
        // r942：style 值未变不写（setProperty 同值也触发样式失效/重排）
        `function __setImp(el,prop,val){try{if(el&&el.style.getPropertyValue(prop)!==val){el.style.setProperty(prop,val,'important');}}catch(e){}}` +

        // r578：地址栏悬浮覆盖后，页面顶部 56vp 会被盖住；给 body 补等高 padding
        // （CSS px 按 innerWidth/screen.width 换算，真机 480/366≈1.31，56vp≈73px），
        // 初始内容在地址栏下方，滚动时流过其下；地址栏放底部时不补。
        `try{var __addrVp=${this.addressBarAtBottom ? 0 : 56};var __ratio=(window.screen&&window.screen.width>0)?(window.innerWidth/window.screen.width):1;if(!(__ratio>0.5&&__ratio<3)){__ratio=1;}var __pad=Math.round(__addrVp*__ratio);var __st=document.getElementById('onedm-top-pad');if(!__st){__st=document.createElement('style');__st.id='onedm-top-pad';(document.head||document.documentElement).appendChild(__st);}var __padCss=__pad>0?('body{padding-top:'+__pad+'px !important;}'):'';if(__st.textContent!==__padCss){__st.textContent=__padCss;}}catch(e){}` +
        // r577：滚动期 defer——注入脚本的 DOM 扫描（主题探测/夹宽）全是强制重排，
        // 滚动中跑会占渲染主线程、页面跟不上手指。被动 scroll 监听记最后滚动时刻，
        // 扫描类工作一律等停稳 600ms 后再跑。
        `if(!window.__onedmScrollWatch){window.__onedmScrollWatch=true;window.__onedmLastScrollAt=0;` +
        `window.addEventListener('scroll',function(){window.__onedmLastScrollAt=Date.now();},{passive:true,capture:true});}` +
        `function __onedmScrolling(){return Date.now()-(window.__onedmLastScrollAt||0)<600;}` +
        `function parseRGB(s){` +
        `try{var a=s.indexOf('(');var b=s.lastIndexOf(')');if(a<0||b<=a){return null;}var p=s.substring(a+1,b).split(',');var r=parseFloat(p[0]);var g=parseFloat(p[1]);var b2=parseFloat(p[2]);var al=p.length>3?parseFloat(p[3]):1;if(isNaN(r)||isNaN(g)||isNaN(b2)){return null;}return{r:r,g:g,b:b2,a:isNaN(al)?1:al};}catch(e){return null;}` +
        `}` +
        `function bgOf(el){` +
        `try{if(!el){return null;}var cs=window.getComputedStyle(el);if(!cs){return null;}return parseRGB(cs.backgroundColor);}catch(e){return null;}` +
        `}` +
        `function detectPageTheme(){` +
        `try{` +
        `var topPx=window.__onedmTopPx;if(typeof topPx!=='number'){topPx=TOP;}` +
        `var topBg=null;` +
        // r942：选择器收窄——[class*="header"] 等子串匹配要扫全 DOM，
        // 只留语义标签/role（顶栏绝大多数是 header/nav/banner）
        `var els=document.querySelectorAll('header,nav,[role="banner"]');` +
        `var lim=els.length<8?els.length:8;` +
        `for(var i=0;i<lim;i++){` +
        `var el=els[i];var cs=window.getComputedStyle(el);if(!cs){continue;}` +
        `var pos=cs.position;if(pos!=='fixed'&&pos!=='sticky'){continue;}` +
        `var r=el.getBoundingClientRect();if(r.top<topPx&&r.height>0){var bg=bgOf(el);if(bg&&bg.a>0.5){topBg=bg;break;}}` +
        `}` +
        `var bodyBg=bgOf(document.body);if(!bodyBg||bodyBg.a<=0){bodyBg=bgOf(document.documentElement);}` +
        `var eff=topBg||bodyBg;if(!eff||eff.a<=0){eff={r:255,g:255,b:255,a:1};}` +
        `var hx=function(n){var h=Math.round(n).toString(16);return h.length<2?'0'+h:h;};` +
        `var bgHex='#'+hx(eff.r)+hx(eff.g)+hx(eff.b);` +
        `var isDark=(0.299*eff.r+0.587*eff.g+0.114*eff.b)<128;` +
        `if(window.JSInterface&&window.JSInterface.onPageThemeDetected){window.JSInterface.onPageThemeDetected(isDark,bgHex);}` +
        `}catch(e){}` +
        `}` +
        // 宽页面纠正：有些站没有 viewport 或写死宽度，会用 980px 布局导致需要左右拖。
        // 只在“确实比窗口宽 15% 以上”时补一条标准 viewport，不影响 Google 这类本来正常的页面。
        `function fixPageWidth(){if(window.__onedmDesktop){return;}` + // r941 桌面本就宽，跳过宽度诊断全页扫描
        `try{` +
        `var iw=window.innerWidth||0;if(iw<=0){return;}` +
        `var de=document.documentElement;` +
        `var sw=de?de.scrollWidth:0;` +
        `var m=document.querySelector('meta[name="viewport"]');` +
        `var c=m?(m.getAttribute('content')||''):'';` +
        // 两种情况都要修：①没有 viewport；②viewport 写死了宽度（width=980 这类桌面布局）
        `var badMeta=(!m)||(c.indexOf('width=device-width')<0);` +
        `var tooWide=sw>iw*1.05;` +
        // r150：布局视口本身太宽（innerWidth 远大于屏幕宽，页面按 980px 桌面布局渲染、整页约 2 倍宽，
        // 文档并不溢出所以 tooWide 是假、诊断从不报、监听器也不触发）。直接按屏幕宽判断，
        // 不管 meta 写没写对都重写一遍；只在内容真的变了才 set，避免反复触发监听器。
        `var scrW=(window.visualViewport&&window.visualViewport.width)||0;if(scrW<=0){scrW=iw;}` + // r578：screen.width 在 ArkWeb 是 vp(366)，innerWidth 是 CSS px(480)，混比 wideVp 恒真、夹宽扫描每页误触发；改用 visualViewport.width 同单位比
        `var wideVp=scrW>0&&iw>scrW*1.1;` +
        // r836：真机 iw=480 CSS px、可视宽 366，页面按 480 排版右边约 1/4 在屏外
        // （播放器右上角分辨率选择看不见、黑块占位按 480 等比撑高）。移动模式下把
        // viewport 改写为按可视宽度排版；桌面模式不动。改写后 iw≈scrW，wideVp 转假，
        // 且目标值相同不再 set，不会与 badMeta 分支来回翻。
        `var __vpTarget=(wideVp&&!window.__onedmDesktop)?('width='+Math.round(scrW)+', initial-scale=1'):((badMeta&&tooWide&&c.indexOf('width='+Math.round(scrW))<0)?'width=device-width, initial-scale=1':'');` +
        `if(__vpTarget){` +
        `if(!m){m=document.createElement('meta');m.setAttribute('name','viewport');(document.head||document.documentElement).appendChild(m);}` +
        `if((m.getAttribute('content')||'')!==__vpTarget){m.setAttribute('content',__vpTarget);}` +
        `}` +
        // meta 没问题但页面还是超宽（有元素定宽溢出，pornhub 就是这种）：直接禁掉横向滚动。
        // 站点自己常写 `html{overflow-x:visible}`，普通赋值压不住，必须 setProperty(...,'important')；
        // 同时给 html/body 加 max-width:100vw，防止个别定宽块把整页撑宽。
        `if(!window.__onedmDesktop&&(tooWide||wideVp||((document.body&&document.body.scrollWidth||0)>iw*1.05))){` + // r939 桌面模式允许横滑
        `try{var de2=document.documentElement;if(de2){__setImp(de2,'overflow-x','hidden');__setImp(de2,'max-width','100vw');}}catch(e){}` +
        `try{if(document.body){__setImp(document.body,'overflow-x','hidden');__setImp(document.body,'max-width','100vw');}}catch(e){}` +
        `}` +
        // 宽度诊断（r138 的办法，r145 重上，r150：视口太宽也报，带屏幕宽和 meta 内容）：
        // 页面超宽或布局视口比屏幕宽时，把最宽的几个元素报回原生日志，下次看日志就知道是谁把页面撑宽了。
        // 2 秒内只报一次，后加载的更宽元素也能补报。
        `if(tooWide||wideVp){` +
        `var now=Date.now();var lastAt=window.__onedmWidthLastAt||0;` +
        // r577：宽度诊断全页扫描（2000 节点 rect+computedStyle）每文档只报一次，
        // 旧口径每 2 秒重扫，滚动期反复强制重排。
        `if(!window.__onedmWidthReported){window.__onedmWidthReported=true;window.__onedmWidthLastAt=now;` +
        `try{` +
        `var nodes=document.body?document.body.querySelectorAll('*'):[];var arr=[];` +
        `for(var i=0;i<nodes.length&&arr.length<2000;i++){var el=nodes[i];if(!el||!el.getBoundingClientRect){continue;}var r=el.getBoundingClientRect();if(r.width>iw+4){var cs=window.getComputedStyle(el);var cn=(typeof el.className==='string')?el.className:'';arr.push({w:Math.round(r.width),t:el.tagName,cl:cn.substring(0,60),id:(el.id||'').substring(0,40),pos:cs?cs.position:''});}}` +
        `arr.sort(function(a,b){return b.w-a.w;});var top=arr.slice(0,5);` +
        `var bw=document.body?document.body.scrollWidth:0;` +
        `if(window.JSInterface&&window.JSInterface.onWidthReport){window.JSInterface.onWidthReport(JSON.stringify({iw:iw,sw:sw,bw:bw,scrW:scrW,dpr:window.devicePixelRatio||0,vvW:(window.visualViewport?Math.round(window.visualViewport.width):0),vvScale:(window.visualViewport?window.visualViewport.scale:0),meta:c.substring(0,80),wideVp:wideVp,top:top}));}` +
        `}catch(e){}` +
        `}` +
        `}` +
        `}catch(e){}` +
        `}` +
        // 逐元素夹宽：整页横向滚动有时不是 html/body 造成的（pornhub 这类站点把内容包在一个定宽容器里，
        // 滚动就发生在那个容器上）。只夹“比视口宽”且不是浮层的元素；站内横向轮播只夹宽度、不动 overflow-x，
        // 保留它内部的横向滑动，只是不让它把整页撑宽。
        `function clampOverflow(){` +
        `if(window.__onedmDesktop){return;}try{` + // r939
        `var vw=document.documentElement.clientWidth||window.innerWidth||0;if(vw<=0||!document.body){return;}` +
        `if(document.documentElement.scrollWidth<=vw+4&&document.body.scrollWidth<=vw+4){return;}` + // r578：未溢出不扫全页
        // r835：播放器保护——含 video 的容器被夹宽+overflow-x:hidden 会把站点 JS 按原宽排的
        // 右上角控件（分辨率选择/设置）裁掉、播放器变窄（pornhub 真机）。video 本体、向上 6 层
        // 祖先容器及其内部元素一律不夹；整页防横滑仍靠 html/body 的 overflow-x:hidden 兜底。
        `var __prot=[];try{var __vids=document.body.querySelectorAll('video');for(var vi=0;vi<__vids.length;vi++){var __p=__vids[vi];var __d=0;while(__p&&__p!==document.body&&__p!==document.documentElement&&__d<6){__prot.push(__p);__p=__p.parentElement;__d++;}}}catch(e){}` +
        `function __isProt(el){for(var pi=0;pi<__prot.length;pi++){var pp=__prot[pi];if(pp===el){return true;}try{if(pp.contains&&pp.contains(el)){return true;}}catch(e){}}return false;}` +
        `var nodes=document.body.querySelectorAll('*');var lim=nodes.length<1200?nodes.length:1200;` +
        `for(var i=0;i<lim;i++){var el=nodes[i];if(!el||!el.getBoundingClientRect){continue;}` +
        `if(__prot.length>0&&__isProt(el)){continue;}` +
        `var r=el.getBoundingClientRect();if(r.width<=vw+4&&el.scrollWidth<=vw+4){continue;}` +
        `var cs=window.getComputedStyle(el);if(!cs){continue;}` +
        `if(cs.position==='fixed'){__setImp(el,'max-width','100vw');continue;}` +
        // r149：fixed 也夹宽（只夹 max-width，不动 overflow）——之前完全跳过 fixed，
        // 定宽的固定横幅/悬浮条成了漏网之鱼；诊断没报（文档 scrollWidth 不超），说明滑的不是文档本身。
        `if(cs.position==='absolute'){__setImp(el,'max-width','100vw');continue;}` +
        `if(cs.overflowX==='auto'||cs.overflowX==='scroll'){` +
        // 横向轮播行本身不能比视口宽（否则它把整页撑宽），但只夹宽度、不动 overflow-x，保留它内部的横向滑动
        `if(r.width>vw+4){__setImp(el,'max-width','100vw');}` +
        `continue;}` +
        `__setImp(el,'max-width','100vw');` +
        `__setImp(el,'overflow-x','hidden');` +
        `}` +
        `}catch(e){}` +
        `}` +
        `function run(force){var n=Date.now();if(!force){if(__onedmScrolling()){return;}` +
        `if(n-(window.__onedmThemeLastAt||0)<2000){return;}}window.__onedmThemeLastAt=n;detectPageTheme();}` +
        // r942：run(true) 改正常节流——每次注入都强制主题探测
        // （querySelectorAll+逐个 getComputedStyle/rect 强制重排）
        `run();` +
        // 整页横向滚动的底线：不管后面加载什么、宽修复跑没跑到，文档本身永远不能左右平移；
        // 站内轮播（overflow-x:auto/scroll 的元素）内部滑动不受影响。
        // r149：再加 touch-action:pan-y（只允许纵向手势）——r148 日志里宽度诊断一次没报，
        // 说明滑的不是文档本身（scrollWidth 没超），是固定/内层元素或手势把页面带偏了；
        // touch-action 直接从手势层面禁掉文档横滑，站内横向轮播（自己就是滚动容器）不受影响。
        `try{var de0=document.documentElement;if(de0&&!window.__onedmDesktop){__setImp(de0,'overflow-x','hidden');__setImp(de0,'touch-action','pan-y');}else if(de0){__setImp(de0,'overflow-x','auto');__setImp(de0,'touch-action','pan-x pan-y');}}catch(e){}` + // r939 桌面横滑
        `try{if(document.body&&!window.__onedmDesktop){__setImp(document.body,'overflow-x','hidden');__setImp(document.body,'touch-action','pan-y');}else if(document.body){__setImp(document.body,'overflow-x','auto');__setImp(document.body,'touch-action','pan-x pan-y');}}catch(e){}` +
        `setTimeout(run,300);setTimeout(run,1200);` +
        `setTimeout(fixPageWidth,400);setTimeout(fixPageWidth,1000);setTimeout(fixPageWidth,2200);setTimeout(fixPageWidth,3500);setTimeout(fixPageWidth,6000);` +
        `setTimeout(function(){fixPageWidth();clampOverflow();},1500);setTimeout(clampOverflow,4000);` +
        `if(!window.__onedmTopListeners){` +
        `window.__onedmTopListeners=true;` +
        `window.__onedmLastIw=window.innerWidth||0;` +
        `window.addEventListener('resize',function(){var iw3=window.innerWidth||0;` +
        `if(iw3===window.__onedmLastIw){run();return;}window.__onedmLastIw=iw3;` +
        `setTimeout(function(){if(__onedmScrolling()){setTimeout(function(){fixPageWidth();clampOverflow();},700);return;}fixPageWidth();clampOverflow();},300);run();});` +
        `}` +
        `if(!window.__onedmLinkClick){` +
        `window.__onedmLinkClick=true;` +
        // 谷歌这类站移动端常在 touchend/mousedown 就跳走，click 还没派发页面就走了，
        // 只听 click 会漏报，三个事件都听、谁先摸到链接谁报（原生只记最近一次，重复报无害）。
        `function __onedmReportLink(e){try{var a=e.target?e.target.closest('a'):null;if(a&&a.href){JSInterface.onLinkClick(a.href);}}catch(err){}}` +
        `document.addEventListener('click',__onedmReportLink,true);` +
        `document.addEventListener('touchend',__onedmReportLink,true);` +
        `document.addEventListener('mousedown',__onedmReportLink,true);` +
        `}` +
        `if(!window.__onedmObserver){` +
        // 后加载内容（懒加载广告、无限滚动新卡片）也可能超宽：DOM 一变就复查宽度，超宽才扫全页；
        // 不设 8 秒断开，页面活多久、监听就活多久；debounce + 超宽才扫，平时每次只读一次 scrollWidth。
        // r577：观察器回调先判滚动——滚动中（懒加载 DOM 变化最密时）整段推迟到停稳后；
        // 夹宽全页扫描再加 5 秒限频 + scrollWidth 变化门。旧口径 wideVp 恒真时
        // 每次 DOM 变化 debounce 300ms 就全页扫描，滚动不跟手的元凶。
        `window.__onedmObsRun=function(){window.__onedmObsTimer=null;` +
        `if(__onedmScrolling()){window.__onedmObsTimer=setTimeout(window.__onedmObsRun,700);return;}` +
        `run();if(window.__onedmDesktop){return;}try{var iw2=window.innerWidth||0;var de2=document.documentElement;var sw2=de2?de2.scrollWidth:0;var w2=iw2>0&&sw2>iw2*1.02;if(!w2&&document.body){w2=document.body.scrollWidth>iw2*1.02;}var scrW2=(window.visualViewport&&window.visualViewport.width)||iw2;if(!w2&&scrW2>0){w2=iw2>scrW2*1.1;}` +
        `var n2=Date.now();var lastClamp=window.__onedmClampLastAt||0;var lastSw=window.__onedmClampLastSw||0;` +
        `if(w2&&(n2-lastClamp>5000||Math.abs(sw2-lastSw)>iw2*0.1)){window.__onedmClampLastAt=n2;window.__onedmClampLastSw=sw2;fixPageWidth();clampOverflow();}}catch(e){}};` +
        `var obs=new MutationObserver(function(){if(window.__onedmObsTimer){return;}window.__onedmObsTimer=setTimeout(window.__onedmObsRun,1000);});` +
        `try{if(document.documentElement){obs.observe(document.documentElement,{childList:true,subtree:true});}}catch(e){}` +
        `window.__onedmObserver=obs;` +
        `}` +
        // r840：黑块=.watchpageAd 空广告位（h=154 不塌陷），注入 CSS 塌陷。
        // r847：探针已清理（用户真机确认正常），只留生效修复。
        // r841：控件区闪一下就被自动隐藏淡掉（用户真机确认），强制顶部/底部
        // 控件不透明且无淡出过渡，分辨率胶囊补半透明黑底白字；黑块广告位
        // class 随机化，改按结构塌陷（mobileContainer 内 videoShow 之前的高容器）。
        `try{var __adSt=document.getElementById('onedm-ad-collapse');if(!__adSt){__adSt=document.createElement('style');__adSt.id='onedm-ad-collapse';(document.head||document.documentElement).appendChild(__adSt);}var __adCss='.watchpageAd{display:none !important;}.mgp_top-controls,.mgp_bottom-controls{opacity:1 !important;visibility:visible !important;transition:none !important;}.mgp_quality-btn-pill{background:rgba(0,0,0,0.55) !important;color:#fff !important;}.mgp_top-controls{z-index:9999 !important;}.playerWrapper{margin-top:84px !important;}.mgp_btn-quality,.mgp_btn-settings{opacity:1 !important;visibility:visible !important;z-index:9999 !important;}';if(__adSt.textContent!==__adCss){__adSt.textContent=__adCss;}}catch(e){}` +
        `function __onedmCollapseAd(){try{var mc=document.getElementById('mobileContainer');var vs=document.getElementById('videoShow');if(!mc||!vs){return;}var kids=mc.children;for(var i=0;i<kids.length;i++){var k=kids[i];if(k===vs){break;}var r=k.getBoundingClientRect();if(r.height>=100&&r.width>=280&&!k.querySelector('video')&&k.style.display!=='none'){k.style.display='none';}}}catch(e){}}` +
        `setTimeout(__onedmCollapseAd,1200);setTimeout(__onedmCollapseAd,3500);` +
        `})();`;
      this.webController.runJavaScript(script).catch(() => {
        // 忽略
      });
    } catch (e) {
      // 忽略
    }
  }

  /** JS 亮度上报：网页实际背景偏暗时 isDark=true，并带回顶栏实测背景色（hex）给顶部实底护盾。JS 桥回调可能不在 UI 线程，用 setTimeout 推到主线程再改 @State。 */
  private onPageThemeDetected(isDark: boolean, bgCss: string): void {
    setTimeout(() => {
      if (bgCss && bgCss !== this.topShieldColor) {
        this.topShieldColor = bgCss;
      }
      this.isPageDark = isDark;
      // 状态栏图标按当前模式取色（沉浸→跟网页深浅；安全区→跟应用主题）
      this.syncStatusBarIcons();
    }, 0);
  }

  /** 向当前页面注入嗅探脚本（每次页面加载完都注一次，跳转后 JS 环境会重置） */
  private injectSniffScript(): void {
    const settings: SettingsStore = SettingsStore.getInstance();
    if (!settings.sniffEnabled) {
      return;
    }
    try {
      // r716②：把正文过筛开关注入脚本常量（脚本本身有 __onedmHooked 幂等守卫，重复注入安全）
      // r637：深度扫描正则取自规则库（热更新后新页面即用新规则），JSON 编码注入防引号破串
      const script: string = SNIFF_SCRIPT.replace('__BODY_MINE__', settings.sniffBodyMine ? 'true' : 'false')
        .split('__BODY_SCAN_REGEX__').join(JSON.stringify(SniffRuleManager.getInstance().bodyScanRegex))
        .replace('__MSE_HINT__', settings.sniffMseHint ? 'true' : 'false')
        .replace('__WORKER_HINT__', settings.sniffMseHint ? 'true' : 'false');
      this.webController.runJavaScript(script).catch((e: Error) => {
        logWarn(`注入嗅探脚本失败: ${e.message}`);
      });
    } catch (e) {
      logWarn(`注入嗅探脚本失败: ${(e as Error).message}`);
    }
  }

  /**
   * r252：从 DOM 直接读 <video> 的源地址。
   * 播放器（Fluid Player）用 JS 动态设置 video.src，网络嗅探抓不到它——
   * hotntubes 主视频页的完整 MP4 直链就藏在 <video src> 里（服务端渲染、带有效签名），
   * 而嗅探只能抓到预览片和 HLS 清单。所以页面加载完延时再从 DOM 读一遍。
   * 每个 <video> 取 currentSrc/src，每个 <video> 里的 <source> 取 src；同源 iframe 也扫一遍。
   * 只收 http(s) 视频文件地址（.mp4 或含 /media/mp4/），去重后记进抓取列表。
   */
  private collectDomVideoSources(): void {
    if (!SettingsStore.getInstance().sniffEnabled) {
      return;
    }
    const js: string = `(function(){var out=[];` +
      `function scan(d){try{var vs=d.querySelectorAll('video');` +
      `for(var i=0;i<vs.length;i++){var v=vs[i];var s='';` +
      `try{s=v.currentSrc||v.src||'';}catch(e){}` +
      `if(s)out.push(s);` +
      `var ss=v.querySelectorAll('source');` +
      `for(var j=0;j<ss.length;j++){var s2='';` +
      `try{s2=ss[j].src||ss[j].getAttribute('src')||'';}catch(e){}` +
      `if(s2)out.push(s2);}}}catch(e){}}` +
      `scan(document);` +
      `try{var frs=document.querySelectorAll('iframe');` +
      `for(var k=0;k<frs.length;k++){try{var fd=frs[k].contentDocument;if(fd)scan(fd);}catch(e){}}}catch(e){}` +
      `return JSON.stringify(out);})()`;
    try {
      this.webController.runJavaScript(js).then((raw: string) => {
        // 与 probePageAfterLoad 同一套解包：ArkWeb 会把字符串结果再包一层引号并转义。
        let payload: string = (raw ?? '').trim();
        if (payload.startsWith('"')) {
          try {
            payload = JSON.parse(payload) as string;
          } catch (e) {
            payload = '';
          }
        }
        let urls: string[] = [];
        try {
          urls = JSON.parse(payload.length > 0 ? payload : '[]') as string[];
        } catch (e) {
          urls = [];
        }
        for (const rawUrl of urls) {
          const url: string = (rawUrl ?? '').trim();
          if (url.length === 0 || !url.startsWith('http')) {
            continue;
          }
          const lowerPath: string = url.toLowerCase().split('?')[0].split('#')[0];
          const isVideoFile: boolean = lowerPath.endsWith('.mp4') ||
            url.toLowerCase().includes('/media/mp4/');
          if (!isVideoFile) {
            continue;
          }
          if (this.domVideoSrcSeen.has(url)) {
            continue;
          }
          this.domVideoSrcSeen.add(url);
          if (!this.incognito) { logInfo(`DOM 视频源: ${redactUrlForLog(url)}`); }
          this.onMediaFound(url, 'video', '', '', '', true);
        }
      }).catch(() => {
        // DOM 读不到不影响浏览
      });
    } catch (e) {
      // 忽略
    }
  }

  /**
   * r252：页面加载完延时读 DOM 视频源（播放器 JS 要在 load 之后才把 src 设上去，
   * 立刻读是空的）。1.5 秒和 3.5 秒各读一次；页面已切走就跳过。
   */
  private scheduleDomVideoCollect(): void {
    if (!SettingsStore.getInstance().sniffEnabled) {
      return;
    }
    const urlAtSchedule: string = this.currentUrl;
    // r577：DOM 收集是注入脚本扫 <video>/iframe，滚动中推迟到停稳后（最多续等 3 次）
    const collectWhenSettled = (retries: number): void => {
      if (this.currentUrl !== urlAtSchedule) {
        return;
      }
      if (retries > 0 && Date.now() - this.lastScrollEventAt < 800) {
        setTimeout(() => collectWhenSettled(retries - 1), 1000);
        return;
      }
      this.collectDomVideoSources();
    };
    setTimeout(() => collectWhenSettled(3), 1500);
    setTimeout(() => collectWhenSettled(3), 3500);
  }

  /** 嗅探到视频地址：不再弹框，只记下来并轻提示一次（本页第一次发现时），
   * 视频进抓取列表，点“抓取本页”下载。
   * 注意：JS 桥回调不在 UI 线程，直接改 @State 会闪退，
   * 这里只记数据，用 setTimeout 推迟到主线程再执行。
   * headersJson 是页面请求该地址时用的原请求头，playlistText 是浏览器拉到的 m3u8 清单正文，
   * 下载时都带上（1DM 的做法）。 */
  /** r587：MSE 信号——页面用 MediaSource 播放且 JS 侧 6 秒内没嗅到明文清单。
   * 原生侧再核一遍候选池（有 m3u8/mpd 就不打扰），同页只提示一次；
   * 用户确认才打开抓取列表走会话嗅探/旁听链，不自动启动、不碰解密。 */
  private mseHintGen: number = -1;

  private onMseDetected(mime: string): void {
    if (this.mseHintGen === this.sniffGeneration) {
      return;
    }
    if (this.hasDownloadableVideoCandidate() || !this.effectiveCaptureEnabled()) { return; }
    this.mseHintGen = this.sniffGeneration;
    this.showMseHint(mime);
  }

  /** r587：无后缀直链候选（Content-Disposition / 大体积二进制 MIME）。
   * 去重与广告过滤沿用候选池口径；文件名优先响应头提取值。 */
  private onAttachmentFound(url: string, fileName: string, headersJson: string,
    contentType: string, size: number): void {
    if (url.length === 0 || !this.effectiveCaptureEnabled()) {
      return;
    }
    if (this.foundMediaLinks.some((l: GrabbedLink) => l.url === url)) {
      return;
    }
    const link: GrabbedLink = new GrabbedLink(url, headersJson, '', this.grabPageTitle(), contentType);
    if (fileName.length > 0) {
      link.fileName = fileName;
    }
    if (isKnownAdHost(link.url) || isAdMediaPath(link.url)) {
      return;
    }
    if (!this.incognito) { logInfo(`无后缀直链候选: ${link.fileName} ${contentType} ${size}B ${redactUrlForLog(url)}`); }
    this.foundMediaLinks = [...this.foundMediaLinks, link];
    this.trimFoundMediaLinks();
    if (!this.incognito) {
      CapturedLinksStore.getInstance().add(url, this.currentUrl, 'video', headersJson, '')
        .catch(() => {});
    }
    if (this.showGrabDialog) {
      this.addFoundMediaToGrabList(url, headersJson, '', contentType, false);
    }
  }

  /** r598 Phase6：Worker 线索——脚本 blob/data 只记日志；媒体 URL 走既有
   * onMediaFound 候选池（过滤/去重/广告拦截全复用），来源日志标注 worker，
   * 不打全 URL 签名。开关复用 sniffMseHint（注入侧 __WORKER_HINT__）。 */
  private onWorkerClue(url: string, kind: string): void {
    if (!this.effectiveCaptureEnabled()) {
      return;
    }
    if (url.length === 0) {
      logInfo(`Worker 线索: 脚本 ${kind}（无直链，靠消息线索）`);
      return;
    }
    const path: string = url.split('?')[0].toLowerCase();
    const isManifest: boolean = path.indexOf('.m3u8') >= 0 || path.indexOf('.mpd') >= 0;
    logInfo(`Worker 线索: ${hostOf(url)} ${isManifest ? '清单' : '直链'} (${kind})`);
    this.onMediaFound(url, path.indexOf('.m3u8') >= 0 ? 'm3u8' : 'video', '', '');
  }

  private onMediaFound(url: string, type: string, headersJson: string = '', playlistText: string = '', contentType: string = '', fromDom: boolean = false): void {
    // r537：注入脚本的 reportVideoSrc 用 type='domvideo' 报 <video> 元素源：
    // 对外仍按 video 记（捕获库/日志口径不变），只把 domVideo 来源标上——
    // 它是「页面播放器真正在用的源」，是定稿列表页降权与清单探测放行的判据
    const mediaType: string = type === 'domvideo' ? 'video' : type;
    const domSrc: boolean = fromDom || type === 'domvideo';
    // 日志别被嗅探刷满：同一地址只记一次，且每页最多 40 条（pornhub 一个首页就有几十上百条封面 mp4）。
    // 真正排查时看“抓取完成/页面探测”那几行就够，逐条只在需要时看前 40 条。
    if (mediaType === 'm3u8' || playlistText.length > 0 || /\.(m3u8|mp4|ts|m4s)(\?|#|$)/i.test(url)) {
      if (!this.sniffLogSeen.has(url) && this.sniffLogCount < 40) {
        this.sniffLogSeen.add(url);
        this.sniffLogCount++;
        if (!this.incognito) { logInfo(`嗅探到: ${redactUrlForLog(url)}${playlistText.length > 0 ? '（含清单正文）' : ''}`); }
        if (this.sniffLogCount === 40) {
          this.sniffSummaryLogged = true;
          logInfo('本页嗅探日志已记满 40 条，后续同类不再逐条记录（抓取结果里仍有）');
        }
      }
    }
    if (url.length === 0) {
      return;
    }
    // r561：入口即拦确定性噪声端点（埋点/统计/RPC/静态资源），别让它们
    // 写进已捕获库、刷日志、触发空拉清单和误弹"发现视频"。
    // 证据白名单优先：带清单正文、媒体 Content-Type、domVideo、媒体后缀
    // 的一律放行——签名地址即使路径撞上 /api/ 也不误杀。
    const hasStrongEvidence: boolean = playlistText.length > 0 ||
      domSrc || isMediaContentType(contentType) ||
      /\.(m3u8|mp4|ts|m4s|webm|mov|mpd)(\?|#|$)/i.test(url);
    if (!hasStrongEvidence && isCaptureNoiseUrl(url)) {
      this.noteCaptureNoise(url);
      return;
    }
    // 本站关了捕获（按站点设置），就不记嗅探结果
    if (!this.effectiveCaptureEnabled()) {
      return;
    }
    // 同一地址已在队列里等主线程：只补记新信息（后到的那次可能带上了请求头或清单正文）。
    // r469：队列里那条若是上一页代次的（还没冲刷就翻了页），不合并——它冲刷时
    // 会被整条丢弃，本条按新页上报重新入队
    const queued: PendingMedia | undefined =
      this.pendingMediaQueue.find((it: PendingMedia) => it.url === url && it.gen === this.sniffGeneration);
    if (queued) {
      if (domSrc) {
        queued.domVideo = true;
      }
      if (headersJson.length > 0 && queued.headers.length === 0) {
        queued.headers = headersJson;
      }
      if (playlistText.length > 0 && queued.playlist.length === 0) {
        queued.playlist = playlistText;
      }
      if (contentType.length > 0 && queued.contentType.length === 0) {
        queued.contentType = contentType;
      }
      return;
    }
    if (this.pendingMediaQueue.length >= 80 && !domSrc && playlistText.length === 0) { this.sniffSuppressedCount++; return; } // r941 队列封顶
    this.pendingMediaQueue.push({ url, type: mediaType, headers: headersJson, playlist: playlistText, contentType, domVideo: domSrc, gen: this.sniffGeneration });
    if (this.mediaDialogScheduled) {
      return;
    }
    this.mediaDialogScheduled = true;
    setTimeout(() => { this.flushPendingMedia(); }, 0);
  }

  /** r942：嗅探队列冲刷每 tick 至多 10 条、余下续排下一 tick——
   * 旧口径 setTimeout(0) 一次冲完至多 80+ 条（逐条捕获库 add、
   * 抓取列表合并、清单拉取），正落在页面加载/滚动期堵主线程 */
  private flushPendingMedia(): void {
      const queue: PendingMedia[] = this.pendingMediaQueue.splice(0, 10);
      // r577：本批新建链接先攒着，整批只给 foundMediaLinks 赋一次值——
      // 旧口径每条 spread 赋值触发整树重建，嗅探密集时滚动期抢主线程。
      const createdBatch: GrabbedLink[] = [];
      for (const item of queue) {
        // r469：入队后翻了页（代次已变）→ 上一页迟到的上报，整条丢弃，
        // 不写 foundMediaLinks、不记捕获库、不合并进正开着的抓取列表
        if (item.gen !== this.sniffGeneration) {
          continue;
        }
        const pendingUrl: string = item.url;
        const pendingType: string = item.type;
        const pendingHeaders: string = item.headers;
        const pendingPlaylist: string = item.playlist;
        const pendingContentType: string = item.contentType;
        const pendingDomVideo: boolean = item.domVideo;
        if (pendingUrl.length === 0) {
          continue;
        }
        // r249：这路原来没限流，一页几百条广告链接全记下来，把 Aria2/HLS 的行顶出缓冲。
        // 和上面“嗅探到:”共用同一套去重 + 40 条上限，同一地址一页只记一次，超出的只计数。
        // r577：只有真媒体（清单/媒体后缀/DOM 源）逐条记日志且截断 160 字符；
        // 广告/埋点候选只计数汇总，长 URL 逐条写盘不再抢滚动期主线程。
        const isRealMediaLog: boolean = pendingDomVideo || pendingPlaylist.length > 0 ||
          /\.(m3u8|mp4|ts|m4s)(\?|#|$)/i.test(pendingUrl);
        if (isRealMediaLog && !this.sniffLogSeen.has(pendingUrl) && this.sniffLogCount < 40) {
          this.sniffLogSeen.add(pendingUrl);
          this.sniffLogCount++;
          if (!this.incognito) { logInfo(`嗅探到视频: ${redactUrlForLog(pendingUrl)}`); }
        } else {
          this.sniffSuppressedCount++;
        }
        // 记进“已捕获链接”库（隐私模式不记），随时可以在已捕获页里下载
        if (!this.incognito) {
          CapturedLinksStore.getInstance().add(pendingUrl, this.currentUrl, pendingType,
            pendingHeaders, pendingPlaylist).catch(() => {
            // 忽略保存失败
          });
        }
        // 记下来：抓取列表打开时合并进去（静态抓取拿不到 XHR 加载的 m3u8）
        const existing: GrabbedLink | undefined =
          this.foundMediaLinks.find((link: GrabbedLink) => link.url === pendingUrl || isMirrorStreamUrl(link.url, pendingUrl)) ??
          createdBatch.find((link: GrabbedLink) => link.url === pendingUrl || isMirrorStreamUrl(link.url, pendingUrl));
        if (existing) {
          // 地址已在：只补记新信息；补了清单正文就把 isM3u8 立起来（无后缀地址靠正文才算 HLS）
          if (pendingDomVideo) {
            existing.domVideo = true;
          }
          if (pendingHeaders.length > 0 && existing.headersJson.length === 0) {
            existing.headersJson = pendingHeaders;
          }
          if (pendingPlaylist.length > 0 && existing.playlistText.length === 0) {
            existing.playlistText = pendingPlaylist;
            if (pendingPlaylist.trim().startsWith('#EXTM3U')) {
              existing.isM3u8 = true;
            }
          }
          // r86：补记 Content-Type，m3u8 的 MIME 也把 isM3u8 立起来
          if (pendingContentType.length > 0 && existing.contentType.length === 0) {
            existing.contentType = pendingContentType;
            if (isM3u8ContentType(pendingContentType)) {
              existing.isM3u8 = true;
            }
          }
        } else {
          // r710：URL 级广告（广告联盟域 / 正站 CDN 广告目录）在入库当帧就打标，
          // 且不用页面正片标题命名——传空标题让它走站点来源名兜底，
          // 杜绝“广告顶着正片标题、名字和内容对不上”。
          const adByUrl: boolean = isAdByUrl(pendingUrl);
          const created: GrabbedLink = new GrabbedLink(pendingUrl, pendingHeaders, pendingPlaylist,
            adByUrl ? '' : this.grabPageTitle(), pendingContentType);
          created.domVideo = pendingDomVideo;
          if (adByUrl) {
            created.adLike = true;
          }
          createdBatch.push(created);
          // 本页第一次发现视频：轻提示一次，不弹框挡住页面
          if (this.foundMediaLinks.length === 0 && createdBatch.length === 1) {
            promptAction.showToast({ message: '发现视频，可点“抓取本页”下载' });
          }
        }
        // r221：记下这批嗅探记录属于哪个页面（广告跳转页不记，回来时才认得出是原站）；
        // m3u8 没清单正文的，趁签名还新鲜在后台拉一次（原版 1DM 嗅探时就地拿正文的做法）。
        if (!BrowserLite.isAdHopUrl(this.currentUrl)) {
          this.sniffPageUrl = this.currentUrl;
        }
        const sniffedLink: GrabbedLink | undefined =
          this.foundMediaLinks.find((link: GrabbedLink) => link.url === pendingUrl) ??
          createdBatch.find((link: GrabbedLink) => link.url === pendingUrl);
        if (sniffedLink) {
          this.fetchPlaylistTextForLink(sniffedLink);
        }
        // 抓取列表正开着：直接把视频加进列表最前面
        if (this.showGrabDialog) {
          this.addFoundMediaToGrabList(pendingUrl, pendingHeaders, pendingPlaylist, pendingContentType, pendingDomVideo);
        }
      }
      if (createdBatch.length > 0) {
        this.foundMediaLinks = [...this.foundMediaLinks, ...createdBatch];
        this.trimFoundMediaLinks();
      }
      // 本批被限流略去的嗅探：只记一行汇总（每页一次），别逐条刷屏把下载相关的行顶出缓冲
      if (this.sniffSuppressedCount > 0 && !this.sniffSummaryLogged) {
        this.sniffSummaryLogged = true;
        logInfo(`本页嗅探到视频另有 ${this.sniffSuppressedCount} 条未逐条记录（重复或已满 40 条上限，抓取结果里仍有）`);
      }
      // r942：队列还有余量续排下一 tick；冲完才清调度标记
      if (this.pendingMediaQueue.length > 0) {
        setTimeout(() => { this.flushPendingMedia(); }, 0);
      } else {
        this.mediaDialogScheduled = false;
      }
  }

  /**
   * r221：m3u8 嗅到后立刻在后台拉一次清单正文（签名还新鲜的时候），存进 GrabbedLink.playlistText，
   * 别等到开抓取对话框再拉（那时签名常已过期、或原生客户端被 CDN 按指纹拦，时长算 0，
   * 主视频就被几十秒的广告/预览挤掉）。原版 1DM 就是嗅探时就地拿正文的做法。
   * 浏览器上下文优先（带页面会话/Cookie，不易被拦），不成再走原生 HttpClient；最多 3 条并发。
   * 调用方不用 await，后台跑；拉不到就不填，抓取时再试，不影响浏览。
   */
  private fetchPlaylistTextForLink(link: GrabbedLink): Promise<void> {
    if (!link.isM3u8 && link.url.indexOf('.m3u8') < 0) { return Promise.resolve(); }
    if (link.playlistText.length > 0) { return Promise.resolve(); }
    if (isKnownAdHost(link.url) || isAdMediaPath(link.url)) { return Promise.resolve(); }
    const existing: Promise<void> | undefined = this.playlistFetchInFlight.get(link.url);
    if (existing) { return existing; }
    let resolveTask: () => void = () => {};
    const promise: Promise<void> = new Promise<void>((resolve: () => void) => { resolveTask = resolve; });
    this.playlistFetchInFlight.set(link.url, promise);
    const task: PlaylistFetchTask = new PlaylistFetchTask();
    task.link = link; task.resolve = resolveTask;
    this.playlistFetchQueue.push(task);
    this.startPlaylistFetch();
    return promise;
  }
  private startPlaylistFetch(): void {
    while (this.playlistFetchRunning < 3 && this.playlistFetchQueue.length > 0) {
      const task: PlaylistFetchTask | undefined = this.playlistFetchQueue.shift();
      if (!task || !task.link) { continue; }
      this.playlistFetchRunning++;
      this.runPlaylistFetch(task).finally(() => {
        this.playlistFetchRunning--;
        if (task.link) { this.playlistFetchInFlight.delete(task.link.url); }
        if (task.resolve) { task.resolve(); }
        this.startPlaylistFetch();
      });
    }
  }
  private async runPlaylistFetch(task: PlaylistFetchTask): Promise<void> {
    const link: GrabbedLink | null = task.link;
    if (!link) { return; }
    const url: string = link.url;
    try {
      let cookies: string = '';
      try { cookies = webview.WebCookieManager.fetchCookieSync(url, this.incognito); } catch (e) {}
      const headers: Record<string, string> = HttpClient.downloadHeaders(this.currentUrl, cookies, link.headersJson, url);
      let text: string = '';
      try { if (WebViewFetcher.hasWebController()) { text = await WebViewFetcher.fetchText(url, headers); } } catch (e) { text = ''; }
      if (typeof text !== 'string' || text.trim().indexOf('#EXTM3U') !== 0) {
        try { text = await HttpClient.fetchText(url, headers); } catch (e) { text = ''; }
      }
      if (typeof text === 'string' && text.trim().indexOf('#EXTM3U') === 0) {
        link.playlistText = text; link.isM3u8 = true;
        const d: number = playlistDurationSeconds(text);
        if (d > 0) { link.durationSec = d; }
        if (!this.incognito) { logInfo(`嗅探时清单已取到: ${redactUrlForLog(url)}（${text.length} 字符）`); }
      }
    } catch (e) {}
  }
  private async refreshPlaylistDurations(): Promise<number> {
    const emptyItems: GrabItem[] = this.grabItems.filter((it: GrabItem) => (it.link.isM3u8 || it.link.url.indexOf('.m3u8') >= 0) && it.link.playlistText.length === 0);
    await Promise.all(emptyItems.map((it: GrabItem) => this.fetchPlaylistTextForLink(it.link)));
    return emptyItems.filter((it: GrabItem) => it.link.playlistText.length > 0).length;
  }

  /**
   * r588：诊断面板“展开诊断”时调用——对抓取列表里清单为空的 m3u8 候选补拉一次正文，
   * 尽量不靠播放器播放（等子清单）就算出时长。复用 fetchPlaylistTextForLink 的双通道与并发闸门。
   * 补拉是直接改 GrabItem.link（引用），完成后重建数组触发弹窗 @Watch 刷新诊断行。
   */
  private async refreshPlaylistsForDiagnostics(): Promise<void> {
    const hlsItems: GrabItem[] = this.grabItems.filter((it: GrabItem) =>
      it.link.isM3u8 || it.link.url.indexOf('.m3u8') >= 0);
    if (hlsItems.length === 0) {
      return;
    }
    // r589：分两种情况都覆盖——
    //  (1) 清单正文为空的：趁签名新鲜补拉一次（双通道，复用 fetchPlaylistTextForLink）；
    //  (2) 清单正文早就有、但 durationSec 还是 0 的（某些时机漏算）：直接重算。
    // 真机反馈“清单 77017 字符却显示时长:子清单无EXTINF”就是第 (2) 种。
    const emptyItems: GrabItem[] = hlsItems.filter((it: GrabItem) => it.link.playlistText.length === 0);
    if (emptyItems.length > 0) {
      logInfo(`诊断补拉清单: ${emptyItems.length} 条候选正文为空`);
      const fetched: number = await this.refreshPlaylistDurations();
      logInfo(`诊断补拉实际完成: ${fetched}/${emptyItems.length} 条`);
    }
    // 所有 m3u8 候选：正文非空就重算时长，修正漏算的 0 秒
    let recalculated: number = 0;
    for (const it of hlsItems) {
      if (it.link.playlistText.length > 0) {
        const d: number = playlistDurationSeconds(it.link.playlistText);
        if (d > 0 && it.link.durationSec !== d) {
          it.link.durationSec = d;
          recalculated++;
        }
      }
    }
    if (recalculated > 0 || emptyItems.length > 0) {
      // 重建数组让 @Prop @Watch(items) 触发，诊断行即时刷新
      this.grabItems = [...this.grabItems];
      logInfo(`诊断刷新完成: 重算时长 ${recalculated} 条，补拉 ${emptyItems.length} 条`);
    }
  }

  /** 抓取列表开着时嗅探到新视频：同一视频（同 key）只留最优的一条（新地址更优才替换），不同视频都列出来让用户挑 */
  private addFoundMediaToGrabList(url: string, headersJson: string = '', playlistText: string = '', contentType: string = '', domVideo: boolean = false): void {
    const existingItem: GrabItem | undefined =
      this.grabItems.find((it: GrabItem) => it.link.url === url || isMirrorStreamUrl(it.link.url, url));
    if (existingItem) {
      // 已在列表里：只补记新信息；补了清单正文就把 isM3u8 立起来（无后缀地址靠正文才算 HLS）
      if (domVideo) {
        existingItem.link.domVideo = true;
      }
      if (headersJson.length > 0 && existingItem.link.headersJson.length === 0) {
        existingItem.link.headersJson = headersJson;
      }
      if (playlistText.length > 0 && existingItem.link.playlistText.length === 0) {
        existingItem.link.playlistText = playlistText;
        if (playlistText.trim().startsWith('#EXTM3U')) {
          existingItem.link.isM3u8 = true;
        }
      }
      if (contentType.length > 0 && existingItem.link.contentType.length === 0) {
        existingItem.link.contentType = contentType;
        if (isM3u8ContentType(contentType)) {
          existingItem.link.isM3u8 = true;
        }
      }
      return;
    }
    // r561：展示层再过一道噪声过滤——这条路径也会被静态抓取/补抓调用，
    // 不只走 onMediaFound。证据白名单：带清单正文/媒体类型/domVideo/媒体
    // 后缀的一律放行，签名地址路径撞上埋点关键词也不误杀。
    const showEvidence: boolean = playlistText.length > 0 || domVideo ||
      isMediaContentType(contentType) ||
      /\.(m3u8|mp4|ts|m4s|webm|mov|mpd)(\?|#|$)/i.test(url);
    if (!showEvidence && isCaptureNoiseUrl(url)) {
      this.noteCaptureNoise(url);
      return;
    }
    const link: GrabbedLink = new GrabbedLink(url, headersJson, playlistText, this.grabPageTitle(), contentType);
    link.domVideo = domVideo;
    // r221：已知广告域的视频不进抓取列表（域名级判定，见 AD_MEDIA_HOSTS）
    // r537：广告路径同理（正站 CDN 上的广告目录，域名表拦不住）
    if (isKnownAdHost(link.url) || isAdMediaPath(link.url)) {
      return;
    }
    // HLS 初始化分片不是视频，不要进列表
    if (isHlsInitSegment(link)) {
      return;
    }
    // 新来的视频分更低就不要（短片、变体不往里加）；同分要放行：广告 m3u8 和主视频 m3u8
    // 都只有 isM3u8 的 500 分时，同分拒收会把后到的主视频挡在外面（r221 修 hotntubes）。
    // 同视频（同 key）的新地址更要放行：播放器会换新签名的地址，不放行就一直留着旧的过期地址，下载就 404。
    // r253：同 key 但格式不同（HLS 清单 vs MP4 直链）不算同一条，各留各的。
    if (isVideoLink(link)) {
      const best: GrabItem | undefined = this.grabItems.find((item: GrabItem) => isVideoLink(item.link));
      const sameVideo: boolean = !!best && grabVideoKey(link.url) === grabVideoKey(best.link.url) &&
        link.isM3u8 === best.link.isM3u8;
      if (best && !sameVideo && grabVideoScore(link) < grabVideoScore(best.link)) {
        return;
      }
    }
    const key: string = grabVideoKey(url);
    const idx: number = this.grabItems.findIndex((item: GrabItem) =>
      isVideoLink(item.link) && item.link.isM3u8 === link.isM3u8 && grabVideoKey(item.link.url) === key);
    if (idx >= 0) {
      const cur: GrabItem | undefined = this.grabItems[idx];
      if (!cur) {
        return;
      }
      // r465：同 key 且双方都是 HLS 时改按 r464 主选规则保优（真实时长→画质→
      // 评分），不再按旧评分——旧评分里主清单吃 3600 秒兜底时长，弹窗打开
      // 期间后嗅到的高画质变体会压不过主清单、★ 落错档（r464 记账留的尾巴）。
      // 同分仍替换（新地址签名更新鲜），与非 HLS 分支的原口径一致；非 HLS
      // 比较逐字保持旧评分。
      if (link.isM3u8 && cur.link.isM3u8) {
        if (hlsPrimaryCompare(link, cur.link) < 0) {
          return;
        }
      } else if (grabVideoScore(link) < grabVideoScore(cur.link)) {
        return;
      }
      // 新地址分一样或更高都替换（同分时新地址更新鲜，旧的签名可能已过期）：保留原来的勾选状态
      const replacement: GrabItem = new GrabItem(link, cur.selected);
      replacement.meta = cur.meta;
      this.grabItems.splice(idx, 1, replacement);
      return;
    }
    // 列表里已有视频时，非视频媒体（音频/图片）也不再往里加
    if (!isVideoLink(link) && !isImageLink(link.url, link.contentType) && this.grabItems.some((it: GrabItem) => isVideoLink(it.link))) {
      return;
    }
    // r221：放宽“只留最长”——新视频不再替换已有视频，直接加进列表最前面；
    // 已有视频时新视频默认不勾，只勾最先那条（原版 1DM 是列表任选）。
    const hasVideo: boolean = this.grabItems.some((it: GrabItem) => isVideoLink(it.link));
    const item: GrabItem = new GrabItem(link, false);
    this.grabItems = [item, ...this.grabItems];
    this.probeGrabItem(item.link.url);
  }

  /** 抓取当前页面可下载链接，弹出勾选列表（默认只勾视频，找不到视频时全勾） */
  /**
   * 点放大镜：立刻把窗口打开（先填已嗅探到的媒体），静态抓取放到后台跑。
   * 之前是先 await Grabber.grab() 再开窗，页面稍慢/被拦就要等几秒，
   * 点下去像没反应。现在点了就有反馈，抓取结果回来再补进去。
   */
  private startGrab(): void {
    // r560 诊断：每次点击必打一行。日志里没有这行 = 点击没到达处理函数
    // （覆盖层/底栏命中问题）；有这行但没弹窗 = 看紧随其后的分支日志。
    logInfo(`抓取按钮点击: host=${BrowserLite.hostOf(this.currentUrl)} ` +
      `候选=${this.foundMediaLinks.length} 列表=${this.grabItems.length} ` +
      `loading=${this.grabLoading} dialog=${this.showGrabDialog}`);
    if (!this.grabLoading && this.startShareGrab()) { return; }
    if (this.grabLoading) {
      const ageMs: number = Date.now() - this.grabStartedAt;
      if (ageMs <= 20000) {
        // 抓取还在跑：弹窗若真开着，遮罩会挡住底栏、点击根本到不了这里；
        // 能点到就说明弹窗已被关掉或状态与真实显隐脱节。重新打开同一轮
        // 弹窗（异步结果仍会经 @Prop 填进来），不再静默吞掉这次点击。
        logInfo(`抓取按钮: 本轮抓取进行中（${ageMs}ms），重新打开抓取弹窗`);
        this.closeGrabDialog();
        if (this.openGrabDialog()) {
          promptAction.showToast({ message: '正在抓取本页链接…' });
        }
        return;
      }
      // 超过正常上限（静态抓取 8 秒 + 清单探测 4 秒）仍未结束：判定
      // loading 卡死，作废旧一轮并重开；旧异步迟到结果按代次丢弃。
      logWarn(`抓取按钮: loading 已卡 ${ageMs}ms，作废旧一轮并重新抓取`);
      this.grabGeneration++;
      this.grabLoading = false;
      this.closeGrabDialog();
    } else if (this.showGrabDialog) {
      // 同理：弹窗真开着时点击到不了底栏；状态说开着却能点到，说明
      // 显隐状态已脱节，先清掉旧控制器再走正常打开。
      logWarn('抓取按钮: 弹窗状态为打开但点击已到达底栏，判定状态脱节并重开');
      this.closeGrabDialog();
    }
    const generation: number = ++this.grabGeneration;
    const src: GrabSourceSnapshot = new GrabSourceSnapshot();
    src.tabId = this.currentTabId; src.url = this.currentUrl; src.sniffGeneration = this.sniffGeneration; src.grabGeneration = generation;
    this.grabSource = src;
    this.grabStartedAt = Date.now();
    this.grabLoading = true;
    this.grabHint = '正在抓取本页链接…';
    try {
    // 先用已嗅探到的媒体把列表填上（视频站的 m3u8 只能靠嗅探拿到）；
    // r221：不再只留得分最高的一条——非广告视频都列出来让用户挑（原版 1DM 是列表任选），
    // 只默认勾排第一的（得分最高、最可能是主视频）；其余不勾，等抓取结果回来再定。
    const sniffed: GrabbedLink[] = this.foundMediaLinks.filter((l: GrabbedLink) => !isHlsInitSegment(l));
    // r710：快速填充是点抓取瞬间先填列表、后台判定还没跑——这里按 URL 特征
    // 先给广告打标（域名/路径，纯地址不依赖页面时长），别让广告 master 靠评分
    // 抢到首位被默认勾选、戴上 ★ 主视频。
    for (const l of sniffed) {
      if (!l.adLike && isAdByUrl(l.url)) {
        l.adLike = true;
      }
    }
    const sniffedVideos: GrabbedLink[] = sniffed.filter((l: GrabbedLink) => isVideoLink(l));
    // r710：有正片时把广告踢出“默认勾选主候选”的排序池（列表里仍保留、不勾），
    // 全是广告时退回原样让用户自己选，别把唯一广告又顶成主视频。
    const sniffedReal: GrabbedLink[] = sniffedVideos.filter((l: GrabbedLink) => !l.adLike);
    const sniffedOrdered: GrabbedLink[] = sniffedVideos.length > 0
      // 先倒序再按分排：同分时取最新的地址（播放器刚换的新签名），旧的签名可能已过期（404）
      // r712：最终主排序改用 grabPrimaryCompare（HLS 按时长→画质），不再用
      // grabVideoScore——后者给无时长 master 兜底 3600 秒，会把 144P/无时长的
      // 主清单顶成 ★，压过真实 323 秒的 1080p 正片变体。
      ? (sniffedReal.length > 0 ? sniffedReal : sniffedVideos).slice().reverse()
        .sort((a: GrabbedLink, b: GrabbedLink) => grabPrimaryCompare(b, a))
      : sniffed;
    // r464：同一视频的 HLS 候选在组内按主选规则（真实时长→画质→评分）重排、组外不动：
    // grabVideoScore 给主清单记了 3600 秒兜底时长，它恒排在自家变体前面，
    // ★ 就标在了主清单上；重排后最高画质变体回到组首（列表首位即 ★）。
    {
      const groupPos: Map<string, number[]> = new Map<string, number[]>();
      sniffedOrdered.forEach((l: GrabbedLink, i: number) => {
        if (l.isM3u8 && isVideoLink(l)) {
          const k: string = grabVideoKey(l.url);
          const arr: number[] | undefined = groupPos.get(k);
          if (arr) {
            arr.push(i);
          } else {
            groupPos.set(k, [i]);
          }
        }
      });
      groupPos.forEach((positions: number[]) => {
        if (positions.length < 2) {
          return;
        }
        const group: GrabbedLink[] = positions.map((i: number) => sniffedOrdered[i]);
        group.sort((a: GrabbedLink, b: GrabbedLink) => hlsPrimaryCompare(b, a));
        positions.forEach((pos: number, j: number) => {
          sniffedOrdered[pos] = group[j];
        });
      });
    }
    // r710：默认勾选只给排在首位的非广告视频；全广告时不默认勾任何一条。
    const primaryPick: number = sniffedOrdered.findIndex((l: GrabbedLink) => !l.adLike);
    this.grabItems = sniffedOrdered.map((link: GrabbedLink, i: number) => {
      const selected: boolean = false;
      const item: GrabItem = new GrabItem(link, selected);
      if (link.isM3u8) {
        item.meta = '';
      }
      return item;
    });
    if (!this.openGrabDialog()) {
      // 弹窗没打开就不要启动后台抓取，更不能把 loading 留在 true：
      // 那正是此前后续点击全部被静默吞掉的卡死形态。
      if (generation === this.grabGeneration) {
        this.grabLoading = false;
      }
      return;
    }
    this.grabCurrentPage(generation);
    } catch (e) {
      logWarn(`抓取按钮: 打开抓取弹窗前失败: ${(e as Error).message}`);
      if (generation === this.grabGeneration) {
        this.grabLoading = false;
        this.closeGrabDialog();
      }
      promptAction.showToast({ message: '打开抓取窗口失败，请再点一次' });
    }
  }

  /** 抓取结果弹窗控制器（CustomDialog + systemMaterial：内容区的自绘层拿不到沉浸光感材质） */
  private grabController: CustomDialogController | null = null;

  private openGrabDialog(): boolean {
    let controller: CustomDialogController | null = null;
    try {
    controller = new CustomDialogController({
      // 弹窗只接“数据快照 + 回调”，勾选状态在弹窗内部维护（r14 崩溃教训：不要把页面 @Builder 传进去）
      builder: GrabListDialog({
        items: this.grabItems,
        pageTitle: this.currentPageTitle(),
        hint: this.grabHint,
        loading: this.grabLoading,
        // r588：展开诊断时补拉空清单，尽量不靠播放就算出时长
        onRefreshPlaylists: () => {
          this.refreshPlaylistsForDiagnostics();
        },
        onDownload: (links: GrabbedLink[]) => {
          this.closeGrabDialog();
          this.addGrabUrlsToQueue(links);
          // r372 开关普查：“抓取链接后关闭标签页”此前无人消费。下载已派发，
          // 这里关掉当前标签（closeTab 自带 5 秒撤销条；只剩一个标签时它自己不关）
          if (SettingsStore.getInstance().closeTabAfterCapture) {
            const idx: number = this.tabs.findIndex((t: TabInfo) => t.id === this.currentTabId);
            if (idx >= 0) {
              this.closeTab(idx);
            }
          }
          // r467：用户定版——点下载只关弹窗、留在当前浏览器页，不再跳首页；
          // r395 的点击即跳与 r466 的 popToRoot 跳转均已作废，整套跳转删除。
        },
        // r181 M-09：预览视频（关抓取弹窗、开预览层，直接播不下载）
        previewEnabled: SettingsStore.getInstance().previewVideo,
        onPreview: (link: GrabbedLink) => {
          this.closeGrabDialog();
          this.openVideoPreview(link.url);
        },
        onDismiss: () => {
          // 只认当前控制器：旧弹窗迟到的 aboutToDisappear 不得把新弹窗
          // 的状态清掉（重开恢复路径会先关旧、再开新）。
          if (this.grabController === controller) {
            this.grabController = null;
            this.showGrabDialog = false;
          }
        }
      }),
      alignment: DialogAlignment.Center,
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true, // r778：点空白/侧滑/返回关闭
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.35)',
      // 材质挂在 Controller 上：这是“弹窗类组件”的官方接入方式（内容区设 systemMaterial 不生效）
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.grabController = controller;
    controller.open();
    // open() 成功返回后才记为打开：此前先置 true，创建/打开抛错会留下
    // 「状态开着、实际没弹窗」的脱节，后续点击又被 loading 吞掉。
    this.showGrabDialog = true;
    logInfo(`抓取弹窗已打开: 列表=${this.grabItems.length} loading=${this.grabLoading}`);
    // 弹窗打开会让页面失焦、播放器自己暂停；主视频一停就不再拉清单，正片地址嗅不到，
    // 抓到的只剩自动播的广告。等弹窗打开、暂停发生后再把视频恢复播放。
    setTimeout(() => {
      try {
        this.webController.runJavaScript(
          `(function(){document.querySelectorAll('video').forEach(function(v){` +
          `if(v.paused){v.play().catch(function(){});}});})()`).catch(() => {
          // 忽略
        });
      } catch (e) {
        // 忽略
      }
    }, 500);
    return true;
    } catch (e) {
      logWarn(`抓取弹窗打开失败: ${(e as Error).message}`);
      if (this.grabController === controller) {
        this.grabController = null;
      }
      this.showGrabDialog = false;
      promptAction.showToast({ message: '打开抓取窗口失败，请再点一次' });
      return false;
    }
  }

  private closeGrabDialog(): void {
    const controller: CustomDialogController | null = this.grabController;
    this.grabController = null;
    this.showGrabDialog = false;
    if (controller) {
      try {
        controller.close();
      } catch (e) {
        logWarn(`关闭抓取弹窗失败: ${(e as Error).message}`);
      }
    }
  }

  /** 把选中的链接加进下载队列（链接对象直接从弹窗传进来，带请求头/清单正文/文件名，不再按 URL 回查 grabItems） */
  private addGrabUrlsToQueue(selectedLinks: GrabbedLink[]): void {
    // r560：入队前过滤网页/非媒体候选并按 URL 去重（见
    // GrabQueueSanitizer）。只影响真正建任务的集合，不改弹窗勾选语义；
    // 已存在的失败任务不自动删除。
    const sanitized: GrabQueueSanitizeResult = sanitizeGrabQueueLinks(
      selectedLinks, this.currentUrl, SettingsStore.getInstance().sniffExtraTypes);
    const links: GrabbedLink[] = sanitized.links;
    if (sanitized.filtered > 0 || sanitized.deduped > 0) {
      logInfo(`抓取入队过滤: 原 ${selectedLinks.length} 条，过滤网页/非媒体 ` +
        `${sanitized.filtered} 条，同址去重 ${sanitized.deduped} 条，入队 ${links.length} 条`);
    }
    const title: string = this.grabPageTitle();
    // r464：派发前把 HLS 命名再定一次稿：队列内的 HLS 按主选规则（真实时长→画质→评分）
    // 定主，★ 用纯标题、其余档用“标题-画质”；静态抓取定稿已跑过时这里算出来一致、不变样，
    // 没等定稿就点下载（嗅探列表阶段）时靠这里兜住。
    const prefix: string = titleAsPrefix(title);
    // r710：广告条目不能被当 ★ 主档、也不能套页面正片标题——派发前再按 URL 特征兜一道。
    for (const link of links) {
      if (link.adLike || isAdByUrl(link.url)) {
        link.adLike = true;
      }
    }
    let primaryHls: GrabbedLink | null = null;
    for (const link of links) {
      if (!link.isM3u8 || !isVideoLink(link) || link.adLike) {
        continue;
      }
      const curPrimary: GrabbedLink | null = primaryHls;
      if (curPrimary === null || hlsPrimaryCompare(link, curPrimary) > 0) {
        primaryHls = link;
      }
    }
    for (const link of links) {
      // r710：广告用站点来源名（空标题），不套页面正片标题
      const nameTitle: string = link.adLike ? '' : title;
      const namePrefix: string = link.adLike ? '' : prefix;
      if (link.isM3u8 && (isHashLikeName(link.fileName) || isGenericMediaName(link.fileName) ||
        isHlsTechName(link.fileName) || isStubMediaName(link.fileName) ||
        (namePrefix.length > 0 && link.fileName.startsWith(namePrefix)))) {
        const titled: string = hlsTitleFileName(link.url, nameTitle, link.playlistText, link === primaryHls, primaryQualityOf(link));
        if (titled.length > 0) {
          link.fileName = titled;
          continue;
        }
      }
      // 兜底：还是哈希名/通用名就换成“标题/站点_清晰度_短码”（下载列表里也才会是人话）
      if (isHashLikeName(link.fileName) || isGenericMediaName(link.fileName)) {
        link.fileName = fallbackMediaName(link.url, link.isM3u8, nameTitle);
      } else if (isStubMediaName(link.fileName) && namePrefix.length > 0) {
        // r537：残名兜底（"v.ts" 类）——有标题才换标题名，没标题保留原名
        link.fileName = fallbackMediaName(link.url, link.isM3u8, nameTitle);
      }
    }
    if (links.length === 0) {
      promptAction.showToast({ message: '没有选中任何链接' });
      return;
    }
    // r192 M-53：字幕自动随片下载——选中的是视频时，把同页嗅到的字幕文件（.vtt/.srt/.ass）也一起加进队列，
    // 文件名跟视频走（同名不同后缀，播放器才能自动认出来）；字幕不进抓取列表，只从嗅探库 foundMediaLinks 里取。
    if (SettingsStore.getInstance().autoDownloadSubtitles) {
      const videoLinks: GrabbedLink[] = links.filter((l: GrabbedLink) => isVideoLink(l));
      if (videoLinks.length > 0) {
        const firstVideo: GrabbedLink = videoLinks[0];
        const dot: number = firstVideo.fileName.lastIndexOf('.');
        const baseName: string = dot > 0 ? firstVideo.fileName.substring(0, dot) : firstVideo.fileName;
        const selectedUrls: Set<string> = new Set(links.map((l: GrabbedLink) => l.url));
        for (const sub of this.foundMediaLinks) {
          if (!isSubtitleLink(sub) || selectedUrls.has(sub.url)) {
            continue;
          }
          // r524：故事板型 VTT 不是对白字幕，自动随片不建任务（只拦自动路径；
          // 抓取弹窗里用户手动勾选的候选不经此处、照旧不拦）。
          const storyboardName: string = storyboardVttName(sub.url);
          if (storyboardName.length > 0) {
            logInfo(`字幕随片下载：跳过预览故事板（非对白字幕）：${storyboardName}`);
            continue;
          }
          const ext: string = subtitleExtOf(sub.url);
          if (ext.length === 0) {
            continue;
          }
          const subLink: GrabbedLink = new GrabbedLink(sub.url, sub.headersJson, '', title, sub.contentType);
          subLink.fileName = `${baseName}${ext}`;
          links.push(subLink);
          logInfo(`字幕随片下载: ${subLink.fileName}`);
        }
      }
    }
    Grabber.getInstance().addAllToQueue(links, this.currentUrl, getContext(this) as common.UIAbilityContext).then((n: number) => {
      promptAction.showToast({ message: `已加入下载队列：${n} 个` });
    }).catch((e: Error) => {
      promptAction.showToast({ message: `加入下载队列失败: ${e.message}` });
    });
  }

  /**
   * 同步状态栏图标颜色。
   * 华为 UX 规范 2.2.6：状态栏文字/图标必须与所在区域背景色对比清晰。
   * 顶部是 AppGallery 风格的自适应色（占位条 = 网页顶部实测色 topShieldColor），
   * 状态栏区域就是网页顶色 → 按网页深色检测结果取黑/白；
   * 还没上报网页顶色时占位条是应用底色（topShieldColor 的初始值），按应用主题取黑/白。
   */
  private syncStatusBarIcons(): void {
    const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    if (this.topShieldColor === Theme.background()) {
      Immersive.syncStatusBarIconColor(ctx);
    } else {
      Immersive.syncStatusBarIconColorForWebPage(ctx, this.isPageDark);
    }
  }

  /** r372 开关普查：“嗅探时同时记页面标题”此前无人消费——抓取链接一直无条件
   * 带页面标题。关着时返回空串，抓到的链接命名退回“站点_清晰度_时间”兜底
   * （GrabbedLink / fallbackMediaName 的既有行为），开着与之前一致 */
  private grabPageTitle(): string {
    return SettingsStore.getInstance().capturePageTitle ? this.currentPageTitle() : '';
  }

  /** 当前标签页标题（用作媒体文件名前缀）；没有就返回空串 */
  private currentPageTitle(): string {
    const idx: number = this.tabs.findIndex((tb: TabInfo) => tb.id === this.currentTabId);
    if (idx < 0) {
      return '';
    }
    const title: string = this.tabs[idx].title;
    return title === undefined || title === null ? '' : title;
  }

  private async grabCurrentPage(generation: number): Promise<void> {
    const url: string = this.currentUrl;
    if (!this.grabSourceStillCurrent(generation)) { return; }
    try {
      // 抓取设上限：页面慢/被拦时不至于让用户盯着空窗口干等
      const timeout: Promise<GrabbedLink[]> = new Promise<GrabbedLink[]>((resolve: (v: GrabbedLink[]) => void) => {
        setTimeout(() => {
          resolve([]);
        }, 8000);
      });
      const grabbed: GrabbedLink[] = await Promise.race([
        Grabber.getInstance().grab(url, 1, this.grabPageTitle()).catch((): GrabbedLink[] => []),
        timeout
      ]);
      if (!this.grabSourceStillCurrent(generation)) { return; }
      const links: GrabbedLink[] = grabbed;
      // 把嗅探到的视频（静态抓取拿不到的 m3u8）合并进来，按地址去重
      for (const found of this.foundMediaLinks) {
        if (!links.some((link: GrabbedLink) => link.url === found.url)) {
          links.push(found);
        }
      }
      // 没清单正文的 m3u8 先把清单拉回来再比时长：<video> 标签 / 静态抓取拿到的地址
      // 没有 playlistText，时长算 0，几秒的预览（有正文、有时长）会把 2 小时正片挤掉。
      // 并行拉，4 秒封顶；拉不到（403/超时）就保持空正文，不堵住抓取。
      // 无后缀的候选也拉：静态抓取/嗅探拿到的无后缀流地址，isM3u8 是 false，不拉正文就没时长、会被预览挤掉。
      // 已知二进制后缀（.mp4/.jpg/.css/.js…）不拉，避免把大文件当文本下回来。
      // r537：清单探测收紧——非 .m3u8 候选必须带 HLS 特征才许进探测：
      // 被页面 <video> 元素实际引用（domVideo），或地址里带 m3u8 字样。
      // 以前任何无后缀地址都探（r81 本意是救无后缀流地址），结果广告配置
      // 接口（_xa/ads_batch 这类）也被当清单候选白拉一遍、还落一行
      // 「清单改走浏览器上下文」；静态抓取来的无特征地址从此不探。
      // 广告路径候选同样不探（与广告域同口径）。
      const needPlaylist: GrabbedLink[] = links.filter((l: GrabbedLink) => l.playlistText.length === 0 &&
        !isKnownAdHost(l.url) && !isAdMediaPath(l.url) &&
        (l.isM3u8 || ((l.domVideo || l.url.toLowerCase().includes('m3u8')) &&
          !/\.(mp4|webm|mov|mkv|avi|m4v|jpg|jpeg|png|gif|webp|css|js)(\?|#|$)/i.test(l.url))));
      if (needPlaylist.length > 0) {
        try {
          const fetchAll: Promise<void> = Promise.all(needPlaylist.map(async (l: GrabbedLink): Promise<void> => {
            try {
              // 每条链接按自己的 CDN 域取 Cookie，再和页面主域的合并（认身份的常在主域）
              let cookies = '';
              try {
                cookies = webview.WebCookieManager.fetchCookieSync(l.url, this.incognito);
              } catch (e) {
                // 忽略
              }
              // 带上嗅探到的原请求头（页面请求这地址时用的头）：清单可能要特定头才给，空头去拉会 403
              const headers: Record<string, string> = HttpClient.downloadHeaders(url, cookies, l.headersJson, l.url);
              let text: string = '';
              // r539：清单 host 命中全局标记时跳过原生首拉（必 403、白等
              // 一轮），直接走浏览器上下文；无浏览器页时保持空正文，
              // 与旧「原生失败且无浏览器页」同结果，不堵抓取。
              const hostMarked: boolean = BrowserGateHosts.isUrlMarked(l.url);
              if (!hostMarked) {
                try {
                  text = await HttpClient.fetchText(l.url, headers);
                } catch (e) {
                  // 原生 http 被 CDN 按指纹/风控 403（surrit 这类）：改走浏览器上下文再拉一次
                  if (WebViewFetcher.hasWebController()) {
                    try {
                      text = await WebViewFetcher.fetchText(l.url, headers);
                      if (!this.incognito) { logInfo(`清单改走浏览器上下文: ${redactUrlForLog(l.url)}`); }
                    } catch (e2) {
                      text = '';
                    }
                  }
                }
              } else if (WebViewFetcher.hasWebController()) {
                try {
                  text = await WebViewFetcher.fetchText(l.url, headers);
                  if (!this.incognito) { logInfo(`清单命中 host 标记，浏览器上下文直拉: ${redactUrlForLog(l.url)}`); }
                } catch (e2) {
                  text = '';
                }
              }
              if (typeof text === 'string' && text.trim().indexOf('#EXTM3U') === 0) {
                l.playlistText = text;
                l.isM3u8 = true;
                if (!this.incognito) { logInfo(`清单已取到: ${redactUrlForLog(l.url)}（${text.length} 字符）`); }
              }
            } catch (e) {
              // 拉不到就不填，不影响其他候选
            }
          })).then((): void => {
          });
          await Promise.race([
            fetchAll,
            new Promise<void>((resolve: () => void) => {
              setTimeout(() => {
                resolve();
              }, 4000);
            })
          ]);
        } catch (e) {
          // 忽略，继续用已有的正文比
        }
      }
      if (!this.grabSourceStillCurrent(generation)) { return; }
      // 用当前标题重新算名：嗅探到的链接文件名是嗅探时算的，那时标题可能还是加载占位
      // （"Wait a moment, loading..."），现在页面已加载、标题是对的，按 URL 原名重新判一次：
      // 是通用/哈希名就用当前标题兜底，真名不动；fMP4（清单里有 #EXT-X-MAP）的成品改叫 .mp4。
      // r464：HLS 先按 key 分组定主（主选规则：真实时长→画质→评分），命名分开处理：
      // ★ 主视频用纯标题、其余档用“标题-画质”，主清单的画质按其正文里实际会下到的档取。
      if (!this.grabSourceStillCurrent(generation)) { return; }
      const nowTitle: string = this.currentPageTitle();
      const nowPrefix: string = titleAsPrefix(nowTitle);
      const hlsPrimarySet: Set<GrabbedLink> = new Set<GrabbedLink>();
      {
        const groups: Map<string, GrabbedLink[]> = new Map<string, GrabbedLink[]>();
        for (const l of links) {
          // r710：广告不参与“★ 纯标题主档”定主
          if (!l.isM3u8 || !isVideoLink(l) || l.adLike || isAdByUrl(l.url)) {
            continue;
          }
          const k: string = grabVideoKey(l.url);
          const arr: GrabbedLink[] | undefined = groups.get(k);
          if (arr) {
            arr.push(l);
          } else {
            groups.set(k, [l]);
          }
        }
        groups.forEach((arr: GrabbedLink[]) => {
          let best: GrabbedLink = arr[0];
          for (const l of arr) {
            if (hlsPrimaryCompare(l, best) > 0) {
              best = l;
            }
          }
          hlsPrimarySet.add(best);
        });
      }
      for (const l of links) {
        // r710：广告用站点来源名（空标题），不套页面正片标题——名字和内容才对得上
        const isAd: boolean = l.adLike || isAdByUrl(l.url);
        const nameTitle: string = isAd ? '' : nowTitle;
        const namePrefix: string = isAd ? '' : nowPrefix;
        const orig: string = l.isM3u8
          ? guessFileName(l.url).replace(/\.m3u8$/i, '.ts')
          : guessFileName(l.url);
        // HLS：原名是技术名/哈希名/通用名/残名，或构造时已按标题命过名（标题可能已变，按新标题重算）
        if (l.isM3u8 && (isHashLikeName(orig) || isGenericMediaName(orig) || isHlsTechName(orig) ||
          isStubMediaName(orig) ||
          (namePrefix.length > 0 && l.fileName.startsWith(namePrefix)))) {
          const titled: string = hlsTitleFileName(l.url, nameTitle, l.playlistText, hlsPrimarySet.has(l), primaryQualityOf(l));
          if (titled.length > 0) {
            let nm: string = titled;
            if (l.playlistText.includes('#EXT-X-MAP') && nm.toLowerCase().endsWith('.ts')) {
              nm = nm.substring(0, nm.length - 3) + '.mp4';
            }
            l.fileName = nm;
            continue;
          }
        }
        if (isHashLikeName(orig) || isGenericMediaName(orig)) {
          let nm: string = fallbackMediaName(l.url, l.isM3u8, nameTitle);
          if (l.playlistText.includes('#EXT-X-MAP') && nm.toLowerCase().endsWith('.ts')) {
            nm = nm.substring(0, nm.length - 3) + '.mp4';
          }
          l.fileName = nm;
        } else if (isStubMediaName(orig) && namePrefix.length > 0) {
          // r537：残名兜底（"v.ts" 类）——有标题才换标题名，没标题保留原推导名
          let nm: string = fallbackMediaName(l.url, l.isM3u8, nameTitle);
          if (l.playlistText.includes('#EXT-X-MAP') && nm.toLowerCase().endsWith('.ts')) {
            nm = nm.substring(0, nm.length - 3) + '.mp4';
          }
          l.fileName = nm;
        }
      }
      // 广告/预览识别：页面里真正在播的那个 <video> 时长（MSE 的 blob: 也能读 duration）
      // 远大于候选清单时长，就说明候选是广告或预览分片，不是正片。
      // 这条是用户“嗅到的 ★ 主视频其实是 910 KB 的广告”的直接修法。
      const pageDur: number = this.pageMaxVideoDuration;
      for (const l of links) {
        const parsedDur: number = playlistDurationSeconds(l.playlistText);
        if (parsedDur > 0 || l.playlistText.length > 0) { l.durationSec = parsedDur; }
      }
      // 域名级判定：广告联盟的 m3u8 不管多长都不是正片（播放器在跨域 iframe 里时拿不到 <video> 时长，
      // 这条就不依赖页面状态，实机日志里 sabtpledge/myavlive 这些域全是 LIVE 广告位）。
      for (const l of links) {
        if (isKnownAdHost(l.url) && !l.adLike) {
          l.adLike = true;
          if (!this.incognito) { logInfo(`候选判为广告（域名）：${redactUrlForLog(l.url)}`); }
        }
      }
      // r537：路径级判定（域名级的补强）：广告素材挂在正站 CDN 域名下时
      // 域名表拦不住，靠路径特征词认（见 AD_PATH_WORDS）。
      for (const l of links) {
        if (isAdMediaPath(l.url) && !l.adLike) {
          l.adLike = true;
          if (!this.incognito) { logInfo(`候选判为广告（路径）：${redactUrlForLog(l.url)}`); }
        }
      }
      // r637：规则库 adBlockPatterns 关键词判定（adjump/preroll 等，云端可热更新扩表）
      const ruleManager: SniffRuleManager = SniffRuleManager.getInstance();
      for (const l of links) {
        if (!l.adLike && ruleManager.isAdByRules(l.url)) {
          l.adLike = true;
          if (!this.incognito) { logInfo(`候选判为广告（规则库关键词）：${redactUrlForLog(l.url)}`); }
        }
      }
      // r637：规则库 minMainVideoDurationSec——清单时长短于阈值且另有达标候选时
      // 判短片降权保留（r638）；只有短片时不降权（真短视频仍可下、仍可占 ★）
      const minMainSec: number = ruleManager.minMainVideoDurationSec;
      if (minMainSec > 0) {
        const hasQualified: boolean = links.some((l: GrabbedLink) =>
          !l.adLike && l.durationSec >= minMainSec);
        if (hasQualified) {
          for (const l of links) {
            if (!l.adLike && l.durationSec > 0 && l.durationSec < minMainSec) {
              // r638：未命中广告黑名单的短片只降权保留（排长正片之后、不占 ★），
              // 不再打 adLike 被定稿整条滤除——花絮/精彩片段用户仍可下载；
              // 明确广告（域名/路径/规则关键词）仍走 adLike 滤除口径
              l.shortClip = true;
              if (!this.incognito) { logInfo(`候选短片降权保留（${l.durationSec} 秒 < 规则阈值 ${minMainSec} 秒）：${redactUrlForLog(l.url)}`); }
            }
          }
        }
      }
      if (pageDur >= 300) {
        const adLimit: number = Math.min(180, pageDur / 4);
        for (const l of links) {
          if (l.durationSec > 0 && l.durationSec < adLimit && !l.adLike) {
            l.adLike = true;
            logInfo(`候选判为广告/预览：${l.durationSec} 秒（页面正片 ${Math.round(pageDur)} 秒）`);
          }
        }
      }
      // r713：把页面正片时长挂到每条候选上，供第二行“X小时X分X秒”显示用。
      // MP4 直链没有清单时长（durationSec=0），页面 <video>.duration 是唯一可得的真时长；
      // 用独立字段 pageDurationSec，不碰 durationSec，避免影响主文件排序/广告判定。
      for (const l of links) {
        l.pageDurationSec = pageDur > 0 && !l.adLike ? pageDur : 0;
      }
      // r537：列表/搜索页降权——这类页面按定义没有正片，在播的 <video>
      // 只会是广告位或列表预览；此页又没嗅到任何 HLS 候选时，DOM 探来的
      // 视频候选一律打广告标记：不进 ★、不默认勾选、不作唯一视频。
      // 实证：搜索结果页唯一的 <video> 是 outstream 广告（14 秒），旧口径
      // 无标记、被当唯一主视频下了下来。正片页路径段不命中列表特征，
      // 且正片页通常有 HLS 候选，双条件都不成立时本条不触发。
      if (isListPageUrl(url)) {
        const hasHlsCandidate: boolean = links.some((l: GrabbedLink) => l.isM3u8 && !l.adLike);
        if (!hasHlsCandidate) {
          for (const l of links) {
            if (l.domVideo && isVideoLink(l) && !l.adLike) {
              l.adLike = true;
              if (!this.incognito) { logInfo(`候选判为广告（列表页DOM视频）：${redactUrlForLog(l.url)}`); }
            }
          }
        }
      }
      // 先踢掉 HLS 初始化分片（init-*.mp4，不是视频）
      const usableLinks: GrabbedLink[] = links.filter((l: GrabbedLink) => !isHlsInitSegment(l));
      // 同一视频只留最优的一条（master 清单优先、其次最高清晰度），视频排最前
      let videoLinks: GrabbedLink[] = usableLinks.filter((l: GrabbedLink) => isVideoLink(l));
      // 正片和广告同时在列表里时，先把广告踢掉；只剩广告时留着但标出来，别当主视频
      const realVideos: GrabbedLink[] = videoLinks.filter((l: GrabbedLink) => !l.adLike);
      const onlyAds: boolean = videoLinks.length > 0 && realVideos.length === 0;
      if (realVideos.length > 0) {
        videoLinks = realVideos;
      }
      const otherLinks: GrabbedLink[] = usableLinks.filter((l: GrabbedLink) => !isVideoLink(l));
      const bestByKey: Map<string, GrabbedLink> = new Map<string, GrabbedLink>();
      for (const link of videoLinks) {
        // r253：同一视频的 HLS 清单和 MP4 直链是两种格式，都留着（以前只按 key 去重，
        // HLS 分高会把同 key 的 MP4 顶掉，主视频 MP4 在列表里出不来）。
        const key: string = `${grabVideoKey(link.url)}|${link.isM3u8 ? 'hls' : 'file'}`;
        const cur: GrabbedLink | undefined = bestByKey.get(key);
        // 同分也替换：后到的链接是播放器刚换的新签名地址，旧的可能已过期（404）
        // r464：HLS 同 key 之间改按主选规则（真实时长→画质→评分）保优——
        // grabVideoScore 里主清单有 3600 秒兜底时长，纯按分保优永远留主清单、丢高画质变体，
        // 与“时长最长、画质最高当主视频”的定版口径冲突；非 HLS 仍按原评分。
        let take: boolean;
        if (!cur) {
          take = true;
        } else if (link.isM3u8 && cur.isM3u8) {
          take = hlsPrimaryCompare(link, cur) >= 0;
        } else {
          take = grabVideoScore(link) >= grabVideoScore(cur);
        }
        if (take) {
          bestByKey.set(key, link);
        }
      }
      const bestVideos: GrabbedLink[] = Array.from(bestByKey.values());
      // r712：同上使用时长→画质主选规则，确保 ★ 落在时长最长、画质最高的正片上，
      // 而不是被 master 清单的 3600 秒兜底分顶上来的低画质/无时长条目。
      bestVideos.sort((a: GrabbedLink, b: GrabbedLink) => {
        if (a.shortClip !== b.shortClip) {
          return a.shortClip ? 1 : -1;
        }
        return grabPrimaryCompare(b, a);
      });
      // r221：不再只留得分最高的一条——非广告视频（已按 key 去重、按分排好）都列出来让用户挑
      // （原版 1DM 是列表任选；只留一条时一旦排第一的是广告/预览，用户就以为“主视频没嗅到”）。
      // 默认只勾排第一的（得分最高、最可能是主视频），其余不勾；没视频时保持原样。
      if (!this.grabSourceStillCurrent(generation)) { return; }
      const ordered: GrabbedLink[] = bestVideos.length > 0 ? [...bestVideos] : [...otherLinks];
      // 默认勾选：有视频只勾排第一的 ★ 主视频；没有视频全勾
      this.grabItems = ordered.map((link: GrabbedLink, i: number) => {
        const selected: boolean = false;
        const item: GrabItem = new GrabItem(link, selected);
        if (link.isM3u8) {
          // m3u8 显示清晰度，清单本身的大小没意义，不用探测
          item.meta = '';
        }
        return item;
      });
      // 一个链接都没有：窗口留着但把原因写清楚（视频站的 m3u8 是播放器用 XHR 拉的，没播放时静态解析本来就空）
      const diag: string = this.pageVideoSummary.length > 0 ? `（${this.pageVideoSummary}）` : '';
      const adCount: number = links.filter((l: GrabbedLink) => l.adLike).length;
      logInfo(`抓取完成: 候选 ${links.length} 条，视频 ${videoLinks.length} 条，广告标记 ${adCount} 条，页面时长 ${Math.round(pageDur)} 秒`);
      if (onlyAds) {
        this.grabHint = '只抓到广告/预览分片（正片还没开始加载）。先点一下播放器让正片开始播，再点放大镜' + diag;
      } else {
        this.grabHint = ordered.length === 0
          ? '本页没抓到可下载链接：视频站请先在页面里播放视频，再点放大镜' + diag
          : '';
      }
      // 逐个探测大小（带 Referer），逐行更新
      for (const item of this.grabItems) {
        if (!item.link.isM3u8) {
          this.probeGrabItem(item.link.url);
        }
      }
    } catch (e) {
      if (generation === this.grabGeneration) {
        this.grabHint = `抓取失败：${(e as Error).message}`;
      }
    } finally {
      if (generation === this.grabGeneration) {
        this.grabLoading = false;
      }
      // 弹窗通过 @Prop 自动跟随 grabItems/grabHint/grabLoading 刷新，这里不需要重建
    }
  }

  /** 探测一个抓取项的大小和类型，更新第二行显示 */
  private probeGrabItem(url: string): void {
    if (url.toLowerCase().indexOf('.m3u8') >= 0 && BrowserGateHosts.isUrlMarked(url)) {
      if (!this.incognito) { logInfo(`抓取：清单候选命中 host 标记，跳过大小探测: ${redactUrlForLog(url)}`); }
      return;
    }
    if (this.probeInFlight.has(url)) { return; }
    const item: GrabItem | undefined = this.grabItems.find((it: GrabItem) => it.link.url === url);
    const entry: ProbeQueueEntry = new ProbeQueueEntry();
    entry.item = item ?? null; entry.generation = this.grabGeneration;
    const promise: Promise<void> = new Promise<void>((resolve: () => void) => {
      const run = (): void => {
        const probeLimit: number = SettingsStore.getInstance().sniffProbeOnEnqueue ? 8 : 4;
        if (this.probeRunning >= probeLimit) {
          this.probeQueue.push(entry);
          const wait = (): void => {
            if (this.probeQueue[0] === entry && this.probeRunning < probeLimit) {
              this.probeQueue.shift(); this.doProbeGrabItem(url, entry.generation).finally(resolve);
            } else { setTimeout(wait, 50); }
          };
          wait();
          return;
        }
        this.doProbeGrabItem(url, entry.generation).finally(resolve);
      };
      run();
    });
    this.probeInFlight.set(url, promise);
    promise.finally(() => { this.probeInFlight.delete(url); });
  }
  private async doProbeGrabItem(url: string, generation: number): Promise<void> {
    this.probeRunning++;
    try {
      const result = await HttpClient.probe(url, { 'Referer': this.currentUrl }, true);
      if (generation !== this.grabGeneration) { return; }
      const item: GrabItem | undefined = this.grabItems.find((it: GrabItem) => it.link.url === url);
      if (!item) { return; }
      const typeLabel: string = typeLabelOf(url, result.contentType);
      const sizeText: string = result.totalSize > 0 ? formatSize(result.totalSize) : '未知';
      item.meta = `${typeLabel} · ${sizeText}`;
      const idx: number = this.grabItems.findIndex((it: GrabItem) => it.link.url === url);
      if (idx >= 0) {
        const replacement: GrabItem = new GrabItem(item.link, item.selected);
        replacement.meta = item.meta;
        this.grabItems.splice(idx, 1, replacement);
      }
    } catch (e) {
      const item: GrabItem | undefined = this.grabItems.find((it: GrabItem) => it.link.url === url);
      if (item) { item.meta = `${typeLabelOf(url, '')} · 未知`; }
    } finally { this.probeRunning--; }
  }

  /** 地址栏前往：输入网址直接打开，输入文字按当前搜索引擎搜索 */
  /**
   * 应用主动加载地址（地址栏 / 切标签 / 刷新等）：记下时间，供 onLoadIntercept 区分
   * “应用自己要去的网址”和“页内 JS/链接触发的跨站跳转”。后者才拦，前者永远放行。
   */
  private loadUrlApp(url: string): void {
    if (this.isBlockedUrl(url)) { promptAction.showToast({ message: '该网站已被屏蔽（按站点设置）' }); return; }
    this.appNavAt = Date.now();
    const navHost: string = hostOf(url);
    if (navHost.length > 0) {
      this.visitedHosts.add(navHost);
    }
    // 目标站点需要的 UA 和当前下发的不一样（例如刚从 missav 切到 google）就先换掉：
    // 光在 onPageShow 里设置不够——同一个 Web 组件内的导航不会重新走一遍挂载流程。
    // r940：UA 要变时先排队切 UA、延时后再导航。setCustomUserAgent 本身会
    // Reload 当前页，与 loadUrl 同帧叠加会撞 ArkWeb 导航重入守卫崩溃
    // （冷启动恢复标签 APP_CRASH 实证）。
    if (this.ensureUserAgentFor(url)) {
      this.uaPendingNavUrl = url;
      this.scheduleUaFlush(60);
      return;
    }
    // 地址里的中文/空格先编码：直接从系统浏览器复制来的地址常常是解码后的中文，
    // 原样交给 Web 组件可能加载失败（白屏），编码后才是合法 URL。
    this.webController.loadUrl(encodeUrlForLoad(url));
  }

  /**
   * 应用浏览器 UA。
   * 默认“用系统 UA”：value 为空串，表示清掉自定义 UA、保持 ArkWeb 自带的那一个。
   * 原因见 SettingsStore.getBrowserUserAgent——伪装 UA 和引擎真实 UA-CH 对不上，
   * Cloudflare 的托管验证会直接判机器人，验证页永远过不去。
   */
  /** 当前页是不是 Cloudflare 之类的人机验证页（验证过程中不要拦导航、不要注入脚本） */
  private challengePage: boolean = false;
  /** 自动切 UA 的尝试记录（host|模式 → 试过），同站同模式只试一次，避免来回重载 */
  private uaAutoTried: Record<string, boolean> = {};
  /**
   * 本标签访问过的 host 集合。
   * 返回（后退）时目标 host 只要来过就放行——比“返回栈里有这个 URL”可靠得多：
   * 谷歌/百度会在返回时给地址追加 `&sei=`、`&rsv_spt=` 之类的参数，URL 永远对不齐。
   */
  private visitedHosts: Set<string> = new Set<string>();
  /** 本页子资源失败数、广告拦截数：日志只记汇总，别逐条刷屏（实机一页能刷上百条） */
  private subFailCount: number = 0;
  private adBlockCount: number = 0;
  private cosmeticJsCache: string = ''; // r941 化妆品注入脚本缓存，免每页拼选择器
  private cosmeticCacheKey: string = '';
  /** r942：化妆品已注入的页面+规则键，onPageShow 回同页不重注 */
  private cosmeticInjectedUrl: string = '';
  private cosmeticInjectedKey: string = '';
  /** r942：injectTopInset 原生节流（同 URL+几何 2 秒内只注一次）与累计次数诊断 */
  private lastTopInsetKey: string = '';
  private lastTopInsetAt: number = 0;
  private topInsetInjectCount: number = 0;
  private adBlockLogged: number = 0;
  /** 本页已记过日志的嗅探地址（去重）与条数（折叠，别让日志被刷满） */
  private sniffLogSeen: Set<string> = new Set<string>();
  /** r252：本页已通过 DOM 读到的 <video> 源地址（去重，同一地址只记一次“DOM 视频源”日志） */
  private domVideoSrcSeen: Set<string> = new Set<string>();
  private sniffLogCount: number = 0;
  /** 本页被嗅探限流略去的条数与“已略去”汇总是否记过（只记一次，别让汇总本身刷屏） */
  private sniffSuppressedCount: number = 0;
  private sniffSummaryLogged: boolean = false;
  /** r562：本页被入口噪声过滤（埋点/统计/RPC）拦下的条数，节流记日志，便于验证修复是否生效 */
  private captureNoiseCount: number = 0;
  /** 嗅探记录属于哪个页面（抓到视频时的 currentUrl）：广告跳转/跟踪中间页不清空记录，
   * 回到这个页面也不清；真正换到别的页面才清（r221 修 hotntubes 主视频被广告跳转清掉） */
  private sniffPageUrl: string = '';
  /** r469：嗅探页面代次——resetSniffForPage 每清一次 +1；嗅探上报排队时
   * 带上当时的代次，冲刷时与当前代次不符的（上一页迟到的上报）整条丢弃 */
  private sniffGeneration: number = 0;
  /** 正在后台拉清单正文的 m3u8 地址（去重，别对同一地址重复拉；最多 3 条并发） */
  private playlistFetchInFlight: Map<string, Promise<void>> = new Map<string, Promise<void>>();
  private playlistFetchQueue: PlaylistFetchTask[] = [];
  private playlistFetchRunning: number = 0;
  /** 本页 <video> 里最长的时长（秒）：用来判断抓到的清单是正片还是广告/预览 */
  private pageMaxVideoDuration: number = 0;
  /** 本页视频状态摘要（数量/最长时长/readyState/错误码）：抓不到正片时写进弹窗提示，便于定位 */
  private pageVideoSummary: string = '';

  /** Web 控制器是否已挂载：没挂载时调 setCustomUserAgent 会抛
   * “The WebviewController must be associated with a Web component”，日志里那条 W 就是这么来的 */
  private controllerReady: boolean = false;
  /** 上次真正下发的 UA（setCustomUserAgent 会重载当前页，UA 没变就别重复调） */
  private appliedUa: string = '';
  private uaApplied: boolean = false;
  /** r940 UA 下发队列：导航在途时只排队，页面稳定后再切，防 ArkWeb
   * SetUserAgentOverride→Reload 撞导航重入守卫 NativeCrash。 */
  private uaNavInFlight: boolean = false;
  private uaPendingValue: string = '';
  private uaHasPending: boolean = false;
  private uaPendingNavUrl: string = '';
  private uaFlushTimer: number = -1;
  private uaQueuedAt: number = 0;
  private uaLastAppliedAt: number = 0;
  private uaApplying: boolean = false;

  private queueUserAgent(ua: string): boolean {
    if (this.uaApplied && ua === this.appliedUa) {
      this.uaHasPending = false;
      return false;
    }
    if (!this.uaHasPending || this.uaPendingValue !== ua) {
      this.uaQueuedAt = Date.now();
    }
    this.uaPendingValue = ua;
    this.uaHasPending = true;
    this.scheduleUaFlush(60);
    return true;
  }

  private scheduleUaFlush(delayMs: number): void {
    if (!this.uaHasPending || this.uaFlushTimer !== -1) {
      return;
    }
    this.uaFlushTimer = setTimeout(() => {
      this.uaFlushTimer = -1;
      this.flushUserAgent();
    }, delayMs);
  }

  private flushUserAgent(): void {
    if (!this.uaHasPending || !this.controllerReady || this.uaApplying) {
      return;
    }
    const now: number = Date.now();
    // 导航在途先等 onPageEnd；超过 10 秒仍未结束才兜底下发，避免 UA 永久不生效
    if (this.uaNavInFlight && now - this.uaQueuedAt < 10000) {
      this.scheduleUaFlush(500);
      return;
    }
    // 两次下发至少隔 1 秒，快速连切不叠 Reload
    const sinceLast: number = now - this.uaLastAppliedAt;
    if (this.uaLastAppliedAt > 0 && sinceLast < 1000) {
      this.scheduleUaFlush(1000 - sinceLast);
      return;
    }
    const ua: string = this.uaPendingValue;
    this.uaHasPending = false;
    if (this.uaApplied && ua === this.appliedUa) {
      this.flushPendingNav();
      return;
    }
    this.uaApplying = true;
    try {
      this.webController.setCustomUserAgent(ua);
      this.uaApplied = true;
      this.appliedUa = ua;
      this.uaLastAppliedAt = Date.now();
      logInfo(`[r940] 浏览器 UA 已下发: ${ua.length > 0 ? ua.substring(0, 60) : '系统默认'}`);
    } catch (e) {
      logWarn(`设置 UA 失败: ${(e as Error).message}`);
    }
    this.uaApplying = false;
    // setCustomUserAgent 自带 Reload，待导航延时再发，不与切 UA 同帧叠加
    if (this.uaPendingNavUrl.length > 0) {
      setTimeout(() => { this.flushPendingNav(); }, 350);
    }
  }

  private flushPendingNav(): void {
    const url: string = this.uaPendingNavUrl;
    if (url.length === 0) {
      return;
    }
    this.uaPendingNavUrl = '';
    try {
      this.loadUrlApp(url);
    } catch (e) {
      logWarn(`UA 切换后导航失败: ${(e as Error).message}`);
    }
  }

  private applyUserAgent(force: boolean = false): void {
    if (!this.controllerReady) {
      return;
    }
    // r940：force 也不重复下发相同 UA——相同值下发只会白 Reload 且有崩溃风险
    this.queueUserAgent(this.userAgentForUrl(this.currentUrl));
  }

  /** 上次下发的安全 DNS 配置（'OFF' = 已经关掉） */
  private appliedSecureDns: string = '';
  private secureDnsApplied: boolean = false;
  /** r400pre：安全 DNS 自动重试进行中（内核 DoH 只是临时开的，用户的设置没动过） */
  private dnsAutoRetryActive: boolean = false;
  /** r400pre：自动重试的目标地址（失败的那条主文档地址） */
  private dnsAutoRetryUrl: string = '';

  /**
   * 安全 DNS（DoH）：把 Web 内核的域名解析改走 HTTPS，绕开本地 DNS 被污染/被拦。
   * -102 ERR_CONNECTION_REFUSED 最常见的原因就是 DNS 返回了错误 IP（或被运营商/系统风险库挡掉），
   * 换成 DoH 解析后往往就能连上，而页面内容、UA、广告拦截都不用动。
   * 关闭时用 SecureDnsMode.OFF 撤销配置，回到系统 DNS。
   */
  private applySecureDns(): void {
    const enabled: boolean = SettingsStore.getInstance().secureDns;
    // OFF 时也要传一个合法 URL：API 要求 secureDnsConfig 必须以 http(s) 开头，传 '' 会报 401；
    // OFF 模式下这个 URL 不会被使用，只是占位。去重 key 用开关状态，避免 ON→OFF 时因 cfg 相同被跳过。
    const cfg: string = DOH_SERVER;
    const key: string = enabled ? DOH_SERVER : 'OFF';
    if (this.secureDnsApplied && key === this.appliedSecureDns) {
      return;
    }
    try {
      // setHttpDns 是 WebviewController 的**静态**方法（文档写法就是 webview.WebviewController.setHttpDns），
      // 不是实例方法；调用它会作用到整个 ArkWeb 内核，跟具体 Web 组件无关，所以不需要 controller 已挂载。
      if (enabled) {
        webview.WebviewController.setHttpDns(webview.SecureDnsMode.AUTO, cfg);
      } else {
        webview.WebviewController.setHttpDns(webview.SecureDnsMode.OFF, cfg);
      }
      this.secureDnsApplied = true;
      this.appliedSecureDns = key;
      logInfo(enabled ? `安全 DNS 已开启: ${cfg}` : '安全 DNS 已关闭（用系统 DNS）');
    } catch (e) {
      logWarn(`设置安全 DNS 失败: ${(e as Error).message}`);
    }
  }

  /**
   * r400pre：自动重试收尾——把内核 DNS 恢复成用户自己的设置。
   * 重试只在用户设置关着时触发，所以恢复就是把 OFF 重新下发一次；
   * 先清掉去重标记，否则 applySecureDns 会因 key 未变直接跳过，内核还停在临时 DoH 上。
   */
  private restoreDnsAfterAutoRetry(): void {
    if (this.dnsAutoRetryTimer !== -1) { clearTimeout(this.dnsAutoRetryTimer); this.dnsAutoRetryTimer = -1; }
    if (!this.dnsAutoRetryActive) {
      return;
    }
    this.dnsAutoRetryActive = false;
    this.dnsAutoRetryUrl = '';
    this.secureDnsApplied = false;
    this.applySecureDns();
    logInfo('安全 DNS 自动重试结束，已恢复原设置');
  }

  /** 按目标地址切 UA（装载/导航/回退时都走这里，保证 UA 与站点匹配） */
  /** 返回 true = UA 要变且已排队，调用方须延后导航（见 loadUrlApp） */
  private ensureUserAgentFor(url: string): boolean {
    if (url.length === 0 || !this.controllerReady) {
      return false;
    }
    // r372 开关普查：本站设置的“桌面模式”此前只在保存本站设置那一刻靠
    // toggleDesktopMode 翻一次会话模式，之后导航到已设过的站点不会自动应用
    // （effectiveDesktopMode 写了却没人调用）。导航前先把本站显式设置同步进
    // 会话模式，下面的 UA 计算自然跟上；本站没设（null）时不动会话模式。
    try {
      const siteForUa: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(url);
      if (siteForUa && siteForUa.desktopMode !== null) {
        this.desktopMode = siteForUa.desktopMode;
      }
    } catch (e) {
      // 忽略，按会话模式走
    }
    return this.queueUserAgent(this.userAgentForUrl(url));
  }

  private goToAddress(input: string): void {
    let text: string = input.trim();
    if (text.length === 0) {
      return;
    }
    // 停止编辑，避免输入法状态干扰
    try {
      this.inputController.stopEditing();
    } catch (e) {
      // 忽略
    }
    if (tryRouteShareUrl(text)) { return; }
    text = SettingsStore.getInstance().resolveAddressInput(text);
    // 本站被屏蔽（按站点设置）：不打开
    const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(text);
    if (site && site.blockWebsite === true) {
      promptAction.showToast({ message: '该网站已被屏蔽（按站点设置）' });
      return;
    }
    const idx: number = this.tabs.findIndex((t: TabInfo) => t.id === this.currentTabId);
    if (idx >= 0) {
      const tab: TabInfo = this.tabs[idx];
      const updated: TabInfo = new TabInfo(tab.id, text);
      updated.title = tab.title;
      updated.history = tab.history.slice();
      this.tabs.splice(idx, 1, updated);
    }
    this.currentUrl = text;
    this.addressText = text;
    try {
      this.loadUrlApp(text);
    } catch (e) {
      logWarn(`打开地址失败: ${(e as Error).message}`);
    }
  }

  /** 新标签页（主页） */
  /** r179 M-18：在新标签页打开指定地址 */
  private openInNewTab(url: string): void {
    this.grabGeneration++; this.clearPendingPassword(true); this.pendingBookmarklet = ''; this.pendingBookmarkletUrl = '';
    const id: number = this.nextTabId++;
    const tab: TabInfo = new TabInfo(id, url);
    this.tabs.push(tab);
    this.tabs = this.tabs.slice();
    this.currentTabId = id;
    this.currentUrl = url;
    this.addressText = url;
    this.saveTabs();
    try {
      this.loadUrlApp(url);
    } catch (e) {
      logWarn(`新标签打开失败: ${(e as Error).message}`);
    }
  }

  private newTab(): void {
    this.grabGeneration++; this.clearPendingPassword(true); this.pendingBookmarklet = ''; this.pendingBookmarkletUrl = '';
    const id: number = this.nextTabId++;
    const home: string = SettingsStore.getInstance().homepageUrl;
    const tab: TabInfo = new TabInfo(id, home);
    this.tabs.push(tab);
    this.tabs = this.tabs.slice();
    this.currentTabId = id;
    this.currentUrl = tab.url;
    this.addressText = tab.url;
    try {
      this.loadUrlApp(tab.url);
    } catch (e) {
      logWarn(`打开新标签失败: ${(e as Error).message}`);
    }
  }

  /**
   * 页面加载后的探测：一次 JS 拿三样东西。
   * - t/b：标题 + 正文前 400 字，用来认“人机验证页”和 Google 那种“浏览器已不再受支持”；
   * - u：performance 资源计时里已经拉过的 m3u8/mp4。播放器常常在我们注入钩子之前就把清单拉了，
   *   靠这个补漏，比只等 XHR/fetch 钩子可靠。
   */
  private probePageAfterLoad(): void {
    // r469：记下探测发起时的页面——runJavaScript 的结果异步回来，若期间已
    // 翻页，结果是上一页的（资源计时/<video> 时长），整段丢弃，别把旧页
    // 媒体与时长串进新页（与 scheduleDomVideoCollect 的同款守卫）
    const urlAtProbe: string = this.currentUrl;
    const js: string = `(function(){var r={t:'',b:'',u:[],v:[]};try{r.t=document.title||'';}catch(e){}` +
      `try{r.b=document.body?(document.body.textContent||'').slice(0,400):'';}catch(e){}` +
      `try{var l=performance.getEntriesByType('resource')||[];for(var i=0;i<l.length;i++){var u=l[i].name||'';` +
      `if(/\.(m3u8|mp4)(\?|#|$)/i.test(u)&&r.u.length<20){r.u.push(u);}}}catch(e){}` +
      // 页面里真正在播的视频：时长用来分辨正片（几千秒）和广告/预览（几十秒），
      // 最大的那个 video 的地址（http 直链时）直接当候选
      `try{var vs=document.querySelectorAll('video');for(var j=0;j<vs.length;j++){var vv=vs[j];` +
      `r.v.push({d:(vv.duration||0),w:(vv.clientWidth||0),h:(vv.clientHeight||0),s:(vv.currentSrc||vv.src||''),` +
      `r:(vv.readyState||0),e:(vv.error&&vv.error.code?vv.error.code:0)});}}catch(e){}` +
      // r221：上面这段之前一直没生效——r 里没初始化 v，r.v.push 第一次就抛错被 catch 吃掉，
      // 页面时长恒为 0，广告时长过滤全程不跑（首行已补 v:[]）。播放器还常在同源 iframe 里，
      // 顶层文档查不到 <video>；同源 iframe 的 contentDocument 能读就扫一遍，
      // 跨域 iframe 读它会抛错，直接跳过；资源计时也一样补（iframe 里的 m3u8/mp4 请求顶层看不到）。
      `try{var frs=document.querySelectorAll('iframe');for(var k=0;k<frs.length;k++){try{var fd=frs[k].contentDocument;if(!fd)continue;` +
      `var vs2=fd.querySelectorAll('video');for(var j2=0;j2<vs2.length;j2++){var vv2=vs2[j2];` +
      `r.v.push({d:(vv2.duration||0),w:(vv2.clientWidth||0),h:(vv2.clientHeight||0),s:(vv2.currentSrc||vv2.src||''),` +
      `r:(vv2.readyState||0),e:(vv2.error&&vv2.error.code?vv2.error.code:0)});}` +
      `try{var fp=frs[k].contentWindow.performance;if(fp){var l2=fp.getEntriesByType('resource')||[];for(var i2=0;i2<l2.length;i2++){var u2=l2[i2].name||'';` +
      `var u2l=u2.toLowerCase().split('?')[0].split('#')[0];` +
      `if((u2l.slice(-5)==='.m3u8'||u2l.slice(-4)==='.mp4')&&r.u.length<20){r.u.push(u2);}}}}catch(e3){}}catch(e2){}}}catch(e){}` +
      `return JSON.stringify(r);})()`;
    try {
      this.webController.runJavaScript(js).then((raw: string) => {
        // r469：探测结果回来时已经翻页 → 是上一页的数据，整段丢弃（新页
        // 自己 onPageEnd 时会重新探测）
        if (this.currentUrl !== urlAtProbe) {
          return;
        }
        // ArkWeb 的 runJavaScript 会把字符串结果再包一层引号并转义（"{\"t\":…}"），
        // 直接 JSON.parse 得到的是一个字符串而不是对象——之前 r93 的自动切 UA 就是栽在这里，
        // 解析失败直接 return，Google 的“浏览器已不再受支持”永远识别不到。先解开这层再解析。
        let payload: string = (raw ?? '').trim();
        if (payload.startsWith('"')) {
          try {
            payload = JSON.parse(payload) as string;
          } catch (e) {
            payload = '';
          }
        }
        let info: PageProbeInfo | null = null;
        try {
          info = JSON.parse(payload.length > 0 ? payload : '{}') as PageProbeInfo;
        } catch (e) {
          info = null;
        }
        // 解析不出来也不要紧：标题从标签页状态拿，照样能认出“更新浏览器”这类页
        const tabTitle: string = this.currentPageTitle();
        const title: string = info ? (info.t ?? tabTitle) : tabTitle;
        const body: string = info ? (info.b ?? '') : '';
        const text: string = `${title} ${body}`;
        if (BrowserLite.looksLikeChallengePage(title) ||
          text.toLowerCase().includes('just a moment') || text.includes('正在进行安全验证')) {
          this.challengePage = true;
        }
        // 补漏：资源计时里的媒体地址（已经去重，onMediaFound 内部还有一层去重）
        const urls: string[] = info ? (info.u ?? []) : [];
        for (const u of urls) {
          this.onMediaFound(u, u.indexOf('.m3u8') >= 0 ? 'm3u8' : 'video', '', '');
        }
        // 页面里 <video> 的最长时长：抓取时用它区分正片与几十秒的广告/预览
        let maxDur: number = 0;
        let biggestSrc: string = '';
        const vids: PageProbeVideo[] = info ? (info.v ?? []) : [];
        for (const v of vids) {
          const d: number = v.d ?? 0;
          if (d > maxDur) {
            maxDur = d;
          }
          const s: string = v.s ?? '';
          if (s.startsWith('http') && (v.w ?? 0) >= 200 && biggestSrc.length === 0) {
            biggestSrc = s;
          }
        }
        this.pageMaxVideoDuration = maxDur;
        // 摘要写给人看：一直缓冲时，readyState 0 + 错误 0 说明“没数据”（清单/分片没下来），
        // 错误 4 说明“源不支持/被 CORS 拒”，错误 3 是解码问题——三种修法完全不同。
        if (vids.length > 0) {
          let maxReady: number = 0;
          let errCode: number = 0;
          for (const v of vids) {
            if ((v.r ?? 0) > maxReady) {
              maxReady = v.r ?? 0;
            }
            if (errCode === 0 && (v.e ?? 0) > 0) {
              errCode = v.e ?? 0;
            }
          }
          this.pageVideoSummary =
            `页面视频 ${vids.length} 个，最长 ${Math.round(maxDur)} 秒，readyState ${maxReady}，错误码 ${errCode}`;
        } else {
          this.pageVideoSummary = '页面里没有 <video>（播放器可能在跨域 iframe 里）';
        }
        if (biggestSrc.length > 0) {
          this.onMediaFound(biggestSrc, biggestSrc.indexOf('.m3u8') >= 0 ? 'm3u8' : 'video', '', '');
        }
        if (!this.incognito) { logInfo(`页面探测: ${this.pageVideoSummary} | ${redactUrlForLog(this.currentUrl)}`); }
        this.autoFixUserAgent(text);
      }).catch(() => {
        // 探测失败不影响浏览
      });
    } catch (e) {
      // 忽略
    }
  }

  /**
   * 需要时给这个站点换另一种 UA 再试一次。
   * Google 认“UA 里的 Chrome 版本”，版本旧就整页只显示“更新浏览器”；
   * Cloudflare 认“UA 与 UA-CH 是否自洽”，伪装 UA 就对不上。
   * 两个要求互斥，所以按站点记住：哪个站自动切过，下次直接用对的那种（SettingsStore.siteUaModes）。
   */
  private autoFixUserAgent(text: string): void {
    const host: string = BrowserLite.hostOf(this.currentUrl);
    if (host.length === 0 || text.length === 0) {
      return;
    }
    const lower: string = text.toLowerCase();
    let want: string = '';
    if (lower.includes('just a moment') || lower.includes('security verification') ||
      lower.includes('attention required') || lower.includes('checking your browser') ||
      lower.includes('正在进行安全验证') || lower.includes('正在验证') ||
      lower.includes('验证成功') || lower.includes('正在等待') || lower.includes('cf-mitigated')) {
      want = 'native';
    } else if (lower.includes('不再受支持') || lower.includes('更新浏览器') ||
      lower.includes('update your browser') || lower.includes('unsupported browser') ||
      lower.includes('browser is not supported') || lower.includes('out of date')) {
      want = 'fake';
    }
    if (want.length === 0) {
      return;
    }
    const settings: SettingsStore = SettingsStore.getInstance();
    if (settings.getUaModeForUrl(this.currentUrl) === want) {
      return;
    }
    const key: string = `${host}|${want}`;
    if (this.uaAutoTried[key] === true) {
      return;
    }
    this.uaAutoTried[key] = true;
    settings.setUaModeForUrl(this.currentUrl, want);
    logInfo(`站点 ${host} 的 UA 自动切到 ${want}，重新加载`);
    // 先切 UA（会重载一次），再显式加载一次保证一定重新请求
    this.applyUserAgent(true);
    const reloadUrl: string = this.currentUrl;
    setTimeout(() => {
      try {
        this.loadUrlApp(reloadUrl);
      } catch (e) {
        // 忽略
      }
    }, 300);
    promptAction.showToast({
      message: want === 'native' ? '该站点需人机验证，已改用系统 UA 重试' : '该站点不支持旧内核，已改用兼容 UA 重试'
    });
  }

  /** 站内广告跳转器页的路径特征（不吃谷歌的 /url?q=，那是正常的搜索结果跳转） */
  private static isAdRedirectorUrl(url: string): boolean {
    const path: string = (url ?? '').split('?')[0].toLowerCase();
    return /\/(pop|popup|popunder|out|go|away|exit|jump|redirect|redir)(\/|$)/.test(path);
  }

  /**
   * r221：这次地址变化是不是广告跳转/跟踪中间页（不要因此清空嗅探记录）。
   * 通用判定，不针对具体站点：已知广告域、跳转器路径（/pop、/go、/redirect…）、
   * 广告联盟的点击跟踪参数（clickid）。误判的代价只是多留几条旧记录，
   * 漏判的代价是主视频被清掉，所以宁可多留。
   */
  private static isAdHopUrl(url: string): boolean {
    if (url.length === 0) {
      return false;
    }
    if (isKnownAdHost(url)) {
      return true;
    }
    if (BrowserLite.isAdRedirectorUrl(url)) {
      return true;
    }
    return url.toLowerCase().includes('clickid=');
  }

  /** r221：两个地址是不是同一个页面（忽略 ? 查询串和 # 锚点）：广告跳转回来后地址可能多个参数 */
  private static samePageUrl(a: string, b: string): boolean {
    const norm = (u: string): string => (u ?? '').split('#')[0].split('?')[0].toLowerCase();
    return norm(a).length > 0 && norm(a) === norm(b);
  }

  /** 标题像不像人机验证页（Cloudflare / 通用安全验证） */
  private static looksLikeChallengePage(title: string): boolean {
    const t: string = (title ?? '').toLowerCase();
    if (t.length === 0) {
      return false;
    }
    return t.includes('just a moment') || t.includes('attention required') ||
      t.includes('security verification') || t.includes('checking your browser') ||
      t.includes('正在进行安全验证') || t.includes('安全验证');
  }

  /** 当前站的 JavaScript 是否开启（本站设置优先，其次全局） */
  private effectiveJavascript(): boolean {
    if (/(^|\.)bilibili\.com$/i.test(BrowserLite.hostOf(this.currentUrl))) { return true; } // r944 登录需 JS
    const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(this.currentUrl);
    if (site && site.javascript !== null) {
      return site.javascript;
    }
    return SettingsStore.getInstance().javascriptEnabled;
  }

  /** 当前站的桌面模式是否开启（本站设置优先，其次全局默认） */
  private effectiveDesktopMode(): boolean {
    const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(this.currentUrl);
    if (site && site.desktopMode !== null) {
      return site.desktopMode;
    }
    return this.desktopMode;
  }

  /** 当前站是否开启捕获（本站设置优先，其次全局嗅探开关） */
  private effectiveCaptureEnabled(): boolean {
    const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(this.currentUrl);
    if (site && site.captureAudioVideo !== null) {
      return site.captureAudioVideo;
    }
    return SettingsStore.getInstance().sniffEnabled;
  }

  /** r183 M-25：当前站是否强制允许缩放（本站设置优先，其次全局） */
  private effectiveForceZoom(): boolean {
    const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(this.currentUrl);
    if (site && site.forceZoom !== null) {
      return site.forceZoom;
    }
    return SettingsStore.getInstance().forceZoom;
  }

  /** r183 M-25：当前站是否加载图片（本站省流量开着就不加载；其次全局图片开关与数据节省） */
  private effectiveImageAccess(): boolean {
    if (/(^|\.)bilibili\.com$/i.test(BrowserLite.hostOf(this.currentUrl))) { return true; } // r944 二维码/验证码图
    // r254：底部菜单“无图”开着就不加载图片（会话内有效）
    if (this.noImageMode) {
      return false;
    }
    const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(this.currentUrl);
    if (site && site.saveData === true) {
      return false;
    }
    if (site && site.saveData === false) {
      return SettingsStore.getInstance().imagesEnabled; // r938 本站关压全局省流量
    }
    return SettingsStore.getInstance().imagesEnabled && !SettingsStore.getInstance().dataSaver;
  }

  /** r183 M-25：当前站是否强制允许文本选择/右键菜单（本站设置任一开着就注入） */
  private effectiveForceTextSelection(): boolean {
    const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(this.currentUrl);
    if (site && site.forceTextSelection !== null) { return site.forceTextSelection; }
    return SettingsStore.getInstance().allowSelectionCopyPaste;
  }
  private effectiveForceContextMenu(): boolean {
    const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(this.currentUrl);
    if (site && site.forceContextMenu !== null) { return site.forceContextMenu; }
    return SettingsStore.getInstance().allowSelectionCopyPaste;
  }

  /** 当前站是否被屏蔽（按站点设置） */
  private isSiteBlocked(): boolean {
    const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(this.currentUrl);
    return site !== null && site.blockWebsite === true;
  }

  /** 域名→App 映射：当前地址有映射就弹提示（同一地址只提示一次） */
  private checkUrlMapping(): void {
    const mapping: UrlAppMapping | null = UrlAppMappingStore.getInstance().findForUrl(this.currentUrl);
    if (!mapping) {
      return;
    }
    if (this.lastMappingPromptUrl === this.currentUrl) {
      return;
    }
    this.lastMappingPromptUrl = this.currentUrl;
    this.pendingMappingUrl = this.currentUrl;
    this.pendingMappingPackages = mapping.mapping;
    this.openUrlMappingPrompt();
  }

  /** 用映射的 App 打开当前地址 */
  private async openInMappedApp(): Promise<void> {
    this.showUrlMappingPrompt = false;
    const first: string = this.pendingMappingPackages.split(',')[0].trim();
    if (first.length === 0) {
      return;
    }
    try {
      const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      await context.startAbility({
        bundleName: first,
        action: 'ohos.want.action.viewData',
        uri: this.pendingMappingUrl
      });
    } catch (e) {
      promptAction.showToast({ message: `打不开该应用: ${(e as Error).message}` });
    }
  }

  /** 把当前页加到快捷方式条 */
  private async addCurrentPageShortcut(): Promise<void> {
    const idx: number = this.tabs.findIndex((t: TabInfo) => t.id === this.currentTabId);
    const title: string = idx >= 0 && this.tabs[idx].title.length > 0
      ? this.tabs[idx].title : BrowserLite.hostOf(this.currentUrl);
    const ok: boolean = await ShortcutStore.getInstance().add(title, this.currentUrl, '#1A73E8');
    if (ok) {
      this.shortcuts = ShortcutStore.getInstance().getAll();
      promptAction.showToast({ message: '已添加到快捷方式' });
    } else {
      promptAction.showToast({ message: '添加失败' });
    }
  }

  /** 保存当前标签页地址（供下次启动恢复） */
  private saveTabs(): void {
    try {
      // r217：连返回栈一起存，只存地址的话重启后侧滑直接回下载列表
      const data: SavedTab[] = this.tabs.map((t: TabInfo): SavedTab => {
        return { url: t.url, history: t.history.slice() };
      });
      const context: Context = getContext(this) as Context;
      // 用偏好存标签页列表
      const prefs = preferences.getPreferencesSync(context, { name: 'onedm_lite_tabs' });
      prefs.putSync('saved_tabs', JSON.stringify(data));
      // r219：同时存当前标签是哪个，恢复时回到同一个标签，而不是永远第一个
      prefs.putSync('saved_current_tab_id', this.currentTabId);
      prefs.flushSync();
    } catch (e) {
      // 忽略
    }
  }

  private loadSavedTabs(): SavedTab[] {
    try {
      const context: Context = getContext(this) as Context;
      const prefs = preferences.getPreferencesSync(context, { name: 'onedm_lite_tabs' });
      const text: string = prefs.getSync('saved_tabs', '[]') as string;
      const parsed: Object = JSON.parse(text);
      if (!(parsed instanceof Array)) {
        return [];
      }
      const arr: Array<Object> = parsed as Array<Object>;
      const out: SavedTab[] = [];
      for (let i: number = 0; i < arr.length; i++) {
        const item: Object = arr[i];
        if (typeof item === 'string') {
          // 旧格式：只有地址，返回栈为空
          out.push({ url: item as string, history: [] });
        } else if (item !== null && typeof item === 'object') {
          const o: SavedTab = item as SavedTab;
          const url: string = typeof o.url === 'string' ? o.url : '';
          const hist: string[] = Array.isArray(o.history) ? (o.history as string[]) : [];
          if (url.length > 0) {
            out.push({ url: url, history: hist });
          }
        }
      }
      return out;
    } catch (e) {
      return [];
    }
  }

  /** 保存当前网页（HTML 源码存到下载目录） */
  private async saveWebPage(): Promise<void> {
    try {
      const html: string = await this.webController.runJavaScript(
        'document.documentElement.outerHTML') as string;
      const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      const host: string = BrowserLite.hostOf(this.currentUrl).replace(/[^a-zA-Z0-9.-]/g, '_');
      const path: string = MediaHelper.writeTextFile(context, `webpage_${host}_${Date.now()}.html`, html);
      promptAction.showToast({ message: `网页已保存到 ${path}` });
    } catch (e) {
      promptAction.showToast({ message: `保存网页失败: ${(e as Error).message}` });
    }
  }

  /** 打开本站设置弹窗（先读当前站的设置） */
  private openSiteSettings(): void {
    const host: string = BrowserLite.hostOf(this.currentUrl);
    const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(this.currentUrl);
    this.siteAdblock = site ? site.adblock : null;
    this.siteDesktop = site ? site.desktopMode : null;
    this.siteJavascript = site ? site.javascript : null;
    this.sitePopupBlock = site ? site.popupBlock : null;
    this.siteCapture = site ? site.captureAudioVideo : null;
    this.siteBlockWebsite = site ? site.blockWebsite : null;
    // r183 M-25：按站点新增项
    this.siteForceZoom = site ? site.forceZoom : null;
    this.siteForceTextSelection = site ? site.forceTextSelection : null;
    this.siteForceContextMenu = site ? site.forceContextMenu : null;
    this.siteSaveData = site ? site.saveData : null;
    this.siteDoNotTrack = site ? site.doNotTrack : null;
    this.siteRemoveIdentifyingHeaders = site ? site.removeIdentifyingHeaders : null;
    this.siteUserAgent = site ? site.userAgent : '';
    this.openSiteSettingsDialog();
  }

  /** 保存本站设置 */
  private async saveSiteSettings(): Promise<void> {
    const host: string = BrowserLite.hostOf(this.currentUrl);
    if (host.length === 0) {
      this.showSiteSettings = false;
      return;
    }
    const site: SiteSettings = SiteSettingsStore.getInstance().getOrCreate(host);
    site.adblock = this.siteAdblock;
    site.desktopMode = this.siteDesktop;
    site.javascript = this.siteJavascript;
    site.popupBlock = this.sitePopupBlock;
    site.captureAudioVideo = this.siteCapture;
    site.blockWebsite = this.siteBlockWebsite;
    // r183 M-25：按站点新增项
    site.forceZoom = this.siteForceZoom;
    site.forceTextSelection = this.siteForceTextSelection;
    site.forceContextMenu = this.siteForceContextMenu;
    site.saveData = this.siteSaveData;
    site.doNotTrack = this.siteDoNotTrack;
    site.removeIdentifyingHeaders = this.siteRemoveIdentifyingHeaders;
    site.userAgent = this.siteUserAgent;
    await SiteSettingsStore.getInstance().set(host, site);
    this.showSiteSettings = false;
    promptAction.showToast({ message: '本站设置已保存' });
    // r937：保存即生效——JS/图片/缩放/弹窗/广告/捕获等此前改完不重载，
    // 当前页看不出变化像没反应。同步桌面模式后统一重载当前页。
    this.siteSettingsTick++;
    if (site.desktopMode !== null) {
      this.desktopMode = site.desktopMode;
    }
    this.applyUserAgent(true);
    try {
      if (site.blockWebsite === true) {
        // r938 屏蔽保存后当前页立即消失
        this.currentUrl = 'about:blank';
        this.addressText = 'about:blank';
        this.webController.loadUrl('about:blank');
        promptAction.showToast({ message: '该网站已被屏蔽（按站点设置）' });
      } else {
        this.loadUrlApp(this.currentUrl);
      }
    } catch (e) {
      // 忽略
    }
  }

  /** r178 M-03：边缘滑动切标签。左边缘（<24vp）右滑→上一个标签；右边缘（>宽-24vp）左滑→下一个。
   * 触发后置 edgeSwipeHandled，onBackPress 见到就直接消费，不再回退，避免一次滑动又切标签又回退。 */
  private handleEdgeSwipeTouch(event: TouchEvent): void {
    const touches: TouchObject[] = event.touches;
    if (touches.length === 0) {
      return;
    }
    const t: TouchObject = touches[0];
    if (event.type === TouchType.Down) {
      this.edgeTouchStartX = t.windowX;
      this.edgeTouchStartY = t.windowY;
      this.edgeSwipeDone = false;
      return;
    }
    if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
      this.edgeTouchStartX = -1;
      this.edgeTouchStartY = -1;
      this.edgeSwipeDone = false;
      return;
    }
    // Move：起点在边缘内且横向位移够大才触发，一次触摸只触发一次
    if (event.type !== TouchType.Move || this.edgeSwipeDone || this.edgeTouchStartX < 0) {
      return;
    }
    const dx: number = t.windowX - this.edgeTouchStartX;
    const dy: number = t.windowY - this.edgeTouchStartY;
    if (Math.abs(dy) > Math.abs(dx)) {
      return;
    }
    if (this.edgeTouchStartX < 24 && dx > 60) {
      // 左边缘右滑 → 上一个标签
      this.edgeSwipeDone = true;
      this.edgeSwipeHandled = true;
      this.switchTab(-1);
    } else if (this.webWidthVp > 0 && this.edgeTouchStartX > this.webWidthVp - 24 && dx < -60) {
      // 右边缘左滑 → 下一个标签
      this.edgeSwipeDone = true;
      this.edgeSwipeHandled = true;
      this.switchTab(1);
    }
  }

  /** 切换到上一个/下一个标签页（地址栏滑动手势用） */
  private switchTab(delta: number): void {
    this.grabGeneration++; this.clearPendingPassword(true); this.pendingBookmarklet = ''; this.pendingBookmarkletUrl = '';
    const idx: number = this.tabs.findIndex((t: TabInfo) => t.id === this.currentTabId);
    if (idx < 0 || this.tabs.length <= 1) {
      return;
    }
    const next: number = (idx + delta + this.tabs.length) % this.tabs.length;
    const tab: TabInfo = this.tabs[next];
    this.currentTabId = tab.id;
    this.currentUrl = tab.url;
    this.addressText = tab.url;
    try {
      this.loadUrlApp(tab.url);
    } catch (e) {
      // 忽略
    }
  }

  /** 关闭一个标签页（r178 M-04：关后 5 秒内可在底部撤销条里恢复） */
  private closeTab(index: number): void {
    this.grabGeneration++; this.clearPendingPassword(true); this.pendingBookmarklet = ''; this.pendingBookmarkletUrl = '';
    if (this.tabs.length <= 1) {
      return;
    }
    const closing: TabInfo = this.tabs[index];
    // r178 M-04：记下被关的标签（连同它自己的返回栈），供撤销恢复
    this.lastClosedTab = closing;
    this.lastClosedTabIndex = index;
    this.lastClosedWasCurrent = closing.id === this.currentTabId;
    this.tabs.splice(index, 1);
    this.tabs = this.tabs.slice();
    if (closing.id === this.currentTabId) {
      const tab: TabInfo = this.tabs[Math.max(0, index - 1)];
      this.currentTabId = tab.id;
      this.currentUrl = tab.url;
      this.addressText = tab.url;
      try {
        this.loadUrlApp(tab.url);
      } catch (e) {
        // 忽略
      }
    }
    this.saveTabs();
    // r178 M-04：弹出撤销条，5 秒后自动消失；再关一个标签就刷新它
    if (this.undoTimerId !== 0) {
      clearTimeout(this.undoTimerId);
      this.undoTimerId = 0;
    }
    const label: string = closing.title.length > 0 ? closing.title : closing.url;
    this.undoBarText = `已关闭标签：${label.length > 24 ? label.slice(0, 24) + '…' : label}`;
    this.showUndoBar = true;
    this.undoTimerId = setTimeout(() => {
      this.showUndoBar = false;
      this.lastClosedTab = null;
      this.undoTimerId = 0;
    }, 5000);
  }

  /** r178 M-04：撤销刚才关闭的标签，恢复到原来的位置 */
  /** r179 M-14：打开页内查找条 */
  private openFindBar(): void {
    this.showFindBar = true;
    this.findQuery = '';
    this.findResult = '';
  }

  /** r179 M-14：关闭页内查找条并清除页面高亮 */
  private closeFindBar(): void {
    this.showFindBar = false;
    this.findQuery = '';
    this.findResult = '';
    if (this.controllerReady) {
      try {
        this.webController.runJavaScript(FIND_SCRIPT + `;window.__onedmFindClear && window.__onedmFindClear();`).catch(() => {});
      } catch (e) {
        // 忽略
      }
    }
  }

  /** r179 M-14：执行查找（定义 + 调用拼成一段发过去，页面跳转后函数不丢） */
  private runFind(query: string): void {
    if (!this.controllerReady) {
      return;
    }
    const q: string = query.trim();
    if (q.length === 0) {
      this.findResult = '';
      return;
    }
    const safe: string = q.replace(/\\/g, '\\\\').replace(/'/g, "\\'").replace(/\n/g, ' ');
    try {
      this.webController.runJavaScript(FIND_SCRIPT + `;window.__onedmFind('${safe}');`).then((r: string) => {
        const count: number = Number(r);
        if (isNaN(count) || count <= 0) {
          this.findResult = '未找到';
        } else {
          this.findResult = `1/${count}`;
        }
      }).catch(() => {
        this.findResult = '';
      });
    } catch (e) {
      // 忽略
    }
  }

  /** r179 M-14：上一个（dir=-1）/下一个（dir=1）匹配 */
  private findNav(dir: number): void {
    if (!this.controllerReady || this.findQuery.trim().length === 0) {
      return;
    }
    try {
      this.webController.runJavaScript(FIND_SCRIPT + `;window.__onedmFindNav(${dir});`).then((r: string) => {
        const s: string = (r ?? '').replace(/^\"|\"$/g, '');
        this.findResult = s.length > 0 ? s : '';
      }).catch(() => {});
    } catch (e) {
      // 忽略
    }
  }

  /**
   * r197：按原版 AdBlock 的资源类型判定（Accept 头优先，URL 后缀兜底）。
   * 类型只影响带 $script/$image/$stylesheet/$font/$xmlhttprequest 等选项的规则；
   * 无类型选项的规则（绝大多数 ||域名^）对所有类型都生效。
   */
  private static resourceTypeOf(reqUrl: string, acceptValue: string): ResourceType {
    const a: string = (acceptValue ?? '').toLowerCase();
    if (a.length > 0) {
      if (a.includes('text/html')) {
        return 'subdocument';
      }
      if (a.includes('image/')) {
        return 'image';
      }
      if (a.includes('text/css')) {
        return 'stylesheet';
      }
      if (a.includes('javascript') || a.includes('ecmascript')) {
        return 'script';
      }
      if (a.includes('video/') || a.includes('audio/') || a.includes('mpegurl') || a.includes('dash+xml')) {
        return 'media';
      }
      if (a.includes('font/')) {
        return 'font';
      }
      if (a.includes('json') || a.includes('xml') || a.includes('text/plain')) {
        return 'xmlhttprequest';
      }
    }
    const lower: string = reqUrl.toLowerCase().split('?')[0].split('#')[0];
    if (/\.(css)(\.|$)/.test(lower) || lower.endsWith('.css')) {
      return 'stylesheet';
    }
    if (lower.endsWith('.js') || lower.endsWith('.mjs')) {
      return 'script';
    }
    if (/\.(png|jpg|jpeg|gif|webp|svg|ico|bmp|avif)$/.test(lower)) {
      return 'image';
    }
    if (/\.(woff|woff2|ttf|otf|eot)$/.test(lower)) {
      return 'font';
    }
    if (/\.(mp4|webm|mov|mp3|m4a|aac|flv|m3u8|ts|m4s)$/.test(lower)) {
      return 'media';
    }
    if (lower.endsWith('.html') || lower.endsWith('.htm')) {
      return 'subdocument';
    }
    if (lower.endsWith('.json') || lower.endsWith('.xml')) {
      return 'xmlhttprequest';
    }
    return 'other';
  }

  /** r180 M-06：化妆品过滤器——把隐藏规则注成 <style id="__onedm-cosmetic">，后加载的广告元素也会被 CSS 藏掉。
   * 开关关着时把已注入的 <style> 删掉（恢复被藏的元素）。页面加载完和回到浏览器时各调一次。 */
  /**
   * r632：主文档异步 CSP 剥离判定。仅主框 GET http(s) 且命中已启用强力嗅探
   * 或强力嗅探模式时返回待填充响应（setResponseIsReady(false) 后异步代发）；
   * 其余一律 null 走内核原生通道。验证页流量不碰。
   */
  private maybeStripMainDocument(event: OnInterceptRequestEvent, reqUrl: string): WebResourceResponse | null {
    try {
      if (!event.request.isMainFrame()) {
        return null;
      }
      const lower: string = reqUrl.toLowerCase();
      if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
        return null;
      }
      if (lower.includes('/cdn-cgi/') || lower.includes('challenges.cloudflare.com')) {
        return null;
      }
      let method: string = 'GET';
      try {
        method = event.request.getRequestMethod().toUpperCase();
      } catch (e) {
        method = 'GET';
      }
      if (method !== 'GET') {
        return null;
      }
      // r633 第一道防线：媒体/二进制扩展名命中直接放行，绝不代发
      let pathOnly: string = lower;
      const qAt: number = pathOnly.indexOf('?');
      if (qAt >= 0) {
        pathOnly = pathOnly.substring(0, qAt);
      }
      const hashAt: number = pathOnly.indexOf('#');
      if (hashAt >= 0) {
        pathOnly = pathOnly.substring(0, hashAt);
      }
      for (const ext of MAIN_DOC_BLOCKED_EXTS) {
        if (pathOnly.endsWith(ext)) {
          return null;
        }
      }
      const siteOv: SniffSiteOverride | null = SniffRuleManager.getInstance().matchSiteOverride(reqUrl);
      if (!StrongSniffStore.getInstance().strongSniff && !(siteOv && siteOv.stripCsp)) {
        return null;
      }
      const resp: WebResourceResponse = new WebResourceResponse();
      resp.setResponseIsReady(false);
      const reqHeaders: Record<string, string> = {};
      try {
        const headers = event.request.getRequestHeader();
        for (const h of headers) {
          reqHeaders[h.headerKey] = h.headerValue;
        }
      } catch (e) {
        // 取不到请求头就用默认头代发
      }
      this.fillStrippedMainDocument(resp, reqUrl, reqHeaders).catch(() => {});
      return resp;
    } catch (e) {
      return null;
    }
  }

  /**
   * r632：异步代发主文档：同步取 Cookie 带上，响应 Set-Cookie 写回，
   * 剔除 CSP/CSP-Report-Only/X-Frame-Options（大小写不敏感）后填充并就绪；
   * 异常也安全结束响应（502 提示页），不让页面无限转圈。
   */
  private async fillStrippedMainDocument(resp: WebResourceResponse, url: string,
    reqHeaders: Record<string, string>): Promise<void> {
    try {
      const headers: Record<string, string> = {};
      for (const key of Object.keys(reqHeaders)) {
        const lk: string = key.toLowerCase();
        if (lk === 'host' || lk === 'content-length' || lk === 'accept-encoding' || lk === 'range') {
          continue;
        }
        headers[key] = reqHeaders[key];
      }
      try {
        const cookie: string = webview.WebCookieManager.fetchCookieSync(url, this.incognito);
        if (cookie && cookie.length > 0) {
          headers['Cookie'] = cookie;
        }
      } catch (e) {
        // Cookie 取不到就裸发，不阻断页面
      }
      const raw: RawHttpResponse = await HttpClient.fetchHtmlCapped(url, headers, MAIN_DOC_MAX_BODY_BYTES);
      const outHeaders: Header[] = [];
      let mime: string = 'text/html';
      let encoding: string = 'utf-8';
      for (const key of Object.keys(raw.headers)) {
        const lk: string = key.toLowerCase();
        if (lk === 'content-security-policy' || lk === 'content-security-policy-report-only' ||
          lk === 'x-frame-options' || lk === 'content-length' || lk === 'content-encoding' ||
          lk === 'transfer-encoding' || lk === 'connection') {
          continue;
        }
        if (lk === 'set-cookie') {
          try {
            webview.WebCookieManager.configCookieSync(url, raw.headers[key], this.incognito);
          } catch (e) {
            // 写回失败忽略
          }
          continue;
        }
        if (lk === 'content-type') {
          const ct: string = raw.headers[key];
          const semi: number = ct.indexOf(';');
          mime = (semi >= 0 ? ct.substring(0, semi) : ct).trim();
          const charsetAt: number = ct.toLowerCase().indexOf('charset=');
          if (charsetAt >= 0) {
            encoding = ct.substring(charsetAt + 8).trim();
          }
        }
        outHeaders.push({ headerKey: key, headerValue: raw.headers[key] });
      }
      resp.setResponseCode(raw.code > 0 ? raw.code : 200);
      resp.setReasonMessage('OK');
      resp.setResponseMimeType(mime.length > 0 ? mime : 'text/html');
      resp.setResponseEncoding(encoding.length > 0 ? encoding : 'utf-8');
      resp.setResponseHeader(outHeaders);
      resp.setResponseData(raw.body);
      if (!this.incognito) { logInfo(`主文档 CSP 剥离代发完成: ${redactUrlForLog(url)} code=${raw.code} bytes=${raw.body.byteLength}`); }
    } catch (e) {
      const errMsg: string = (e as Error).message;
      logWarn(`主文档 CSP 剥离代发失败: ${this.urlForLog(url)} ${errMsg}`);
      const aborted: boolean = errMsg.startsWith(ERR_MAIN_DOC_ABORTED);
      try {
        resp.setResponseCode(502);
        resp.setReasonMessage('Bad Gateway');
        resp.setResponseMimeType('text/html');
        resp.setResponseEncoding('utf-8');
        resp.setResponseData('<html><head><meta charset="utf-8"></head><body>' +
          (aborted
            ? '<p>该链接不是网页文档（或超过 5MB），已中止代发防爆内存。请关闭强力嗅探后重新打开，或用下载功能获取该文件。</p>'
            : '<p>页面代发失败（CSP 剥离模式），请下拉刷新或关闭强力嗅探后重试。</p>') +
          '</body></html>');
      } catch (e2) {
        // 填充失败也要走 finally 就绪
      }
    } finally {
      try {
        resp.setResponseIsReady(true);
      } catch (e) {
        // 忽略
      }
    }
  }

  /**
   * r637：规则库站点 customJs——单独 IIFE + try-catch 包裹、单独 runJavaScript，
   * 报错只记日志，绝不影响嗅探钩子/页面本身。
   */
  private runSiteCustomJs(): void {
    if (!this.controllerReady) {
      return;
    }
    const url: string = this.currentUrl;
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      return;
    }
    const ov: SniffSiteOverride | null = SniffRuleManager.getInstance().matchSiteOverride(url);
    if (!ov || ov.customJs.trim().length === 0) {
      return;
    }
    const wrapped: string = `(function(){try{${ov.customJs}}catch(e){}})();`;
    this.webController.runJavaScript(wrapped).then(() => {
      if (!this.incognito) { logInfo(`嗅探规则 customJs 已执行: ${redactUrlForLog(url)}`); }
    }).catch((e: Error) => {
      logWarn(`嗅探规则 customJs 执行失败（已隔离）: ${e.message}`);
    });
  }

  private injectCosmeticFilter(force: boolean = false): void {
    if (!this.controllerReady) {
      return;
    }
    const s: SettingsStore = SettingsStore.getInstance();
    // r943 登录页不注入化妆品：订阅选择器曾把域名部分剥掉全局生效，
    // 别站的 .login/.captcha 类规则会藏掉登录/验证码元素（B站二次
    // 校验空白）。passport 页整页跳过；www 页内登录弹窗靠下方
    // 关键词过滤保住登录元素。
    if (/(^|\.)bilibili\.com$/i.test(BrowserLite.hostOf(this.currentUrl))) { // r944 B站全域不注入化妆品，保登录弹窗
      return;
    }
    if (!s.cosmeticFilterEnabled) {
      // r942：只在真注入过时才发移除脚本，回页反复发无谓 JS
      if (this.cosmeticInjectedUrl.length > 0) {
        this.cosmeticInjectedUrl = '';
        this.cosmeticInjectedKey = '';
        try {
          this.webController.runJavaScript(`(function(){var st=document.getElementById('__onedm-cosmetic');if(st)st.remove();})();`).catch(() => {});
        } catch (e) {
          // 忽略
        }
      }
      return;
    }
    // r942：内置+自定义+订阅合并去重，总上限 500，扩展语法
    // （:has/:contains 等）剔除——5000 条选择器 <style> 是每页
    // 样式重算爆炸的主因（APP_FREEZE）
    const selectors: string[] = [];
    const seen: Set<string> = new Set<string>();
    const addAll = (list: string[]): void => {
      for (const sel of list) {
        if (selectors.length >= 500) {
          return;
        }
        const clean: string = sel.trim();
        // r943 含登录/验证码语义的选择器永不注入：存量订阅数据是
        // 剥掉域名后的裸选择器，别站规则（如 .geetest_holder、
        // #captcha、.login-box）全局生效会藏掉本页登录弹窗元素。
        const lowerSel: string = clean.toLowerCase();
        if (clean.length === 0 || clean.length > 200 || seen.has(clean) ||
          isExtendedCosmeticSelector(clean) ||
          lowerSel.includes('captcha') || lowerSel.includes('geetest') ||
          lowerSel.includes('login') || lowerSel.includes('passport') ||
          lowerSel.includes('qrcode') || lowerSel.includes('verify')) {
          continue;
        }
        seen.add(clean);
        selectors.push(clean);
      }
    };
    addAll(COSMETIC_BUILTIN_SELECTORS);
    addAll(s.customCosmeticRules);
    addAll(FilterSourceStore.getInstance().getEnabledCosmeticSelectors());
    if (selectors.length === 0) {
      return;
    }
    let totalLen: number = 0;
    for (const sel of selectors) {
      totalLen += sel.length;
    }
    const cacheKey: string = selectors.length + ':' + totalLen + ':' +
      (selectors[0] ?? '') + ':' + (selectors[selectors.length - 1] ?? '');
    // r942：onPageShow 回到同页且规则未变不重注（<style> 还在文档里）
    if (!force && this.currentUrl === this.cosmeticInjectedUrl &&
      cacheKey === this.cosmeticInjectedKey) {
      return;
    }
    if (cacheKey !== this.cosmeticCacheKey || this.cosmeticJsCache.length === 0) {
      const css: string = selectors.join(',') + '{display:none !important;}';
      const safe: string = css.replace(/\\/g, '\\\\').replace(/'/g, "\\'").replace(/\n/g, ' ');
      // r942：JS 侧 textContent 相同不重写（重写触发全页样式重算）
      this.cosmeticJsCache = `(function(){var st=document.getElementById('__onedm-cosmetic');if(!st){st=document.createElement('style');st.id='__onedm-cosmetic';(document.head||document.documentElement).appendChild(st);}var css='${safe}';if(st.textContent!==css){st.textContent=css;}})();`;
      this.cosmeticCacheKey = cacheKey;
    }
    const js: string = this.cosmeticJsCache;
    try {
      this.webController.runJavaScript(js).catch(() => {});
      this.cosmeticInjectedUrl = this.currentUrl;
      this.cosmeticInjectedKey = cacheKey;
      if (!this.incognito) {
        logInfo(`[r942] 化妆品注入 selectors=${selectors.length} url=${redactUrlForLog(this.currentUrl)}`);
      }
    } catch (e) {
      // 忽略
    }
  }

  /** r181 M-10：视频全屏横屏切换（true=横屏，false=恢复竖屏） */
  private async setVideoOrientation(landscape: boolean): Promise<void> {
    try {
      const win: window.Window = await window.getLastWindow(getContext(this) as common.UIAbilityContext);
      await win.setPreferredOrientation(landscape ? window.Orientation.LANDSCAPE : window.Orientation.PORTRAIT);
      logInfo(`视频方向已切为${landscape ? '横屏' : '竖屏'}`);
    } catch (e) {
      logWarn(`视频横屏切换失败: ${(e as Error).message}`);
    }
  }

  /** r181 M-09：打开页内视频预览（直接播嗅探到的视频地址，不下载） */
  private openVideoPreview(url: string): void {
    if (url.length === 0) { return; }
    this.previewVideoUrl = url;
    this.showVideoPreview = true;
    this.previewUseAvPlayer = /\.m3u8(\?|#|$)/i.test(url) || url.toLowerCase().includes('.m3u8');
    if (this.previewUseAvPlayer) { this.startPreviewAvPlayer(url); }
  }
  private async startPreviewAvPlayer(url: string): Promise<void> {
    await this.releasePreviewAvPlayer();
    try {
      const player: media.AVPlayer = await media.createAVPlayer();
      this.previewAvPlayer = player;
      player.url = url;
      player.on('stateChange', (state: string) => {
        this.previewAvPlaying = state === 'playing';
      });
      player.on('error', () => { this.previewAvPlaying = false; });
      await player.prepare();
      await player.play();
      this.previewAvPlaying = true;
    } catch (e) {
      this.previewAvPlaying = false;
      promptAction.showToast({ message: 'HLS 预览启动失败，可下载后播放' });
    }
  }
  private async togglePreviewAvPlayer(): Promise<void> {
    const player: media.AVPlayer | null = this.previewAvPlayer;
    if (!player) { if (this.previewVideoUrl.length > 0) { this.startPreviewAvPlayer(this.previewVideoUrl); } return; }
    try {
      if (this.previewAvPlaying) { await player.pause(); this.previewAvPlaying = false; }
      else { await player.play(); this.previewAvPlaying = true; }
    } catch (e) {}
  }
  private async releasePreviewAvPlayer(): Promise<void> {
    const player: media.AVPlayer | null = this.previewAvPlayer;
    this.previewAvPlayer = null;
    this.previewAvPlaying = false;
    if (!player) { return; }
    try { await player.stop(); } catch (e) {}
    try { await player.release(); } catch (e) {}
  }
  private closeVideoPreview(): void {
    try { this.previewVideoController.stop(); } catch (e) {}
    this.releasePreviewAvPlayer();
    this.previewUseAvPlayer = false;
    this.showVideoPreview = false;
    this.previewVideoUrl = '';
  }

  /** r182 M-24：允许复制粘贴选择（全局）——设置开着时注入强制选择脚本 */
  private injectSelectionCopyPaste(): void {
    if (!this.controllerReady || (!this.effectiveForceTextSelection() && !this.effectiveForceContextMenu())) {
      return;
    }
    try {
      this.webController.runJavaScript(SELECTION_SCRIPT.replace('__SEL__', this.effectiveForceTextSelection() ? '1' : '0').replace('__CTX__', this.effectiveForceContextMenu() ? '1' : '0')).catch(() => {});
    } catch (e) {
      // 忽略
    }
  }

  /** r182 M-27：全局 Cookie 开关——关着时清掉全部 Cookie（ArkWeb 没有禁 Cookie 的开关，清掉是现有 API 能做的最接近的） */
  private applyCookieSetting(): void {
    if (SettingsStore.getInstance().cookiesEnabled) {
      // r943 登录/验证码域进 ITP 豁免名单：www 页内登录弹窗跨域
      // 请求 passport，智能跟踪防护若开启会拦第三方 Cookie，
      // 二维码/验证码接口随之失败。ITP 默认关，此为防误伤兜底。
      try {
        webview.WebviewController.addIntelligentTrackingPreventionBypassingList(
          ['passport.bilibili.com', 'api.bilibili.com', 'account.bilibili.com', 'www.bilibili.com', 'bilibili.com', 'geetest.com', 'geetest.cn', 'api.geetest.com', 'static.geetest.com']);
      } catch (e) {
        // 忽略：低版本不支持时不影响浏览
      }
      return;
    }
    try {
      webview.WebCookieManager.clearAllCookies();
      logInfo('Cookie 开关已关，已清除全部 Cookie');
    } catch (e) {
      // 忽略
    }
  }

  private undoCloseTab(): void {
    const tab: TabInfo | null = this.lastClosedTab;
    if (tab === null) {
      this.showUndoBar = false;
      return;
    }
    if (this.undoTimerId !== 0) {
      clearTimeout(this.undoTimerId);
      this.undoTimerId = 0;
    }
    const idx: number = Math.min(Math.max(0, this.lastClosedTabIndex), this.tabs.length);
    this.tabs.splice(idx, 0, tab);
    this.tabs = this.tabs.slice();
    if (this.lastClosedWasCurrent) {
      this.currentTabId = tab.id;
      this.currentUrl = tab.url;
      this.addressText = tab.url;
      try {
        this.loadUrlApp(tab.url);
      } catch (e) {
        // 忽略
      }
    }
    if (!this.incognito) { this.saveTabs(); }
    this.lastClosedTab = null;
    this.showUndoBar = false;
  }
}
