/**
 * r401：失败任务重试前「重抓新鲜直链」的隐藏 Web 宿主（首页与任务详情页共用）。
 *
 * 背景：浏览器抓取的视频任务用的是带签名的 MP4 直链，签名过期后点重试、
 * 拿旧链接必然再失败一遍。本组件在重试前先把任务的来源页（task.referer，
 * 派发时存的就是抓取页面的完整地址）在隐藏 Web 里重新跑一遍，按
 * BrowserLite.collectDomVideoSources 的同款 DOM 读法读出播放器 JS 设上去的
 * <video> 当前地址，挑一条新鲜直链回给调用方；调用方拿到才换链重试，
 * 拿不到就停下、不许回退旧链接。
 *
 * 挂载与时序照 TaskDialogs 里 ShareParseDialog 的常驻隐藏 Web（r315 起的
 * 写法）：Web 常驻挂载、控制器只建一个长期持有，onControllerAttached 只
 * 登记就绪、不发导航；导航由 regrab() 在控制器就绪后按需 loadUrl，并带
 * 一次 about:blank 安全网重发。Web 用 position 绝对定位 + 固定 360×720vp
 * 脱离父容器尺寸测量，透明且不接手势，用户看不见它。
 *
 * r751 增量（审查表 RegrabHost ✅4 + r661 ✅1，按反汇编恢复）：
 * - 每次重抓分配递增代号 gen，异步 DOM 回调/定时器/收尾一律校验代号
 *   （isCurrent），上一次超时后的迟到回调不再串扰下一次（:202）；
 * - 选链取消「唯一候选无条件兜底」：候选必须与旧链同路径，且旧链带
 *   身份参数（id/vid/file_id 等）时身份参数须逐项一致；旧链是通用
 *   路径（/play、/video/index.m3u8 这类）且无身份参数时，还要求同
 *   host 且候选不带身份参数（:277）；
 * - 首轮候选不匹配不再立即失败，与空候选一样走 5 轮宽限再判（:215）；
 * - onPageBegin/onPageEnd 校验导航地址（navUrlAccepted/stripFrag 规范
 *   化比较）：about:blank 与上次导航的迟到事件不再标记加载完成，
 *   目标导航开始后才接受重定向后的地址（:342，r661）；
 * - DOM 脚本追加 performance 资源条目扫描、文本扫描同时收 .mp4；
 * - 主文档加载错误不再判死（只记日志继续轮询，等超时收尾）；
 * - loadUrl 同步抛错计数，连续 3 次判「原页面打开失败」；安全网重发
 *   只在导航发出满 3 秒后触发。
 * 注：审查表 :273 称「排除与 oldUrl 完全相同的候选」，但 r751 反汇编
 * pickCandidate 首分支为「去锚点后与旧链完全相同即返回该候选」，与
 * 审查表不一致——本版按反汇编恢复并在此标注，待协调者裁定。
 */
import webview from '@ohos.web.webview';
import { WebNetErrorList } from '@ohos.web.netErrorList';
import { logInfo, logWarn } from '../utils/Logger';

/** 重抓结果：ok=true 时 newUrl 为新鲜直链；ok=false 时 reason 是给用户看的原因 */
export interface RegrabResult {
  ok: boolean;
  newUrl: string;
  reason: string;
}

/** 重抓函数签名（宿主经 registerRegrab 交给挂载方，与 ShareParseDialog 的 registerWebExtractor 同款） */
export type RegrabFn = (referer: string, oldUrl: string) => Promise<RegrabResult>;

