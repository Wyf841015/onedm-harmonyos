/**
 * r587/r751：轻量 DASH MPD 解析器（静态 VOD）。
 *
 * 只做下载需要的子集：BaseURL 多级、AdaptationSet/Representation 选轨
 * （默认最高码率，指定 qualityKey/qualityBandwidth 时按所选画质）、
 * SegmentTemplate（$RepresentationID$/$Number$/$Time$/$Bandwidth$、
 * SegmentTimeline、逐属性跨 Period/AdaptationSet/Representation 继承）、
 * SegmentList、SegmentBase。dynamic/live 与 ContentProtection（DRM）
 * 明确抛错，不假装支持、不碰解密。
 *
 * 不受信任清单的边界（593 审查带回）：清单大小、XML 深度/节点数、
 * 模板补零宽度、SegmentTimeline 数值格式与安全整数、每轨分片上限
 * （含多 Period 累计与清单总量，残余补完）、多 Period 轨道兼容性
 * （编码/MIME/初始化段/整文件/轨道标识/分辨率/时间轴连续性，
 * 不兼容明确拒绝拼接，残余补完）。
 */
import { resolveUrl } from '../utils/UrlUtils';

export class DashSegment {
  url: string = '';
  /** 字节区间起点（含），-1 = 整文件 */
  rangeStart: number = -1;
  /** 字节区间终点（含），-1 = 到文件尾 */
  rangeEnd: number = -1;
  /** r751：是否为初始化段（init），与媒体段区分，空轨校验与多 Period 拼接用 */
  isInit: boolean = false;
  /** r751：是否为整文件段（SegmentBase/无分片描述的 BaseURL 本体） */
  isWholeFile: boolean = false;
}

