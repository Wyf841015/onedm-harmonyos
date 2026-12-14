/**
 * r587：轻量 DASH MPD 解析器（静态 VOD）。
 *
 * 只做下载需要的子集：BaseURL 多级、AdaptationSet/Representation 选最高码率
 * 视频轨+音频轨、SegmentTemplate（$RepresentationID$/$Number$/$Time$/
 * $Bandwidth$、SegmentTimeline）、SegmentList、SegmentBase。
 * dynamic/live 与 ContentProtection（DRM）明确抛错，不假装支持、不碰解密。
 */
import { resolveUrl } from '../utils/UrlUtils';

export class DashSegment {
  url: string = '';
  /** 字节区间起点（含），-1 = 整文件 */
  rangeStart: number = -1;
  /** 字节区间终点（含），-1 = 到文件尾 */
  rangeEnd: number = -1;
}

export class DashTrack {
  /** 'video' | 'audio' */
  kind: string = '';
  mimeType: string = '';
  codecs: string = '';
  bandwidth: number = 0;
  width: number = 0;
  height: number = 0;
  /** init 分片在最前，其后媒体分片按序 */
  segments: DashSegment[] = [];
}

export class DashManifest {
  durationSec: number = 0;
  video: DashTrack | null = null;
  audio: DashTrack | null = null;
}

const MAX_SEGMENTS_PER_TRACK: number = 10000;

class XmlNode {
  name: string = '';
  attrs: Record<string, string> = {};
  children: XmlNode[] = [];
  text: string = '';

  child(name: string): XmlNode | null {
    for (const c of this.children) {
      if (c.name === name) {
        return c;
      }
    }
    return null;
  }

  childrenNamed(name: string): XmlNode[] {
    return this.children.filter((c: XmlNode) => c.name === name);
  }

  attr(name: string): string {
    return this.attrs[name] ?? '';
  }
}

function decodeEntities(s: string): string {
  return s.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'").replace(/&#(\d+);/g, (_m: string, d: string) => String.fromCharCode(parseInt(d, 10)))
    .replace(/&amp;/g, '&');
}

/** 极简 XML 解析：够 MPD 用（元素/属性/文本/CDATA/注释/声明），不做命名空间展开，取本地名。 */
function parseXml(xml: string): XmlNode {
  const root: XmlNode = new XmlNode();
  root.name = '#root';
  const stack: XmlNode[] = [root];
  let i: number = 0;
  const n: number = xml.length;
  while (i < n) {
    const lt: number = xml.indexOf('<', i);
    if (lt < 0) {
      stack[stack.length - 1].text += decodeEntities(xml.substring(i));
      break;
    }
    if (lt > i) {
      stack[stack.length - 1].text += decodeEntities(xml.substring(i, lt));
    }
    if (xml.startsWith('<!--', lt)) {
      const end: number = xml.indexOf('-->', lt);
      i = end < 0 ? n : end + 3;
      continue;
    }
    if (xml.startsWith('<![CDATA[', lt)) {
      const end: number = xml.indexOf(']]>', lt);
      stack[stack.length - 1].text += xml.substring(lt + 9, end < 0 ? n : end);
      i = end < 0 ? n : end + 3;
      continue;
    }
    if (xml.startsWith('<?', lt) || xml.startsWith('<!', lt)) {
      const end: number = xml.indexOf('>', lt);
      i = end < 0 ? n : end + 1;
      continue;
    }
    const gt: number = xml.indexOf('>', lt);
    if (gt < 0) {
      break;
    }
    let tag: string = xml.substring(lt + 1, gt).trim();
    i = gt + 1;
    if (tag.startsWith('/')) {
      if (stack.length > 1) {
        stack.pop();
      }
      continue;
    }
    const selfClose: boolean = tag.endsWith('/');
    if (selfClose) {
      tag = tag.substring(0, tag.length - 1).trim();
    }
    const node: XmlNode = new XmlNode();
    const nameMatch: RegExpExecArray | null = /^([^\s]+)/.exec(tag);
    const rawName: string = nameMatch ? nameMatch[1] : tag;
    const colon: number = rawName.indexOf(':');
    node.name = colon >= 0 ? rawName.substring(colon + 1) : rawName;
    const attrRe: RegExp = /([A-Za-z0-9_:\-.]+)\s*=\s*"([^"]*)"|([A-Za-z0-9_:\-.]+)\s*=\s*'([^']*)'/g;
    let m: RegExpExecArray | null = attrRe.exec(tag);
    while (m !== null) {
      const key: string = m[1] ?? m[3] ?? '';
      const val: string = m[2] ?? m[4] ?? '';
      if (key.length > 0) {
        node.attrs[key] = decodeEntities(val);
      }
      m = attrRe.exec(tag);
    }
    stack[stack.length - 1].children.push(node);
    if (!selfClose) {
      stack.push(node);
    }
  }
  return root;
}