/**
 * DOM 读源脚本：与 BrowserLite.collectDomVideoSources 的脚本同源——
 * 每个 <video> 取 currentSrc/src，其内 <source> 取 src，同源 iframe 也扫。
 * 返回 JSON 字符串数组（未过滤，过滤与解包在 ArkTS 侧做，与浏览器侧同口径）。
 *
 * r474 追加一层页面文本扫描：有些站的播放器把 m3u8 清单地址写在页面
 * 脚本/JSON 里、<video> 上读不到（blob 播法），故再扫一遍整页 innerHTML
 * 里明文出现的 http(s) 地址，去查询串后以 .m3u8 结尾的并入同一候选数组
 * （innerHTML 序列化会把 & 写成 &amp;，先还原再交回）。类型过滤仍在
 * ArkTS 侧 parseCandidates 做，非 m3u8 任务不会收到这批候选。
 * r751：文本扫描同时收 .mp4（分隔符补 \n\r\t），再追加一层
 * performance.getEntriesByType('resource') 资源条目扫描（播放器实际
 * 拉过的 mp4/m3u8 地址，DOM 上读不到时靠它）。
 */
const REGRAB_DOM_SCRIPT: string = `(function(){var out=[];` +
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
  `try{var html=document.documentElement.innerHTML||'';var pos=0;` +
  `while(true){var hs=html.indexOf('http',pos);if(hs<0){break;}` +
  `var he=hs;while(he<html.length){var hc=html.charAt(he);` +
  `if(hc===' '||hc==='"'||hc==="'"||hc==='<'||hc==='>'||hc===String.fromCharCode(92)||hc===String.fromCharCode(10)||hc===String.fromCharCode(13)||hc===String.fromCharCode(9)){break;}he++;}` +
  `var hu=html.substring(hs,he).split('&amp;').join('&');` +
  `var hp=hu.split('?')[0].split('#')[0].toLowerCase();` +
  `if((hu.indexOf('http://')===0||hu.indexOf('https://')===0)&&(hp.endsWith('.m3u8')||hp.endsWith('.mp4'))){out.push(hu);}` +
  `pos=he>hs?he:hs+4;}}catch(e){}` +
  `try{var es=performance.getEntriesByType('resource');` +
  `for(var pi=0;pi<es.length;pi++){var pu=es[pi].name||'';` +
  `var pp=pu.split('?')[0].split('#')[0].toLowerCase();` +
  `if(pp.endsWith('.mp4')||pp.endsWith('.m3u8'))out.push(pu);}}catch(e){}` +
  `return JSON.stringify(out);})()`;

/** 去掉查询串与锚点 */
function rgStripQuery(url: string): string {
  let end: number = url.length;
  const q: number = url.indexOf('?');
  if (q >= 0 && q < end) {
    end = q;
  }
  const h: number = url.indexOf('#');
  if (h >= 0 && h < end) {
    end = h;
  }
  return url.substring(0, end);
}

/** r751：只去掉锚点（保留查询串，身份参数比较靠它） */
function rgStripFragment(url: string): string {
  const h: number = url.indexOf('#');
  return h >= 0 ? url.substring(0, h) : url;
}

/** 取 URL 的路径段（scheme://host 之后的部分，已去查询串）；解析不出时退回整串去查询串 */
function rgPathOf(url: string): string {
  const bare: string = rgStripQuery(url);
  const schemeEnd: number = bare.indexOf('://');
  if (schemeEnd < 0) {
    return bare;
  }
  const slash: number = bare.indexOf('/', schemeEnd + 3);
  return slash >= 0 ? bare.substring(slash) : '/';
}

/** r751：取 URL 的 host[:port]（小写、去 userinfo）；解析不出回空串 */
function rgHostOf(url: string): string {
  const bare: string = rgStripQuery(url);
  const schemeEnd: number = bare.indexOf('://');
  let start: number = 0;
  if (schemeEnd >= 0) {
    start = schemeEnd + 3;
  } else if (bare.startsWith('//')) {
    start = 2;
  } else {
    return '';
  }
  const slash: number = bare.indexOf('/', start);
  const authority: string = slash >= 0 ? bare.substring(start, slash) : bare.substring(start);
  const at: number = authority.lastIndexOf('@');
  const host: string = at >= 0 ? authority.substring(at + 1) : authority;
  return host.toLowerCase();
}