export class DashTrack {
  /** 'video' | 'audio' */
  kind: string = '';
  mimeType: string = '';
  codecs: string = '';
  bandwidth: number = 0;
  /** r751：Representation id（画质键/续传指纹用） */
  repId: string = '';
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
/** 残余补完：清单全部轨道分片总量上限（音+视两轨），防多 Period 绕过单轨上限 */
const MAX_SEGMENTS_TOTAL: number = 20000;
const MAX_TEMPLATE_WIDTH: number = 20;
const MAX_XML_DEPTH: number = 64;
const MAX_XML_NODES: number = 100000;
const MAX_MPD_TEXT_LENGTH: number = 16 * 1024 * 1024;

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

/**
 * 实体解码单遍扫描：命名实体与十进制/十六进制字符引用。
 * 非法码点（0、控制字符除 tab/LF/CR、代理对区间、超 Unicode 上限）
 * 统一替换为 U+FFFD，不让清单把半个代理对塞进 URL。
 */
function decodeEntities(s: string): string {
  return s.replace(/&(lt|gt|quot|apos|amp|#\d+|#[xX][0-9a-fA-F]+);/g,
    (_m: string, body: string): string => {
      if (body === 'lt') {
        return '<';
      }
      if (body === 'gt') {
        return '>';
      }
      if (body === 'quot') {
        return '"';
      }
      if (body === 'apos') {
        return '\'';
      }
      if (body === 'amp') {
        return '&';
      }
      const hex: boolean = body.charAt(1) === 'x' || body.charAt(1) === 'X';
      const code: number = parseInt(body.substring(hex ? 2 : 1), hex ? 16 : 10);
      if (!isFinite(code) || code <= 0 ||
        (code < 32 && code !== 9 && code !== 10 && code !== 13) ||
        (code > 55295 && code < 57344) || code > 1114111) {
        return String.fromCharCode(65533);
      }
      return String.fromCodePoint(code);
    });
}

/**
 * 从 lt 处扫描一个 <!DOCTYPE ...> 声明的结束位置（返回 '>' 的下标，-1 未闭合）。
 * 内部子集 [...] 里可含注释/处理指令/带引号的声明，引号与子集内的 '>'
 * 不能误判为声明结束。注释/PI 未闭合时抛错（与 parseXml 口径一致）。
 */
function scanDoctypeEnd(xml: string, lt: number): number {
  const n: number = xml.length;
  let i: number = lt + 9;
  let quote: string = '';
  let bracketDepth: number = 0;
  while (i < n) {
    const ch: string = xml.charAt(i);
    if (quote.length > 0) {
      if (ch === quote) {
        quote = '';
      }
      i++;
      continue;
    }
    if (xml.startsWith('<!--', i)) {
      const end: number = xml.indexOf('-->', i + 4);
      if (end < 0) {
        throw new Error('MPD XML DOCTYPE 内部子集注释未闭合，缺少 -->');
      }
      i = end + 3;
      continue;
    }
    if (xml.startsWith('<?', i)) {
      const end: number = xml.indexOf('?>', i + 2);
      if (end < 0) {
        throw new Error('MPD XML DOCTYPE 内部子集处理指令未闭合，缺少 ?>');
      }
      i = end + 2;
      continue;
    }
    if (ch === '"' || ch === '\'') {
      quote = ch;
    } else if (ch === '[') {
      bracketDepth++;
    } else if (ch === ']') {
      if (bracketDepth > 0) {
        bracketDepth--;
      }
    } else if (ch === '>' && bracketDepth === 0) {
      return i;
    }
    i++;
  }
  if (quote.length > 0) {
    throw new Error(`MPD XML 标签或声明中的引号 ${quote} 未闭合`);
  }
  if (bracketDepth > 0) {
    throw new Error('MPD XML DOCTYPE 内部子集未闭合，缺少 ]>');
  }
  return -1;
}

/**
 * 扫描普通标签的结束 '>'（引号内的 '>' 不算）。返回下标，-1 未闭合；
 * 引号未闭合单独抛错，便于定位坏清单。
 */
function scanTagEnd(xml: string, lt: number): number {
  const n: number = xml.length;
  let quote: string = '';
  for (let i: number = lt + 1; i < n; i++) {
    const ch: string = xml.charAt(i);
    if (quote.length > 0) {
      if (ch === quote) {
        quote = '';
      }
      continue;
    }
    if (ch === '"' || ch === '\'') {
      quote = ch;
    } else if (ch === '>') {
      return i;
    }
  }
  if (quote.length > 0) {
    throw new Error(`MPD XML 标签或声明中的引号 ${quote} 未闭合`);
  }
  return -1;
}

/**
 * 极简 XML 解析：够 MPD 用（元素/属性/文本/CDATA/注释/声明/DOCTYPE），
 * 不做命名空间展开，取本地名。严格校验闭合：注释/CDATA/处理指令/声明/
 * 标签未闭合、结束标签与栈顶不匹配、多余结束标签一律抛错；
 * 深度与节点数设上限，深层嵌套清单不能打爆调用栈/内存（593 带回）。
 */
function parseXml(xml: string): XmlNode {
  const root: XmlNode = new XmlNode();
  root.name = '#root';
  const stack: XmlNode[] = [root];
  let nodeCount: number = 0;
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
      const end: number = xml.indexOf('-->', lt + 4);
      if (end < 0) {
        throw new Error('MPD XML 注释未闭合，缺少 -->');
      }
      i = end + 3;
      continue;
    }
    if (xml.startsWith('<![CDATA[', lt)) {
      const end: number = xml.indexOf(']]>', lt + 9);
      if (end < 0) {
        throw new Error('MPD XML CDATA 未闭合，缺少 ]]>');
      }
      stack[stack.length - 1].text += xml.substring(lt + 9, end);
      i = end + 3;
      continue;
    }
    if (xml.startsWith('<?', lt)) {
      const end: number = xml.indexOf('?>', lt + 2);
      if (end < 0) {
        throw new Error('MPD XML 处理指令未闭合，缺少 ?>');
      }
      i = end + 2;
      continue;
    }
    if (xml.startsWith('<!DOCTYPE', lt) &&
      (lt + 9 >= n || ' \t\r\n'.indexOf(xml.charAt(lt + 9)) >= 0)) {
      const end: number = scanDoctypeEnd(xml, lt);
      if (end < 0) {
        throw new Error('MPD XML 声明未闭合，缺少 >');
      }
      i = end + 1;
      continue;
    }
    if (xml.startsWith('<!', lt)) {
      const end: number = scanTagEnd(xml, lt);
      if (end < 0) {
        throw new Error('MPD XML 声明未闭合，缺少 >');
      }
      i = end + 1;
      continue;
    }
    const gt: number = scanTagEnd(xml, lt);
    if (gt < 0) {
      throw new Error('MPD XML 标签未闭合，缺少 >');
    }
    let tag: string = xml.substring(lt + 1, gt).trim();
    i = gt + 1;
    if (tag.startsWith('/')) {
      const rawClose: string = tag.substring(1).trim();
      const closeColon: number = rawClose.indexOf(':');
      const closeName: string = closeColon >= 0 ? rawClose.substring(closeColon + 1) : rawClose;
      if (stack.length <= 1) {
        throw new Error(`MPD XML 存在多余的结束标签 </${closeName}>，栈顶为 #root`);
      }
      const top: XmlNode = stack[stack.length - 1];
      if (top.name !== closeName) {
        throw new Error(`MPD XML 结束标签 </${closeName}> 与栈顶标签 <${top.name}> 不匹配`);
      }
      stack.pop();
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
    const attrRe: RegExp = /([A-Za-z0-9_:\-.]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/g;
    let m: RegExpExecArray | null = attrRe.exec(tag);
    while (m !== null) {
      const key: string = m[1] ?? '';
      const val: string = m[2] ?? m[3] ?? '';
      if (key.length > 0) {
        node.attrs[key] = decodeEntities(val);
      }
      m = attrRe.exec(tag);
    }
    nodeCount++;
    if (nodeCount > MAX_XML_NODES) {
      throw new Error(`MPD XML 节点数超过上限 ${MAX_XML_NODES}，拒绝解析`);
    }
    stack[stack.length - 1].children.push(node);
    if (!selfClose) {
      if (stack.length > MAX_XML_DEPTH) {
        throw new Error(`MPD XML 嵌套深度超过上限 ${MAX_XML_DEPTH}，拒绝解析`);
      }
      stack.push(node);
    }
  }
  if (stack.length > 1) {
    throw new Error(`MPD XML 输入已结束，标签 <${stack[stack.length - 1].name}> 未闭合`);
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

/** 该节点是否显式声明了非空 BaseURL（区分「媒体本体地址」与「清单地址」）。 */
function hasBaseUrl(node: XmlNode): boolean {
  for (const b of node.childrenNamed('BaseURL')) {
    if (b.text.trim().length > 0) {
      return true;
    }
  }
  return false;
}

/** 显式栈遍历找 ContentProtection，深层嵌套不递归（593 带回）。 */
function hasContentProtection(node: XmlNode): boolean {
  const stack: XmlNode[] = [node];
  while (stack.length > 0) {
    const cur: XmlNode = stack.pop() as XmlNode;
    if (cur.name === 'ContentProtection') {
      return true;
    }
    for (const c of cur.children) {
      stack.push(c);
    }
  }
  return false;
}

/**
 * SegmentTemplate 变量替换：$$ 转义、$RepresentationID$、$Bandwidth$、
 * $Number$/$Time$ 及 %0Nd 补零形式。补零宽度受上限约束（593 带回）；
 * 未知变量原样保留，不猜。
 */
function fillTemplate(tpl: string, repId: string, bandwidth: number, number: number, time: number): string {
  const pad = (value: number, widthText: string): string => {
    const width: number = parseInt(widthText, 10);
    if (!isFinite(width) || width < 0 || width > MAX_TEMPLATE_WIDTH) {
      throw new Error(`DASH 模板补零宽度非法: ${widthText}（上限 ${MAX_TEMPLATE_WIDTH}），拒绝展开`);
    }
    let s: string = `${value}`;
    while (s.length < width) {
      s = `0${s}`;
    }
    return s;
  };
  let out: string = '';
  let i: number = 0;
  while (i < tpl.length) {
    const ch: string = tpl.charAt(i);
    if (ch !== '$') {
      out += ch;
      i++;
      continue;
    }
    if (tpl.charAt(i + 1) === '$') {
      out += '$';
      i += 2;
      continue;
    }
    const close: number = tpl.indexOf('$', i + 1);
    if (close < 0) {
      out += tpl.substring(i);
      break;
    }
    const inner: string = tpl.substring(i + 1, close);
    if (inner === 'RepresentationID') {
      out += repId;
    } else if (inner === 'Bandwidth') {
      out += `${bandwidth}`;
    } else if (inner === 'Number') {
      out += `${number}`;
    } else if (inner === 'Time') {
      out += `${time}`;
    } else {
      const m: RegExpExecArray | null = /^(Bandwidth|Number|Time)%0(\d+)d$/.exec(inner);
      if (m) {
        const value: number = m[1] === 'Bandwidth' ? bandwidth : (m[1] === 'Number' ? number : time);
        out += pad(value, m[2]);
      } else {
        out += `$${inner}$`;
      }
    }
    i = close + 1;
  }
  return out;
}

/**
 * 字节范围 "start-end" / "start-"；空串 = 无范围 [-1,-1]。
 * 格式非法、非安全整数、结束小于起始一律抛错，不静默当整文件。
 */
function parseRange(s: string): number[] {
  const text: string = (s ?? '').trim();
  if (text.length === 0) {
    return [-1, -1];
  }
  const m: RegExpExecArray | null = /^(\d+)-(\d*)$/.exec(text);
  if (!m) {
    throw new Error(`MPD 字节范围格式非法：${text}`);
  }
  const start: number = parseInt(m[1], 10);
  const end: number = m[2].length > 0 ? parseInt(m[2], 10) : -1;
  if (!Number.isSafeInteger(start) || (end >= 0 && !Number.isSafeInteger(end))) {
    throw new Error(`MPD 字节范围数值不是安全整数：${text}`);
  }
  if (end >= 0 && end < start) {
    throw new Error(`MPD 字节范围结束位置小于起始位置：${text}`);
  }
  return [start, end];
}

class RepChoice {
  node: XmlNode = new XmlNode();
  setNode: XmlNode = new XmlNode();
  base: string = '';
  bandwidth: number = 0;
  /** 祖先链上是否显式声明过 BaseURL（无则 base 只是清单地址，不能当媒体本体） */
  baseExplicit: boolean = false;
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

/** 模板整数属性：缺失/非法回退默认值（startNumber=0 合法保留，593 带回）。 */
function templateInt(raw: string, fallback: number): number {
  if (raw.length === 0) {
    return fallback;
  }
  const value: number = parseInt(raw, 10);
  return isFinite(value) ? value : fallback;
}

/** 展开一个 Representation 的全部分片（init 在最前）。 */
function expandSegments(choice: RepChoice, periodNode: XmlNode, periodDuration: number): DashSegment[] {
  const rep: XmlNode = choice.node;
  const set: XmlNode = choice.setNode;
  const repId: string = rep.attr('id');
  const base: string = baseUrlOf(rep, choice.base);
  const baseExplicit: boolean = choice.baseExplicit || hasBaseUrl(rep);
  const segs: DashSegment[] = [];
  const push = (url: string, rs: number = -1, re: number = -1,
    isInit: boolean = false, isWholeFile: boolean = false): void => {
    if (segs.length >= MAX_SEGMENTS_PER_TRACK) {
      throw new Error(`DASH 分片数超过上限 ${MAX_SEGMENTS_PER_TRACK}，拒绝展开`);
    }
    const s: DashSegment = new DashSegment();
    s.url = resolveUrl(base, url);
    s.rangeStart = rs;
    s.rangeEnd = re;
    s.isInit = isInit;
    s.isWholeFile = isWholeFile;
    segs.push(s);
  };

  // 分片描述可出现在 Representation / AdaptationSet / Period 任一层。
  const templates: XmlNode[] = [];
  const repTemplate: XmlNode | null = rep.child('SegmentTemplate');
  if (repTemplate) {
    templates.push(repTemplate);
  }
  const setTemplate: XmlNode | null = set.child('SegmentTemplate');
  if (setTemplate) {
    templates.push(setTemplate);
  }
  const periodTemplate: XmlNode | null = periodNode.child('SegmentTemplate');
  if (periodTemplate) {
    templates.push(periodTemplate);
  }
  const lists: XmlNode[] = [];
  const repList: XmlNode | null = rep.child('SegmentList');
  if (repList) {
    lists.push(repList);
  }
  const setList: XmlNode | null = set.child('SegmentList');
  if (setList) {
    lists.push(setList);
  }
  const periodList: XmlNode | null = periodNode.child('SegmentList');
  if (periodList) {
    lists.push(periodList);
  }
  const segBases: XmlNode[] = [];
  const repBase: XmlNode | null = rep.child('SegmentBase');
  if (repBase) {
    segBases.push(repBase);
  }
  const setBaseNode: XmlNode | null = set.child('SegmentBase');
  if (setBaseNode) {
    segBases.push(setBaseNode);
  }
  const periodBaseNode: XmlNode | null = periodNode.child('SegmentBase');
  if (periodBaseNode) {
    segBases.push(periodBaseNode);
  }

  if (templates.length > 0) {
    // 逐属性继承：Representation 只覆盖部分属性时，其余取父级（593 带回）。
    const tplAttr = (name: string): string => {
      for (const t of templates) {
        const value: string = t.attr(name);
        if (value.length > 0) {
          return value;
        }
      }
      return '';
    };
    const timescaleRaw: number = templateInt(tplAttr('timescale'), 1);
    const timescale: number = timescaleRaw > 0 ? timescaleRaw : 1;
    const duration: number = templateInt(tplAttr('duration'), 0);
    const startNumber: number = templateInt(tplAttr('startNumber'), 1);
    const presentationTimeOffset: number = templateInt(tplAttr('presentationTimeOffset'), 0);
    const mediaTpl: string = tplAttr('media');
    const initTpl: string = tplAttr('initialization');
    if (initTpl.length > 0) {
      push(fillTemplate(initTpl, repId, choice.bandwidth, startNumber, presentationTimeOffset),
        -1, -1, true);
    } else {
      // 模板下挂 Initialization 子元素（sourceURL/range）的写法同样认。
      let initNode: XmlNode | null = null;
      for (const t of templates) {
        initNode = t.child('Initialization');
        if (initNode) {
          break;
        }
      }
      if (initNode) {
        const sourceUrl: string = initNode.attr('sourceURL');
        const rangeText: string = initNode.attr('range');
        if (sourceUrl.length > 0 || rangeText.length > 0) {
          if (sourceUrl.length === 0 && !baseExplicit) {
            throw new Error('DASH SegmentTemplate Initialization 无有效媒体 BaseURL，拒绝把清单地址当媒体下载');
          }
          const r: number[] = parseRange(rangeText);
          push(sourceUrl, r[0], r[1], true);
        }
      }
    }
    if (mediaTpl.length === 0) {
      throw new Error('DASH SegmentTemplate 缺 media 模板');
    }
    let timeline: XmlNode | null = null;
    for (const t of templates) {
      timeline = t.child('SegmentTimeline');
      if (timeline) {
        break;
      }
    }
    if (timeline) {
      const sNodes: XmlNode[] = timeline.childrenNamed('S');
      let number: number = startNumber;
      let time: number = presentationTimeOffset;
      for (let idx: number = 0; idx < sNodes.length; idx++) {
        const sNode: XmlNode = sNodes[idx];
        const tAttr: string = sNode.attr('t');
        if (tAttr.length > 0) {
          if (!/^[0-9]+$/.test(tAttr)) {
            throw new Error('SegmentTimeline S@t 格式非法');
          }
          const tValue: number = Number(tAttr);
          if (!Number.isSafeInteger(tValue) || tValue < 0) {
            throw new Error('SegmentTimeline S@t 必须为非负安全整数');
          }
          time = tValue;
        }
        const dAttr: string = sNode.attr('d');
        if (!/^[0-9]+$/.test(dAttr)) {
          throw new Error('SegmentTimeline S@d 缺失或格式非法');
        }
        const d: number = Number(dAttr);
        if (!Number.isSafeInteger(d) || d <= 0) {
          throw new Error('SegmentTimeline S@d 必须为正安全整数');
        }
        const rAttr: string = sNode.attr('r');
        let repeat: number = 0;
        if (rAttr.length > 0) {
          if (!/^-?[0-9]+$/.test(rAttr)) {
            throw new Error('SegmentTimeline S@r 格式非法');
          }
          repeat = Number(rAttr);
          if (!Number.isSafeInteger(repeat) || repeat < -1) {
            throw new Error('SegmentTimeline S@r 必须为不小于 -1 的安全整数');
          }
        }
        if (repeat < 0) {
          // r=-1：优先以下一条 S 的显式 t 为终点（593 带回），
          // 末尾负重复项才按 Period 结束时间（媒体时间轴 =
          // presentationTimeOffset + Period 时长，593 带回）展开。
          let endTime: number = -1;
          if (idx + 1 < sNodes.length) {
            const nextT: string = sNodes[idx + 1].attr('t');
            if (nextT.length > 0) {
              if (!/^[0-9]+$/.test(nextT)) {
                throw new Error('SegmentTimeline 下一 S@t 格式非法');
              }
              const nextValue: number = Number(nextT);
              if (!Number.isSafeInteger(nextValue) || nextValue < 0) {
                throw new Error('SegmentTimeline 下一 S@t 必须为非负安全整数');
              }
              endTime = nextValue;
            }
          }
          if (endTime < 0) {
            if (!isFinite(periodDuration) || periodDuration <= 0) {
              throw new Error('SegmentTimeline r=-1 缺少有效的 Period 时长');
            }
            endTime = presentationTimeOffset + periodDuration * timescale;
          }
          if (!isFinite(endTime) || endTime <= time) {
            throw new Error('SegmentTimeline r=-1 展开终点非法');
          }
          const count: number = Math.ceil((endTime - time) / d);
          if (!Number.isSafeInteger(count) || count > MAX_SEGMENTS_PER_TRACK - segs.length) {
            throw new Error('SegmentTimeline 展开分片数量超过上限');
          }
          repeat = count - 1;
        }
        if (repeat + 1 > MAX_SEGMENTS_PER_TRACK - segs.length) {
          throw new Error('SegmentTimeline 展开分片数量超过上限');
        }
        if (!Number.isSafeInteger(number + repeat) ||
          !Number.isSafeInteger(time + repeat * d)) {
          throw new Error('SegmentTimeline 分片编号或时间戳超出安全整数范围');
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
      const rawCount: number = periodDuration * timescale / duration;
      const rounded: number = Math.round(rawCount);
      const tolerance: number = Math.max(1e-9,
        Math.abs(rawCount) * Number.EPSILON * 8);
      const count: number = Math.abs(rawCount - rounded) <= tolerance ?
        rounded : Math.ceil(rawCount);
      if (!isFinite(count) || count < 0 ||
        count > MAX_SEGMENTS_PER_TRACK - segs.length) {
        throw new Error(`DASH 分片数超过上限 ${MAX_SEGMENTS_PER_TRACK}，拒绝展开`);
      }
      for (let k: number = 0; k < count; k++) {
        push(fillTemplate(mediaTpl, repId, choice.bandwidth,
          startNumber + k, presentationTimeOffset + k * duration));
      }
    }
    return segs;
  }

  if (lists.length > 0) {
    const list: XmlNode = lists[0];
    const init: XmlNode | null = list.child('Initialization');
    if (init) {
      const sourceUrl: string = init.attr('sourceURL');
      const rangeText: string = init.attr('range');
      if (sourceUrl.length > 0 || rangeText.length > 0) {
        // 无 sourceURL 时用有效 BaseURL 本体 + range（同文件字节范围，593 带回）；
        // 没有显式 BaseURL 时 base 只是清单地址，拒绝误下清单。
        if (sourceUrl.length === 0 && !baseExplicit) {
          throw new Error('DASH SegmentList Initialization 无有效媒体 BaseURL，拒绝把清单地址当媒体下载');
        }
        const r: number[] = parseRange(rangeText);
        push(sourceUrl, r[0], r[1], true);
      }
    }
    for (const su of list.childrenNamed('SegmentURL')) {
      const media: string = su.attr('media');
      if (media.length === 0 && !baseExplicit) {
        throw new Error('DASH SegmentList SegmentURL 无有效媒体 BaseURL，拒绝把清单地址当媒体下载');
      }
      const r: number[] = parseRange(su.attr('mediaRange'));
      push(media, r[0], r[1]);
    }
    return segs;
  }

  if (segBases.length > 0) {
    if (!baseExplicit) {
      throw new Error('DASH SegmentBase 无有效媒体 BaseURL，拒绝把清单地址当媒体下载');
    }
    const segBase: XmlNode = segBases[0];
    const init: XmlNode | null = segBase.child('Initialization');
    if (init && init.attr('sourceURL').length > 0) {
      const r: number[] = parseRange(init.attr('range'));
      push(init.attr('sourceURL'), r[0], r[1], true);
      // init 独立文件时媒体本体整文件随后
      push('', -1, -1, false, true);
      return segs;
    }
    // init 是同一文件头部区间（或无 init 描述）：整文件一次拉完即含 init，不再拆
    push('', -1, -1, false, true);
    return segs;
  }

  // 无分片描述：显式 BaseURL 即整文件本体；没有显式 BaseURL 不能拿清单地址充数
  if (baseExplicit) {
    push('', -1, -1, false, true);
    return segs;
  }
  throw new Error('DASH Representation 无 SegmentTemplate/List/Base，无法展开');
}

/** 解析并校验 MPD：大小上限、根元素、只支持静态 VOD、拒绝 DRM，返回 MPD 节点。 */
function parseValidatedMpd(xml: string): XmlNode {
  if (xml.length > MAX_MPD_TEXT_LENGTH) {
    throw new Error(`MPD 清单过大（${xml.length} 字符，上限 ${MAX_MPD_TEXT_LENGTH}），拒绝解析`);
  }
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
  return mpd;
}

/**
 * 解析 MPD 并选轨。qualityKey 为所选视频 Representation id（空 = 最高码率）；
 * qualityKey 对不上时按 qualityBandwidth 选码率最接近的一档（同距取高码率），
 * 两者都无则最高码率。音频始终最高码率。
 * 多 Period：各 Period 选轨后拼接，兼容性/累计上限校验见 apply 与时间轴检查。
 */
export function parseMpd(xml: string, mpdUrl: string,
  qualityKey: string = '', qualityBandwidth: number = 0): DashManifest {
  const mpd: XmlNode = parseValidatedMpd(xml);
  const manifest: DashManifest = new DashManifest();
  manifest.durationSec = parseIsoDuration(mpd.attr('mediaPresentationDuration'));
  const mpdBase: string = baseUrlOf(mpd, mpdUrl);
  const mpdBaseExplicit: boolean = hasBaseUrl(mpd);
  const periods: XmlNode[] = mpd.childrenNamed('Period');
  if (periods.length === 0) {
    throw new Error('MPD 无 Period');
  }

  // 先算各 Period 起止：显式 start/duration 优先，缺失时长用下一 Period
  // 起点或清单总时长推导（593 带回），不用 0 充数。
  const periodStarts: number[] = [];
  const periodDurations: number[] = [];
  let cumulative: number = 0;
  let cumulativeKnown: boolean = true;
  for (let i: number = 0; i < periods.length; i++) {
    const startAttr: string = periods[i].attr('start');
    const explicitStart: number = startAttr.length > 0 ?
      parseIsoDuration(startAttr) : -1;
    let start: number = -1;
    if (explicitStart >= 0 && (startAttr === 'PT0S' || explicitStart > 0 || i === 0)) {
      start = explicitStart;
    } else if (cumulativeKnown) {
      start = cumulative;
    }
    periodStarts.push(start);
    const durationAttr: string = periods[i].attr('duration');
    let duration: number = durationAttr.length > 0 ?
      parseIsoDuration(durationAttr) : 0;
    if (duration <= 0 && i + 1 < periods.length) {
      const nextStartAttr: string = periods[i + 1].attr('start');
      if (nextStartAttr.length > 0 && start >= 0) {
        const nextStart: number = parseIsoDuration(nextStartAttr);
        if (nextStart > start) {
          duration = nextStart - start;
        }
      }
    }
    if (duration <= 0 && manifest.durationSec > 0 && start >= 0 &&
      manifest.durationSec > start) {
      duration = manifest.durationSec - start;
    }
    if (duration <= 0 && periods.length === 1) {
      duration = manifest.durationSec;
    }
    periodDurations.push(duration);
    if (start >= 0 && duration > 0) {
      cumulative = start + duration;
      cumulativeKnown = true;
    } else {
      cumulativeKnown = false;
    }
  }
  // 残余补完：多 Period 时间轴必须连续（显式 start 与前一 Period 结束
  // 对不上 = 有空洞/重叠，拼接会音画错位或时间戳回退，明确拒绝）。
  for (let i: number = 1; i < periods.length; i++) {
    const prevEnd: number = periodStarts[i - 1] >= 0 && periodDurations[i - 1] > 0 ?
      periodStarts[i - 1] + periodDurations[i - 1] : -1;
    const startAttr: string = periods[i].attr('start');
    if (prevEnd >= 0 && startAttr.length > 0 && periodStarts[i] >= 0 &&
      Math.abs(periodStarts[i] - prevEnd) > 0.5) {
      throw new Error(
        `DASH 多 Period 时间轴不连续（Period ${i} 起点 ${periodStarts[i]}s，前一 Period 结束 ${prevEnd}s），暂不支持拼接下载`);
    }
  }

  let totalSegments: number = 0;
  for (let periodIndex: number = 0; periodIndex < periods.length; periodIndex++) {
    const period: XmlNode = periods[periodIndex];
    const periodBase: string = baseUrlOf(period, mpdBase);
    const periodBaseExplicit: boolean = mpdBaseExplicit || hasBaseUrl(period);
    const periodDuration: number = periodDurations[periodIndex];
    const videoChoices: RepChoice[] = [];
    const audioChoices: RepChoice[] = [];
    for (const set of period.childrenNamed('AdaptationSet')) {
      const setBase: string = baseUrlOf(set, periodBase);
      const setBaseExplicit: boolean = periodBaseExplicit || hasBaseUrl(set);
      for (const rep of set.childrenNamed('Representation')) {
        const kind: string = trackKind(set, rep);
        if (kind.length === 0) {
          continue;
        }
        const choice: RepChoice = new RepChoice();
        choice.node = rep;
        choice.setNode = set;
        choice.base = setBase;
        choice.baseExplicit = setBaseExplicit;
        choice.bandwidth = parseInt(rep.attr('bandwidth') || '0', 10) || 0;
        if (kind === 'video') {
          videoChoices.push(choice);
        } else {
          audioChoices.push(choice);
        }
      }
    }
    let bestVideo: RepChoice | null = null;
    if (qualityKey.length > 0) {
      for (const choice of videoChoices) {
        if (choice.node.attr('id') === qualityKey) {
          bestVideo = choice;
          break;
        }
      }
    }
    if (!bestVideo && qualityBandwidth > 0 && videoChoices.length > 0) {
      let bestDiff: number = -1;
      for (const choice of videoChoices) {
        const diff: number = Math.abs(choice.bandwidth - qualityBandwidth);
        if (!bestVideo || diff < bestDiff ||
          (diff === bestDiff && choice.bandwidth > bestVideo.bandwidth)) {
          bestVideo = choice;
          bestDiff = diff;
        }
      }
    }
    if (!bestVideo) {
      for (const choice of videoChoices) {
        if (!bestVideo || choice.bandwidth > bestVideo.bandwidth) {
          bestVideo = choice;
        }
      }
    }
    let bestAudio: RepChoice | null = null;
    for (const choice of audioChoices) {
      if (!bestAudio || choice.bandwidth > bestAudio.bandwidth) {
        bestAudio = choice;
      }
    }

    const apply = (choice: RepChoice | null, kind: string): void => {
      if (!choice) {
        return;
      }
      const segs: DashSegment[] = expandSegments(choice, period, periodDuration);
      let mediaCount: number = 0;
      for (const seg of segs) {
        if (!seg.isInit || seg.isWholeFile) {
          mediaCount++;
        }
      }
      if (mediaCount === 0) {
        throw new Error('DASH 轨道展开后无有效媒体分片，拒绝下载');
      }
      const codecs: string = choice.node.attr('codecs') || choice.setNode.attr('codecs');
      const mimeType: string = choice.node.attr('mimeType') || choice.setNode.attr('mimeType');
      const repId: string = choice.node.attr('id');
      const width: number = parseInt(
        choice.node.attr('width') || choice.setNode.attr('width') || '0', 10) || 0;
      const height: number = parseInt(
        choice.node.attr('height') || choice.setNode.attr('height') || '0', 10) || 0;
      let track: DashTrack | null = kind === 'video' ? manifest.video : manifest.audio;
      if (track) {
        // 多 Period 拼接兼容性（593 核心已修 + 残余补完）：编码/MIME/
        // 轨道标识/分辨率/初始化段存在性与内容/整文件，任一不一致都
        // 明确拒绝，不拼出损坏或音画不同步的文件。
        if (track.codecs.length > 0 && codecs.length > 0 &&
          track.codecs.toLowerCase() !== codecs.toLowerCase()) {
          throw new Error(
            `DASH 多 Period ${kind} 轨编码不一致（${track.codecs} → ${codecs}），暂不支持拼接下载`);
        }
        if (track.mimeType.length > 0 && mimeType.length > 0 &&
          track.mimeType.toLowerCase() !== mimeType.toLowerCase()) {
          throw new Error(
            `DASH 多 Period ${kind} 轨 MIME 不一致（${track.mimeType} → ${mimeType}），暂不支持拼接下载`);
        }
        if (track.repId.length > 0 && repId.length > 0 && track.repId !== repId) {
          throw new Error(
            `DASH 多 Period ${kind} 轨 Representation 不一致（${track.repId} → ${repId}），暂不支持拼接下载`);
        }
        if ((track.width > 0 && width > 0 && track.width !== width) ||
          (track.height > 0 && height > 0 && track.height !== height)) {
          throw new Error(
            `DASH 多 Period ${kind} 轨分辨率不一致（${track.width}x${track.height} → ${width}x${height}），暂不支持拼接下载`);
        }
        const existingHasInit: boolean = track.segments.length > 0 &&
          track.segments[0].isInit;
        const newHasInit: boolean = segs.length > 0 && segs[0].isInit;
        if (existingHasInit !== newHasInit) {
          throw new Error('DASH 多 Period 初始化段存在性不一致，暂不支持拼接下载');
        }
        let existingWholeFile: boolean = false;
        for (const seg of track.segments) {
          if (seg.isWholeFile) {
            existingWholeFile = true;
            break;
          }
        }
        let newWholeFile: boolean = false;
        for (const seg of segs) {
          if (seg.isWholeFile) {
            newWholeFile = true;
            break;
          }
        }
        if (existingWholeFile || newWholeFile) {
          throw new Error('DASH 多 Period 整文件（SegmentBase）拼接暂不支持');
        }
        if (existingHasInit && newHasInit) {
          const oldInit: DashSegment = track.segments[0];
          const newInit: DashSegment = segs[0];
          if (oldInit.url !== newInit.url ||
            oldInit.rangeStart !== newInit.rangeStart ||
            oldInit.rangeEnd !== newInit.rangeEnd) {
            throw new Error(
              `DASH 多 Period ${kind} 轨初始化段不一致，暂不支持拼接下载`);
          }
        }
      } else {
        track = new DashTrack();
        track.kind = kind;
        track.mimeType = mimeType;
        track.codecs = codecs;
        track.bandwidth = choice.bandwidth;
        track.repId = repId;
        track.width = width;
        track.height = height;
        if (kind === 'video') {
          manifest.video = track;
        } else {
          manifest.audio = track;
        }
      }
      // 残余补完：合并前校验累计分片数（单轨 + 清单总量），逐项追加
      // 不用 concat 反复复制；重复的相同 init 段只保留一份。
      let appendCount: number = 0;
      for (let i: number = 0; i < segs.length; i++) {
        if (i === 0 && segs[i].isInit && track.segments.length > 0 &&
          track.segments[0].isInit) {
          continue;
        }
        appendCount++;
      }
      if (track.segments.length + appendCount > MAX_SEGMENTS_PER_TRACK ||
        totalSegments + appendCount > MAX_SEGMENTS_TOTAL) {
        throw new Error(`DASH 分片数超过上限 ${MAX_SEGMENTS_PER_TRACK}，拒绝展开`);
      }
      for (let i: number = 0; i < segs.length; i++) {
        if (i === 0 && segs[i].isInit && track.segments.length > 0 &&
          track.segments[0].isInit) {
          continue;
        }
        track.segments.push(segs[i]);
        totalSegments++;
      }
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

/**
 * 正文是否像 MPD：跳过 BOM/空白/XML 声明/注释/DOCTYPE 后，
 * 根元素必须是（可带命名空间前缀的）MPD。只看开头不全文搜索，
 * 避免 HTML 里嵌个 <MPD 字样就误判。
 */
export function looksLikeMpdText(text: string): boolean {
  let t: string = text ?? '';
  if (t.length > 0 && t.charCodeAt(0) === 65279) {
    t = t.substring(1);
  }
  let i: number = 0;
  const n: number = t.length;
  while (i < n) {
    const ch: string = t.charAt(i);
    if (ch === ' ' || ch === '\t' || ch === '\r' || ch === '\n') {
      i++;
      continue;
    }
    if (t.startsWith('<?', i)) {
      const end: number = t.indexOf('?>', i + 2);
      if (end < 0) {
        return false;
      }
      i = end + 2;
      continue;
    }
    if (t.startsWith('<!--', i)) {
      const end: number = t.indexOf('-->', i + 4);
      if (end < 0) {
        return false;
      }
      i = end + 3;
      continue;
    }
    if (t.startsWith('<!DOCTYPE', i)) {
      let end: number = -1;
      try {
        end = scanDoctypeEnd(t, i);
      } catch (e) {
        return false;
      }
      if (end < 0) {
        return false;
      }
      i = end + 1;
      continue;
    }
    break;
  }
  return /^<([A-Za-z_][A-Za-z0-9_.\-]*:)?MPD(?=[\s\/>]|$)/.test(t.substring(i));
}

/** MPD 一个视频 Representation 的画质选项（key 为 Representation id） */
export class DashQualityOption {
  key: string = '';
  bandwidth: number = 0;
  width: number = 0;
  height: number = 0;
  codecs: string = '';
  /** 按 (视频码率+最高音频码率)×时长/8 估算的字节数，时长/码率未知为 0 */
  estimatedBytes: number = 0;
}

/**
 * 列出 MPD 全部视频画质选项（仅第一个 Period 的视频轨，去重后按码率降序），
 * estimatedBytes 含最高音频轨码率。清单非法/动态/DRM 时由 parseValidatedMpd 抛错。
 */
export function listDashQualities(xml: string, mpdUrl: string): DashQualityOption[] {
  const mpd: XmlNode = parseValidatedMpd(xml);
  const durationSec: number = parseIsoDuration(mpd.attr('mediaPresentationDuration') || '');
  const options: DashQualityOption[] = [];
  const seen: Set<string> = new Set<string>();
  let audioBandwidth: number = 0;
  const periods: XmlNode[] = mpd.childrenNamed('Period');
  for (let periodIndex: number = 0; periodIndex < periods.length; periodIndex++) {
    const period: XmlNode = periods[periodIndex];
    for (const set of period.childrenNamed('AdaptationSet')) {
      for (const rep of set.childrenNamed('Representation')) {
        const kind: string = trackKind(set, rep);
        if (kind === 'audio') {
          const bw: number = parseInt(rep.attr('bandwidth') || '0', 10) || 0;
          if (bw > audioBandwidth) {
            audioBandwidth = bw;
          }
          continue;
        }
        if (periodIndex !== 0 || kind !== 'video') {
          continue;
        }
        const repId: string = rep.attr('id') || '';
        const bandwidth: number = parseInt(rep.attr('bandwidth') || '0', 10) || 0;
        const width: number = parseInt(rep.attr('width') || set.attr('width') || '0', 10) || 0;
        const height: number = parseInt(rep.attr('height') || set.attr('height') || '0', 10) || 0;
        const codecs: string = rep.attr('codecs') || set.attr('codecs') || '';
        const dedupeKey: string = `${repId.length}:${repId}:${bandwidth}:${height}`;
        if (seen.has(dedupeKey)) {
          continue;
        }
        seen.add(dedupeKey);
        const option: DashQualityOption = new DashQualityOption();
        option.key = repId;
        option.bandwidth = bandwidth;
        option.width = width;
        option.height = height;
        option.codecs = codecs;
        options.push(option);
      }
    }
  }
  for (const option of options) {
    option.estimatedBytes = durationSec > 0 && option.bandwidth > 0 ?
      Math.floor((option.bandwidth + audioBandwidth) * durationSec / 8) : 0;
  }
  options.sort((a: DashQualityOption, b: DashQualityOption) => b.bandwidth - a.bandwidth);
  return options;
}