/** ISO8601 时长 PT1H2M3.5S → 秒；解析不了返回 0。 */
export function parseIsoDuration(s: string): number {
  const m: RegExpExecArray | null = /^P(?:(\d+(?:\.\d+)?)D)?(?:T(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?)?$/.exec((s ?? '').trim());
  if (!m) {
    return 0;
  }
  const d: number = m[1] ? parseFloat(m[1]) : 0;
  const h: number = m[2] ? parseFloat(m[2]) : 0;
  const min: number = m[3] ? parseFloat(m[3]) : 0;
  const sec: number = m[4] ? parseFloat(m[4]) : 0;
  return d * 86400 + h * 3600 + min * 60 + sec;
}

function baseUrlOf(node: XmlNode, parentBase: string): string {
  const b: XmlNode | null = node.child('BaseURL');
  if (b && b.text.trim().length > 0) {
    return resolveUrl(parentBase, b.text.trim());
  }
  return parentBase;
}

function hasContentProtection(node: XmlNode): boolean {
  if (node.name === 'ContentProtection') {
    return true;
  }
  for (const c of node.children) {
    if (hasContentProtection(c)) {
      return true;
    }
  }
  return false;
}

function fillTemplate(tpl: string, repId: string, bandwidth: number, number: number, time: number): string {
  let out: string = tpl.replace(/\$\$/g, '\u0001');
  out = out.replace(/\$RepresentationID\$/g, repId);
  out = out.replace(/\$Bandwidth\$/g, `${bandwidth}`);
  out = out.replace(/\$Number%0(\d+)d\$/g, (_m: string, w: string) => {
    let s: string = `${number}`;
    const width: number = parseInt(w, 10);
    while (s.length < width) {
      s = `0${s}`;
    }
    return s;
  });
  out = out.replace(/\$Number\$/g, `${number}`);
  out = out.replace(/\$Time%0(\d+)d\$/g, (_m: string, w: string) => {
    let s: string = `${time}`;
    const width: number = parseInt(w, 10);
    while (s.length < width) {
      s = `0${s}`;
    }
    return s;
  });
  out = out.replace(/\$Time\$/g, `${time}`);
  return out.replace(/\u0001/g, '$');
}

function parseRange(s: string): number[] {
  const m: RegExpExecArray | null = /^(\d+)-(\d*)$/.exec((s ?? '').trim());
  if (!m) {
    return [-1, -1];
  }
  return [parseInt(m[1], 10), m[2].length > 0 ? parseInt(m[2], 10) : -1];
}

class RepChoice {
  node: XmlNode = new XmlNode();
  setNode: XmlNode = new XmlNode();
  base: string = '';
  bandwidth: number = 0;
}

function trackKind(setNode: XmlNode, repNode: XmlNode): string {
  const ct: string = (setNode.attr('contentType') || repNode.attr('contentType')).toLowerCase();
  if (ct === 'video' || ct === 'audio') {
    return ct;
  }
  const mime: string = (repNode.attr('mimeType') || setNode.attr('mimeType')).toLowerCase();
  if (mime.startsWith('video/')) {
    return 'video';
  }
  if (mime.startsWith('audio/')) {
    return 'audio';
  }
  const codecs: string = (repNode.attr('codecs') || setNode.attr('codecs')).toLowerCase();
  if (/^(avc|hev|hvc|vp9|vp09|av01)/.test(codecs)) {
    return 'video';
  }
  if (/^(mp4a|opus|ac-3|ec-3)/.test(codecs)) {
    return 'audio';
  }
  return '';
}

/** 展开一个 Representation 的全部分片（init 在最前）。 */
function expandSegments(choice: RepChoice, periodNode: XmlNode, periodDuration: number): DashSegment[] {
  const rep: XmlNode = choice.node;
  const set: XmlNode = choice.setNode;
  const repId: string = rep.attr('id');
  const base: string = baseUrlOf(rep, choice.base);
  const segs: DashSegment[] = [];
  const push = (url: string, rs: number = -1, re: number = -1): void => {
    if (segs.length >= MAX_SEGMENTS_PER_TRACK) {
      throw new Error(`DASH 分片数超过上限 ${MAX_SEGMENTS_PER_TRACK}，拒绝展开`);
    }
    const s: DashSegment = new DashSegment();
    s.url = resolveUrl(base, url);
    s.rangeStart = rs;
    s.rangeEnd = re;
    segs.push(s);
  };

  const template: XmlNode | null = rep.child('SegmentTemplate') ?? set.child('SegmentTemplate') ??
    periodNode.child('SegmentTemplate');
  const list: XmlNode | null = rep.child('SegmentList') ?? set.child('SegmentList');
  const segBase: XmlNode | null = rep.child('SegmentBase') ?? set.child('SegmentBase');

  if (template) {
    const timescale: number = parseInt(template.attr('timescale') || '1', 10) || 1;
    const duration: number = parseInt(template.attr('duration') || '0', 10) || 0;
    const startNumber: number = parseInt(template.attr('startNumber') || '1', 10) || 1;
    const initTpl: string = template.attr('initialization');
    const mediaTpl: string = template.attr('media');
    if (initTpl.length > 0) {
      push(fillTemplate(initTpl, repId, choice.bandwidth, startNumber, 0));
    }
    if (mediaTpl.length === 0) {
      throw new Error('DASH SegmentTemplate 缺 media 模板');
    }
    const timeline: XmlNode | null = template.child('SegmentTimeline');
    if (timeline) {
      let number: number = startNumber;
      let time: number = 0;
      for (const sNode of timeline.childrenNamed('S')) {
        const tAttr: string = sNode.attr('t');
        if (tAttr.length > 0) {
          time = parseInt(tAttr, 10) || 0;
        }
        const d: number = parseInt(sNode.attr('d') || '0', 10) || 0;
        const r: number = parseInt(sNode.attr('r') || '0', 10) || 0;
        if (d <= 0) {
          continue;
        }
        let repeat: number = r;
        if (repeat < 0) {
          // r=-1：重复到 Period 结束，按时长推算并受分片上限约束
          const remain: number = periodDuration * timescale - time;
          repeat = remain > 0 ? Math.ceil(remain / d) - 1 : 0;
        }
        for (let k: number = 0; k <= repeat; k++) {
          push(fillTemplate(mediaTpl, repId, choice.bandwidth, number, time));
          number++;
          time += d;
        }
      }
    } else {
      if (duration <= 0 || periodDuration <= 0) {
        throw new Error('DASH SegmentTemplate 无 duration/时长，无法展开分片');
      }
      const count: number = Math.ceil(periodDuration * timescale / duration);
      for (let k: number = 0; k < count; k++) {
        push(fillTemplate(mediaTpl, repId, choice.bandwidth, startNumber + k, k * duration));
      }
    }
    return segs;
  }

  if (list) {
    const init: XmlNode | null = list.child('Initialization');
    if (init && init.attr('sourceURL').length > 0) {
      const r: number[] = parseRange(init.attr('range'));
      push(init.attr('sourceURL'), r[0], r[1]);
    }
    for (const su of list.childrenNamed('SegmentURL')) {
      const media: string = su.attr('media');
      if (media.length === 0) {
        continue;
      }
      const r: number[] = parseRange(su.attr('mediaRange'));
      push(media, r[0], r[1]);
    }
    return segs;
  }

  if (segBase) {
    const init: XmlNode | null = segBase.child('Initialization');
    const fileUrl: string = base;
    if (init) {
      const r: number[] = parseRange(init.attr('range'));
      if (init.attr('sourceURL').length > 0) {
        push(init.attr('sourceURL'), r[0], r[1]);
        // init 独立文件时媒体本体整文件随后
        push(fileUrl);
        return segs;
      }
      if (r[0] >= 0) {
        // init 是同一文件头部区间：整文件一次拉完即含 init，不再拆
        push(fileUrl);
        return segs;
      }
    }
    push(fileUrl);
    return segs;
  }

  // 无分片描述：Representation 的 BaseURL 即整文件
  if (base.length > 0 && base !== choice.base) {
    push(base);
    return segs;
  }
  throw new Error('DASH Representation 无 SegmentTemplate/List/Base，无法展开');
}

export function parseMpd(xml: string, mpdUrl: string): DashManifest {
  const root: XmlNode = parseXml(xml);
  const mpd: XmlNode | null = root.child('MPD');
  if (!mpd) {
    throw new Error('不是有效的 MPD 清单');
  }
  const type: string = (mpd.attr('type') || 'static').toLowerCase();
  if (type !== 'static') {
    throw new Error(`DASH ${type}（直播/动态）清单不支持，只支持静态 VOD`);
  }
  if (hasContentProtection(mpd)) {
    throw new Error('DASH 清单含 ContentProtection（DRM 加密），不支持下载');
  }
  const manifest: DashManifest = new DashManifest();
  manifest.durationSec = parseIsoDuration(mpd.attr('mediaPresentationDuration'));
  const mpdBase: string = baseUrlOf(mpd, mpdUrl);
  const periods: XmlNode[] = mpd.childrenNamed('Period');
  if (periods.length === 0) {
    throw new Error('MPD 无 Period');
  }
  for (const period of periods) {
    const periodBase: string = baseUrlOf(period, mpdBase);
    const periodDuration: number = parseIsoDuration(period.attr('duration')) ||
      (periods.length === 1 ? manifest.durationSec : 0);
    let bestVideo: RepChoice | null = null;
    let bestAudio: RepChoice | null = null;
    for (const set of period.childrenNamed('AdaptationSet')) {
      const setBase: string = baseUrlOf(set, periodBase);
      for (const rep of set.childrenNamed('Representation')) {
        const kind: string = trackKind(set, rep);
        if (kind.length === 0) {
          continue;
        }
        const choice: RepChoice = new RepChoice();
        choice.node = rep;
        choice.setNode = set;
        choice.base = setBase;
        choice.bandwidth = parseInt(rep.attr('bandwidth') || '0', 10) || 0;
        if (kind === 'video' && (!bestVideo || choice.bandwidth > bestVideo.bandwidth)) {
          bestVideo = choice;
        }
        if (kind === 'audio' && (!bestAudio || choice.bandwidth > bestAudio.bandwidth)) {
          bestAudio = choice;
        }
      }
    }
    const apply = (choice: RepChoice | null, kind: string): void => {
      if (!choice) {
        return;
      }
      const segs: DashSegment[] = expandSegments(choice, period, periodDuration);
      let track: DashTrack | null = kind === 'video' ? manifest.video : manifest.audio;
      if (!track) {
        track = new DashTrack();
        track.kind = kind;
        track.mimeType = choice.node.attr('mimeType') || choice.setNode.attr('mimeType');
        track.codecs = choice.node.attr('codecs') || choice.setNode.attr('codecs');
        track.bandwidth = choice.bandwidth;
        track.width = parseInt(choice.node.attr('width') || '0', 10) || 0;
        track.height = parseInt(choice.node.attr('height') || '0', 10) || 0;
        if (kind === 'video') {
          manifest.video = track;
        } else {
          manifest.audio = track;
        }
      }
      track.segments = track.segments.concat(segs);
    };
    apply(bestVideo, 'video');
    apply(bestAudio, 'audio');
  }
  if (!manifest.video && !manifest.audio) {
    throw new Error('MPD 里没有可下载的音视频轨');
  }
  return manifest;
}

export function isMpdUrl(url: string): boolean {
  return url.split('?')[0].split('#')[0].toLowerCase().endsWith('.mpd');
}

export function isDashContentType(ct: string): boolean {
  const c: string = (ct ?? '').split(';')[0].trim().toLowerCase();
  return c === 'application/dash+xml' || c === 'video/vnd.mpeg.dash.mpd' ||
    c === 'audio/vnd.mpeg.dash.mpd' || c === 'video/vnd.3gpp.mpd' || c === 'audio/vnd.3gpp.mpd';
}

export function looksLikeMpdText(text: string): boolean {
  const t: string = (text ?? '').trim();
  return t.startsWith('<?xml') && t.includes('<MPD') || t.startsWith('<MPD');
}