/** r751：查询参数名是否属「媒体身份」类（同路径不同 id 即不同资源） */
function rgIsIdentityKey(key: string): boolean {
  return key === 'id' || key === 'vid' || key === 'video_id' || key === 'videoid' ||
    key === 'file_id' || key === 'fileid' || key === 'media_id' || key === 'mediaid' ||
    key === 'content_id' || key === 'asset_id' || key === 'resource_id' ||
    key === 'v' || key === 'video' || key === 'file' || key === 'media' ||
    key === 'name' || key === 'filename';
}

/** r751：抽 URL 查询串里的身份参数（key 小写 → 值列表，保序） */
function rgIdentityParams(url: string): Map<string, string[]> {
  const out: Map<string, string[]> = new Map<string, string[]>();
  const bare: string = rgStripFragment(url);
  const q: number = bare.indexOf('?');
  if (q < 0 || q + 1 >= bare.length) {
    return out;
  }
  const pairs: string[] = bare.substring(q + 1).split('&');
  for (const pair of pairs) {
    if (pair.length === 0) {
      continue;
    }
    const eq: number = pair.indexOf('=');
    const key: string = (eq >= 0 ? pair.substring(0, eq) : pair).toLowerCase();
    if (!rgIsIdentityKey(key)) {
      continue;
    }
    const value: string = eq >= 0 ? pair.substring(eq + 1) : '';
    const existing: string[] | undefined = out.get(key);
    if (existing !== undefined) {
      existing.push(value);
    } else {
      out.set(key, [value]);
    }
  }
  return out;
}

/** r751：候选身份参数是否完整覆盖旧链的（逐 key 值列表逐项一致） */
function rgIdentityMatches(oldParams: Map<string, string[]>,
  candParams: Map<string, string[]>): boolean {
  let ok: boolean = true;
  oldParams.forEach((values: string[], key: string) => {
    if (!ok) {
      return;
    }
    const cand: string[] | undefined = candParams.get(key);
    if (cand === undefined || cand.length !== values.length) {
      ok = false;
      return;
    }
    for (let i: number = 0; i < values.length; i++) {
      if (cand[i] !== values[i]) {
        ok = false;
        return;
      }
    }
  });
  return ok;
}

/**
 * r751：路径是否「通用」（段数 ≤2，或末段文件名是 play/video/stream
 * 这类不带资源标识的名字）——通用路径本身认不出是哪条资源，选链时
 * 要额外靠 host 与身份参数把关。
 */
function rgIsGenericPath(path: string): boolean {
  const segments: string[] = path.split('/');
  let count: number = 0;
  let last: string = '';
  for (const seg of segments) {
    if (seg.length > 0) {
      count++;
      last = seg;
    }
  }
  if (count <= 2) {
    return true;
  }
  const dot: number = last.lastIndexOf('.');
  const base: string = (dot > 0 ? last.substring(0, dot) : last).toLowerCase();
  return base === 'play' || base === 'video' || base === 'stream' || base === 'media' ||
    base === 'index' || base === 'master' || base === 'playlist' || base === 'file' ||
    base === 'download' || base === 'movie' || base === 'output' || base === 'source';
}

