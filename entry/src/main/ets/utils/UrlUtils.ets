/**
 * URL 工具（原创实现）
 * 文件名推断与清洗、URL 解析（含 ../ 与协议相对地址）、可下载地址判断、大小格式化。
 */

/**
 * 把文件名清洗成安全的名字：
 * - 去掉路径分隔符与 Windows/ArkTS 都不接受的控制字符（防止 ../ 逃出下载目录）
 * - 去掉开头的点（避免生成隐藏文件 / 保留名）
 * - 合并空白、限制长度（保留扩展名）
 * - 清洗后为空则回退 download
 */
export function sanitizeFileName(name: string): string {
  let n: string = (name ?? '').trim();
  // 路径分隔与控制字符一律换成下划线
  n = n.replace(/[\\/:*?"<>|\u0000-\u001f]/g, '_');
  // 开头的点去掉（..、.hidden 都不留）
  n = n.replace(/^\.+/, '');
  n = n.replace(/\s+/g, ' ').trim();
  const MAX_LEN: number = 120;
  if (n.length > MAX_LEN) {
    const dot: number = n.lastIndexOf('.');
    const ext: string = (dot > 0 && n.length - dot <= 8) ? n.substring(dot) : '';
    n = n.substring(0, MAX_LEN - ext.length) + ext;
  }
  // 只剩点/空白（如“. ..”去前导点后又暴露出“..”）一律回退，守住保留路径名
  if (/^[.\s]*$/.test(n)) {
    return 'download';
  }
  return n;
}

/**
 * 交给 Web 组件加载前，把地址里“不能直接出现”的字符编码掉：非 ASCII（中文、全角符号）和空格。
 * 已经是 %XX 的部分是 ASCII，原样保留，不会二次编码。
 * 例：https://a/b/松本一香?sort=saved → https://a/b/%E6%9D%BE%E6%9C%AC%E4%B8%80%E9%A6%99?sort=saved
 */
export function encodeUrlForLoad(url: string): string {
  const raw: string = (url ?? '').trim();
  if (raw.length === 0) {
    return raw;
  }
  let out: string = '';
  for (let i = 0; i < raw.length; i++) {
    const code: number = raw.charCodeAt(i);
    // 代理对（emoji 等）两个 code unit 一起编码，单独编一个会抛 URIError
    if (code >= 0xD800 && code <= 0xDBFF && i + 1 < raw.length) {
      const next: number = raw.charCodeAt(i + 1);
      if (next >= 0xDC00 && next <= 0xDFFF) {
        out += encodeURIComponent(raw.substring(i, i + 2));
        i++;
        continue;
      }
    }
    if (code > 127) {
      out += encodeURIComponent(raw.charAt(i));
    } else if (code === 0x20) {
      out += '%20';
    } else {
      out += raw.charAt(i);
    }
  }
  return out;
}

/** 从 URL 猜文件名（去掉查询串，URL 解码后清洗） */
export function guessFileName(url: string): string {
  try {
    const clean: string = url.split('?')[0].split('#')[0];
    const parts: string[] = clean.split('/').filter((p: string) => p.length > 0);
    const last: string = parts.length > 0 ? parts[parts.length - 1] : 'download';
    // 纯数字/空名（如 /12345/）也给个可读名
    const decoded: string = decodeURIComponent(last);
    if (decoded.length === 0) {
      return 'download';
    }
    return sanitizeFileName(decoded);
  } catch (e) {
    return 'download';
  }
}

/**
 * 解析相对地址为绝对地址。
 * 支持：绝对地址、协议相对（//host/path）、根相对（/x/y）、查询串（?a=1）、
 * 片段（#x）、以及 ./ 与 ../ 的路径归一化。
 * 之前的实现只做"当前目录 + 相对路径"的字符串拼接，遇到 ../ 或 // 会拼出
 * http://host/a/../b.ts 这种地址，HLS 分片和抓取链接会 404。
 */
export function resolveUrl(base: string, relative: string): string {
  const b: string = (base ?? '').trim();
  const r: string = (relative ?? '').trim();
  if (r.length === 0) {
    return b;
  }
  // 绝对地址
  if (/^[a-zA-Z][a-zA-Z0-9+.\-]*:\/\//.test(r)) {
    return r;
  }
  // 协议相对：//cdn.example.com/a.ts → 沿用 base 的协议
  if (r.startsWith('//')) {
    const m: RegExpExecArray | null = /^([a-zA-Z][a-zA-Z0-9+.\-]*:)/.exec(b);
    return (m ? m[1] : 'https:') + r;
  }
  // 只有片段
  if (r.startsWith('#')) {
    const hashIdx: number = b.indexOf('#');
    return (hashIdx >= 0 ? b.substring(0, hashIdx) : b) + r;
  }
  // 只有查询串
  if (r.startsWith('?')) {
    let t: string = b;
    const h: number = t.indexOf('#');
    if (h >= 0) {
      t = t.substring(0, h);
    }
    const q: number = t.indexOf('?');
    if (q >= 0) {
      t = t.substring(0, q);
    }
    return t + r;
  }
  // 取 base 的 origin + path
  const m: RegExpExecArray | null = /^([a-zA-Z][a-zA-Z0-9+.\-]*:\/\/[^\/?#]+)([^?#]*)/.exec(b);
  if (!m) {
    return r;
  }
  const origin: string = m[1];
  const basePath: string = m[2] && m[2].length > 0 ? m[2] : '/';
  let target: string;
  if (r.startsWith('/')) {
    target = r;
  } else {
    const slash: number = basePath.lastIndexOf('/');
    const dir: string = slash >= 0 ? basePath.substring(0, slash + 1) : '/';
    target = dir + r;
  }
  // 拆出片段与查询串
  const hashIdx: number = target.indexOf('#');
  let tpath: string = hashIdx >= 0 ? target.substring(0, hashIdx) : target;
  const frag: string = hashIdx >= 0 ? target.substring(hashIdx) : '';
  let tquery: string = '';
  const qi: number = tpath.indexOf('?');
  if (qi >= 0) {
    tquery = tpath.substring(qi);
    tpath = tpath.substring(0, qi);
  }
  // 路径归一化：处理 . 与 ..
  const out: string[] = [];
  const parts: string[] = tpath.split('/');
  for (let i = 0; i < parts.length; i++) {
    const p: string = parts[i];
    if (p === '.') {
      continue;
    }
    if (p === '..') {
      if (out.length > 1) {
        out.pop();
      }
      continue;
    }
    if (p === '') {
      if (i === 0 || i === parts.length - 1) {
        out.push('');
      }
      continue;
    }
    out.push(p);
  }
  let path: string = out.join('/');
  if (path.length === 0) {
    path = '/';
  }
  if (!path.startsWith('/')) {
    path = '/' + path;
  }
  return origin + path + tquery + frag;
}

/** 取 URL 的 origin（scheme://host[:port]） */
export function originOf(url: string): string {
  const m: RegExpExecArray | null =
    /^([a-zA-Z][a-zA-Z0-9+.\-]*:\/\/)([^\/?#]+)/.exec((url ?? '').trim());
  if (!m) {
    return '';
  }
  // authority 里的 userinfo（账号密码）不进 origin，避免 Origin 头泄露凭据
  const authority: string = m[2].substring(m[2].lastIndexOf('@') + 1);
  return authority.length > 0 ? m[1] + authority : '';
}

/** 取域名（小写，不含端口），解析失败返回空串 */
export function hostOf(url: string): string {
  const m: RegExpExecArray | null = /^[a-zA-Z][a-zA-Z0-9+.\-]*:\/\/([^\/?#]+)/.exec((url ?? '').trim());
  if (!m) {
    return '';
  }
  const hostPort: string = m[1].substring(m[1].lastIndexOf('@') + 1);
  if (hostPort.startsWith('[')) {
    const close: number = hostPort.indexOf(']');
    if (close < 0) {
      return '';
    }
    return hostPort.substring(1, close).toLowerCase();
  }
  const colon: number = hostPort.indexOf(':');
  return (colon >= 0 ? hostPort.substring(0, colon) : hostPort).toLowerCase();
}

/**
 * 文件名是不是“一串没有意义的哈希/数字”（CDN 常把真实文件名换成 hash）：
 * 纯十六进制、纯数字，或者无分隔符但数字占比很高的长串。
 */
export function isHashLikeName(name: string): boolean {
  const dot: number = name.lastIndexOf('.');
  const base: string = dot > 0 ? name.substring(0, dot) : name;
  if (base.length < 10) {
    return false;
  }
  // 整串就是哈希/数字
  if (/^[0-9a-f]+$/i.test(base)) {
    return true;
  }
  if (/^[0-9]+$/.test(base)) {
    return true;
  }
  // 带前缀/分隔符的：ol_71d3e3c6cc4b89…、abc-<32位hex> 这类
  const segs: string[] = base.split(/[_\-\s.]+/).filter((sg: string) => sg.length > 0);
  let longSegs = 0;
  let hashSegs = 0;
  for (const sg of segs) {
    if (sg.length >= 16) {
      longSegs++;
      if (/^[0-9a-f]+$/i.test(sg)) {
        hashSegs++;
        continue;
      }
      if (/^[A-Za-z0-9]+$/.test(sg)) {
        const digits: number = (sg.match(/[0-9]/g) ?? []).length;
        if (digits / sg.length >= 0.2) {
          hashSegs++;
        }
      }
    }
  }
  if (longSegs > 0 && hashSegs === longSegs) {
    return true;
  }
  // 只有一个短前缀 + 其余全哈希（ol_xxxx、v_xxxx）
  if (hashSegs > 0 && hashSegs >= segs.length - 1) {
    return true;
  }
  // 无分隔符的字母数字混合长串（随机 id 形）
  if (/^[A-Za-z0-9]{10,}$/.test(base) && /[A-Za-z]/.test(base) && /[0-9]/.test(base)) {
    return true;
  }
  // 整串没有分隔符但很长、十六进制字符占比高
  if (/^[A-Za-z0-9]+$/.test(base) && base.length >= 24) {
    const hexChars: number = (base.match(/[0-9a-f]/gi) ?? []).length;
    if (hexChars / base.length >= 0.75) {
      return true;
    }
  }
  return false;
}

/** 文件名是不是“通用占位名”（CDN 用格式/清晰度/码率拼出来的名字，没法读）：
 * 如 mp4_720、360P_360K_69443495_fb、720p。切出来的每一段都只是格式、
 * 清晰度、码率、纯数字或 fb，就当通用名，也用标题兜底（和哈希名同款处理）。 */
/**
 * 两个地址是不是同一个链接（忽略末尾的 /）：拦截时把导航目标和用户刚点的链接 href 对一下，
 * 对上就是用户点的，放行；对不上才是广告跳转。a.href 与 getRequestUrl() 都是绝对地址。
 */
export function sameUrl(a: string, b: string): boolean {
  const norm = (u: string): string => {
    let t: string = u.trim();
    while (t.length > 1 && t.endsWith('/')) {
      t = t.substring(0, t.length - 1);
    }
    return t;
  };
  return norm(a) === norm(b);
}

/**
 * 只比“同一个页面”：忽略查询串与锚点。
 * 谷歌这类站会在 URL 上追加 `&sei=…`、`&ved=…` 之类的参数，用户按返回时目标地址
 * 和返回栈里记的就不完全一样（`sameUrl` 是整串严格比较，会判成不同页面）。
 */
export function samePageUrl(a: string, b: string): boolean {
  const base = (u: string): string => {
    try {
      let s: string = (u ?? '').trim();
      const hash: number = s.indexOf('#');
      if (hash >= 0) {
        s = s.substring(0, hash);
      }
      const q: number = s.indexOf('?');
      if (q >= 0) {
        s = s.substring(0, q);
      }
      s = s.toLowerCase().replace(/^https?:\/\//, '').replace(/^www\./, '');
      while (s.length > 1 && s.endsWith('/')) {
        s = s.substring(0, s.length - 1);
      }
      return s;
    } catch (e) {
      return u;
    }
  };
  const first: string = base(a);
  return first.length > 0 && first === base(b);
}

/** 响应 Content-Type 是不是媒体（m3u8 / DASH / 视频 / 音频）：原版 1DM 用它认流地址， */
/** 不只看 URL 后缀。值可能带参数（;charset=...），先按分号切掉。 */
export function isMediaContentType(contentType: string): boolean {
  if (!contentType || contentType.length === 0) {
    return false;
  }
  const ct: string = contentType.split(';')[0].trim().toLowerCase();
  if (ct.startsWith('video/') || ct.startsWith('audio/')) {
    return true;
  }
  return isM3u8ContentType(ct) || ct === 'application/dash+xml' ||
    ct === 'video/vnd.mpeg.dash.mpd' || ct === 'audio/vnd.mpeg.dash.mpd' ||
    ct === 'video/vnd.3gpp.mpd' || ct === 'audio/vnd.3gpp.mpd';
}

/** Content-Type 是不是 m3u8 清单的 MIME（原版 1DM 的判定表） */
export function isM3u8ContentType(contentType: string): boolean {
  if (!contentType || contentType.length === 0) {
    return false;
  }
  const ct: string = contentType.split(';')[0].trim().toLowerCase();
  return ct === 'application/vnd.apple.mpegurl' || ct === 'application/x-mpegurl' ||
    ct === 'application/vnd.apple.mpegurl.audio' || ct === 'video/x-mpegurl' ||
    ct === 'audio/x-mpegurl' || ct === 'audio/mpegurl' ||
    ct === 'application/mpegurl' || ct === 'application/octet-stream-m3u8';
}

export function isGenericMediaName(name: string): boolean {
  const dot: number = name.lastIndexOf('.');
  const base: string = dot > 0 ? name.substring(0, dot) : name;
  if (base.length === 0) {
    return false;
  }
  const segs: string[] = base.split(/[_\-\s.]+/).filter((sg: string) => sg.length > 0);
  if (segs.length === 0) {
    return false;
  }
  for (const sg of segs) {
    const lower: string = sg.toLowerCase();
    // 格式：mp4 / m3u8 / ts / webm / mkv / mov / avi / flv
    if (['mp4', 'm3u8', 'ts', 'webm', 'mkv', 'mov', 'avi', 'flv'].includes(lower)) {
      continue;
    }
    // 清晰度：720 / 720p / 1080p / 4k
    if (/^\d{3,4}p?$/.test(lower) || lower === '4k') {
      continue;
    }
    // 码率：360k / 1500k
    if (/^\d+k$/.test(lower)) {
      continue;
    }
    // 纯数字
    if (/^\d+$/.test(sg)) {
      continue;
    }
    // CDN 后缀 fb
    if (lower === 'fb') {
      continue;
    }
    // HLS 清单/分片词：master / index / playlist / chunk / seg / segment / media。
    // 主视频的 HLS 清单就叫 master.m3u8、index.m3u8，分片叫 index-v1-a1.ts——
    // 这些词本身没信息，不认出来就一直显示 master.ts、index-v1-a1.ts，主视频认不出名字。
    if (['master', 'index', 'playlist', 'chunk', 'chunks', 'seg', 'segment', 'segments',
      'media'].includes(lower)) {
      continue;
    }
    // HLS 变体号：v1 / v2 / a1 / a2（视频变体/音频变体），也是技术词不是标题
    if (/^[va]\d+$/.test(lower)) {
      continue;
    }
    // 通用名本身：video / vid / movie / film / clip / play / stream / watch。
    // 只有整串都是通用词才算（"video.ts"、"video_720p.mp4"）；"myvideo_2024" 里
    // "myvideo" 不是 "video"，不算，不会误伤真名。
    if (['video', 'vid', 'movie', 'film', 'clip', 'play', 'stream', 'watch',
      'videoplay', 'player'].includes(lower)) {
      continue;
    }
    return false;
  }
  return true;
}

/**
 * r537：文件名是不是「无意义残名」——URL 末段只剩一截代号（如 jd60 清单
 * 地址末段就是个 "v"，推出 "v.ts"），既不是哈希名（太短）也不在通用词的
 * 整段判定里（"v" 不等于 "video"），旧三道判定全漏。判据（通用规则）：
 * ①扩展名前的主名 ≤2 个字符（任何字符都算残名）；②主名整体（小写、整名
 * 匹配）命中通用词表。整名匹配不误伤真名："video2024"、"main-street"
 * 这类带信息的主名不在表内、长度也够，不受影响。命中残名时调用方回退
 * 页面标题命名；标题也拿不到才保留原推导名（见 GrabbedLink 构造注）。
 */
export function isStubMediaName(name: string): boolean {
  const dot: number = name.lastIndexOf('.');
  const base: string = dot > 0 ? name.substring(0, dot) : name;
  if (base.length === 0) {
    return false;
  }
  if (base.length <= 2) {
    return true;
  }
  const lower: string = base.toLowerCase();
  return ['v', 'video', 'vid', 'index', 'playlist', 'master', 'stream', 'play',
    'player', 'media', 'movie', 'clip', 'film', 'watch', 'hls', 'main', 'file',
    'download', 'live', 'seg', 'segment', 'chunk', 'src', 'source'].includes(lower);
}

/**
 * 哈希型文件名没法读，用它兜底：站点名 + 清晰度 + 时间。
 * 例：pornhub_720p_084432.ts
 */
/** URL 的 4 位短码：同一次抓取里区分同名项（确定性，不随机） */
function shortUrlTag(url: string): string {
  let h: number = 0;
  for (let i = 0; i < url.length; i++) {
    h = (h * 31 + url.charCodeAt(i)) >>> 0;
  }
  const s: string = h.toString(16);
  return s.length >= 4 ? s.substring(s.length - 4) : s.padStart(4, '0');
}

/**
 * r538：解码 HTML 实体。标题多取自原始 HTML（<title>/og:title 的正则抠取不解码），
 * `&#039;`、`&amp;` 这类实体会原样进文件名（真机实证：Hashimoto&#039;.ts）。
 * 顺序有讲究：数字实体先、命名实体次之、`&amp;` 必须最后——否则 `&amp;#039;`
 * （字面文本 "&#039;"）会被二次解码成引号。非法码点（0 / 超界 / 代理区）不替换。
 */
function entityChar(cp: number, raw: string): string {
  if (!(cp > 0 && cp <= 0x10FFFF) || (cp >= 0xD800 && cp <= 0xDFFF)) {
    return raw;
  }
  if (cp <= 0xFFFF) {
    return String.fromCharCode(cp);
  }
  const v: number = cp - 0x10000;
  return String.fromCharCode(0xD800 + (v >> 10), 0xDC00 + (v & 0x3FF));
}

function decodeHtmlEntities(text: string): string {
  if (!text || text.indexOf('&') < 0) {
    return text ?? '';
  }
  let out: string = text.replace(/&#x([0-9a-fA-F]{1,6});/g, (m: string, hex: string): string => {
    return entityChar(parseInt(hex, 16), m);
  });
  out = out.replace(/&#(\d{1,7});/g, (m: string, dec: string): string => {
    return entityChar(parseInt(dec, 10), m);
  });
  out = out.replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&nbsp;/g, ' ');
  out = out.replace(/&amp;/g, '&');
  return out;
}

/** 页面标题转成可用的文件名前缀（去非法字符、限长） */
export function titleAsPrefix(title: string): string {
  if (!title) {
    return '';
  }
  let t: string = sanitizeFileName(decodeHtmlEntities(title.trim()));
  t = t.replace(/\s+/g, ' ').trim();
  // 太短或没意义的标题（Video / Pornhub / 新标签页…）交给站点名兜底
  if (t.length < 3 || t === 'download') {
    return '';
  }
  const generic: string[] = ['video', 'videos', 'pornhub', 'home', 'untitled', 'new tab',
    'newtab', '无标题', '视频', '新标签页', '首页', 'google'];
  if (generic.includes(t.toLowerCase())) {
    return '';
  }
  // 加载占位标题（Cloudflare / 还没加载完的页）：整串比对认不出来（"Wait a moment, loading..."），
  // 按子串认。MissAV 这类站嗅探时标题还是占位，不认就把占位写进文件名。
  const lowerT: string = t.toLowerCase();
  const placeholders: string[] = ['wait a moment', 'just a moment', 'checking your browser',
    'attention required', 'please wait', '请稍候', '正在加载', '加载中'];
  for (const ph of placeholders) {
    if (lowerT.includes(ph)) {
      return '';
    }
  }
  if (/^loading\.?\.?\.?$/.test(lowerT)) {
    return '';
  }
  if (t.length > 50) {
    t = t.substring(0, 50).trim();
  }
  return t;
}

/**
 * 取可注册域（最后两段）：www.missav.ws 与 missav.ws 视为同站，missav.ws 与 ad.com 视为跨站。
 * 点播放跳广告站的拦截就靠它判跨站。
 */
/**
 * 跳转器里包的真实目标地址：/pop?url=https%3A%2F%2Fad.com 这类站内跳转器，
 * 域名是本站（missav.ws），真正的广告站在 url= 参数里。解出来交给调用方判跨站。
 * 认常见的参数名；值不是 http(s) 开头的就不算。
 */
export function redirectorTarget(url: string): string {
  try {
    const q: number = (url ?? '').indexOf('?');
    if (q < 0) {
      return '';
    }
    const query: string = url.substring(q + 1).split('#')[0];
    const params: string[] = query.split('&');
    // q：谷歌搜索结果的跳转器 /url?q=目标地址（只认值是 http(s) 开头的，搜索框的 q=关键词不受影响）
    const keys: string[] = ['url', 'u', 'target', 'redirect', 'to', 'dest', 'destination', 'link', 'q'];
    for (const kv of params) {
      const eq: number = kv.indexOf('=');
      if (eq <= 0) {
        continue;
      }
      const k: string = kv.substring(0, eq).toLowerCase();
      if (!keys.includes(k)) {
        continue;
      }
      let v: string = kv.substring(eq + 1);
      try {
        v = decodeURIComponent(v);
      } catch (e) {
        // 解码失败就用原值
      }
      if (v.toLowerCase().startsWith('http://') || v.toLowerCase().startsWith('https://')) {
        return v;
      }
    }
  } catch (e) {
    // 忽略
  }
  return '';
}

/** 常见二级公共后缀（co.uk/com.cn 等）与托管平台后缀：可注册域名要多取一段 */
const TWO_LEVEL_PUBLIC_SUFFIXES: string[] = [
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
  'gov.my', 'com.tr', 'net.tr', 'org.tr', 'edu.tr', 'gov.tr',
  'github.io', 'gitlab.io', 'blogspot.com', 'wordpress.com', 'herokuapp.com', 'netlify.app',
  'vercel.app', 'pages.dev', 'workers.dev', 'firebaseapp.com'
];

/**
 * host 的可注册域名（站点）：二级公共后缀（a.co.uk → a.co.uk）多取一段，
 * IPv4 按完整地址、IPv6（含冒号）原样返回，避免不同站点被判同站。
 */
export function registrableDomain(host: string): string {
  const h: string = (host ?? '').trim().toLowerCase();
  if (h.includes(':')) {
    return h;
  }
  const parts: string[] = h.split('.').filter((p: string) => p.length > 0);
  if (parts.length === 4 && parts.every((p: string) => /^\d+$/.test(p) && Number(p) <= 255)) {
    return h;
  }
  if (parts.length <= 2) {
    return parts.join('.');
  }
  const lastTwo: string = parts.slice(-2).join('.');
  if (TWO_LEVEL_PUBLIC_SUFFIXES.includes(lastTwo)) {
    return parts.slice(-3).join('.');
  }
  return lastTwo;
}

/** host 是否等于 suffix 或是其子域（两者均须非空；调用方负责小写化） */
export function hostMatchesSuffix(host: string, suffix: string): boolean {
  return host.length > 0 && suffix.length > 0 &&
    (host === suffix || host.endsWith('.' + suffix));
}

/** host 是否命中任一后缀（见 hostMatchesSuffix） */
export function hostMatchesAny(host: string, suffixes: string[]): boolean {
  for (const suffix of suffixes) {
    if (hostMatchesSuffix(host, suffix)) {
      return true;
    }
  }
  return false;
}

/** 请求头名是否敏感（凭据类）：跨站转发/日志/规则 extraHeaders 都要剥掉 */
export function isSensitiveHeaderName(name: string): boolean {
  const n: string = (name ?? '').trim().toLowerCase();
  if (n === 'cookie' || n === 'cookie2' || n === 'authorization' ||
    n === 'proxy-authorization' || n === 'authentication' || n === 'x-api-key' ||
    n === 'api-key' || n === 'x-auth-token' || n === 'auth-token' ||
    n === 'x-access-token' || n === 'access-token' || n === 'x-session-id' ||
    n === 'x-csrf-token' || n === 'x-xsrf-token') {
    return true;
  }
  return n.indexOf('token') >= 0 || n.indexOf('secret') >= 0 ||
    n.indexOf('password') >= 0 || n.endsWith('-auth') || n.indexOf('auth-') === 0;
}

export function fallbackMediaName(url: string, isHls: boolean, title?: string): string {
  const host: string = hostOf(url);
  // 站点名：CDN 域名（ev-h.phncdn.com）直接取一级域会得到 "phncdn" 这种没意义的名字，
  // 常见 CDN 做一次映射，其余取可注册域名的第二段（example.com → example）
  let site: string = 'video';
  if (host.includes('pornhub') || host.includes('phncdn')) {
    site = 'pornhub';
  } else if (host.includes('xhcdn') || host.includes('xhamster')) {
    site = 'xhamster';
  } else if (host.includes('xvideos') || host.includes('xv-cdn')) {
    site = 'xvideos';
  } else if (host.length > 0) {
    const parts: string[] = host.replace(/^www\./, '').split('.');
    site = parts.length >= 2 ? parts[parts.length - 2] : parts[0];
  }
  if (site.length === 0) {
    site = 'video';
  }
  const q: RegExpExecArray | null = /(\d{3,4})[pP]/.exec(url);
  const quality: string = q ? `_${q[1]}p` : '';
  const ext: string = isHls ? '.ts' : '.mp4';
  // 有网页标题就用标题（更像人话），并加 4 位 URL 短码避免同页多条重名；没有才退回站点名+时间
  const prefix: string = titleAsPrefix(title ?? '');
  if (prefix.length > 0) {
    return `${prefix}${quality}_${shortUrlTag(url)}${ext}`;
  }
  const now: Date = new Date();
  const p2 = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
  const stamp: string = `${p2(now.getHours())}${p2(now.getMinutes())}${p2(now.getSeconds())}`;
  return `${site}${quality}_${stamp}${ext}`;
}

/**
 * r464：HLS 清单文件名是不是“技术名”（hls、hls-1080p-8a92c 这类 CDN 拼出来的名字）：
 * 切出来的每一段都只是 hls/清单词、格式、清晰度、码率、变体号、纯数字或短 hex 标签
 * （8a92c、79cce、102eb——带数字的 4~8 位十六进制），整名就没有任何标题信息。
 * 只给 HLS 命名用：这类名字和哈希名/通用名一样没法读，有页面标题时按标题命名。
 * 非 HLS 的判定不走这里（isGenericMediaName / isHashLikeName 的口径一律不动）。
 */
export function isHlsTechName(name: string): boolean {
  const dot: number = name.lastIndexOf('.');
  const base: string = dot > 0 ? name.substring(0, dot) : name;
  if (base.length === 0) {
    return false;
  }
  const segs: string[] = base.split(/[_\-\s.]+/).filter((sg: string) => sg.length > 0);
  if (segs.length === 0) {
    return false;
  }
  for (const sg of segs) {
    const lower: string = sg.toLowerCase();
    if (['hls', 'master', 'index', 'playlist', 'chunk', 'chunks', 'seg', 'segment', 'segments',
      'media', 'video', 'vid', 'movie', 'film', 'clip', 'play', 'stream', 'watch', 'player',
      'live', 'main', 'file', 'mp4', 'm3u8', 'ts', 'webm', 'mkv', 'mov', 'avi', 'flv',
      'fb',
      // r714：编解码/分辨率占位段（xhamster 变体名如 144p.h264.mp4、_TPL_.h264.mp4）——
      // 这些是技术标识不是真名，漏了会让变体名对不上正片标题。
      'h264', 'h265', 'h266', 'hevc', 'avc', 'av1', 'vp9', 'x264', 'x265',
      'tpl', 'template', 'init'].includes(lower)) {
      continue;
    }
    // 清晰度：720 / 720p / 1080p / 4k；分辨率：850x480 / 1280x720
    if (/^\d{3,4}p?$/.test(lower) || lower === '4k' || /^\d{2,4}x\d{2,4}$/i.test(lower)) {
      continue;
    }
    // 码率：360k / 1500k
    if (/^\d+k$/.test(lower)) {
      continue;
    }
    // 纯数字
    if (/^\d+$/.test(sg)) {
      continue;
    }
    // 变体号：v1 / a1
    if (/^[va]\d+$/.test(lower)) {
      continue;
    }
    // 短 hex 标签：8a92c / 79cce / 102eb（全是十六进制字符且带数字，真实单词如 cafe/dead 无数字不误伤）
    if (/^[0-9a-f]{4,8}$/i.test(sg) && /\d/.test(sg)) {
      continue;
    }
    return false;
  }
  return true;
}

/** 地址里的画质标（如 1080P），取不到返回空串 */
function urlQualityLabel(url: string): string {
  const m: RegExpExecArray | null = /(\d{3,4})[pP]/.exec(url ?? '');
  return m ? `${m[1]}P` : '';
}

/**
 * r464：主清单正文里“实际会下到的档”的画质标：与 HlsDownloader.pickBestVariant 同规则
 * （按 BANDWIDTH 选最高变体），画质取该变体的 RESOLUTION 高（如 1920x1080 → 1080P），
 * 没有 RESOLUTION 就取变体地址里的 1080p 这类标记；都取不到返回空串。
 */
function masterVariantQuality(playlistText: string): string {
  if (!playlistText || !playlistText.includes('#EXT-X-STREAM-INF')) {
    return '';
  }
  const lines: string[] = playlistText.split('\n').map((l: string) => l.trim());
  let bestBandwidth = -1;
  let bestQuality = '';
  for (let i = 0; i < lines.length; i++) {
    if (!lines[i].startsWith('#EXT-X-STREAM-INF')) {
      continue;
    }
    const bwMatch: RegExpExecArray | null = /BANDWIDTH=(\d+)/.exec(lines[i]);
    const bandwidth: number = bwMatch ? parseInt(bwMatch[1], 10) : 0;
    let quality = '';
    const resMatch: RegExpExecArray | null = /RESOLUTION=(\d+)x(\d+)/.exec(lines[i]);
    if (resMatch) {
      quality = `${resMatch[2]}P`;
    } else {
      for (let j = i + 1; j < lines.length; j++) {
        const uriLine: string = lines[j];
        if (uriLine.length > 0 && !uriLine.startsWith('#')) {
          quality = urlQualityLabel(uriLine);
          break;
        }
      }
    }
    if (bandwidth > bestBandwidth) {
      bestBandwidth = bandwidth;
      bestQuality = quality;
    }
  }
  return bestQuality;
}

/**
 * r464：HLS 按页面标题命名的文件名（标题来源与 MP4 候选的标题兜底同一套 titleAsPrefix）。
 * 主视频（★）就用标题本身、不加后缀（主视频只有一个，不会重名）；
 * 其余档在标题后加画质后缀（如 -1080P）防同页多档互撞：画质先取地址里的标记，
 * 主清单地址里没有，就按主清单正文里实际会下到的档取。
 * 标题不可用（空/占位/通用词）返回空串，调用方回退原有命名行为。
 */
export function hlsTitleFileName(url: string, title: string, playlistText: string, isPrimary: boolean, selfQuality: number = 0): string {
  const prefix: string = titleAsPrefix(title ?? '');
  if (prefix.length === 0) {
    return '';
  }
  if (isPrimary) {
    return `${prefix}.ts`;
  }
  // r714：优先用变体自身画质档（如 720p.h264.mp4.ts 的 720）——master URL 里常含
  // 完整 multi=...144p,...,1080p，urlQualityLabel 只取第一个会全变 144P。
  let quality: string = selfQuality > 0 ? `${selfQuality}P` : urlQualityLabel(url);
  if (quality.length === 0) {
    quality = masterVariantQuality(playlistText ?? '');
  }
  return quality.length > 0 ? `${prefix}-${quality}.ts` : `${prefix}.ts`;
}

/** 字节数转可读字符串，如 1.5 MB */
export function formatSize(bytes: number): string {
  if (bytes < 0) {
    return '未知';
  }
  if (bytes < 1024) {
    return `${bytes} B`;
  }
  if (bytes < 1024 * 1024) {
    return `${(bytes / 1024).toFixed(1)} KB`;
  }
  if (bytes < 1024 * 1024 * 1024) {
    return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
  }
  return `${(bytes / (1024 * 1024 * 1024)).toFixed(2)} GB`;
}

/** 是否为可下载地址（按扩展名 + m3u8/mp4 等媒体后缀） */
export function isDownloadableUrl(url: string, extraTypes: string = ''): boolean {
  const lower: string = url.split('?')[0].toLowerCase();
  if (/\.(zip|rar|7z|apk|pdf|epub|mp3|mp4|m4a|mkv|avi|mov|webm|m3u8|jpg|jpeg|png|gif|webp|doc|docx|xls|xlsx|ppt|pptx|exe|dmg|iso|torrent|vtt|srt|ass|flac|wav|ogg|m4v|ts)$/.test(lower)) {
    return true;
  }
  // 用户在设置里加的附加嗅探文件类型（如 flac,zip）
  const extras: string[] = extraTypes.split(',').map((s: string) => s.trim().toLowerCase()).filter((s: string) => s.length > 0);
  for (const ext of extras) {
    if (lower.endsWith(`.${ext}`)) {
      return true;
    }
  }
  return false;
}

/**
 * 是否为 X / Twitter 推文页链接（x.com 或 twitter.com 的 /status/<id> 地址）。
 * 推文页本身是网页、不是视频文件：直接下载只会拿到 HTML，而且 X 的视频数据不在服务端 HTML 里（JS 渲染后才走接口拉），光靠拉网页解析拿不到直链。
 * 这种链接要走浏览器打开、等视频加载后点放大镜抓取。
 */
export function isTwitterStatusUrl(url: string): boolean {
  const lower: string = url.trim().toLowerCase();
  return /^(https?:\/\/)?(www\.|mobile\.)?(x\.com|twitter\.com)\/[^\/\s]+\/status\/\d+/.test(lower);
}

/**
 * r339：把 FTP 新建下载弹窗的三个输入拼成最终下载地址。
 * 地址必须是 ftp:// 开头、带主机和文件名（aria2 要求 FTP 地址里含文件路径，
 * 只给目录下不了）；用户名填了就把用户名/密码百分号编码后嵌进 authority
 * （aria2 靠地址里的 userinfo 登录 FTP，桥接层没有单独的凭据通道），
 * 地址里原本带的 userinfo 会被表单里的用户名覆盖；用户名留空 = 匿名，
 * 地址原样通过（含用户直接粘贴的完整 ftp://user:pass@host/file）。
 * 拼不出合法地址返回空串，调用方据此提示。
 */
export function buildFtpUri(address: string, user: string, pass: string): string {
  const addr: string = address.trim();
  if (addr.length < 9 || addr.substring(0, 6).toLowerCase() !== 'ftp://') {
    return '';
  }
  const rest: string = addr.substring(6);
  const slash: number = rest.indexOf('/');
  if (slash <= 0) {
    return ''; // 没有主机或没有路径
  }
  let authority: string = rest.substring(0, slash);
  const path: string = rest.substring(slash);
  const fileName: string = path.substring(path.lastIndexOf('/') + 1);
  if (fileName.length === 0) {
    return ''; // 路径以 / 结尾，只有目录没有文件名
  }
  const u: string = user.trim();
  if (u.length === 0) {
    return 'ftp://' + rest;
  }
  const at: number = authority.lastIndexOf('@');
  if (at >= 0) {
    authority = authority.substring(at + 1);
  }
  if (authority.length === 0) {
    return '';
  }
  let cred: string = encodeURIComponent(u);
  if (pass.length > 0) {
    cred += ':' + encodeURIComponent(pass);
  }
  return 'ftp://' + cred + '@' + authority + path;
}

/**
 * r339：展示用地址脱敏——authority 里带密码（scheme://user:pass@host/...）时
 * 把密码段换成 ***，用户名保留。只用于界面展示，任务记录里的原地址不动
 * （续传/重下还要靠它登录）。没有密码段的地址原样返回。
 */
export function maskUrlPassword(url: string): string {
  const schemeEnd: number = url.indexOf('://');
  if (schemeEnd < 0) {
    return url;
  }
  const authStart: number = schemeEnd + 3;
  const slash: number = url.indexOf('/', authStart);
  const authEnd: number = slash < 0 ? url.length : slash;
  const authority: string = url.substring(authStart, authEnd);
  const at: number = authority.lastIndexOf('@');
  if (at < 0) {
    return url;
  }
  const userinfo: string = authority.substring(0, at);
  const colon: number = userinfo.indexOf(':');
  if (colon < 0) {
    return url;
  }
  return url.substring(0, authStart) + userinfo.substring(0, colon) + ':***' +
    url.substring(authStart + at);
}

export function hostnameOf(url: string): string {
  let raw: string = (url ?? '').trim();
  if (raw.length === 0 || /[\s\\]/.test(raw)) {
    return '';
  }
  if (raw.startsWith('//')) {
    raw = `https:${raw}`;
  }
  const schemeMatch: RegExpExecArray | null = /^https?:\/\//i.exec(raw);
  if (!schemeMatch) {
    return '';
  }
  let authority: string = raw.substring(schemeMatch[0].length);
  const cut: number = authority.search(/[/?#]/);
  if (cut >= 0) {
    authority = authority.substring(0, cut);
  }
  const at: number = authority.lastIndexOf('@');
  if (at >= 0) {
    authority = authority.substring(at + 1);
  }
  if (authority.length === 0) {
    return '';
  }
  let host: string = '';
  let port: string = '';
  if (authority.startsWith('[')) {
    const close: number = authority.indexOf(']');
    if (close < 0) {
      return '';
    }
    host = authority.substring(0, close + 1).toLowerCase();
    if (!/^[0-9a-fA-F:.]+$/.test(host.substring(1, close))) {
      return '';
    }
    const rest: string = authority.substring(close + 1);
    if (rest.length > 0) {
      if (!rest.startsWith(':') || rest.length === 1) {
        return '';
      }
      port = rest.substring(1);
    }
  } else {
    const colon: number = authority.indexOf(':');
    if (colon >= 0) {
      host = authority.substring(0, colon);
      port = authority.substring(colon + 1);
      if (port.length === 0) {
        return '';
      }
    } else {
      host = authority;
    }
    host = host.toLowerCase();
    if (host.endsWith('.')) {
      host = host.substring(0, host.length - 1);
    }
    if (host.length === 0 || host.length > 253) {
      return '';
    }
    for (const label of host.split('.')) {
      if (!/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label)) {
        return '';
      }
    }
  }
  if (port.length > 0 && (!/^[0-9]{1,5}$/.test(port) || parseInt(port, 10) > 65535)) {
    return '';
  }
  return host;
}

/** 凭据归属站点（可注册域名）；r751 为 registrableDomain 的转发 */
export function credentialSiteOf(host: string): string {
  return registrableDomain(host);
}

/**
 * 两个 http/https 地址是否同站：主机名相同，或可注册域名相同
 * （IP / 无点主机名只认完全相同）。
 */
export function sameSiteUrl(a: string, b: string): boolean {
  const hostA: string = hostnameOf(a);
  const hostB: string = hostnameOf(b);
  if (hostA.length === 0 || hostB.length === 0) {
    return false;
  }
  if (!/^https?:\/\//i.test((a ?? '').trim()) || !/^https?:\/\//i.test((b ?? '').trim())) {
    return false;
  }
  if (hostA === hostB) {
    return true;
  }
  if (/^[0-9.]+$/.test(hostA) || /^[0-9.]+$/.test(hostB) ||
    hostA.indexOf('.') < 0 || hostB.indexOf('.') < 0) {
    return false;
  }
  return credentialSiteOf(hostA) === credentialSiteOf(hostB);
}