@Component
export struct RegrabHost {
  /** 挂载方接收重抓函数的回调（aboutToAppear 时登记） */
  registerRegrab: (fn: RegrabFn) => void = () => {};
  private webController: webview.WebviewController = new webview.WebviewController();
  /** 控制器已挂载（onControllerAttached 已回） */
  private webAttached: boolean = false;
  /** 本次重抓进行中（同时只跑一次） */
  private busy: boolean = false;
  /** 本次重抓是否已收尾 */
  private settled: boolean = true;
  private targetReferer: string = '';
  /** r751：目标导航已开始（onPageBegin 命中目标地址后置位，之后才
   * 接受重定向后的地址，见 navUrlAccepted） */
  private navBegun: boolean = false;
  private oldUrl: string = '';
  /** 目标导航是否已发出 */
  private loadIssued: boolean = false;
  /** r751：目标导航发出时刻（安全网重发满 3 秒才触发） */
  private loadIssuedAt: number = 0;
  /** r751：loadUrl 同步抛错次数（连续 3 次判打开失败） */
  private loadFailCount: number = 0;
  /** 安全网是否已重发过一次导航（最多一次） */
  private reloadIssued: boolean = false;
  /** 目标页是否已 pageEnd（pageEnd 前读 DOM 必为空，不计空轮） */
  private pageEnded: boolean = false;
  /** pageEnd 后连续读到空/不匹配候选的轮数（播放器设 src 有延迟，给约 4 秒宽限） */
  private emptyPolls: number = 0;
  /** r751：在飞的 DOM 读取令牌（0 = 无在飞读取，防轮询重叠读） */
  private pollToken: number = 0;
  private pollSeq: number = 0;
  /** r751：导航纪元（每次新导航/新重抓自增，在飞读取回来时核对，
   * 旧页面读到的候选不算数） */
  private navEpoch: number = 0;
  private resolveFn: ((r: RegrabResult) => void) | null = null;
  /** r751：重抓代号（每次 regrab 自增，异步回调只认当前代） */
  private gen: number = 0;
  private pollTimer: number = -1;
  private deadlineTimer: number = -1;

  aboutToAppear(): void {
    this.registerRegrab((referer: string, oldUrl: string): Promise<RegrabResult> => this.regrab(referer, oldUrl));
  }

  aboutToDisappear(): void {
    if (!this.settled) {
      this.settle({ ok: false, newUrl: '', reason: '页面已关闭' }, this.gen);
    }
    // 作废一切在飞回调（迟到的 DOM 读取/定时器回来时 gen 已对不上）
    this.gen++;
  }

  /** r751：回调是否仍属当前这次重抓（代号一致且未收尾） */
  private isCurrent(gen: number): boolean {
    return gen === this.gen && !this.settled;
  }

  /**
   * r751：导航地址规范化（去锚点、scheme/host 小写、空路径补 '/'），
   * 供 navUrlAccepted 与目标地址比较——只差大小写/锚点的同一地址
   * 不误判为别的导航。
   */
  private stripFrag(url: string): string {
    const bare: string = rgStripFragment(url);
    const schemeEnd: number = bare.indexOf('://');
    if (schemeEnd < 0) {
      return bare;
    }
    const scheme: string = bare.substring(0, schemeEnd);
    const rest: string = bare.substring(schemeEnd + 3);
    const slash: number = rest.indexOf('/');
    const q: number = rest.indexOf('?');
    let authEnd: number = rest.length;
    if (slash >= 0 && slash < authEnd) {
      authEnd = slash;
    }
    if (q >= 0 && q < authEnd) {
      authEnd = q;
    }
    const authority: string = rest.substring(0, authEnd);
    const tail: string = rest.substring(authEnd);
    const at: number = authority.lastIndexOf('@');
    const userinfo: string = at >= 0 ? authority.substring(0, at + 1) : '';
    const hostPort: string = at >= 0 ? authority.substring(at + 1) : authority;
    const normalizedTail: string = tail.length === 0 ? '/'
      : (tail.startsWith('?') ? `/${tail}` : tail);
    return `${scheme.toLowerCase()}://${userinfo}${hostPort.toLowerCase()}${normalizedTail}`;
  }

  /**
   * r751（r661）：导航事件地址是否属本次目标导航——目标为空/非
   * http(s) 一律不认；与目标规范化后相同认；目标导航已开始后，
   * 重定向到的地址也认（navBegun 前的迟到事件是上次导航的，不认）。
   */
  private navUrlAccepted(url: string): boolean {
    if (this.targetReferer.length === 0 || !url) {
      return false;
    }
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      return false;
    }
    if (this.stripFrag(url) === this.stripFrag(this.targetReferer)) {
      return true;
    }
    if (!this.navBegun) {
      return false;
    }
    return true;
  }

  /**
   * 重抓入口：隐藏 Web 加载 referer 页面，800ms 一轮读 DOM 候选，
   * 总超时 20 秒。成功/失败都经 settle 收尾，Promise 必 resolve 不 reject。
   */
  regrab(referer: string, oldUrl: string): Promise<RegrabResult> {
    return new Promise<RegrabResult>((resolve: (r: RegrabResult) => void) => {
      if (this.busy) {
        resolve({ ok: false, newUrl: '', reason: '已有链接刷新进行中' });
        return;
      }
      if (referer.trim().length === 0) {
        resolve({ ok: false, newUrl: '', reason: '来源地址为空' });
        return;
      }
      this.gen++;
      const gen: number = this.gen;
      this.busy = true;
      this.settled = false;
      this.resolveFn = resolve;
      this.targetReferer = referer;
      this.oldUrl = oldUrl;
      this.navBegun = false;
      this.loadIssued = false;
      this.loadIssuedAt = 0;
      this.loadFailCount = 0;
      this.reloadIssued = false;
      this.pageEnded = false;
      this.emptyPolls = 0;
      this.pollToken = 0;
      this.navEpoch++;
      logInfo(`Regrab start referer=${this.targetReferer}`);
      this.tryLoad();
      this.pollTimer = setInterval(() => {
        this.poll(gen);
      }, 800);
      this.deadlineTimer = setTimeout(() => {
        this.settle({ ok: false, newUrl: '', reason: '原页面打开超时' }, gen);
      }, 20000);
    });
  }

  /** 发出目标导航（只发一次）；控制器还没挂上时等 onControllerAttached 补发 */
  private tryLoad(): void {
    if (this.settled || this.loadIssued || this.targetReferer.length === 0) {
      return;
    }
    if (!this.webAttached) {
      return;
    }
    this.loadIssued = true;
    this.loadIssuedAt = Date.now();
    try {
      this.webController.loadUrl(this.targetReferer);
    } catch (e) {
      this.loadIssued = false;
      this.loadIssuedAt = 0;
      this.loadFailCount++;
      logWarn(`Regrab 加载失败（第 ${this.loadFailCount} 次）: ${(e as Error).message}`);
      if (this.loadFailCount >= 3) {
        this.settle({ ok: false, newUrl: '', reason: '原页面打开失败' }, this.gen);
      }
    }
  }

  /** 轮询：导航安全网 + pageEnd 后读 DOM 候选并选链 */
  private poll(gen: number): void {
    if (!this.isCurrent(gen)) {
      return;
    }
    if (!this.loadIssued) {
      this.tryLoad();
      return;
    }
    if (!this.pageEnded) {
      // 安全网：导航发出满 3 秒后页面还停在 about:blank 就重发一次（最多一次）
      if (!this.reloadIssued && Date.now() - this.loadIssuedAt >= 3000) {
        let cur: string = '';
        try {
          cur = this.webController.getUrl();
        } catch (e) {
          cur = '';
        }
        if (cur === '' || cur === 'about:blank') {
          this.reloadIssued = true;
          try {
            this.webController.loadUrl(this.targetReferer);
            logInfo('Regrab reload issued');
          } catch (e) {
            this.reloadIssued = false;
            this.loadFailCount++;
            logWarn(`Regrab 重发加载失败（第 ${this.loadFailCount} 次）: ${(e as Error).message}`);
            if (this.loadFailCount >= 3) {
              this.settle({ ok: false, newUrl: '', reason: '原页面打开失败' }, gen);
            }
          }
        }
      }
      return;
    }
    if (this.pollToken !== 0) {
      return;
    }
    this.pollSeq++;
    const token: number = this.pollSeq;
    const epoch: number = this.navEpoch;
    this.pollToken = token;
    const capturedOldUrl: string = this.oldUrl;
    try {
      this.webController.runJavaScript(REGRAB_DOM_SCRIPT).then((raw: string) => {
        if (this.pollToken === token) {
          this.pollToken = 0;
        }
        if (!this.isCurrent(gen) || this.navEpoch !== epoch) {
          return;
        }
        const candidates: string[] = this.parseCandidates(raw, capturedOldUrl);
        if (candidates.length === 0) {
          this.emptyPolls++;
          if (this.emptyPolls >= 5) {
            this.settle({ ok: false, newUrl: '', reason: '原页面里没找到视频直链' }, gen);
          }
          return;
        }
        const picked: string = this.pickCandidate(candidates, capturedOldUrl);
        if (picked.length === 0) {
          // r751（审查表 :215 ✅）：不匹配同样给宽限轮次，播放器稍后
          // 才设上的目标直链还有机会被采集，不再首轮立即失败
          this.emptyPolls++;
          if (this.emptyPolls >= 5) {
            this.settle({ ok: false, newUrl: '', reason: '原页面里的视频与任务对不上' }, gen);
          }
          return;
        }
        this.settle({ ok: true, newUrl: picked, reason: '' }, gen);
      }).catch(() => {
        if (this.pollToken === token) {
          this.pollToken = 0;
        }
        // 页面还没跑起来时读不到，下一轮再试
      });
    } catch (e) {
      if (this.pollToken === token) {
        this.pollToken = 0;
      }
      // 控制器没挂上时调用会抛，等下一轮
    }
  }

  /** 解包 runJavaScript 的字符串结果并过滤候选（口径与 collectDomVideoSources 一致） */
  private parseCandidates(raw: string, oldUrl: string): string[] {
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
    // r474：候选类型与任务旧链对齐——旧链（去查询串）以 .m3u8 结尾时只认
    // .m3u8 候选；旧链是 mp4 时保持 r401 口径一字不变（只认 .mp4 /
    // /media/mp4/）。两边互不串味：mp4 任务不会拿到 m3u8、反之亦然。
    const oldIsM3u8: boolean = rgStripQuery(oldUrl).toLowerCase().endsWith('.m3u8');
    const out: string[] = [];
    const seen: Set<string> = new Set<string>();
    for (const rawUrl of urls) {
      const url: string = (rawUrl ?? '').trim();
      if (url.length === 0 || !url.startsWith('http')) {
        continue;
      }
      const lowerPath: string = url.toLowerCase().split('?')[0].split('#')[0];
      const isVideoFile: boolean = oldIsM3u8 ? lowerPath.endsWith('.m3u8')
        : (lowerPath.endsWith('.mp4') || url.toLowerCase().includes('/media/mp4/'));
      if (!isVideoFile) {
        continue;
      }
      if (!seen.has(url)) {
        seen.add(url);
        out.push(url);
      }
    }
    return out;
  }

  /**
   * r751 选链（审查表 :277 ✅，按反汇编）：去锚点后与旧链完全相同的
   * 候选直接返回（与审查表 :273 的说法不一致，见头注）；其余候选
   * 必须与旧链同路径，旧链带身份参数时身份参数须逐项一致；旧链是
   * 通用路径且无身份参数时，还要求候选同 host 且不带身份参数。
   * 无「唯一候选兜底」——对不上就回空，靠轮询宽限等目标直链出现。
   */
  private pickCandidate(candidates: string[], oldUrl: string): string {
    const oldBare: string = rgStripFragment(oldUrl);
    const oldPath: string = rgPathOf(oldUrl);
    const oldHost: string = rgHostOf(oldUrl);
    const oldIdentity: Map<string, string[]> = rgIdentityParams(oldUrl);
    const hasIdentity: boolean = oldIdentity.size > 0;
    const generic: boolean = rgIsGenericPath(oldPath);
    for (const c of candidates) {
      if (rgStripFragment(c) === oldBare) {
        return c;
      }
      if (rgPathOf(c) !== oldPath) {
        continue;
      }
      const candIdentity: Map<string, string[]> = rgIdentityParams(c);
      if (hasIdentity && !rgIdentityMatches(oldIdentity, candIdentity)) {
        continue;
      }
      if (generic && !hasIdentity) {
        if (rgHostOf(c) !== oldHost) {
          continue;
        }
        if (candIdentity.size > 0) {
          continue;
        }
      }
      return c;
    }
    return '';
  }

  /** 收尾：停表、复位、兑现 Promise（只兑现一次，只认当前代） */
  private settle(r: RegrabResult, gen: number): void {
    if (!this.isCurrent(gen)) {
      return;
    }
    this.pollToken = 0;
    this.settled = true;
    this.busy = false;
    if (this.pollTimer !== -1) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
    if (this.deadlineTimer !== -1) {
      clearTimeout(this.deadlineTimer);
      this.deadlineTimer = -1;
    }
    try {
      this.webController.stop();
      this.webController.loadUrl('about:blank');
    } catch (e) {
      // 忽略
    }
    const fn: ((r: RegrabResult) => void) | null = this.resolveFn;
    this.resolveFn = null;
    if (fn) {
      fn(r);
    }
  }

  build() {
    // 常驻隐藏 Web：position 绝对定位脱离父容器尺寸测量（TaskDialogs r342 同款），
    // 固定 360×720vp 让渲染器能初始化；透明、不接手势，用户看不见。
    Web({ src: 'about:blank', controller: this.webController })
      .position({ x: 0, y: 0 })
      .width(360)
      .height(720)
      .opacity(0)
      .hitTestBehavior(HitTestMode.None)
      .javaScriptAccess(true)
      .domStorageAccess(true)
      .databaseAccess(true)
      .fileAccess(false)
      .mediaPlayGestureAccess(false)
      .onControllerAttached(() => {
        this.webAttached = true;
        // regrab 若先于挂载登记了目标，这里补发（正常路径下重抓在挂载之后，不走这支）
        this.tryLoad();
      })
      .onOverrideUrlLoading((request: WebResourceRequest) => {
        // 非 http(s) 导航（页面跳起 App 等）一律拦下，页面留在原地；about: 放行
        let url: string = '';
        try {
          url = request.getRequestUrl();
        } catch (e) {
          return false;
        }
        if (url.startsWith('http://') || url.startsWith('https://') || url.startsWith('about:')) {
          return false;
        }
        return true;
      })
      .onPageBegin((event: OnPageBeginEvent) => {
        // r751（r661）：只认本次目标导航的事件；命中目标地址先置
        // navBegun，之后重定向的地址才被 navUrlAccepted 接受；
        // 新导航开始即作废上一页的 pageEnd/空轮计数与在飞读取
        if (this.settled || !this.loadIssued || !event.url) {
          return;
        }
        if (this.stripFrag(event.url) === this.stripFrag(this.targetReferer)) {
          this.navBegun = true;
        }
        if (this.navUrlAccepted(event.url)) {
          this.pageEnded = false;
          this.emptyPolls = 0;
          this.navEpoch++;
        }
      })
      .onPageEnd((event: OnPageEndEvent) => {
        if (!this.settled && this.loadIssued && this.navUrlAccepted(event.url)) {
          this.pageEnded = true;
          this.poll(this.gen);
        }
      })
      .onErrorReceive((event: OnErrorReceiveEvent) => {
        try {
          if (event.request.isMainFrame()) {
            const errCode: number = event.error.getErrorCode();
            // 未知 scheme（页面跳起 App）不是加载失败，忽略并继续轮询
            if (errCode === WebNetErrorList.ERR_UNKNOWN_URL_SCHEME) {
              return;
            }
            logWarn(`Regrab 主文档加载出错 code=${errCode} info=${event.error.getErrorInfo()}`);
            // r751：主文档错误不判死（子资源/重定向中间态也会报），
            // 继续轮询等候选或总超时收尾
            logWarn('Regrab 主文档错误不判死，继续轮询');
          }
        } catch (e) {
          // 读不到错误详情就等超时收尾
        }
      })
  }
}
