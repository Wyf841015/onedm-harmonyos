/**
 * PageMediaProbe：通用网页媒体嗅探与画质探测（r751 恢复，第4a批）。
 * 扫描页面 HTML/内嵌 JSON/meta 提取媒体候选，展开 HLS master 为多画质选项
 * （下载前画质确认标大小），并对候选做尺寸/大小探测。
 */
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import webview from '@ohos.web.webview';
import cryptoFramework from '@ohos.security.cryptoFramework';
import { HttpClient } from '../utils/HttpClient';
import { logInfo, logWarn, redactUrlForLog } from '../utils/Logger';
import {
  formatSize, hostnameOf, originOf, resolveUrl, sameSiteUrl, sanitizeFileName, titleAsPrefix
} from '../utils/UrlUtils';
import { QualityFetchResult, QualityOption, QualityProbe } from './QualityProbe';
import { DEFAULT_USER_AGENT, SettingsStore } from './SettingsStore';
import { ShareParser } from './ShareParser';
import { SiteSettings, SiteSettingsStore } from './SiteSettingsStore';
import { SniffRuleManager } from './SniffRuleManager';
import { TempDirs } from './TempDirs';

const TAG: string = 'PageMediaProbe';
const PAGE_TIMEOUT: number = 15000;
const PROBE_TIMEOUT: number = 6000;
const HTML_LIMIT: number = 4 * 1024 * 1024;
const ARRAY_LIMIT: number = 512 * 1024;
const DEFINITION_LIMIT: number = 4;
const SCAN_LIMIT: number = 2000;
const CANDIDATE_LIMIT: number = 12;
const PROBE_LIMIT: number = 8;
const DIRECT_EXTENSIONS: string[] = [
  'mp4', 'mkv', 'mov', 'webm', 'm4v', 'flv', 'avi', 'ts', 'm3u8', 'mpd', 'mp3', 'm4a', 'aac',
  'flac', 'wav', 'ogg', 'opus', 'zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz', 'tgz', 'apk',
  'hap', 'apks', 'aab', 'xapk', 'apkm', 'ipa', 'app', 'hsp', 'har', 'pdf', 'jpg', 'jpeg',
  'png', 'gif', 'webp', 'epub', 'iso', 'exe', 'dmg', 'msi', 'pkg', 'deb', 'rpm', 'appimage',
  'msix', 'appx', 'msixbundle', 'appxbundle', 'flatpak', 'snap'
];
const PAGE_EXTENSIONS: string[] = [
  'html', 'htm', 'shtml', 'php', 'asp', 'aspx', 'jsp', 'do', 'action', 'cfm', 'ashx', 'asmx'
];
const MEDIA_EXTENSIONS: string[] = ['mp4', 'webm', 'mov', 'm4v', 'flv', 'm3u8', 'mpd'];
const AUDIO_EXTENSIONS: string[] = ['mp3', 'm4a', 'aac', 'ogg', 'oga', 'opus', 'wav', 'flac', 'weba'];
const IMAGE_EXTENSIONS: string[] = ['jpg', 'jpeg', 'png', 'gif', 'webp', 'avif', 'bmp'];
const ARCHIVE_EXTENSIONS: string[] = ['zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz', 'tgz', 'iso'];
const INSTALLER_EXTENSIONS: string[] = ['apk', 'hap', 'apks', 'aab', 'xapk', 'apkm', 'ipa',
  'app', 'hsp', 'har', 'exe', 'dmg', 'msi', 'pkg', 'deb', 'rpm', 'appimage',
  'msix', 'appx', 'msixbundle', 'appxbundle', 'flatpak', 'snap'];
const IMAGE_LIMIT: number = 12;
const FILE_LIMIT: number = 24;
const VIDEO_META: string[] = [
  'og:video', 'og:video:url', 'og:video:secure_url', 'twitter:player:stream',
  'og:audio', 'og:audio:url', 'og:audio:secure_url'
];
const AD_PATHS: string[] = ['pre_videos', 'preroll', 'midroll', 'outstream', 'vast', '/ads/'];
const TITLE_SITES: string[] = ['youtube', 'vimeo', 'bilibili'];

class UtlsHlsResult {
  playlist: string = '';
  options: QualityOption[] = [];
}

function pageMediaCleanTextUrl(raw: string): string {
  let url: string = raw.trim();
  if (url.length === 0) {
    return '';
  }
  url = url.replace(/&amp;/gi, '&');
  url = url.replace(/&#38;/gi, '&');
  url = url.replace(/&#x26;/gi, '&');
  const queryIndex: number = url.indexOf('?');
  const hashIndex: number = url.indexOf('#');
  if (queryIndex < 0 && hashIndex < 0) {
    url = url.replace(/[.,;)\]}]+$/, '');
  }
  return url;
}

function pageMediaHlsFailureReason(error: Error): string {
  const message: string = error.message.toLowerCase();
  if (/超时|timeout|timed out/.test(message)) {
    return 'timeout';
  }
  if (/清单为空|empty playlist|empty manifest/.test(message)) {
    return 'empty_playlist';
  }
  if (/\b401\b/.test(message)) {
    return 'http_401';
  }
  if (/\b403\b/.test(message)) {
    return 'http_403';
  }
  if (/\b404\b/.test(message)) {
    return 'http_404';
  }
  if (/\b429\b/.test(message)) {
    return 'http_429';
  }
  if (/\b5[0-9]{2}\b/.test(message)) {
    return 'http_5xx';
  }
  if (/证书|certificate|ssl|tls/.test(message)) {
    return 'tls_error';
  }
  if (/网络|network|connect|dns|socket/.test(message)) {
    return 'network_error';
  }
  if (/解析|parse|invalid|格式/.test(message)) {
    return 'parse_error';
  }
  return 'fetch_error';
}

function pageMediaIsSupportedUrl(url: string): boolean {
  const path: string = url.split('#')[0].split('?')[0];
  return /\.(?:mp4|webm|mov|m4v|flv|m3u8|mpd|mp3|m4a|aac|ogg|oga|opus|wav|flac|weba)$/i.test(path);
}

function pageMediaLogHlsStats(stats: PageMediaHlsStats, candidateCount: number): void {
  logInfo(`[${TAG}] HLS 展开 master=${stats.master} attempted=${stats.attempted} expanded=${stats.expanded} failed=${stats.failed} reason=${stats.reasonText()} candidates=${candidateCount}`);
}

export class PageMediaCandidate {
  url: string = '';
  fileName: string = '';
  format: string = '';
  height: number = 0;
  width: number = 0;
  bandwidth: number = 0;
  estimatedBytes: number = 0;
  isHls: boolean = false;
  isDash: boolean = false;
  isAudio: boolean = false;
  /** video/audio/image/archive/installer，空串按扩展名推断 */
  kind: string = '';
  durationSec: number = 0;
  title: string = '';
  referer: string = '';
  cookies: string = '';
  headersJson: string = '';
  contentType: string = '';
  qualityKey: string = '';
  mainVideo: boolean = false;
  probeInvalid: boolean = false;
  /** 大小为接口精确值（PikPak detail），弹窗不再后台复探 */
  sizeExact: boolean = false;
  defaultQualityKind: string = '';
}

export class PageMediaResult {
  title: string = '';
  noteText: string = '';
  pageUrl: string = '';
  candidates: PageMediaCandidate[] = [];
  options: QualityOption[] = [];
  directMedia: boolean = false;
}

class ScanContext {
  pageUrl: string = '';
  ogTitle: string = '';
  pageWidth: number = 0;
  pageDurationSec: number = 0;
  pageHeight: number = 0;
  items: PageMediaCandidate[] = [];
  byUrl: Map<string, PageMediaCandidate> = new Map();
  definitions: number = 0;
  metadata: number = 0;
  textMatches: number = 0;
  filtered: number = 0;
  youPornVideoId: string = '';
  scanningMainDefinitions: boolean = false;
  xhamsterDeciphered: number = 0;
  xhamsterMp4: number = 0;
  ogImageWidth: number = 0;
  ogImageHeight: number = 0;
  assetImages: number = 0;
  assetFiles: number = 0;
}

class PageAssetImgHit {
  url: string = '';
  w: number = 0;
  h: number = 0;
  alt: string = '';
}

class IndexedCandidate {
  index: number = 0;
  item: PageMediaCandidate = new PageMediaCandidate();
}

class ProbeState {
  settled: boolean = false;
}

class PageMediaHlsStats {
  master: number = 0;
  attempted: number = 0;
  expanded: number = 0;
  failed: number = 0;
  reasons: Map<string, number> = new Map();

  addFailure(reason: string): void {
    this.failed++;
    this.addReason(reason);
  }

  addReason(reason: string): void {
    this.reasons.set(reason, (this.reasons.get(reason) || 0) + 1);
  }

  reasonText(): string {
    if (this.reasons.size === 0) {
      return 'none';
    }
    const parts: string[] = [];
    this.reasons.forEach((count: number, reason: string) => {
      parts.push(`${reason}:${count}`);
    });
    return parts.join(',');
  }
}

class PageMediaDimensions {
  width: number = 0;
  height: number = 0;
}

class PageMediaBitReader {
  private data: Uint8Array;
  private bitPos: number = 0;

  constructor(data: Uint8Array) {
    this.data = data;
  }

  readBit(): number {
    return this.readBits(1);
  }

  readBits(count: number): number {
    if (count < 0 || count > 32 || this.bitPos + count > this.data.length * 8) {
      throw new Error('Invalid bitstream');
    }
    let value: number = 0;
    for (let i: number = 0; i < count; i++) {
      value = value * 2 + ((this.data[this.bitPos >> 3] >> (7 - (this.bitPos & 7))) & 1);
      this.bitPos++;
    }
    return value;
  }

  skipBits(count: number): void {
    if (count < 0 || this.bitPos + count > this.data.length * 8) {
      throw new Error('Invalid bitstream');
    }
    this.bitPos += count;
  }

  readUE(): number {
    let leadingZeros: number = 0;
    while (this.readBit() === 0) {
      leadingZeros++;
      if (leadingZeros > 31) {
        throw new Error('Invalid Exp-Golomb');
      }
    }
    return Math.pow(2, leadingZeros) - 1 + this.readBits(leadingZeros);
  }

  readSE(): number {
    const ue: number = this.readUE();
    return (ue & 1) !== 0 ? (ue + 1) / 2 : -(ue / 2);
  }
}

/** 从媒体字节流（MP4 box / AnnexB NAL）中解析视频宽高，取面积最大的一组。 */
class PageMediaDimensionParser {
  static parse(data: Uint8Array): PageMediaDimensions {
    const dimensions: PageMediaDimensions = new PageMediaDimensions();
    if (data.length < 4) {
      return dimensions;
    }
    PageMediaDimensionParser.scanBoxes(data, dimensions);
    PageMediaDimensionParser.scanAnnexB(data, dimensions);
    return dimensions;
  }

  /** 逐字节扫描 tkhd/avcC/hvcC box（不依赖容器结构，容忍截断/拼接流）。 */
  private static scanBoxes(data: Uint8Array, dimensions: PageMediaDimensions): void {
    for (let i: number = 4; i + 4 <= data.length; i++) {
      const first: number = data[i];
      if (first !== 116 && first !== 97 && first !== 104) {
        continue;
      }
      const isTkhd: boolean = first === 116 && data[i + 1] === 107 && data[i + 2] === 104 && data[i + 3] === 100;
      const isAvcC: boolean = first === 97 && data[i + 1] === 118 && data[i + 2] === 99 && data[i + 3] === 67;
      const isHvcC: boolean = first === 104 && data[i + 1] === 118 && data[i + 2] === 99 && data[i + 3] === 67;
      if (!isTkhd && !isAvcC && !isHvcC) {
        continue;
      }
      const boxStart: number = i - 4;
      let size: number = PageMediaDimensionParser.readU32(data, boxStart);
      let headerSize: number = 8;
      if (size === 1) {
        // 64 位 largesize
        if (boxStart + 16 > data.length) {
          continue;
        }
        const sizeHigh: number = PageMediaDimensionParser.readU32(data, boxStart + 8);
        const sizeLow: number = PageMediaDimensionParser.readU32(data, boxStart + 12);
        if (sizeHigh < 0 || sizeLow < 0 || sizeHigh > 2097151) {
          continue;
        }
        size = sizeHigh * 4294967296 + sizeLow;
        headerSize = 16;
      } else if (size === 0) {
        size = data.length - boxStart;
      }
      if (size < headerSize || size > data.length - boxStart) {
        continue;
      }
      const payloadStart: number = boxStart + headerSize;
      const boxEnd: number = boxStart + size;
      if (isTkhd) {
        PageMediaDimensionParser.parseTkhd(data, payloadStart, boxEnd, dimensions);
      } else if (isAvcC) {
        PageMediaDimensionParser.parseAvcC(data, payloadStart, boxEnd, dimensions);
      } else {
        PageMediaDimensionParser.parseHvcC(data, payloadStart, boxEnd, dimensions);
      }
    }
  }

  /** 扫描 AnnexB 起始码（00 00 [00] 01），逐个 NAL 交给 parseAnnexBNal。 */
  private static scanAnnexB(data: Uint8Array, dimensions: PageMediaDimensions): void {
    let nalStart: number = -1;
    let zeros: number = 0;
    for (let i: number = 0; i < data.length; i++) {
      const byte: number = data[i];
      if (byte === 0) {
        zeros++;
      } else {
        if (byte === 1 && zeros >= 2) {
          const nalEnd: number = i - zeros;
          if (nalStart >= 0 && nalEnd > nalStart) {
            PageMediaDimensionParser.parseAnnexBNal(data, nalStart, nalEnd, dimensions);
          }
          nalStart = i + 1;
        }
        zeros = 0;
      }
    }
    const end: number = data.length - zeros;
    if (nalStart >= 0 && end > nalStart) {
      PageMediaDimensionParser.parseAnnexBNal(data, nalStart, end, dimensions);
    }
  }

  private static parseAnnexBNal(data: Uint8Array, start: number, end: number,
    dimensions: PageMediaDimensions): void {
    if (start < 0 || start >= end || end > data.length) {
      return;
    }
    const header: number = data[start];
    if ((header & 128) !== 0) {
      return;
    }
    if ((header & 31) === 7) {
      PageMediaDimensionParser.parseH264SPS(data, start, end, dimensions);
    } else if (((header >> 1) & 63) === 33) {
      PageMediaDimensionParser.parseHEVCSPS(data, start, end, dimensions);
    }
  }

  private static parseTkhd(data: Uint8Array, start: number, end: number,
    dimensions: PageMediaDimensions): void {
    if (start < 0 || start >= end || end > data.length) {
      return;
    }
    const version: number = data[start];
    let required: number = 0;
    if (version === 0) {
      required = 84;
    } else if (version === 1) {
      required = 96;
    } else {
      return;
    }
    if (end - start < required) {
      return;
    }
    // 末尾 8 字节为 16.16 定点宽高
    const widthFixed: number = PageMediaDimensionParser.readU32(data, end - 8);
    const heightFixed: number = PageMediaDimensionParser.readU32(data, end - 4);
    if (widthFixed <= 0 || heightFixed <= 0) {
      return;
    }
    PageMediaDimensionParser.update(dimensions, widthFixed / 65536, heightFixed / 65536);
  }

  private static parseAvcC(data: Uint8Array, start: number, end: number,
    dimensions: PageMediaDimensions): void {
    if (start < 0 || start + 6 > end || end > data.length || data[start] !== 1) {
      return;
    }
    const spsCount: number = data[start + 5] & 31;
    let offset: number = start + 6;
    for (let i: number = 0; i < spsCount; i++) {
      if (offset + 2 > end) {
        return;
      }
      const length: number = PageMediaDimensionParser.readU16(data, offset);
      offset += 2;
      if (length <= 0 || length > end - offset) {
        return;
      }
      PageMediaDimensionParser.parseH264SPS(data, offset, offset + length, dimensions);
      offset += length;
    }
  }

  private static parseHvcC(data: Uint8Array, start: number, end: number,
    dimensions: PageMediaDimensions): void {
    if (start < 0 || start + 23 > end || end > data.length || data[start] !== 1) {
      return;
    }
    const arrayCount: number = data[start + 22];
    let offset: number = start + 23;
    for (let i: number = 0; i < arrayCount; i++) {
      if (offset + 3 > end) {
        return;
      }
      const nalType: number = data[offset] & 63;
      const nalCount: number = PageMediaDimensionParser.readU16(data, offset + 1);
      offset += 3;
      if (nalCount < 0 || nalCount > Math.floor((end - offset) / 2)) {
        return;
      }
      for (let j: number = 0; j < nalCount; j++) {
        if (offset + 2 > end) {
          return;
        }
        const length: number = PageMediaDimensionParser.readU16(data, offset);
        offset += 2;
        if (length <= 0 || length > end - offset) {
          return;
        }
        if (nalType === 33) {
          PageMediaDimensionParser.parseHEVCSPS(data, offset, offset + length, dimensions);
        }
        offset += length;
      }
    }
  }

  private static parseH264SPS(data: Uint8Array, start: number, end: number,
    dimensions: PageMediaDimensions): void {
    if (start < 0 || start + 4 > end || end > data.length) {
      return;
    }
    if ((data[start] & 128) !== 0 || (data[start] & 31) !== 7) {
      return;
    }
    try {
      const reader: PageMediaBitReader =
        new PageMediaBitReader(PageMediaDimensionParser.rbsp(data, start + 1, end));
      const profileIdc: number = reader.readBits(8);
      reader.skipBits(8);
      reader.skipBits(8);
      const seqParameterSetId: number = reader.readUE();
      if (seqParameterSetId > 31) {
        return;
      }
      let chromaFormatIdc: number = 1;
      let separateColourPlaneFlag: number = 0;
      if (PageMediaDimensionParser.isHighProfile(profileIdc)) {
        chromaFormatIdc = reader.readUE();
        if (chromaFormatIdc > 3) {
          return;
        }
        if (chromaFormatIdc === 3) {
          separateColourPlaneFlag = reader.readBit();
        }
        const bitDepthLumaMinus8: number = reader.readUE();
        const bitDepthChromaMinus8: number = reader.readUE();
        if (bitDepthLumaMinus8 > 6 || bitDepthChromaMinus8 > 6) {
          return;
        }
        reader.skipBits(1);
        const seqScalingMatrixPresentFlag: number = reader.readBit();
        if (seqScalingMatrixPresentFlag !== 0) {
          const scalingListCount: number = chromaFormatIdc === 3 ? 12 : 8;
          for (let i: number = 0; i < scalingListCount; i++) {
            if (reader.readBit() !== 0) {
              PageMediaDimensionParser.skipScalingList(reader, i < 6 ? 16 : 64);
            }
          }
        }
      }
      const log2MaxFrameNumMinus4: number = reader.readUE();
      if (log2MaxFrameNumMinus4 > 12) {
        return;
      }
      const picOrderCntType: number = reader.readUE();
      if (picOrderCntType === 0) {
        const log2MaxPicOrderCntLsbMinus4: number = reader.readUE();
        if (log2MaxPicOrderCntLsbMinus4 > 12) {
          return;
        }
      } else if (picOrderCntType === 1) {
        reader.skipBits(1);
        reader.readSE();
        reader.readSE();
        const numRefFramesInPicOrderCntCycle: number = reader.readUE();
        if (numRefFramesInPicOrderCntCycle > 255) {
          return;
        }
        for (let i: number = 0; i < numRefFramesInPicOrderCntCycle; i++) {
          reader.readSE();
        }
      } else if (picOrderCntType !== 2) {
        return;
      }
      reader.readUE();
      reader.skipBits(1);
      const picWidthInMbsMinus1: number = reader.readUE();
      const picHeightInMapUnitsMinus1: number = reader.readUE();
      if (picWidthInMbsMinus1 > 4095 || picHeightInMapUnitsMinus1 > 4095) {
        return;
      }
      const frameMbsOnlyFlag: number = reader.readBit();
      if (frameMbsOnlyFlag === 0) {
        reader.skipBits(1);
      }
      reader.skipBits(1);
      let cropLeft: number = 0;
      let cropRight: number = 0;
      let cropTop: number = 0;
      let cropBottom: number = 0;
      if (reader.readBit() !== 0) {
        cropLeft = reader.readUE();
        cropRight = reader.readUE();
        cropTop = reader.readUE();
        cropBottom = reader.readUE();
      }
      const chromaArrayType: number = separateColourPlaneFlag !== 0 ? 0 : chromaFormatIdc;
      let cropUnitX: number = 1;
      let cropUnitY: number = 2 - frameMbsOnlyFlag;
      if (chromaArrayType !== 0) {
        const subWidthC: number = chromaArrayType === 3 ? 1 : 2;
        const subHeightC: number = chromaArrayType === 1 ? 2 : 1;
        cropUnitX = subWidthC;
        cropUnitY = subHeightC * (2 - frameMbsOnlyFlag);
      }
      const width: number = (picWidthInMbsMinus1 + 1) * 16 - cropUnitX * (cropLeft + cropRight);
      const height: number =
        (picHeightInMapUnitsMinus1 + 1) * 16 * (2 - frameMbsOnlyFlag) - cropUnitY * (cropTop + cropBottom);
      PageMediaDimensionParser.update(dimensions, width, height);
    } catch (e) {
      // SPS 截断/损坏时放弃该 NAL，不影响其它候选
    }
  }

  private static parseHEVCSPS(data: Uint8Array, start: number, end: number,
    dimensions: PageMediaDimensions): void {
    if (start < 0 || start + 3 > end || end > data.length) {
      return;
    }
    if ((data[start] & 128) !== 0 || ((data[start] >> 1) & 63) !== 33 || (data[start + 1] & 7) !== 0) {
      return;
    }
    try {
      const reader: PageMediaBitReader =
        new PageMediaBitReader(PageMediaDimensionParser.rbsp(data, start + 2, end));
      reader.skipBits(4);
      const maxSubLayersMinus1: number = reader.readBits(3);
      if (maxSubLayersMinus1 > 6) {
        return;
      }
      reader.skipBits(1);
      PageMediaDimensionParser.skipProfileTierLevel(reader, maxSubLayersMinus1);
      const spsSeqParameterSetId: number = reader.readUE();
      if (spsSeqParameterSetId > 15) {
        return;
      }
      const chromaFormatIdc: number = reader.readUE();
      if (chromaFormatIdc > 3) {
        return;
      }
      let separateColourPlaneFlag: number = 0;
      if (chromaFormatIdc === 3) {
        separateColourPlaneFlag = reader.readBit();
      }
      let width: number = reader.readUE();
      let height: number = reader.readUE();
      if (width === 0 || height === 0 || width > 65536 || height > 65536) {
        return;
      }
      if (reader.readBit() !== 0) {
        const confWinLeftOffset: number = reader.readUE();
        const confWinRightOffset: number = reader.readUE();
        const confWinTopOffset: number = reader.readUE();
        const confWinBottomOffset: number = reader.readUE();
        const chromaArrayType: number = separateColourPlaneFlag !== 0 ? 0 : chromaFormatIdc;
        const subWidthC: number = chromaArrayType === 1 || chromaArrayType === 2 ? 2 : 1;
        const subHeightC: number = chromaArrayType === 1 ? 2 : 1;
        width -= subWidthC * (confWinLeftOffset + confWinRightOffset);
        height -= subHeightC * (confWinTopOffset + confWinBottomOffset);
      }
      PageMediaDimensionParser.update(dimensions, width, height);
    } catch (e) {
      // SPS 截断/损坏时放弃该 NAL，不影响其它候选
    }
  }

  /** 去除 emulation prevention byte（00 00 03 -> 00 00），最多取 64KB。 */
  private static rbsp(data: Uint8Array, start: number, end: number): Uint8Array {
    if (start < 0 || start >= end || end > data.length) {
      throw new Error('Invalid NAL');
    }
    const limit: number = Math.min(end, start + 65536);
    const out: Uint8Array = new Uint8Array(limit - start);
    let outLength: number = 0;
    let zeros: number = 0;
    for (let i: number = start; i < limit; i++) {
      const byte: number = data[i];
      if (zeros >= 2 && byte === 3 && i + 1 < end && data[i + 1] <= 3) {
        zeros = 0;
        continue;
      }
      out[outLength++] = byte;
      zeros = byte === 0 ? zeros + 1 : 0;
    }
    return out.subarray(0, outLength);
  }

  private static readU16(data: Uint8Array, offset: number): number {
    if (offset < 0 || offset + 2 > data.length) {
      return -1;
    }
    return data[offset] * 256 + data[offset + 1];
  }

  private static readU32(data: Uint8Array, offset: number): number {
    if (offset < 0 || offset + 4 > data.length) {
      return -1;
    }
    return data[offset] * 16777216 + data[offset + 1] * 65536 + data[offset + 2] * 256 + data[offset + 3];
  }

  /** 校验尺寸合理性后，仅当面积更大时更新。 */
  private static update(dimensions: PageMediaDimensions, width: number, height: number): void {
    if (!Number.isFinite(width) || !Number.isFinite(height)) {
      return;
    }
    const roundedWidth: number = Math.round(width);
    const roundedHeight: number = Math.round(height);
    if (roundedWidth < 256 || roundedWidth > 7680 || roundedHeight < 144 || roundedHeight > 4320) {
      return;
    }
    const ratio: number = roundedWidth / roundedHeight;
    if (ratio < 0.2 || ratio > 5) {
      return;
    }
    if (roundedWidth * roundedHeight > dimensions.width * dimensions.height) {
      dimensions.width = roundedWidth;
      dimensions.height = roundedHeight;
    }
  }

  private static isHighProfile(profileIdc: number): boolean {
    return profileIdc === 44 || profileIdc === 83 || profileIdc === 86 || profileIdc === 100 ||
      profileIdc === 110 || profileIdc === 118 || profileIdc === 122 || profileIdc === 128 ||
      profileIdc === 134 || profileIdc === 135 || profileIdc === 138 || profileIdc === 139 ||
      profileIdc === 144 || profileIdc === 244;
  }

  private static skipScalingList(reader: PageMediaBitReader, size: number): void {
    let lastScale: number = 8;
    let nextScale: number = 8;
    for (let i: number = 0; i < size; i++) {
      if (nextScale !== 0) {
        const deltaScale: number = reader.readSE();
        nextScale = (lastScale + deltaScale + 256) & 255;
      }
      if (nextScale !== 0) {
        lastScale = nextScale;
      }
    }
  }

  private static skipProfileTierLevel(reader: PageMediaBitReader, maxSubLayersMinus1: number): void {
    reader.skipBits(96);
    const subLayerProfilePresent: Uint8Array = new Uint8Array(8);
    const subLayerLevelPresent: Uint8Array = new Uint8Array(8);
    for (let i: number = 0; i < maxSubLayersMinus1; i++) {
      subLayerProfilePresent[i] = reader.readBit();
      subLayerLevelPresent[i] = reader.readBit();
    }
    if (maxSubLayersMinus1 > 0) {
      reader.skipBits((8 - maxSubLayersMinus1) * 2);
    }
    for (let i: number = 0; i < maxSubLayersMinus1; i++) {
      if (subLayerProfilePresent[i] !== 0) {
        reader.skipBits(88);
      }
      if (subLayerLevelPresent[i] !== 0) {
        reader.skipBits(8);
      }
    }
  }
}

export class PageMediaProbe {
  private static readPageInFlight: Map<string, Promise<string>> = new Map<string, Promise<string>>();
  private static probeChain: Promise<void> = Promise.resolve();

  static absoluteUrl(pageUrl: string, raw: string): string {
    const value: string = PageMediaProbe.unescapeUrl(raw).trim();
    if (value.length === 0 || /^([a-z][a-z0-9+.-]*):(?!\/\/)/i.test(value)) {
      return '';
    }
    if (/^[a-z][a-z0-9+.-]*:/i.test(value) && !/^https?:\/\//i.test(value)) {
      return '';
    }
    try {
      const resolved: string = /^https?:\/\//i.test(value) ? value : resolveUrl(pageUrl, value);
      return /^https?:\/\/[^\s/?#]+/i.test(resolved) ? resolved : '';
    } catch (e) {
      return '';
    }
  }

  static addCandidate(ctx: ScanContext, candidate: PageMediaCandidate): void {
    const existing: PageMediaCandidate | undefined = ctx.byUrl.get(candidate.url);
    if (existing !== undefined) {
      existing.mainVideo = existing.mainVideo || candidate.mainVideo;
      existing.isHls = existing.isHls || candidate.isHls;
      existing.isDash = existing.isDash || candidate.isDash;
      if (existing.kind.length === 0 && candidate.kind.length > 0) {
        existing.kind = candidate.kind;
      }
      if (existing.title.length === 0 && candidate.title.length > 0) {
        existing.title = candidate.title;
      }
      if (candidate.format.length > 0 &&
        (existing.format.length === 0 || candidate.isHls || candidate.isDash)) {
        existing.format = candidate.format;
      }
      if (candidate.defaultQualityKind === 'value' ||
        (candidate.defaultQualityKind === 'bool' && existing.defaultQualityKind !== 'value') ||
        (candidate.defaultQualityKind === 'none' && existing.defaultQualityKind.length === 0)) {
        existing.defaultQualityKind = candidate.defaultQualityKind;
      }
      if (existing.height === 0 && candidate.height > 0) {
        existing.height = candidate.height;
      }
      if (existing.width === 0 && candidate.width > 0) {
        existing.width = candidate.width;
      }
      if (existing.bandwidth === 0 && candidate.bandwidth > 0) {
        existing.bandwidth = candidate.bandwidth;
      }
      if (existing.estimatedBytes === 0 && candidate.estimatedBytes > 0) {
        existing.estimatedBytes = candidate.estimatedBytes;
      }
      return;
    }
    ctx.byUrl.set(candidate.url, candidate);
    ctx.items.push(candidate);
  }

  static addEmbeddedCandidate(ctx: ScanContext, url: string): void {
    const path: string = PageMediaProbe.pathOf(url).toLowerCase();
    const candidate: PageMediaCandidate = new PageMediaCandidate();
    candidate.url = url;
    candidate.isHls = PageMediaProbe.isHlsProxyUrl(url) || path.endsWith('.m3u8');
    candidate.isDash = !candidate.isHls && path.endsWith('.mpd');
    candidate.isAudio = AUDIO_EXTENSIONS.includes(PageMediaProbe.extension(url));
    candidate.format = candidate.isHls ? 'hls' : candidate.isDash ? 'mpd' :
      candidate.isAudio ? PageMediaProbe.extension(url) : 'mp4';
    candidate.referer = ctx.pageUrl;
    PageMediaProbe.addCandidate(ctx, candidate);
  }

  static addUrl(ctx: ScanContext, url: string): void {
    const candidate: PageMediaCandidate = new PageMediaCandidate();
    candidate.url = url;
    PageMediaProbe.addCandidate(ctx, candidate);
  }

  static applyHlsQualityOption(candidate: PageMediaCandidate, masterUrl: string,
    option: QualityOption, playlistText: string): void {
    if (PageMediaProbe.isHlsDirectQualityOption(option, masterUrl, playlistText)) {
      candidate.url = option.key;
      candidate.qualityKey = '';
    } else {
      candidate.url = masterUrl;
      candidate.qualityKey = option.key;
    }
    // 档位无 RESOLUTION 时 option 宽高为 0，不得覆盖已探到的尺寸
    // （通用嗅探视频元素高度/分片探测），否则标签退回「未知画质」
    if (option.bandwidth > 0) {
      candidate.bandwidth = option.bandwidth;
    }
    if (option.width > 0) {
      candidate.width = option.width;
    }
    if (option.height > 0) {
      candidate.height = option.height;
    }
    if (option.estimatedBytes > 0) {
      candidate.estimatedBytes = option.estimatedBytes;
    }
  }

  static attachMediaTitles(html: string, ctx: ScanContext): void {
    const text: string = html.replace(/\\"/g, '"').replace(/\\\//g, '/');
    const titles: Map<string, string> = new Map<string, string>();
    const pattern: RegExp = new RegExp(
      '"(?:title|name)"\\s*:\\s*"([^"]{1,120})"[\\s\\S]{0,300}?' +
      '"(?:src|audio_url|audioUrl|url)"\\s*:\\s*"' +
      '(https?:[^"]+\\.(?:mp3|m4a|aac|ogg|opus|wav|flac|mp4|webm|m3u8)[^"]*)"', 'gi');
    let match: RegExpExecArray | null = pattern.exec(text);
    let count: number = 0;
    while (match !== null && count < 200) {
      count++;
      const title: string = match[1].trim();
      const key: string = match[2].split(/[?#]/)[0];
      if (title.length > 0 && !titles.has(key)) {
        titles.set(key, title);
      }
      match = pattern.exec(text);
    }
    if (titles.size === 0) {
      return;
    }
    for (let i: number = 0; i < ctx.items.length; i++) {
      const item: PageMediaCandidate = ctx.items[i];
      if (item.title.length === 0) {
        const found: string | undefined = titles.get(item.url.split(/[?#]/)[0]);
        if (found !== undefined) {
          item.title = found;
        }
      }
    }
  }

  static attribute(tag: string, name: string): string {
    const pattern: RegExp = /\s+([^\s=\/>]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'<>`]+))/g;
    let match: RegExpExecArray | null = pattern.exec(tag);
    while (match !== null) {
      if (match[1].toLowerCase() === name) {
        return (match[2] || match[3] || match[4] || '').trim();
      }
      match = pattern.exec(tag);
    }
    return '';
  }

  static balancedEnd(text: string, start: number, open: string, close: string,
    limit: number): number {
    const end: number = Math.min(text.length, start + limit);
    let depth: number = 0;
    let quote: string = '';
    let escaped: boolean = false;
    for (let i: number = start; i < end; i++) {
      const ch: string = text.charAt(i);
      if (quote.length > 0) {
        if (escaped) {
          escaped = false;
        } else if (ch === '\\') {
          escaped = true;
        } else if (ch === quote) {
          quote = '';
        }
      } else if (ch === '"' || ch === '\'' || ch === '`') {
        quote = ch;
      } else if (ch === open) {
        depth++;
      } else if (ch === close) {
        depth--;
        if (depth === 0) {
          return i;
        }
      }
    }
    return -1;
  }

  static build1080VariantUrls(existingUrls: string[], masterUrl: string): string[] {
    const result: string[] = [];
    const seen: Set<string> = new Set<string>();
    const bases: string[] = existingUrls.slice();
    for (let i: number = 0; i < existingUrls.length; i++) {
      seen.add(existingUrls[i].trim().replace(/#[\s\S]*$/, ''));
    }
    bases.push(masterUrl);
    const dimensionPattern: RegExp = /\/[0-9]{3,4}x[0-9]{3,4}\//;
    const heightPattern: RegExp = /\/(720|480|360)p\//;
    const plainHeightPattern: RegExp = /\/(720|480|360)\//;
    for (let i: number = 0; i < bases.length; i++) {
      if (result.length >= 3) {
        break;
      }
      const base: string = bases[i].trim().replace(/#[\s\S]*$/, '');
      const match: RegExpExecArray | null =
        /^(https?:\/\/[^\/\s?#]+)(\/[^\s?#]*)(\?[^\s#]*)?$/i.exec(base);
      if (match === null) {
        continue;
      }
      const origin: string = match[1];
      const path: string = match[2];
      const query: string = match[3] ?? '';
      let variantPath: string = '';
      if (dimensionPattern.test(path)) {
        variantPath = path.replace(dimensionPattern, '/1920x1080/');
      } else if (heightPattern.test(path)) {
        variantPath = path.replace(heightPattern, '/1080p/');
      } else if (plainHeightPattern.test(path)) {
        variantPath = path.replace(plainHeightPattern, '/1080/');
      } else {
        continue;
      }
      const candidate: string = origin + variantPath + query;
      if (!seen.has(candidate) && result.indexOf(candidate) === -1) {
        result.push(candidate);
      }
    }
    return result;
  }

  static buildHlsProbeHeaders(referer: string, targetUrl: string, cookies: string,
    mode: number): Record<string, string> {
    const base: Record<string, string> =
      HttpClient.downloadHeaders(referer, cookies, '', targetUrl);
    const headers: Record<string, string> = {};
    const keys: string[] = Object.keys(base);
    for (let i: number = 0; i < keys.length; i++) {
      const key: string = keys[i];
      const lower: string = key.toLowerCase();
      if (lower === 'referer' || lower === 'accept' || lower === 'cookie') {
        continue;
      }
      if (mode === 3 && lower === 'origin') {
        continue;
      }
      headers[key] = base[key];
    }
    headers['Accept'] = 'application/vnd.apple.mpegurl,application/x-mpegURL,audio/mpegurl,*/*';
    switch (mode) {
      case 1:
        headers['Referer'] = referer;
        break;
      case 2:
        headers['Referer'] = originOf(referer) + '/';
        break;
      case 3:
        headers['Accept'] = '*/*';
        break;
      case 4:
        headers['Referer'] = originOf(targetUrl) + '/';
        break;
      default:
        break;
    }
    if (cookies.length > 0) {
      headers['Cookie'] = cookies;
    }
    return headers;
  }

  static buildOptions(candidates: PageMediaCandidate[]): QualityOption[] {
    const options: QualityOption[] = [];
    let maxHeight: number = 0;
    let maxHeightIndex: number = -1;
    for (let i: number = 0; i < candidates.length; i++) {
      if (!PageMediaProbe.isNonMedia(candidates[i]) && candidates[i].height > maxHeight) {
        maxHeight = candidates[i].height;
        maxHeightIndex = i;
      }
    }
    const urlCounts: Map<string, number> = new Map<string, number>();
    for (let i: number = 0; i < candidates.length; i++) {
      const url: string = candidates[i].url;
      urlCounts.set(url, (urlCounts.get(url) ?? 0) + 1);
    }
    let audioCount: number = 0;
    for (let i: number = 0; i < candidates.length; i++) {
      const candidate: PageMediaCandidate = candidates[i];
      const option: QualityOption = new QualityOption();
      option.key = `${i}`;
      const kind: string = PageMediaProbe.kindOf(candidate);
      if (kind === 'image' || kind === 'archive' || kind === 'installer') {
        option.groupKey = `${kind}-${i}`;
      } else if (candidate.isAudio) {
        option.groupKey = `audio-${i}`;
      } else if ((urlCounts.get(candidate.url) ?? 0) > 1) {
        option.groupKey = `same-url-${candidate.url}`;
      } else if (candidate.mainVideo && candidate.height > 0) {
        option.groupKey = 'main-video';
      } else {
        option.groupKey = `item-${i}`;
      }
      option.bandwidth = candidate.bandwidth;
      option.width = candidate.width;
      option.height = candidate.height;
      option.estimatedBytes = candidate.estimatedBytes;
      const formatLabel: string = candidate.isHls ? 'HLS' : candidate.isDash ? 'DASH' :
        candidate.format.length > 0 ? candidate.format.toUpperCase() :
        kind === 'image' ? 'JPG' : 'MP4';
      if (kind === 'image' || kind === 'archive' || kind === 'installer') {
        const kindLabel: string = kind === 'image' ? '图片' :
          kind === 'archive' ? '压缩包' : '安装包';
        const nameLabel: string = candidate.fileName.length > 0 ? candidate.fileName :
          candidate.title;
        option.label = nameLabel.length > 0 ? `${kindLabel} · ${nameLabel}` :
          `${kindLabel} · ${formatLabel}`;
      } else if (candidate.width > 0 && candidate.height > 0) {
        option.label = `${candidate.width}×${candidate.height} · ${formatLabel}`;
      } else if (candidate.height > 0) {
        option.label = `${candidate.height}p · ${formatLabel}`;
      } else if (candidate.isAudio) {
        audioCount++;
        option.label = candidate.title.length > 0 ? candidate.title :
          `音频 ${audioCount} · ${formatLabel}`;
      } else {
        option.label = `未知画质 · ${formatLabel}`;
      }
      const parts: string[] = [];
      if (kind === 'image' || kind === 'archive' || kind === 'installer') {
        parts.push(formatLabel);
        if (candidate.width > 0 && candidate.height > 0) {
          parts.push(`${candidate.width}×${candidate.height}`);
        }
        parts.push(candidate.estimatedBytes > 0 ?
          `约 ${formatSize(candidate.estimatedBytes)}` : '大小待下载时确认');
      } else if (candidate.isAudio) {
        parts.push(`音频 · ${formatLabel}`);
        const audioBitrate: number = 128000;
        if (candidate.durationSec > 0) {
          const minutes: number = Math.floor(candidate.durationSec / 60);
          const seconds: number = candidate.durationSec % 60;
          parts.push(`时长 ${minutes}:${seconds < 10 ? '0' : ''}${seconds}`);
        } else if (candidate.estimatedBytes > 0) {
          const estimatedSec: number =
            Math.round(candidate.estimatedBytes * 8 / audioBitrate);
          const minutes: number = Math.floor(estimatedSec / 60);
          const seconds: number = estimatedSec % 60;
          parts.push(`约时长 ${minutes}:${seconds < 10 ? '0' : ''}${seconds}（估算）`);
        } else {
          parts.push('时长未知');
        }
        if (candidate.estimatedBytes > 0) {
          parts.push(`约 ${formatSize(candidate.estimatedBytes)}`);
        } else if (candidate.durationSec > 0) {
          parts.push(
            `约 ${formatSize(Math.round(candidate.durationSec * audioBitrate / 8))}（估算）`);
        }
        if (option.bandwidth <= 0) {
          option.bandwidth = audioBitrate;
        }
      } else if (candidate.estimatedBytes > 0) {
        parts.push(`约 ${formatSize(candidate.estimatedBytes)}`);
      }
      if (!PageMediaProbe.isNonMedia(candidate) && candidate.bandwidth > 0) {
        if (candidate.bandwidth >= 1000000) {
          parts.push(`${(candidate.bandwidth / 1000000).toFixed(1)} Mbps`);
        } else {
          parts.push(`${Math.round(candidate.bandwidth / 1000)} kbps`);
        }
      }
      if (!candidate.isAudio && !PageMediaProbe.isNonMedia(candidate) &&
        candidate.estimatedBytes <= 0 && candidate.bandwidth <= 0) {
        let estimatedMbps: number = 0;
        if (candidate.height >= 2160) {
          estimatedMbps = 16;
        } else if (candidate.height >= 1440) {
          estimatedMbps = 10;
        } else if (candidate.height >= 1080) {
          estimatedMbps = 6;
        } else if (candidate.height >= 720) {
          estimatedMbps = 3.5;
        } else if (candidate.height >= 480) {
          estimatedMbps = 1.5;
        } else if (candidate.height >= 360) {
          estimatedMbps = 0.8;
        } else if (candidate.height >= 240) {
          estimatedMbps = 0.4;
        } else if (candidate.height > 0) {
          estimatedMbps = 0.2;
        }
        if (estimatedMbps > 0) {
          parts.push(`估算码率约 ${estimatedMbps.toFixed(1)} Mbps`);
        } else {
          parts.push('大小待下载时确认');
        }
      }
      // 单档/未知画质不误标「最高画质」；图片等非媒体不计入档位数
      const mediaCount: number = candidates.filter(
        (c: PageMediaCandidate): boolean => !PageMediaProbe.isNonMedia(c) && !c.isAudio).length;
      if (i === maxHeightIndex && mediaCount > 1 && maxHeight > 0) {
        parts.push('最高画质');
      }
      option.subLabel = parts.join(' · ');
      options.push(option);
    }
    return options;
  }

  /** 分组组装：媒体在前、图片、压缩包/安装包在后，各组限量防挤占 */
  static assembleCandidates(candidates: PageMediaCandidate[]): PageMediaCandidate[] {
    const media: PageMediaCandidate[] = [];
    const images: PageMediaCandidate[] = [];
    const files: PageMediaCandidate[] = [];
    for (let i: number = 0; i < candidates.length; i++) {
      const kind: string = PageMediaProbe.kindOf(candidates[i]);
      if (kind === 'image') {
        images.push(candidates[i]);
      } else if (kind === 'archive' || kind === 'installer') {
        files.push(candidates[i]);
      } else {
        media.push(candidates[i]);
      }
    }
    // 安装包优先于压缩包（GitHub Releases 源码 zip/gz 不得挤掉 .hap/.apk）
    const installers: PageMediaCandidate[] =
      files.filter((c: PageMediaCandidate): boolean => PageMediaProbe.kindOf(c) === 'installer');
    const archives: PageMediaCandidate[] =
      files.filter((c: PageMediaCandidate): boolean => PageMediaProbe.kindOf(c) !== 'installer');
    // 安装包/压缩包排在图片前：Releases 页资产不得被头像图埋掉
    return PageMediaProbe.sorted(media).slice(0, CANDIDATE_LIMIT)
      .concat(installers.concat(archives).slice(0, FILE_LIMIT))
      .concat(images.slice(0, IMAGE_LIMIT));
  }

  private static mergeKey(candidate: PageMediaCandidate): string {
    const url: string = candidate.url.split('#')[0];
    if (candidate.isHls || candidate.isDash) {
      return `stream|${url}|${candidate.qualityKey}|${candidate.isAudio ? 'a' : 'v'}`;
    }
    return `${PageMediaProbe.kindOf(candidate)}|${url}`;
  }

  /** 两阶段候选合并去重（直链按类型+URL，自适应流按清单+档位+音轨组） */
  static mergeResults(first: PageMediaResult | null,
    second: PageMediaResult): PageMediaResult {
    if (first === null || first.candidates.length === 0) {
      return second;
    }
    const merged: PageMediaResult = new PageMediaResult();
    merged.title = second.title.length > 0 ? second.title : first.title;
    merged.noteText = second.noteText.length > 0 ? second.noteText : first.noteText;
    merged.pageUrl = second.pageUrl.length > 0 ? second.pageUrl : first.pageUrl;
    merged.directMedia = second.directMedia || first.directMedia;
    const byKey: Map<string, PageMediaCandidate> = new Map<string, PageMediaCandidate>();
    const all: PageMediaCandidate[] = first.candidates.concat(second.candidates);
    for (let i: number = 0; i < all.length; i++) {
      const item: PageMediaCandidate = all[i];
      const key: string = PageMediaProbe.mergeKey(item);
      const existing: PageMediaCandidate | undefined = byKey.get(key);
      if (existing === undefined) {
        byKey.set(key, item);
        continue;
      }
      if (existing.height === 0 && item.height > 0) {
        existing.height = item.height;
      }
      if (existing.width === 0 && item.width > 0) {
        existing.width = item.width;
      }
      if (existing.bandwidth === 0 && item.bandwidth > 0) {
        existing.bandwidth = item.bandwidth;
      }
      if (existing.estimatedBytes === 0 && item.estimatedBytes > 0) {
        existing.estimatedBytes = item.estimatedBytes;
      }
      if (existing.title.length === 0 && item.title.length > 0) {
        existing.title = item.title;
      }
      if (existing.fileName.length === 0 && item.fileName.length > 0) {
        existing.fileName = item.fileName;
      }
      if (existing.cookies.length === 0 && item.cookies.length > 0) {
        existing.cookies = item.cookies;
      }
      if (existing.referer.length === 0 && item.referer.length > 0) {
        existing.referer = item.referer;
      }
      existing.mainVideo = existing.mainVideo || item.mainVideo;
    }
    const list: PageMediaCandidate[] = [];
    byKey.forEach((value: PageMediaCandidate) => {
      list.push(value);
    });
    merged.candidates = PageMediaProbe.assembleCandidates(list);
    merged.options = PageMediaProbe.buildOptions(merged.candidates);
    logInfo(`[${TAG}] 两阶段候选合并 first=${first.candidates.length} ` +
      `second=${second.candidates.length} merged=${merged.candidates.length}`);
    return merged;
  }

  static decodeTitle(text: string): string {
    return text.replace(/&#(\d+);/g, (all: string, code: string): string => {
      const value: number = parseInt(code, 10);
      if (!Number.isFinite(value) || value < 0 || value > 0x10ffff ||
        (value >= 0xd800 && value <= 0xdfff)) {
        return all;
      }
      return String.fromCodePoint(value);
    })
      .replace(/&quot;/gi, '"')
      .replace(/&apos;/gi, '\'')
      .replace(/&nbsp;/gi, ' ')
      .replace(/&lt;/gi, '<')
      .replace(/&gt;/gi, '>')
      .replace(/&amp;/gi, '&')
      .replace(/\s+/g, ' ')
      .trim();
  }

  static async decryptHlsProbeBytes(data: Uint8Array, method: string, keyUri: string,
    ivHex: string, sequence: string,
    headers: Record<string, string>): Promise<Uint8Array> {
    if (method !== 'AES-128' && method !== 'AES-256') {
      return data;
    }
    if (keyUri.length === 0) {
      throw new Error('Missing HLS key URI');
    }
    const cipherLength: number = Math.floor(data.length / 16) * 16;
    if (cipherLength === 0) {
      throw new Error('Insufficient HLS cipher data');
    }
    const expectedKeyLength: number = method === 'AES-128' ? 16 : 32;
    let keyBuffer: ArrayBuffer;
    try {
      keyBuffer = await HttpClient.fetchArrayBuffer(keyUri, headers);
    } catch (e) {
      // 分片走回退拿到、密钥仍走系统栈会被同一 CDN Internal error 挡下
      // （18mh 实证链）：密钥先走下载同引擎 aria2，再 uTLS 落文件回退。
      logWarn(`[${TAG}] HLS 密钥系统栈拉取失败，改 aria2 回退 host=${hostnameOf(keyUri)} ` +
        `err=${e instanceof Error ? e.message : 'unknown'}`);
      let keyBytes: Uint8Array;
      try {
        keyBytes = await PageMediaProbe.fetchProbeBytesViaAria2(keyUri, headers,
          expectedKeyLength);
        logInfo(`[${TAG}] HLS 密钥 aria2 回退成功 host=${hostnameOf(keyUri)} bytes=${keyBytes.length}`);
      } catch (eAria2) {
        logWarn(`[${TAG}] HLS 密钥 aria2 回退失败 host=${hostnameOf(keyUri)} ` +
          `err=${eAria2 instanceof Error ? eAria2.message : 'unknown'}，落 uTLS 回退`);
        keyBytes = await PageMediaProbe.fetchProbeBytesViaUtls(keyUri, headers,
          expectedKeyLength);
        logInfo(`[${TAG}] HLS 密钥 uTLS 回退成功 host=${hostnameOf(keyUri)} bytes=${keyBytes.length}`);
      }
      keyBuffer = keyBytes.buffer.slice(keyBytes.byteOffset,
        keyBytes.byteOffset + keyBytes.byteLength) as ArrayBuffer;
    }
    if (keyBuffer.byteLength !== expectedKeyLength) {
      throw new Error('Invalid HLS key length');
    }
    const algorithm: string = expectedKeyLength === 16 ? 'AES128' : 'AES256';
    const keyData: cryptoFramework.DataBlob =
      { data: new Uint8Array(keyBuffer) } as cryptoFramework.DataBlob;
    const keyGenerator = cryptoFramework.createSymKeyGenerator(algorithm);
    const symKey = await keyGenerator.convertKey(keyData);
    const ivData: cryptoFramework.DataBlob =
      { data: PageMediaProbe.hlsIv(ivHex, sequence) } as cryptoFramework.DataBlob;
    const ivParams: cryptoFramework.IvParamsSpec =
      { algName: 'IvParamsSpec', iv: ivData };
    const cipher = cryptoFramework.createCipher(`${algorithm}|CBC|NoPadding`);
    await cipher.init(cryptoFramework.CryptoMode.DECRYPT_MODE, symKey, ivParams);
    const cipherData: cryptoFramework.DataBlob =
      { data: data.slice(0, cipherLength) } as cryptoFramework.DataBlob;
    const plain = await cipher.doFinal(cipherData);
    return plain.data;
  }

  static dedupeExpandedHlsCandidates(candidates: PageMediaCandidate[],
    groupHeights: number[], ctx: ScanContext): PageMediaCandidate[] {
    const result: PageMediaCandidate[] = [];
    const byHeight: Map<string, number> = new Map<string, number>();
    const byQuality: Map<string, number> = new Map<string, number>();
    const byInvalidUrl: Map<string, number> = new Map<string, number>();
    const byUrl: Map<string, number> = new Map<string, number>();
    for (let i: number = 0; i < candidates.length; i++) {
      const item: PageMediaCandidate = candidates[i];
      if (!item.isHls) {
        result.push(item);
        continue;
      }
      if (item.qualityKey.length > 0) {
        const key: string = `hls:${item.url}\n${item.qualityKey}`;
        const existingIndex: number | undefined = byQuality.get(key);
        if (existingIndex === undefined) {
          byQuality.set(key, result.length);
          result.push(item);
        } else {
          ctx.filtered++;
          if (PageMediaProbe.isBetterHlsCandidate(item, result[existingIndex])) {
            result[existingIndex] = item;
          }
        }
        continue;
      }
      const urlIndex: number | undefined = byUrl.get(item.url);
      if (urlIndex !== undefined) {
        ctx.filtered++;
        if (PageMediaProbe.isBetterHlsCandidate(item, result[urlIndex])) {
          result[urlIndex] = item;
        }
        continue;
      }
      if (groupHeights[i] < 0 || item.probeInvalid || item.height <= 0) {
        const existingIndex: number | undefined = byInvalidUrl.get(item.url);
        if (existingIndex === undefined) {
          byInvalidUrl.set(item.url, result.length);
          byUrl.set(item.url, result.length);
          result.push(item);
        } else {
          ctx.filtered++;
          if (PageMediaProbe.isBetterHlsCandidate(item, result[existingIndex])) {
            result[existingIndex] = item;
          }
        }
        continue;
      }
      const key: string = `${groupHeights[i]}:${item.height}`;
      const existingIndex: number | undefined = byHeight.get(key);
      if (existingIndex === undefined) {
        byHeight.set(key, result.length);
        byUrl.set(item.url, result.length);
        result.push(item);
      } else {
        byUrl.set(item.url, existingIndex);
        ctx.filtered++;
        if (PageMediaProbe.isBetterHlsCandidate(item, result[existingIndex])) {
          result[existingIndex] = item;
        }
      }
    }
    return result;
  }

  static domainPart(url: string): string {
    const host: string = hostnameOf(url).toLowerCase().replace(/\.$/, '');
    const parts: string[] = host.split('.');
    if (parts.length < 2) {
      return host;
    }
    const secondLevel: string = parts[parts.length - 2];
    if (parts.length > 2 && parts[parts.length - 1].length === 2 &&
      /^(co|com|net|org|gov|ac)$/.test(secondLevel)) {
      return parts[parts.length - 3];
    }
    return secondLevel;
  }

  static async expandGetMediaCandidates(candidates: PageMediaCandidate[], ctx: ScanContext,
    ua: string, pageCookies: string): Promise<PageMediaCandidate[]> {
    const sources: PageMediaCandidate[] = [];
    const seenSources: Set<string> = new Set<string>();
    const maxSources: number = 4;
    for (let i: number = 0; i < candidates.length; i++) {
      const candidate: PageMediaCandidate = candidates[i];
      if (!PageMediaProbe.isGetMediaUrl(candidate.url) || seenSources.has(candidate.url)) {
        continue;
      }
      seenSources.add(candidate.url);
      sources.push(candidate);
      if (sources.length >= maxSources) {
        break;
      }
    }
    if (sources.length === 0) {
      return candidates;
    }
    const expanded: PageMediaCandidate[] = [];
    const byHeightFormat: Map<string, number> = new Map<string, number>();
    const expandedSources: Set<string> = new Set<string>();
    const heights: string[] = [];
    let failed: number = 0;
    for (let s: number = 0; s < sources.length; s++) {
      const source: PageMediaCandidate = sources[s];
      try {
        const sourceCookies: string = PageMediaProbe.readCookies(source.url);
        const cookies: string = sameSiteUrl(ctx.pageUrl, source.url) ?
          PageMediaProbe.mergeCookies(pageCookies, sourceCookies) : sourceCookies;
        const headers: Record<string, string> =
          HttpClient.downloadHeaders(ctx.pageUrl, cookies, '', source.url);
        headers['Referer'] = ctx.pageUrl;
        headers['Accept'] = 'application/json,*/*';
        if (cookies.length > 0) {
          headers['Cookie'] = cookies;
        }
        const text: string = (await PageMediaProbe.readPage(source.url, ua, headers)).trim();
        if (!text.startsWith('[')) {
          failed++;
          logWarn(`[${TAG}] get_media 响应不是数组 source=${s + 1} failed=${failed}`);
          continue;
        }
        const start: number = text.indexOf('[');
        const balanced: number = PageMediaProbe.balancedEnd(text, start, '[', ']', text.length);
        let end: number = -1;
        if (balanced > start && balanced < text.length && text.charAt(balanced) === ']') {
          end = balanced;
        } else if (balanced > start + 1 && balanced <= text.length &&
          text.charAt(balanced - 1) === ']') {
          end = balanced - 1;
        }
        if (end <= start) {
          failed++;
          logWarn(`[${TAG}] get_media 数组不完整 source=${s + 1} failed=${failed}`);
          continue;
        }
        const inner: string = text.substring(start + 1, end);
        const subCtx: ScanContext = new ScanContext();
        subCtx.pageUrl = ctx.pageUrl;
        PageMediaProbe.scanObjects(inner, subCtx);
        let validCount: number = 0;
        for (let i: number = 0; i < subCtx.items.length; i++) {
          const item: PageMediaCandidate = subCtx.items[i];
          PageMediaProbe.inferMedia(item);
          if (item.height <= 0) {
            continue;
          }
          if (item.url.length === 0 || PageMediaProbe.isGetMediaUrl(item.url)) {
            continue;
          }
          if (item.format.length === 0) {
            item.format = 'mp4';
          }
          validCount++;
          item.fileName = '';
          item.referer = '';
          item.cookies = '';
          item.headersJson = '';
          item.contentType = '';
          const key: string = `${item.height}:${item.format}`;
          const existingIndex: number | undefined = byHeightFormat.get(key);
          if (existingIndex !== undefined) {
            const existing: PageMediaCandidate = expanded[existingIndex];
            if (item.bandwidth > existing.bandwidth ||
              (item.bandwidth === existing.bandwidth &&
                item.estimatedBytes > existing.estimatedBytes)) {
              expanded[existingIndex] = item;
            }
          } else {
            byHeightFormat.set(key, expanded.length);
            expanded.push(item);
            heights.push(item.height.toString());
          }
        }
        if (validCount > 0) {
          expandedSources.add(source.url);
        }
        if (validCount === 0) {
          failed++;
          logWarn(`[${TAG}] get_media 未解析到有效档位 source=${s + 1} failed=${failed}`);
        }
      } catch (e) {
        failed++;
        logWarn(`[${TAG}] get_media 请求或解析失败 source=${s + 1} failed=${failed}`);
      }
    }
    if (expanded.length === 0) {
      logWarn(`[${TAG}] get_media 展开为空，保留原候选 sources=${sources.length} failed=${failed}`);
      return candidates;
    }
    const result: PageMediaCandidate[] = [];
    for (let i: number = 0; i < candidates.length; i++) {
      const candidate: PageMediaCandidate = candidates[i];
      if (!PageMediaProbe.isGetMediaUrl(candidate.url) || !expandedSources.has(candidate.url)) {
        result.push(candidate);
      }
    }
    for (let i: number = 0; i < expanded.length; i++) {
      result.push(expanded[i]);
    }
    logInfo(`[${TAG}] get_media 展开 sources=${sources.length} expanded=${expanded.length} ` +
      `heights=${heights.join(',')}`);
    return result;
  }

  private static async expandHlsCandidates(candidates: PageMediaCandidate[], ctx: ScanContext,
    cookies: string, stats: PageMediaHlsStats): Promise<PageMediaCandidate[]> {
    const concurrency: number = 4;
    const limit: number = 8;
    const masterIndexes: number[] = [];
    const groups: PageMediaCandidate[][] = [];
    const groupOrigins: number[] = [];
    for (let i: number = 0; i < candidates.length; i++) {
      const item: PageMediaCandidate = candidates[i];
      groups.push([item]);
      groupOrigins.push(-1);
      if (item.isHls) {
        stats.master++;
        if (masterIndexes.length >= limit) {
          stats.addReason('limit_skipped');
        } else {
          masterIndexes.push(i);
        }
      }
    }
    for (let start: number = 0; start < masterIndexes.length; start += concurrency) {
      const end: number = Math.min(start + concurrency, masterIndexes.length);
      const tasks: Promise<PageMediaCandidate[]>[] = [];
      for (let i: number = start; i < end; i++) {
        const index: number = masterIndexes[i];
        tasks.push(PageMediaProbe.expandOneHlsCandidate(candidates[index], ctx.pageUrl, cookies, stats));
      }
      const results: PageMediaCandidate[][] = await Promise.all(tasks);
      for (let i: number = 0; i < results.length; i++) {
        const index: number = masterIndexes[start + i];
        groups[index] = results[i].length === 0 ? [candidates[index]] : results[i];
        groupOrigins[index] = index;
      }
    }
    const expanded: PageMediaCandidate[] = [];
    const origins: number[] = [];
    for (let i: number = 0; i < groups.length; i++) {
      const group: PageMediaCandidate[] = groups[i];
      for (let j: number = 0; j < group.length; j++) {
        expanded.push(group[j]);
        origins.push(groupOrigins[i]);
      }
    }
    const deduped: PageMediaCandidate[] =
      PageMediaProbe.dedupeExpandedHlsCandidates(expanded, origins, ctx);
    return PageMediaProbe.sorted(deduped);
  }

  private static async expandHlsViaUtls(candidate: PageMediaCandidate, pageUrl: string,
    cookies: string): Promise<UtlsHlsResult | null> {
    try {
      const text: string =
        await PageMediaProbe.readPageViaUtls(candidate.url, DEFAULT_USER_AGENT, cookies, pageUrl);
      const playlist: string = text.trim();
      if (!/^#EXTM3U(?:\s|$)/i.test(playlist)) {
        return null;
      }
      const fetched: QualityFetchResult =
        await QualityProbe.parseOptionsFromText(playlist, candidate.url);
      const options: QualityOption[] = fetched.options;
      const host: string = hostnameOf(candidate.url);
      const heights: number[] = options.map((option: QualityOption): number => option.height);
      logInfo(`[PageMediaProbe] r686 utls playlist host=${host} options=${options.length} heights=${heights.join(',')}`);
      let best: QualityOption | null = null;
      for (let i: number = 0; i < options.length; i++) {
        const option: QualityOption = options[i];
        if (best === null || option.height > best.height ||
          (option.height === best.height && option.bandwidth > best.bandwidth)) {
          best = option;
        }
      }
      let probeResult: string = 'skip';
      let variantUrls: string[] = [];
      if (host.toLowerCase().includes('surrit') && (best === null || best.height < 1080)) {
        const existingKeys: string[] =
          options.map((option: QualityOption): string => option.key);
        variantUrls = PageMediaProbe.build1080VariantUrls(existingKeys, candidate.url);
        probeResult = 'miss';
        for (let i: number = 0; i < variantUrls.length; i++) {
          const variantUrl: string = variantUrls[i];
          try {
            const variantText: string =
              await PageMediaProbe.readPageViaUtls(variantUrl, DEFAULT_USER_AGENT, cookies, pageUrl);
            const option: QualityOption | null =
              PageMediaProbe.make1080QualityOption(variantUrl, variantText, best);
            if (option !== null) {
              const probeCandidate: PageMediaCandidate = new PageMediaCandidate();
              probeCandidate.url = variantUrl;
              const headers: Record<string, string> =
                PageMediaProbe.buildHlsProbeHeaders(pageUrl, variantUrl, cookies, 1);
              await PageMediaProbe.probeMediaPlaylistDimensions(probeCandidate, variantText, headers);
              if (probeCandidate.height > 0 && probeCandidate.height < 1000) {
                continue;
              }
              if (probeCandidate.height >= 1000) {
                if (probeCandidate.width > 0) {
                  option.width = probeCandidate.width;
                }
                option.height = probeCandidate.height;
              }
            }
            if (option !== null) {
              options.push(option);
              probeResult = 'hit';
              break;
            }
          } catch (e) {
            // 单个 1080 变体探测失败不影响其余变体
          }
        }
      }
      options.sort((a: QualityOption, b: QualityOption): number => {
        if (a.height !== b.height) {
          return b.height - a.height;
        }
        return b.bandwidth - a.bandwidth;
      });
      const finalHeights: number[] =
        options.map((option: QualityOption): number => option.height);
      logInfo(`[PageMediaProbe] r689 variant1080 probe host=${host} result=${probeResult} patterns=${variantUrls.length} heights=${finalHeights.join(',')}`);
      const result: UtlsHlsResult = new UtlsHlsResult();
      result.playlist = playlist;
      result.options = options;
      return result;
    } catch (e) {
      return null;
    }
  }

  private static async expandOneHlsCandidate(candidate: PageMediaCandidate, pageUrl: string,
    cookies: string, stats: PageMediaHlsStats): Promise<PageMediaCandidate[]> {
    stats.attempted++;
    let reason: string = 'invalid_playlist';
    let status: number = 0;
    let bodyClass: string = 'other';
    let bodyBytes: number = 0;
    let effectiveCookies: string = '';
    let headers: Record<string, string> = {};
    let playlist: string = '';
    let options: QualityOption[] = [];
    let fetchedOk: boolean = false;
    for (let attempt: number = 1; attempt <= 4; attempt++) {
      try {
        const readCookies: string = PageMediaProbe.readCookies(candidate.url);
        effectiveCookies = sameSiteUrl(pageUrl, candidate.url) ?
          PageMediaProbe.mergeCookies(cookies, readCookies) : readCookies;
        headers = PageMediaProbe.buildHlsProbeHeaders(pageUrl, candidate.url, effectiveCookies, attempt);
        const fetched: QualityFetchResult =
          await QualityProbe.fetchOptions(candidate.url, false, headers);
        playlist = fetched.playlistText.trim();
        if (!/^#EXTM3U(?:\s|$)/i.test(playlist)) {
          reason = 'invalid_playlist';
          status = 200;
          bodyClass = PageMediaProbe.hlsProbeBodyClass(playlist);
          bodyBytes = PageMediaProbe.playlistUtf8Bytes(fetched.playlistText);
        } else {
          options = fetched.options;
          fetchedOk = true;
          break;
        }
      } catch (e) {
        status = 0;
        bodyClass = 'other';
        bodyBytes = 0;
        if (e instanceof Error) {
          reason = pageMediaHlsFailureReason(e);
          status = PageMediaProbe.hlsProbeHttpStatus(e);
        } else {
          reason = 'unknown_error';
        }
      }
    }
    if (!fetchedOk && (status === 403 ||
      hostnameOf(candidate.url).toLowerCase().includes('surrit'))) {
      const utls: UtlsHlsResult | null =
        await PageMediaProbe.expandHlsViaUtls(candidate, pageUrl, effectiveCookies);
      if (utls !== null) {
        playlist = utls.playlist;
        options = utls.options;
        fetchedOk = true;
        headers = PageMediaProbe.buildHlsProbeHeaders(pageUrl, candidate.url, effectiveCookies, 1);
      }
    }
    if (!fetchedOk) {
      candidate.probeInvalid = true;
      stats.addFailure(reason);
      const path: string = candidate.url.split(/[?#]/)[0].toLowerCase();
      const kind: string = /\.(ts|m4s)$/.test(path) ? 'segment' :
        /\.key$/.test(path) ? 'key' :
        /\.(jpg|jpeg|png|webp|vtt|srt)$/.test(path) ? 'asset' : 'playlist';
      logWarn(`[${TAG}] HLS parse_error host=${hostnameOf(candidate.url)} status=${status} class=${bodyClass} bytes=${bodyBytes} attempts=4 kind=${kind}`);
      PageMediaProbe.inferHeightFromUrl(candidate);
      return [candidate];
    }
    try {
      candidate.probeInvalid = false;
      candidate.referer = pageUrl;
      candidate.cookies = effectiveCookies;
      if (options.length === 0) {
        if (/^#EXT-X-STREAM-INF\s*:/im.test(playlist)) {
          // master 清单却无画质选项，落入下方 no_options
        } else if (/^#EXTINF\s*:/im.test(playlist)) {
          stats.addReason('media_playlist');
          if (candidate.height === 0) {
            const source: string =
              await PageMediaProbe.probeMediaPlaylistDimensions(candidate, playlist, headers);
            const result: string = candidate.width > 0 && candidate.height > 0 ?
              `${candidate.width}x${candidate.height}` : 'unknown';
            logInfo(`[PageMediaProbe] HLS 尺寸探测 host=${hostnameOf(candidate.url)} result=${result} source=${source}`);
          }
          {
            // r785：分片实测采样校准优先于码率估算（峰值码率可高估数倍）
            const sampled: number = await QualityProbe.sampleHlsBytes(playlist,
              candidate.url, headers);
            if (sampled > 0) {
              candidate.estimatedBytes = sampled;
            } else if (!(candidate.estimatedBytes > 0)) {
              const estimated: number = QualityProbe.estimateHlsBytesFromText(playlist,
                candidate.bandwidth, candidate.height);
              if (estimated > 0) {
                candidate.estimatedBytes = estimated;
              }
            }
          }
          return [candidate];
        }
        candidate.probeInvalid = true;
        stats.addFailure('no_options');
        return [candidate];
      }
      if (options.length === 1) {
        PageMediaProbe.applyHlsQualityOption(candidate, candidate.url, options[0], playlist);
        candidate.referer = pageUrl;
        candidate.cookies = effectiveCookies;
        stats.addReason('single_option');
        if (candidate.height === 0) {
          await PageMediaProbe.probeHlsVariantDimensions(candidate, options[0], playlist,
            headers);
        }
        return [candidate];
      }
      const expanded: PageMediaCandidate[] = [];
      const seenKeys: Set<string> = new Set<string>();
      for (let i: number = 0; i < options.length; i++) {
        const option: QualityOption = options[i];
        if (option.key.length === 0 || seenKeys.has(option.key)) {
          continue;
        }
        seenKeys.add(option.key);
        const item: PageMediaCandidate = new PageMediaCandidate();
        item.fileName = candidate.fileName;
        item.format = 'hls';
        item.isHls = true;
        item.isDash = false;
        PageMediaProbe.applyHlsQualityOption(item, candidate.url, option, playlist);
        item.referer = pageUrl;
        item.cookies = effectiveCookies;
        item.headersJson = candidate.headersJson;
        item.contentType = candidate.contentType;
        if (item.height === 0 && candidate.height > 0) {
          item.width = candidate.width;
          item.height = candidate.height;
        }
        expanded.push(item);
      }
      if (expanded.length < 2) {
        stats.addFailure('invalid_quality_keys');
        return [candidate];
      }
      stats.expanded += expanded.length;
      return expanded;
    } catch (e) {
      if (e instanceof Error) {
        stats.addFailure(pageMediaHlsFailureReason(e));
      } else {
        stats.addFailure('unknown_error');
      }
      return [candidate];
    }
  }

  /** 单档 HLS 无 RESOLUTION：拉变体清单后探首分片尺寸回填宽高 */
  private static async probeHlsVariantDimensions(candidate: PageMediaCandidate,
    option: QualityOption, masterPlaylist: string,
    headers: Record<string, string>): Promise<void> {
    try {
      let text: string = masterPlaylist;
      const variantUrl: string = candidate.qualityKey.length > 0 &&
        /^https?:\/\//i.test(candidate.qualityKey) ? candidate.qualityKey :
        candidate.url;
      if (!/#EXTINF\s*:/im.test(text) && variantUrl.length > 0) {
        const fetched: QualityFetchResult =
          await QualityProbe.fetchOptions(variantUrl, false, headers);
        text = fetched.playlistText.trim();
      }
      if (/#EXTINF\s*:/im.test(text)) {
        const source: string =
          await PageMediaProbe.probeMediaPlaylistDimensions(candidate, text, headers);
        const result: string = candidate.width > 0 && candidate.height > 0 ?
          `${candidate.width}x${candidate.height}` : 'unknown';
        logInfo(`[PageMediaProbe] HLS 尺寸探测 host=${hostnameOf(candidate.url)} ` +
          `result=${result} source=${source} single_option=true`);
      }
      if (candidate.height === 0) {
        PageMediaProbe.inferHeightFromUrl(candidate);
      }
    } catch (e) {
      // 探不到保持未知，不挡候选
    }
  }

  private static async expandYouPornCandidates(candidates: PageMediaCandidate[],
    ctx: ScanContext, ua: string, cookies: string): Promise<PageMediaCandidate[]> {
    const videoId: string = ctx.youPornVideoId;
    if (videoId.length === 0) {
      return candidates;
    }
    const endpoints: PageMediaCandidate[] = [];
    const endpointUrls: Set<string> = new Set<string>();
    const kept: PageMediaCandidate[] = [];
    const keptUrls: Set<string> = new Set<string>();
    for (let i: number = 0; i < candidates.length; i++) {
      const item: PageMediaCandidate = candidates[i];
      if (!item.mainVideo) {
        continue;
      }
      const path: string = PageMediaProbe.pathOf(item.url).toLowerCase();
      const isEndpoint: boolean = (item.format === 'hls' || item.format === 'mp4') &&
        !path.endsWith('.m3u8') && !path.endsWith('.mp4');
      if (!isEndpoint) {
        if (!keptUrls.has(item.url)) {
          keptUrls.add(item.url);
          kept.push(item);
        }
        continue;
      }
      if (endpointUrls.has(item.url)) {
        continue;
      }
      endpointUrls.add(item.url);
      endpoints.push(item);
    }
    if (endpoints.length === 0) {
      return candidates;
    }
    const expanded: PageMediaCandidate[] = [];
    const expandedUrls: Set<string> = new Set<string>();
    const doneFormats: Set<string> = new Set<string>();
    for (let i: number = 0; i < endpoints.length; i++) {
      const endpoint: PageMediaCandidate = endpoints[i];
      if (doneFormats.has(endpoint.format)) {
        continue;
      }
      const beforeCount: number = expanded.length;
      try {
        const effectiveCookies: string = sameSiteUrl(ctx.pageUrl, endpoint.url) ?
          PageMediaProbe.mergeCookies(cookies, PageMediaProbe.readCookies(endpoint.url)) : '';
        const headers: Record<string, string> = HttpClient.downloadHeaders(ctx.pageUrl,
          effectiveCookies, '', endpoint.url);
        headers['Referer'] = ctx.pageUrl;
        headers['Accept'] = 'application/json';
        if (effectiveCookies.length > 0) {
          headers['Cookie'] = effectiveCookies;
        }
        const text: string = (await PageMediaProbe.readPage(endpoint.url, ua, headers)).trim();
        if (!text.startsWith('[') || !text.endsWith(']')) {
          continue;
        }
        const parsed: Object = JSON.parse(text) as Object;
        if (!Array.isArray(parsed)) {
          continue;
        }
        const subCtx: ScanContext = new ScanContext();
        subCtx.pageUrl = ctx.pageUrl;
        subCtx.youPornVideoId = videoId;
        subCtx.scanningMainDefinitions = true;
        PageMediaProbe.scanObjects(text.substring(1, text.length - 1), subCtx);
        subCtx.scanningMainDefinitions = false;
        for (let j: number = 0; j < subCtx.items.length; j++) {
          const item: PageMediaCandidate = subCtx.items[j];
          if (item.format !== endpoint.format || item.url.length === 0 ||
            item.url === endpoint.url || expandedUrls.has(item.url)) {
            continue;
          }
          PageMediaProbe.inferMedia(item);
          if (item.format !== endpoint.format || item.isDash) {
            continue;
          }
          if (endpoint.format === 'mp4' && item.height <= 0) {
            continue;
          }
          item.mainVideo = true;
          expandedUrls.add(item.url);
          expanded.push(item);
        }
        if (expanded.length > beforeCount) {
          doneFormats.add(endpoint.format);
        }
      } catch (e) {
        // 单个 get-media 端点失败不影响其余端点
      }
    }
    const idMatched: PageMediaCandidate[] = [];
    for (let i: number = 0; i < expanded.length; i++) {
      if (PageMediaProbe.youPornIdMatches(expanded[i].url, videoId)) {
        idMatched.push(expanded[i]);
      }
    }
    let selected: PageMediaCandidate[] = idMatched.length > 0 ? idMatched : [];
    let otherIdDropped: number = 0;
    if (idMatched.length === 0) {
      for (let i: number = 0; i < expanded.length; i++) {
        const item: PageMediaCandidate = expanded[i];
        if (PageMediaProbe.youPornHasOtherId(item.url, videoId)) {
          otherIdDropped++;
        } else {
          selected.push(item);
        }
      }
    }
    const result: PageMediaCandidate[] = [];
    const heights: string[] = [];
    for (let i: number = 0; i < selected.length; i++) {
      result.push(selected[i]);
      heights.push(selected[i].height.toString());
    }
    const message: string = `[${TAG}] YouPorn 主视频锁定 id=${videoId} endpoints=${endpoints.length} expanded=${result.length} idMatch=${idMatched.length}/${expanded.length} heights=${heights.join(',')} otherIdDropped=${otherIdDropped}`;
    if (result.length === 0) {
      logWarn(message);
      return kept;
    }
    logInfo(message);
    for (let i: number = 0; i < result.length; i++) {
      if (!keptUrls.has(result[i].url)) {
        kept.push(result[i]);
      }
    }
    return kept;
  }

  private static extension(url: string): string {
    const path: string = PageMediaProbe.pathOf(url);
    const name: string = path.substring(path.lastIndexOf('/') + 1);
    const dot: number = name.lastIndexOf('.');
    if (dot <= 0 || dot === name.length - 1) {
      return '';
    }
    return name.substring(dot + 1).toLowerCase();
  }

  private static extractTitle(html: string, ogTitle: string, pageUrl: string): string {
    let raw: string = ogTitle;
    if (raw.length === 0) {
      const match: RegExpExecArray | null =
        /<title\b[^>]*>([\s\S]*?)<\/title\s*>/i.exec(html);
      raw = match === null ? '' : match[1];
    }
    const title: string = PageMediaProbe.decodeTitle(raw);
    const cut: number = Math.max(title.lastIndexOf(' - '), title.lastIndexOf(' | '),
      title.lastIndexOf(' – '));
    if (cut < 0) {
      return title;
    }
    const suffix: string = title.substring(cut + 3).trim().toLowerCase();
    const compact: string = suffix.replace(/\s+/g, '');
    const domain: string = PageMediaProbe.domainPart(pageUrl);
    const isSiteSuffix: boolean = compact === domain ||
      (domain.length > 0 && compact.startsWith(domain + '.') &&
        /^[a-z]{2,}(\.[a-z]{2,})?$/.test(compact.substring(domain.length + 1)));
    if (isSiteSuffix || TITLE_SITES.includes(compact)) {
      const head: string = title.substring(0, cut).trim();
      return head.length > 0 ? head : title;
    }
    return title;
  }

  static async fetchCandidates(pageUrl: string): Promise<PageMediaResult> {
    const result: PageMediaResult = new PageMediaResult();
    result.pageUrl = pageUrl.trim();
    const url: string = result.pageUrl;
    const stats: PageMediaHlsStats = new PageMediaHlsStats();
    logInfo(`[${TAG}] 读取页面 ${redactUrlForLog(url)}`);
    const cookies: string = PageMediaProbe.readCookies(url);
    // 会话一致性：静态探针与浏览器/嗅探宿主同口径 UA（站点 UA/桌面模式优先），
    // Cookie 走 WebCookieManager.fetchCookieSync（同 profile 共享，不搬运）。
    const ua: string = PageMediaProbe.sessionUserAgent(url);
    const headers: Record<string, string> = {};
    headers['Referer'] = url;
    headers['Accept'] = 'text/html,application/xhtml+xml';
    if (cookies.length > 0) {
      headers['Cookie'] = cookies;
    }
    let html: string = '';
    try {
      html = await PageMediaProbe.readPage(url, ua, headers);
    } catch (e) {
      const error: Error = e instanceof Error ? e : new Error(`${e}`);
      if (!/HTTP\s+(403|401|429)\b/i.test(error.message)) {
        throw error;
      }
      try {
        html = await PageMediaProbe.readPageViaUtls(url, ua, cookies);
      } catch (utlsError) {
        throw error;
      }
    }
    const ctx: ScanContext = new ScanContext();
    ctx.pageUrl = url;
    ctx.youPornVideoId = PageMediaProbe.youPornVideoIdOf(url);
    if (PageMediaProbe.isManifest(html)) {
      result.directMedia = true;
      pageMediaLogHlsStats(stats, result.candidates.length);
      PageMediaProbe.logResult(ctx, result);
      return result;
    }
    const capped: string = html.substring(0, HTML_LIMIT);
    PageMediaProbe.scanDefinitions(capped, ctx);
    PageMediaProbe.scanMeta(capped, ctx);
    PageMediaProbe.scanText(capped, ctx);
    PageMediaProbe.scanPageAssets(capped, ctx);
    await PageMediaProbe.scanDeferredAssetFragments(capped, ctx, ua, headers);
    PageMediaProbe.scanXhamsterSources(capped, ctx);
    const durationMatch: RegExpExecArray | null =
      /"(?:durationSec|duration_seconds|duration)"\s*:\s*(\d+(?:\.\d+)?)/.exec(capped);
    if (durationMatch !== null) {
      const duration: number = Number(durationMatch[1]);
      if (duration > 0 && duration < 86400) {
        ctx.pageDurationSec = Math.round(duration);
      }
    } else {
      const durationMsMatch: RegExpExecArray | null =
        /"durationMs"\s*:\s*(\d+)/.exec(capped);
      if (durationMsMatch !== null && Number(durationMsMatch[1]) > 0) {
        ctx.pageDurationSec = Math.round(Number(durationMsMatch[1]) / 1000);
      }
    }
    PageMediaProbe.attachMediaTitles(capped, ctx);
    await PageMediaProbe.scanEpornerXhr(capped, ctx, ua, cookies);
    result.title = PageMediaProbe.extractTitle(capped, ctx.ogTitle, url);
    const filtered: PageMediaCandidate[] = PageMediaProbe.filterCandidates(ctx);
    // og:video 宽高回填：只有一个视频候选时（图片/文件混排不计）任意高度生效，
    // 此前要求候选总数=1，混排图片时 meta 尺寸被丢弃退回「未知画质」
    const metaVideos: PageMediaCandidate[] = filtered.filter(
      (c: PageMediaCandidate): boolean => !PageMediaProbe.isNonMedia(c) && !c.isAudio);
    if (metaVideos.length === 1 && metaVideos[0].height === 0 && ctx.pageHeight > 0) {
      metaVideos[0].width = ctx.pageWidth > 0 ? ctx.pageWidth : metaVideos[0].width;
      metaVideos[0].height = ctx.pageHeight;
      logInfo(`[${TAG}] meta 尺寸回填 ${metaVideos[0].width}x${metaVideos[0].height}`);
    }
    const youPornExpanded: PageMediaCandidate[] =
      await PageMediaProbe.expandYouPornCandidates(filtered, ctx, ua, cookies);
    const getMediaExpanded: PageMediaCandidate[] =
      await PageMediaProbe.expandGetMediaCandidates(PageMediaProbe.sorted(youPornExpanded), ctx, ua, cookies);
    const hlsExpanded: PageMediaCandidate[] =
      await PageMediaProbe.expandHlsCandidates(PageMediaProbe.sorted(getMediaExpanded), ctx, cookies, stats);
    result.candidates = hlsExpanded.slice(0, CANDIDATE_LIMIT * 3);
    if (result.candidates.length === 0) {
      pageMediaLogHlsStats(stats, 0);
      logWarn(`[${TAG}] 未找到媒体候选 host=${hostnameOf(url)}`);
      PageMediaProbe.logResult(ctx, result);
      return result;
    }
    PageMediaProbe.prepareCandidates(result, cookies);
    await PageMediaProbe.probeCandidates(result.candidates);
    result.candidates = PageMediaProbe.filterSmallCandidates(result.candidates, ctx);
    result.candidates = PageMediaProbe.filterUnknownHeightCandidates(result.candidates, ctx);
    result.candidates = PageMediaProbe.assembleCandidates(result.candidates);
    for (let i: number = 0; i < result.candidates.length; i++) {
      const item: PageMediaCandidate = result.candidates[i];
      if (item.isAudio && item.durationSec <= 0 && ctx.pageDurationSec > 0) {
        item.durationSec = ctx.pageDurationSec;
      }
    }
    result.options = PageMediaProbe.buildOptions(result.candidates);
    if (ctx.xhamsterDeciphered > 0) {
      let hasHighMp4: boolean = false;
      let hasHighHls: boolean = false;
      for (let i: number = 0; i < result.candidates.length; i++) {
        const item: PageMediaCandidate = result.candidates[i];
        if (!item.isHls && !item.isDash && item.height >= 720) {
          hasHighMp4 = true;
        }
        if (item.isHls && item.height >= 720) {
          hasHighHls = true;
        }
      }
      if (hasHighHls && !hasHighMp4) {
        result.noteText = '该站高清只提供 HLS，MP4 直链下载需 Premium，未提供 1080 MP4。';
      }
    }
    pageMediaLogHlsStats(stats, result.candidates.length);
    PageMediaProbe.logResult(ctx, result);
    return result;
  }

  static async fetchCandidatesFromSniffedUrls(pageUrl: string, urls: string[],
    pageTitle: string = '', maxVideoWidth: number = 0, maxVideoHeight: number = 0,
    hintedCandidates: PageMediaCandidate[] = []): Promise<PageMediaResult> {
    const result: PageMediaResult = new PageMediaResult();
    result.title = pageTitle.trim().length > 0 ?
      PageMediaProbe.extractTitle('', pageTitle.trim(), pageUrl) : '';
    result.pageUrl = pageUrl;
    result.candidates = [];
    result.options = [];
    result.directMedia = false;
    const ctx: ScanContext = new ScanContext();
    ctx.pageUrl = pageUrl;
    const stats: PageMediaHlsStats = new PageMediaHlsStats();
    const cookies: string = PageMediaProbe.readCookies(pageUrl);
    for (let i: number = 0; i < hintedCandidates.length; i++) {
      const hinted: PageMediaCandidate = hintedCandidates[i];
      if (hinted.url.length === 0) {
        continue;
      }
      const item: PageMediaCandidate = new PageMediaCandidate();
      item.url = hinted.url;
      item.width = hinted.width;
      item.height = hinted.height;
      item.bandwidth = hinted.bandwidth;
      PageMediaProbe.addCandidate(ctx, item);
    }
    for (let i: number = 0; i < urls.length; i++) {
      PageMediaProbe.addUrl(ctx, urls[i]);
    }
    const filtered: PageMediaCandidate[] = PageMediaProbe.filterCandidates(ctx);
    const expanded: PageMediaCandidate[] =
      await PageMediaProbe.expandHlsCandidates(PageMediaProbe.sorted(filtered), ctx, cookies, stats);
    result.candidates = expanded.slice(0, CANDIDATE_LIMIT * 3);
    logInfo(`[${TAG}] 通用嗅探候选数=${result.candidates.length} host=${hostnameOf(pageUrl)}`);
    if (result.candidates.length === 0) {
      PageMediaProbe.logResult(ctx, result);
      return result;
    }
    PageMediaProbe.prepareCandidates(result, cookies);
    await PageMediaProbe.probeCandidates(result.candidates);
    let topHeight: number = 0;
    for (let i: number = 0; i < result.candidates.length; i++) {
      topHeight = Math.max(topHeight, result.candidates[i].height);
    }
    const videoCandidates: PageMediaCandidate[] = result.candidates.filter(
      (c: PageMediaCandidate): boolean => !PageMediaProbe.isNonMedia(c) && !c.isAudio);
    if (videoCandidates.length === 1 && videoCandidates[0].height === 0 &&
      maxVideoHeight > 0) {
      videoCandidates[0].width = maxVideoWidth;
      videoCandidates[0].height = maxVideoHeight;
      logInfo(`[${TAG}] r688 hint applied width=${maxVideoWidth} height=${maxVideoHeight}`);
    } else if (maxVideoHeight > 0) {
      logInfo(`[${TAG}] r688 hint not applied topHeight=${topHeight} maxVideoHeight=${maxVideoHeight}`);
    }
    result.candidates = PageMediaProbe.filterSmallCandidates(result.candidates, ctx);
    result.candidates = PageMediaProbe.filterUnknownHeightCandidates(result.candidates, ctx);
    result.candidates = PageMediaProbe.assembleCandidates(result.candidates);
    for (let i: number = 0; i < result.candidates.length; i++) {
      const item: PageMediaCandidate = result.candidates[i];
      if (item.isAudio && item.durationSec <= 0 && ctx.pageDurationSec > 0) {
        item.durationSec = ctx.pageDurationSec;
      }
    }
    result.options = PageMediaProbe.buildOptions(result.candidates);
    pageMediaLogHlsStats(stats, result.candidates.length);
    PageMediaProbe.logResult(ctx, result);
    return result;
  }

  private static async fetchHlsProbeBytes(url: string, byteRange: string,
    headers: Record<string, string>): Promise<Uint8Array> {
    const probeLimit: number = 262144;
    const fallbackLimit: number = 8 * 1024 * 1024;
    if (byteRange.length > 0) {
      const match: RegExpExecArray | null = /^(\d+)(?:@(\d+))?$/.exec(byteRange.trim());
      if (match === null) {
        throw new Error('Invalid HLS byte range');
      }
      const length: number = Number(match[1]);
      const offset: number = match[2] ? Number(match[2]) : 0;
      const end: number = offset + Math.min(length, probeLimit) - 1;
      if (!Number.isSafeInteger(length) || length <= 0 ||
        !Number.isSafeInteger(offset) || offset < 0 ||
        !Number.isSafeInteger(end)) {
        throw new Error('Invalid HLS byte range bounds');
      }
      const buffer: ArrayBuffer = await HttpClient.fetchRange(url, offset, end, headers);
      return new Uint8Array(buffer, 0, Math.min(buffer.byteLength, end - offset + 1));
    }
    try {
      const buffer: ArrayBuffer =
        await HttpClient.fetchRange(url, 0, probeLimit - 1, headers);
      return new Uint8Array(buffer, 0, Math.min(buffer.byteLength, probeLimit));
    } catch (e) {
      // 带 auth_key 的分片 CDN 对系统 http 栈偶发 Internal error（HEAD/Range
      // 全灭，真机 18mh 实证；curl 各种请求头/HTTP 版本对照全 206，拒绝的是
      // 客户端 TLS 指纹而非请求头）：先走下载同引擎 aria2 拉首分片（OpenSSL
      // 指纹与正式下载一致，18jav 分片下载实证能过），失败再 Accept 变体/
      // uTLS/整段拉取。
      try {
        const viaAria2: Uint8Array =
          await PageMediaProbe.fetchProbeBytesViaAria2(url, headers, probeLimit);
        logInfo(`[${TAG}] HLS 分片探测 aria2 回退成功 host=${hostnameOf(url)} bytes=${viaAria2.length}`);
        return viaAria2;
      } catch (eAria2) {
        logWarn(`[${TAG}] HLS 分片探测 aria2 回退失败 host=${hostnameOf(url)} ` +
          `err=${eAria2 instanceof Error ? eAria2.message : 'unknown'}，落 Accept 变体`);
      }
      const altHeaders: Record<string, string> = {};
      for (const key of Object.keys(headers)) {
        altHeaders[key] = headers[key];
      }
      altHeaders['Accept'] = '*/*';
      try {
        const buffer: ArrayBuffer =
          await HttpClient.fetchRange(url, 0, probeLimit - 1, altHeaders);
        logInfo(`[${TAG}] HLS 分片探测 Accept 变体成功 host=${hostnameOf(url)}`);
        return new Uint8Array(buffer, 0, Math.min(buffer.byteLength, probeLimit));
      } catch (e2) {
        logWarn(`[${TAG}] HLS 分片探测 Accept 变体失败 host=${hostnameOf(url)} ` +
          `err=${e2 instanceof Error ? e2.message : 'unknown'}，落 uTLS 回退`);
      }
      try {
        const viaUtls: Uint8Array =
          await PageMediaProbe.fetchProbeBytesViaUtls(url, headers, probeLimit);
        logInfo(`[${TAG}] HLS 分片探测 uTLS 回退成功 host=${hostnameOf(url)} bytes=${viaUtls.length}`);
        return viaUtls;
      } catch (e3) {
        logWarn(`[${TAG}] HLS 分片探测 uTLS 回退失败 host=${hostnameOf(url)} ` +
          `err=${e3 instanceof Error ? e3.message : 'unknown'}，落整段拉取`);
      }
      // 整段拉取不再先 HEAD 探大小（同一 CDN HEAD 必 Internal error，
      // 探大小先行会短路整段回退）：直接拉取、截断到 fallbackLimit。
      try {
        const buffer: ArrayBuffer = await HttpClient.fetchArrayBuffer(url, altHeaders);
        logInfo(`[${TAG}] HLS 分片探测整段拉取成功 host=${hostnameOf(url)} bytes=${buffer.byteLength}`);
        return new Uint8Array(buffer, 0, Math.min(buffer.byteLength, fallbackLimit));
      } catch (e4) {
        logWarn(`[${TAG}] HLS 分片探测整段拉取失败 host=${hostnameOf(url)} ` +
          `err=${e4 instanceof Error ? e4.message : 'unknown'}`);
        throw new Error(e4 instanceof Error ? e4.message : 'HLS probe whole fetch failed');
      }
    }
  }

  /**
   * 下载同引擎 aria2 拉首 limit 字节（分片/密钥探测回退）：系统 http 栈与
   * uTLS 指纹被 CDN 断开（18mh：Internal error/EOF）时，aria2 的 OpenSSL
   * 指纹与正式 HLS 分片下载一致、能过。单连接保前缀连续，进度到 limit
   * 即取消、读临时文件头部；8 秒封顶不拖嗅探，临时文件与控制文件必删。
   */
  private static async fetchProbeBytesViaAria2(url: string,
    headers: Record<string, string>, limit: number): Promise<Uint8Array> {
    const tmpPath: string = TempDirs.probeTempPath('hls-probe-aria2');
    if (tmpPath.length === 0) {
      throw new Error('aria2 probe temp path unavailable');
    }
    const cancelKey: string =
      `hls-probe-${Date.now()}-${Math.floor(Math.random() * 1000000)}`;
    try {
      const bridge: typeof import('./Aria2Bridge') = await import('./Aria2Bridge');
      let reached: boolean = false;
      const timerId: number = setTimeout((): void => {
        bridge.cancelDownload(cancelKey);
      }, 8000);
      try {
        await bridge.download(url, tmpPath, headers, '',
          (completed: number, total: number): void => {
            void total;
            if (!reached && completed >= limit) {
              reached = true;
              bridge.cancelDownload(cancelKey);
            }
          }, cancelKey, undefined, undefined, undefined, true, undefined, true);
      } catch (e) {
        // 达到 limit 主动取消/超时取消后文件已有前缀可读；真失败且无数据才抛
        if (!bridge.isAria2Cancelled(e)) {
          throw e instanceof Error ? e : new Error(`${e}`);
        }
      } finally {
        clearTimeout(timerId);
      }
      const size: number = fs.statSync(tmpPath).size;
      const capped: number = Math.min(size, limit);
      if (capped <= 0) {
        throw new Error('aria2 probe empty file');
      }
      const buffer: ArrayBuffer = new ArrayBuffer(capped);
      const file: fs.File = fs.openSync(tmpPath, fs.OpenMode.READ_ONLY);
      let read: number = 0;
      try {
        read = fs.readSync(file.fd, buffer, { offset: 0, length: capped });
      } finally {
        fs.closeSync(file);
      }
      if (read <= 0) {
        throw new Error('aria2 probe empty read');
      }
      return new Uint8Array(buffer, 0, read);
    } finally {
      try {
        fs.unlinkSync(tmpPath);
      } catch (e) {
        // 临时文件清理失败不挡探测结果
      }
      try {
        fs.unlinkSync(`${tmpPath}.aria2`);
      } catch (e) {
        // 控制文件可能不存在
      }
    }
  }

  /** uTLS 指纹落文件读首 limit 字节（分片探测回退，身份头与下载同口径） */
  private static async fetchProbeBytesViaUtls(url: string,
    headers: Record<string, string>, limit: number): Promise<Uint8Array> {
    const tmpPath: string = TempDirs.probeTempPath('hls-probe');
    if (tmpPath.length === 0) {
      throw new Error('uTLS probe temp path unavailable');
    }
    try {
      const bridge: typeof import('./UtlsProbeBridge') =
        await import('./UtlsProbeBridge');
      const result: string = await bridge.utlsFetchToFileText(url,
        headers['Referer'] ?? '', headers['Cookie'] ?? '',
        headers['User-Agent'] ?? DEFAULT_USER_AGENT, tmpPath);
      let status: number = 0;
      let error: string = '';
      const lines: string[] = result.split(/\r?\n/);
      for (let i: number = 0; i < lines.length; i++) {
        const line: string = lines[i].trim();
        if (line.startsWith('STATUS:')) {
          status = parseInt(line.substring('STATUS:'.length).trim(), 10);
        } else if (line.startsWith('ERROR:')) {
          error = line.substring('ERROR:'.length).trim();
        }
      }
      if (error.length > 0 || !(status >= 200 && status < 300)) {
        throw new Error(`uTLS probe HTTP ${status} ${error}`);
      }
      const size: number = fs.statSync(tmpPath).size;
      const capped: number = Math.min(size, limit);
      if (capped <= 0) {
        throw new Error('uTLS probe empty file');
      }
      const buffer: ArrayBuffer = new ArrayBuffer(capped);
      const file: fs.File = fs.openSync(tmpPath, fs.OpenMode.READ_ONLY);
      let read: number = 0;
      try {
        read = fs.readSync(file.fd, buffer, { offset: 0, length: capped });
      } finally {
        fs.closeSync(file);
      }
      if (read <= 0) {
        throw new Error('uTLS probe empty read');
      }
      return new Uint8Array(buffer, 0, read);
    } finally {
      try {
        fs.unlinkSync(tmpPath);
      } catch (e) {
        // 临时文件清理失败不挡探测结果
      }
    }
  }

  private static field(text: string, name: string): string {
    const raw: string = PageMediaProbe.topLevelRaw(text, name);
    if (raw.length >= 2 &&
      ((raw.startsWith('"') && raw.endsWith('"')) ||
        (raw.startsWith('\'') && raw.endsWith('\'')))) {
      return raw.substring(1, raw.length - 1).trim();
    }
    return /^\d+(?:\.\d+)?$/.test(raw) ? raw : '';
  }

  private static filterCandidates(ctx: ScanContext): PageMediaCandidate[] {
    for (let i: number = ctx.items.length - 1; i >= 0; i--) {
      if (PageMediaProbe.isPageSelf(ctx.pageUrl, ctx.items[i].url)) {
        ctx.byUrl.delete(ctx.items[i].url);
        ctx.items.splice(i, 1);
        ctx.filtered++;
      }
    }
    const rules: SniffRuleManager = SniffRuleManager.getInstance();
    let hasMainNonAd: boolean = false;
    for (let i: number = 0; i < ctx.items.length; i++) {
      const item: PageMediaCandidate = ctx.items[i];
      if (!item.mainVideo) {
        continue;
      }
      const path: string = PageMediaProbe.pathOf(item.url).toLowerCase();
      if (!PageMediaProbe.isAdCandidate(item.url, path, rules)) {
        hasMainNonAd = true;
        break;
      }
    }
    if (hasMainNonAd) {
      for (let i: number = ctx.items.length - 1; i >= 0; i--) {
        if (!ctx.items[i].mainVideo && !PageMediaProbe.isNonMedia(ctx.items[i])) {
          ctx.byUrl.delete(ctx.items[i].url);
          ctx.items.splice(i, 1);
          ctx.filtered++;
        }
      }
    }
    const normal: PageMediaCandidate[] = [];
    const previews: PageMediaCandidate[] = [];
    for (let i: number = 0; i < ctx.items.length; i++) {
      const item: PageMediaCandidate = ctx.items[i];
      const path: string = PageMediaProbe.pathOf(item.url).toLowerCase();
      if (PageMediaProbe.isAdCandidate(item.url, path, rules)) {
        ctx.filtered++;
        continue;
      }
      PageMediaProbe.inferMedia(item);
      const host: string = hostnameOf(item.url).toLowerCase();
      const isPreview: boolean = !PageMediaProbe.isNonMedia(item) &&
        (PageMediaProbe.isPreviewPath(path) || host.startsWith('thumb-') ||
        host.includes('.thumb-') || path.includes('.t.mp4') ||
        path.includes('.t.av1.mp4'));
      if (isPreview) {
        previews.push(item);
      } else {
        normal.push(item);
      }
    }
    const pool: PageMediaCandidate[] = normal.length > 0 ? normal : previews;
    if (normal.length > 0) {
      ctx.filtered += previews.length;
    }
    const result: PageMediaCandidate[] = [];
    const indexByKey: Map<string, number> = new Map<string, number>();
    for (let i: number = 0; i < pool.length; i++) {
      const item: PageMediaCandidate = pool[i];
      if (item.height > 0 && !PageMediaProbe.isNonMedia(item)) {
        const key: string = `${item.height}:${item.format}`;
        const existingIndex: number | undefined = indexByKey.get(key);
        if (existingIndex !== undefined) {
          const existing: PageMediaCandidate = result[existingIndex];
          const better: boolean = (item.mainVideo && !existing.mainVideo) ||
            (item.mainVideo === existing.mainVideo &&
              (item.bandwidth > existing.bandwidth ||
                (item.bandwidth === existing.bandwidth &&
                  item.estimatedBytes > existing.estimatedBytes)));
          if (better) {
            result[existingIndex] = item;
          }
          ctx.filtered++;
          continue;
        }
        indexByKey.set(key, result.length);
      }
      result.push(item);
    }
    return result;
  }

  private static filterSmallCandidates(candidates: PageMediaCandidate[],
    ctx: ScanContext): PageMediaCandidate[] {
    const minBytes: number = 1024 * 1024;
    let hasUsable: boolean = false;
    for (let i: number = 0; i < candidates.length; i++) {
      const item: PageMediaCandidate = candidates[i];
      if (item.isHls && item.probeInvalid) {
        continue;
      }
      if (item.isHls || item.isDash || item.estimatedBytes >= minBytes) {
        hasUsable = true;
        break;
      }
    }
    if (!hasUsable) {
      return candidates;
    }
    const result: PageMediaCandidate[] = [];
    for (let i: number = 0; i < candidates.length; i++) {
      const item: PageMediaCandidate = candidates[i];
      const dropSmall: boolean = !item.isAudio && !item.isHls && !item.isDash &&
        !PageMediaProbe.isNonMedia(item) &&
        item.estimatedBytes > 0 && item.estimatedBytes < minBytes &&
        !PageMediaProbe.isGetMediaUrl(item.url);
      if (!dropSmall) {
        result.push(item);
      }
    }
    if (result.length === 0) {
      return candidates;
    }
    ctx.filtered += candidates.length - result.length;
    return result;
  }

  private static filterUnknownHeightCandidates(candidates: PageMediaCandidate[],
    ctx: ScanContext): PageMediaCandidate[] {
    let maxHeight: number = 0;
    for (let i: number = 0; i < candidates.length; i++) {
      const item: PageMediaCandidate = candidates[i];
      if (!item.probeInvalid && !PageMediaProbe.isNonMedia(item) && item.height > maxHeight) {
        maxHeight = item.height;
      }
    }
    const unknownHlsLimit: number = maxHeight >= 720 ? 0 : maxHeight > 0 ? 1 : 2;
    let keptUnknownHls: number = 0;
    const result: PageMediaCandidate[] = [];
    for (let i: number = 0; i < candidates.length; i++) {
      const item: PageMediaCandidate = candidates[i];
      if (item.height > 0 || PageMediaProbe.isNonMedia(item)) {
        result.push(item);
        continue;
      }
      if (item.isHls && item.probeInvalid) {
        if (keptUnknownHls < unknownHlsLimit) {
          result.push(item);
          keptUnknownHls++;
        }
        continue;
      }
      if (item.isHls || item.isDash) {
        result.push(item);
        continue;
      }
      if (maxHeight === 0 || item.estimatedBytes >= 1024 * 1024) {
        result.push(item);
      }
    }
    ctx.filtered += candidates.length - result.length;
    return result;
  }

  private static hlsAttribute(line: string, name: string): string {
    const rest: string = line.substring(line.indexOf(':') + 1);
    const m: RegExpExecArray | null =
      new RegExp('(?:^|,)\\s*' + name + '\\s*=\\s*(?:"([^"]*)"|([^,]*))', 'i').exec(rest);
    if (m === null) {
      return '';
    }
    return (m[1] ?? m[2] ?? '').trim();
  }

  private static hlsIv(iv: string, mediaSequence: string): Uint8Array {
    const bytes: Uint8Array = new Uint8Array(16);
    if (iv.length > 0) {
      const hex: string = iv.replace(/^0x/i, '');
      if (!/^[0-9a-fA-F]{1,32}$/.test(hex)) {
        throw new Error('Invalid HLS IV');
      }
      const padded: string = hex.padStart(32, '0');
      for (let i: number = 0; i < 16; i++) {
        bytes[i] = parseInt(padded.substring(i * 2, i * 2 + 2), 16);
      }
      return bytes;
    }
    if (!/^\d+$/.test(mediaSequence)) {
      throw new Error('Invalid HLS media sequence');
    }
    for (let i: number = 0; i < mediaSequence.length; i++) {
      let carry: number = mediaSequence.charCodeAt(i) - 48;
      for (let j: number = 15; j >= 0; j--) {
        const value: number = bytes[j] * 10 + carry;
        bytes[j] = value & 0xff;
        carry = Math.floor(value / 256);
      }
      if (carry !== 0) {
        throw new Error('HLS media sequence overflow');
      }
    }
    return bytes;
  }

  private static hlsProbeBodyClass(body: string): string {
    const head: string = body.trim().substring(0, 512);
    if (head.length === 0) {
      return 'empty';
    }
    if (head.startsWith('{') || head.startsWith('[')) {
      return 'json';
    }
    if (/^<(?:!doctype\s+html\b|html\b|head\b|body\b|script\b|[a-z][\w:-]*(?:\s|>|\/))/i.test(head)) {
      return 'html';
    }
    if (!/[\x00-\x08\x0B\x0C\x0E-\x1F]/.test(head)) {
      return 'text';
    }
    return 'other';
  }

  private static hlsProbeHttpStatus(error: Error): number {
    const m: RegExpExecArray | null =
      /(?:\bHTTP(?:\/[0-9.]+)?|\bstatus(?:\s*code)?|\bresponse\s*code)[\s:=_-]*([1-5][0-9]{2})\b/i.exec(error.message);
    if (m !== null) {
      return parseInt(m[1], 10);
    }
    return 0;
  }

  private static inferHeightFromUrl(candidate: PageMediaCandidate): void {
    if (candidate.height > 0) {
      return;
    }
    const path: string = candidate.url.replace(/^[a-z][a-z0-9+.-]*:\/\/[^/?#]*/i, '').split(/[?#]/)[0];
    const size: RegExpExecArray | null = /(?:^|[^0-9])([0-9]{3,5})x([0-9]{3,5})(?:p)?(?:[^0-9]|$)/i.exec(path);
    if (size !== null) {
      const width: number = parseInt(size[1], 10);
      const height: number = parseInt(size[2], 10);
      if (width > 0 && height > 0) {
        candidate.width = width;
        candidate.height = height;
        return;
      }
    }
    const m: RegExpExecArray | null = /(?:^|[\/_.-])(2160|1440|1080|720|540|480|360|240)p?(?:[\/_.-]|$)/i.exec(path);
    if (m === null) {
      return;
    }
    const height: number = parseInt(m[1], 10);
    candidate.height = height;
    if (candidate.width > 0) {
      return;
    }
    switch (height) {
      case 2160:
        candidate.width = 3840;
        break;
      case 1440:
        candidate.width = 2560;
        break;
      case 1080:
        candidate.width = 1920;
        break;
      case 720:
        candidate.width = 1280;
        break;
      case 540:
        candidate.width = 960;
        break;
      case 480:
        candidate.width = 854;
        break;
      case 360:
        candidate.width = 640;
        break;
      case 240:
        candidate.width = 426;
        break;
      default:
        break;
    }
  }

  private static inferMedia(candidate: PageMediaCandidate): void {
    if (candidate.height === 0 || candidate.width === 0) {
      const path: string = PageMediaProbe.pathOf(candidate.url);
      let height: number = candidate.height;
      let width: number = 0;
      if (candidate.height === 0) {
        const re: RegExp = /(?:^|\D)(\d{3,4})p/gi;
        let m: RegExpExecArray | null = re.exec(path);
        while (m !== null) {
          const value: number = PageMediaProbe.positiveInt(m[1]);
          if (value >= 144 && value <= 4320 && value > height) {
            height = value;
          }
          m = re.exec(path);
        }
      }
      const sizeRe: RegExp = /(?:^|\D)(\d{3,4})x(\d{3,4})(?!\d)/gi;
      let size: RegExpExecArray | null = sizeRe.exec(path);
      while (size !== null) {
        const w: number = PageMediaProbe.positiveInt(size[1]);
        const h: number = PageMediaProbe.positiveInt(size[2]);
        if (w >= 256 && w <= 7680 && h >= 144 && h <= 4320) {
          if (candidate.height === 0) {
            if (h > height) {
              height = h;
              width = w;
            }
          } else if (h === height && w > width) {
            width = w;
          }
        }
        size = sizeRe.exec(path);
      }
      if (candidate.height === 0) {
        candidate.height = height;
      }
      if (candidate.width === 0 && width > 0) {
        candidate.width = width;
      }
    }
    const ext: string = PageMediaProbe.extension(candidate.url);
    if (!candidate.isHls && !candidate.isDash) {
      candidate.isHls = candidate.isHls || ext === 'm3u8' || candidate.format === 'm3u8' ||
        candidate.format === 'hls' || PageMediaProbe.isHlsProxyUrl(candidate.url);
      candidate.isDash = !candidate.isHls && ext === 'mpd';
    }
    if (candidate.isHls) {
      candidate.format = 'hls';
    } else if (candidate.isDash) {
      candidate.format = 'dash';
    } else if (candidate.format.length === 0 || MEDIA_EXTENSIONS.includes(ext) || AUDIO_EXTENSIONS.includes(ext)) {
      candidate.format = ext;
    }
    candidate.isAudio = candidate.isAudio || AUDIO_EXTENSIONS.includes(ext) ||
      candidate.contentType.toLowerCase().startsWith('audio/');
    if (!/^[a-z0-9]{1,16}$/.test(candidate.format)) {
      candidate.format = '';
    }
    if (candidate.kind.length === 0) {
      candidate.kind = PageMediaProbe.kindOf(candidate);
    }
    if (candidate.kind === 'audio') {
      candidate.isAudio = true;
    }
    if ((candidate.kind === 'image' || candidate.kind === 'archive' ||
      candidate.kind === 'installer') && candidate.format.length === 0) {
      candidate.format = ext;
    }
  }

  static kindOf(candidate: PageMediaCandidate): string {
    // 扩展名/Content-Type 权威于预设 kind：og:image 指向 mp4 时是视频，
    // 不能因预设 image 混进图片组；无扩展名才用预设兜底
    const ext: string = PageMediaProbe.extension(candidate.url);
    const type: string = candidate.contentType.toLowerCase();
    const fmt: string = candidate.format.toLowerCase();
    if (MEDIA_EXTENSIONS.includes(ext) || MEDIA_EXTENSIONS.includes(fmt) ||
      candidate.isHls || candidate.isDash || type.startsWith('video/')) {
      return 'video';
    }
    if (IMAGE_EXTENSIONS.includes(ext) || type.startsWith('image/')) {
      return 'image';
    }
    if (INSTALLER_EXTENSIONS.includes(ext) || candidate.kind === 'installer') {
      return 'installer';
    }
    if (ARCHIVE_EXTENSIONS.includes(ext)) {
      return 'archive';
    }
    if (candidate.isAudio || AUDIO_EXTENSIONS.includes(ext) || type.startsWith('audio/')) {
      return 'audio';
    }
    if (candidate.kind.length > 0) {
      return candidate.kind;
    }
    return 'video';
  }

  /** 站点图标/App 下载图/装饰图判定（文件名启发式，防误杀正文图只认强特征） */
  static isJunkImageUrl(url: string): boolean {
    const lower: string = url.toLowerCase();
    return /(?:logo|icon|avatar|profile_images|sprite|favicon|placeholder|blank|tracking|pixel)/.test(lower) ||
      /(?:app[_-]?download|download[_-]?(?:tab|btn|button|icon|app|banner)|[_/-]tab@|[_/-]qr[_./-]|qrcode|app[_-]?icon|badge)/.test(lower) ||
      // 统计追踪像素：无扩展名 img（如 mc.yandex.ru/watch/<id>）曾混进图片组
      // 并被标成「图片 · <id>.mp4」
      /(?:mc\.yandex\.|google-analytics\.|googletagmanager\.|doubleclick\.|hm\.baidu\.|facebook\.com\/tr|analytics|\/watch\/\d+|\/collect(?:\?|$)|\/beacon(?:\?|$))/.test(lower) ||
      // 网盘分享页缩略图（PikPak og:image 曾被当正文图误下）
      /(?:screenshot-thumbnails|thumbnail-drive|\/thumbnails?\/)/.test(lower);
  }

  static isNonMedia(candidate: PageMediaCandidate): boolean {
    const kind: string = PageMediaProbe.kindOf(candidate);
    return kind === 'image' || kind === 'archive' || kind === 'installer';
  }

  private static isAdCandidate(url: string, lowerPath: string, rules: SniffRuleManager): boolean {
    if (rules.isAdByRules(url)) {
      return true;
    }
    for (let i: number = 0; i < AD_PATHS.length; i++) {
      if (lowerPath.includes(AD_PATHS[i])) {
        return true;
      }
    }
    return false;
  }

  private static isBetterHlsCandidate(candidate: PageMediaCandidate, current: PageMediaCandidate): boolean {
    if (candidate.bandwidth !== current.bandwidth) {
      return candidate.bandwidth > current.bandwidth;
    }
    if (candidate.estimatedBytes !== current.estimatedBytes) {
      return candidate.estimatedBytes > current.estimatedBytes;
    }
    return false;
  }

  private static isEmbeddedMediaUrl(url: string): boolean {
    if (url.length === 0) {
      return false;
    }
    if (PageMediaProbe.isHlsProxyUrl(url)) {
      return true;
    }
    const path: string = PageMediaProbe.pathOf(url).toLowerCase();
    return /\.(?:m3u8|mp4|mpd|mp3|m4a|aac|ogg|oga|opus|wav|flac|weba)$/.test(path);
  }

  private static isGetMediaUrl(url: string): boolean {
    const path: string = PageMediaProbe.pathOf(url).toLowerCase();
    if (path.endsWith('.mp4') || path.endsWith('.m3u8')) {
      return false;
    }
    return path === '/get_media' || path.endsWith('/get_media') || path.includes('/get_media/');
  }

  private static isHlsDirectQualityOption(option: QualityOption, playlistUrl: string, playlistText: string): boolean {
    const keyPath: string = option.key.split(/[?#]/)[0];
    if (keyPath.length === 0) {
      return false;
    }
    const lines: string[] = playlistText.split(/\r?\n/);
    for (let i: number = 0; i < lines.length; i++) {
      const line: string = lines[i].trim();
      let uri: string = '';
      if (line.length === 0) {
        continue;
      }
      if (!line.startsWith('#')) {
        uri = line;
      } else if (line.startsWith('#EXT-X-MEDIA:') &&
        PageMediaProbe.hlsAttribute(line, 'TYPE').toUpperCase() === 'VIDEO') {
        uri = PageMediaProbe.hlsAttribute(line, 'URI');
      } else {
        continue;
      }
      if (uri.length === 0) {
        continue;
      }
      let resolvedPath: string = '';
      try {
        resolvedPath = resolveUrl(playlistUrl, uri).split(/[?#]/)[0];
      } catch (e) {
        continue;
      }
      if (resolvedPath === keyPath) {
        return false;
      }
    }
    return true;
  }

  private static isHlsProxyUrl(url: string): boolean {
    const path: string = PageMediaProbe.pathOf(url).toLowerCase();
    return /\/media\/m3u8(?:\/|$)/.test(path);
  }

  private static isManifest(text: string): boolean {
    const trimmed: string = text.trim();
    if (trimmed.startsWith('#EXTM3U')) {
      return trimmed.includes('#EXT-X-');
    }
    return (trimmed.startsWith('<?xml') || trimmed.startsWith('<MPD')) && /<MPD[\s>]/.test(trimmed);
  }

  private static isPageSelf(url: string, pageUrl: string): boolean {
    if (url.length === 0 || pageUrl.length === 0) {
      return false;
    }
    return PageMediaProbe.normalizePageUrl(url) === PageMediaProbe.normalizePageUrl(pageUrl);
  }

  private static isPreviewPath(path: string): boolean {
    const segments: string[] = path.split('/');
    for (let i: number = 0; i < segments.length; i++) {
      const segment: string = segments[i];
      if (segment === 'preview' || segment.startsWith('preview-') || segment.startsWith('preview_') ||
        segment.startsWith('preview.') || segment.startsWith('trailer-') || segment.startsWith('trailer_') ||
        segment.startsWith('trailer.') || segment.includes('-preview.') || segment.includes('_preview.') ||
        segment.includes('-trailer.') || segment.includes('_trailer.')) {
        return true;
      }
    }
    return false;
  }

  private static isWebPageUrl(url: string): boolean {
    const trimmed: string = url.trim();
    if (!/^https?:\/\//i.test(trimmed)) {
      return false;
    }
    const ext: string = PageMediaProbe.extension(trimmed);
    if (DIRECT_EXTENSIONS.includes(ext)) {
      return false;
    }
    return ext.length === 0 || PAGE_EXTENSIONS.includes(ext);
  }

  private static logResult(ctx: ScanContext, result: PageMediaResult): void {
    const quality: string[] = result.candidates.map((candidate: PageMediaCandidate): string => {
      return `${candidate.height}/${candidate.format || 'mp4'}`;
    });
    logInfo(`[${TAG}] 解析结束 host=${hostnameOf(result.pageUrl)} direct=${result.directMedia} ` +
      `definitions=${ctx.definitions} meta=${ctx.metadata} text=${ctx.textMatches} ` +
      `filtered=${ctx.filtered} final=${result.candidates.length} quality=[${quality.join(',')}]`);
  }

  private static make1080QualityOption(key: string, playlistText: string,
    reference: QualityOption | null): QualityOption | null {
    const text: string = playlistText.trim();
    if (!text.startsWith('#EXTM3U') || text.indexOf('#EXTINF:') === -1) {
      return null;
    }
    if (text.indexOf('#EXT-X-STREAM-INF:') !== -1) {
      return null;
    }
    const lines: string[] = text.split(/\r\n|\n|\r/);
    let hasSegment: boolean = false;
    let durationSec: number = 0;
    const extinfRe: RegExp = /^#EXTINF:\s*([0-9]+(?:\.[0-9]+)?)\s*(?:,|$)/;
    for (let i: number = 0; i < lines.length; i++) {
      const line: string = lines[i].trim();
      if (line.length === 0) {
        continue;
      }
      if (!line.startsWith('#')) {
        hasSegment = true;
        continue;
      }
      if (!line.startsWith('#EXTINF:')) {
        continue;
      }
      const m: RegExpExecArray | null = extinfRe.exec(line);
      if (m === null) {
        continue;
      }
      const duration: number = Number(m[1]);
      if (!Number.isFinite(duration) || duration < 0) {
        continue;
      }
      durationSec += duration;
    }
    if (!hasSegment) {
      return null;
    }
    let bandwidth: number = 0;
    if (reference !== null && reference.height > 0 && reference.bandwidth > 0) {
      bandwidth = Math.round(reference.bandwidth * Math.pow(1080 / reference.height, 2));
    }
    const option: QualityOption = new QualityOption();
    option.key = key;
    option.width = 1920;
    option.height = 1080;
    option.bandwidth = bandwidth;
    option.estimatedBytes = bandwidth > 0 ? Math.round(durationSec * bandwidth / 8) : 0;
    option.label = '';
    option.subLabel = '';
    return option;
  }

  private static mergeCookies(first: string, second: string): string {
    const map: Map<string, string> = new Map<string, string>();
    const parts: string[] = (first + ';' + second).split(';');
    for (let i: number = 0; i < parts.length; i++) {
      const part: string = parts[i].trim();
      const eq: number = part.indexOf('=');
      if (eq <= 0) {
        continue;
      }
      const name: string = part.substring(0, eq).trim();
      if (name.length > 0) {
        map.set(name, part.substring(eq + 1).trim());
      }
    }
    const merged: string[] = [];
    map.forEach((value: string, name: string): void => {
      merged.push(`${name}=${value}`);
    });
    return merged.join('; ');
  }

  private static normalizePageUrl(url: string): string {
    const hash: number = url.indexOf('#');
    const base: string = hash >= 0 ? url.substring(0, hash) : url;
    return base.trim().replace(/\/+$/, '');
  }

  private static parseDefinition(raw: string, ctx: ScanContext): void {
    const videoUrl: string = PageMediaProbe.field(raw, 'videoUrl');
    const url: string = PageMediaProbe.absoluteUrl(ctx.pageUrl, videoUrl);
    if (url.length === 0) {
      return;
    }
    const candidate: PageMediaCandidate = new PageMediaCandidate();
    candidate.url = url;
    candidate.mainVideo = ctx.scanningMainDefinitions;
    candidate.format = PageMediaProbe.field(raw, 'format').toLowerCase();
    candidate.isHls = candidate.format === 'hls';
    candidate.isDash = candidate.format === 'dash' || candidate.format === 'mpd';
    if (ctx.youPornVideoId.length > 0) {
      const defaultQuality: string = PageMediaProbe.topLevelRaw(raw, 'defaultQuality').toLowerCase();
      candidate.defaultQualityKind = 'none';
      if (defaultQuality.length > 0) {
        candidate.defaultQualityKind =
          defaultQuality === 'true' || defaultQuality === 'false' ? 'bool' : 'value';
      }
    }
    candidate.width = PageMediaProbe.positiveInt(PageMediaProbe.field(raw, 'width'));
    candidate.height = PageMediaProbe.positiveInt(PageMediaProbe.field(raw, 'height'));
    if (candidate.height === 0) {
      const quality: string = PageMediaProbe.field(raw, 'quality');
      const m: RegExpExecArray | null = /(\d{3,4})\s*[xX×]\s*(\d{3,4})/.exec(quality);
      candidate.height = PageMediaProbe.positiveInt(m !== null ? m[2] : quality);
    }
    candidate.bandwidth = PageMediaProbe.positiveInt(PageMediaProbe.field(raw, 'bandwidth'));
    if (candidate.bandwidth === 0) {
      candidate.bandwidth = PageMediaProbe.positiveInt(PageMediaProbe.field(raw, 'bitrate'));
    }
    if (ctx.youPornVideoId.length > 0 && candidate.format === 'mp4') {
      const m: RegExpExecArray | null = /(\d{3,4})[pP]_(\d+)[kK]_(\d+)/.exec(PageMediaProbe.pathOf(candidate.url));
      if (m !== null) {
        if (candidate.height === 0) {
          candidate.height = PageMediaProbe.positiveInt(m[1]);
        }
        if (candidate.bandwidth === 0) {
          candidate.bandwidth = PageMediaProbe.positiveInt(m[2]) * 1000;
        }
      }
    }
    const sizeFields: string[] = ['fileSize', 'filesize', 'contentLength', 'size'];
    if (ctx.youPornVideoId.length > 0) {
      sizeFields.unshift('videoSize');
    }
    const minBytes: number = 100 * 1024;
    for (let i: number = 0; i < sizeFields.length; i++) {
      const value: string = PageMediaProbe.field(raw, sizeFields[i]);
      if (!/^\d+$/.test(value.trim())) {
        continue;
      }
      const bytes: number = PageMediaProbe.positiveInt(value.trim());
      if (bytes >= minBytes) {
        candidate.estimatedBytes = bytes;
        break;
      }
    }
    ctx.definitions++;
    PageMediaProbe.addCandidate(ctx, candidate);
  }

  private static pathOf(url: string): string {
    const path: string = url.split(/[?#]/)[0];
    return path.replace(/^https?:\/\/[^/]*/i, '');
  }

  private static playlistUtf8Bytes(text: string): number {
    let bytes: number = 0;
    for (let i: number = 0; i < text.length; i++) {
      const code: number = text.charCodeAt(i);
      if (code < 128) {
        bytes += 1;
      } else if (code < 2048) {
        bytes += 2;
      } else if (code >= 0xd800 && code <= 0xdbff && i + 1 < text.length &&
        text.charCodeAt(i + 1) >= 0xdc00 && text.charCodeAt(i + 1) <= 0xdfff) {
        bytes += 4;
        i++;
      } else {
        bytes += 3;
      }
    }
    return bytes;
  }

  private static positiveInt(value: string): number {
    const parsed: number = parseInt(value, 10);
    return Number.isFinite(parsed) && parsed > 0 ? parsed : 0;
  }

  private static prepareCandidates(result: PageMediaResult, pageCookies: string): void {
    let prefix: string = titleAsPrefix(result.title);
    if (prefix.length === 0) {
      prefix = sanitizeFileName(PageMediaProbe.domainPart(result.pageUrl)) || 'video';
    }
    const used: Set<string> = new Set<string>();
    for (let i: number = 0; i < result.candidates.length; i++) {
      const candidate: PageMediaCandidate = result.candidates[i];
      let base: string = candidate.title.length > 0 ? sanitizeFileName(candidate.title) : '';
      if (PageMediaProbe.isNonMedia(candidate)) {
        const pathOnly: string = candidate.url.split('#')[0].split('?')[0];
        const seg: string = pathOnly.substring(pathOnly.lastIndexOf('/') + 1);
        let decoded: string = seg;
        try {
          decoded = decodeURIComponent(seg);
        } catch (e) {
        }
        const dot: number = decoded.lastIndexOf('.');
        const stem: string = dot > 0 ? decoded.substring(0, dot) : decoded;
        if (stem.length > 0) {
          base = sanitizeFileName(stem);
        }
      }
      if (base.length === 0) {
        base = prefix + (candidate.height > 0 && !PageMediaProbe.isNonMedia(candidate) ?
          `_${candidate.height}p` : '');
      }
      let ext: string = '';
      if (candidate.isHls) {
        ext = '.ts';
      } else if (candidate.isDash) {
        ext = '.mp4';
      } else if (PageMediaProbe.isNonMedia(candidate) &&
        /\.tar\.(?:gz|bz2|xz)$/i.test(candidate.url.split('#')[0].split('?')[0])) {
        const lower: string = candidate.url.split('#')[0].split('?')[0].toLowerCase();
        ext = lower.endsWith('.tar.gz') ? '.tar.gz' :
          lower.endsWith('.tar.bz2') ? '.tar.bz2' : '.tar.xz';
        if (base.toLowerCase().endsWith('.tar')) {
          base = base.substring(0, base.length - 4);
        }
      } else {
        ext = '.' + (candidate.format ||
          (PageMediaProbe.isNonMedia(candidate) ? 'jpg' : 'mp4'));
      }
      let fileName: string = base + ext;
      let suffix: number = 2;
      while (used.has(fileName)) {
        fileName = `${base}_${suffix}${ext}`;
        suffix++;
      }
      used.add(fileName);
      candidate.fileName = fileName;
      candidate.referer = result.pageUrl;
      candidate.headersJson = '';
      const cookies: string = PageMediaProbe.readCookies(candidate.url);
      candidate.cookies = sameSiteUrl(result.pageUrl, candidate.url) ?
        PageMediaProbe.mergeCookies(pageCookies, cookies) : cookies;
    }
  }

  private static async probeBatch(items: PageMediaCandidate[], single: boolean = false): Promise<void> {
    const state: ProbeState = new ProbeState();
    const tasks: Promise<void>[] = [];
    const seen: Set<string> = new Set<string>();
    let timerId: number = -1;
    const timeout: Promise<void> = new Promise<void>((resolve: () => void): void => {
      timerId = setTimeout((): void => {
        state.settled = true;
        resolve();
      }, PROBE_TIMEOUT);
    });
    try {
      for (let i: number = 0; i < items.length && tasks.length < PROBE_LIMIT; i++) {
        const item: PageMediaCandidate = items[i];
        if (seen.has(item.url)) {
          continue;
        }
        seen.add(item.url);
        tasks.push(PageMediaProbe.probeOne(item, state, single));
      }
      await Promise.race([Promise.all(tasks).then((): void => {
      }), timeout]);
    } finally {
      state.settled = true;
      clearTimeout(timerId);
    }
  }

  private static async probeCandidates(candidates: PageMediaCandidate[]): Promise<void> {
    const selected: PageMediaCandidate[] = [];
    const seen: Set<string> = new Set<string>();
    for (let pass: number = 0; pass < 2; pass++) {
      if (selected.length >= PROBE_LIMIT) {
        break;
      }
      for (let i: number = 0; i < candidates.length; i++) {
        if (selected.length >= PROBE_LIMIT) {
          break;
        }
        const item: PageMediaCandidate = candidates[i];
        if (PageMediaProbe.kindOf(item) === 'image') {
          continue;
        }
        const manifest: boolean = item.isHls || item.isDash;
        if (pass === 0 && manifest) {
          continue;
        }
        if (pass === 1 && !manifest) {
          continue;
        }
        // 单档直链即使已有大小也要探分辨率，不跳过；多候选已有大小则跳过省流量
        if (!manifest && item.estimatedBytes > 0 &&
          (candidates.length > 1 || item.isAudio || item.height > 0)) {
          continue;
        }
        if (item.url.length === 0 || seen.has(item.url)) {
          continue;
        }
        seen.add(item.url);
        selected.push(item);
      }
    }
    if (selected.length === 0) {
      return;
    }
    await PageMediaProbe.probeSelectedCandidates(selected, candidates.length === 1);
  }

  private static async probeHlsResource(candidate: PageMediaCandidate, url: string, byteRange: string,
    method: string, keyUrl: string, iv: string, mediaSequence: string,
    headers: Record<string, string>): Promise<boolean> {
    if (url.length === 0) {
      return false;
    }
    try {
      const bytes: Uint8Array = await PageMediaProbe.fetchHlsProbeBytes(url, byteRange, headers);
      const plain: Uint8Array =
        await PageMediaProbe.decryptHlsProbeBytes(bytes, method, keyUrl, iv, mediaSequence, headers);
      const dimensions: PageMediaDimensions = PageMediaDimensionParser.parse(plain);
      if (Number.isFinite(dimensions.width) && dimensions.width > 0 &&
        Number.isFinite(dimensions.height) && dimensions.height > 0) {
        candidate.width = dimensions.width;
        candidate.height = dimensions.height;
        return true;
      }
    } catch (e) {
      logWarn(`[${TAG}] HLS 尺寸探测分片失败 host=${hostnameOf(url)} ` +
        `err=${e instanceof Error ? e.message : 'unknown'}`);
      return false;
    }
    logWarn(`[${TAG}] HLS 尺寸探测分片无尺寸 host=${hostnameOf(url)}`);
    return false;
  }

  private static async probeMediaPlaylistDimensions(candidate: PageMediaCandidate, playlistText: string,
    headers: Record<string, string>): Promise<string> {
    try {
      let mediaSequence: string = '0';
      let method: string = 'NONE';
      let keyUrl: string = '';
      let iv: string = '';
      let initUrl: string = '';
      let initByteRange: string = '';
      let initMethod: string = 'NONE';
      let initKeyUrl: string = '';
      let initIv: string = '';
      let segmentUrl: string = '';
      let segmentByteRange: string = '';
      const lines: string[] = playlistText.split(/\r?\n/);
      for (let i: number = 0; i < lines.length; i++) {
        const line: string = lines[i].trim();
        if (line.length === 0) {
          continue;
        }
        if (line.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
          mediaSequence = line.substring('#EXT-X-MEDIA-SEQUENCE:'.length).trim();
        } else if (line.startsWith('#EXT-X-KEY:')) {
          method = PageMediaProbe.hlsAttribute(line, 'METHOD').toUpperCase();
          const uri: string = PageMediaProbe.hlsAttribute(line, 'URI');
          keyUrl = '';
          iv = '';
          if (method === 'AES-128' || method === 'AES-256') {
            if (uri.length > 0) {
              keyUrl = resolveUrl(candidate.url, uri);
            }
            iv = PageMediaProbe.hlsAttribute(line, 'IV');
          }
        } else if (line.startsWith('#EXT-X-MAP:')) {
          const uri: string = PageMediaProbe.hlsAttribute(line, 'URI');
          initUrl = uri.length > 0 ? resolveUrl(candidate.url, uri) : '';
          initByteRange = PageMediaProbe.hlsAttribute(line, 'BYTERANGE');
          initMethod = method;
          initKeyUrl = keyUrl;
          initIv = iv;
        } else if (line.startsWith('#EXT-X-BYTERANGE:')) {
          segmentByteRange = line.substring('#EXT-X-BYTERANGE:'.length).trim();
        } else if (line.startsWith('#')) {
          continue;
        } else {
          segmentUrl = resolveUrl(candidate.url, line);
          break;
        }
      }
      if (initUrl.length > 0 &&
        await PageMediaProbe.probeHlsResource(candidate, initUrl, initByteRange, initMethod, initKeyUrl, initIv,
          mediaSequence, headers)) {
        return 'init';
      }
      if (segmentUrl.length > 0 &&
        await PageMediaProbe.probeHlsResource(candidate, segmentUrl, segmentByteRange, method, keyUrl, iv,
          mediaSequence, headers)) {
        return 'segment';
      }
    } catch (e) {
      return 'none';
    }
    return 'none';
  }

  /**
   * 单档直链下载前探测（HomeTab 直链确认/页面单候选共用）：大小走
   * HttpClient.probe（HEAD Content-Length，403/不支持时 Range bytes=0-0
   * 读 Content-Range 总长，不走抓取熔断）；分辨率在高度未知时 Range 拉
   * 头部 256KB 解析 MP4 tkhd/avcC/hvcC（moov 在尾部时再拉尾部 256KB），
   * 复用 PageMediaDimensionParser。探不到保持 0，由弹窗兜底文案说明。
   */
  static async probeDirectCandidate(candidate: PageMediaCandidate,
    forGrab: boolean = false): Promise<void> {
    const headers: Record<string, string> = HttpClient.downloadHeaders(
      candidate.referer, candidate.cookies, candidate.headersJson, candidate.url);
    if (candidate.estimatedBytes <= 0) {
      try {
        const info = await HttpClient.probe(candidate.url, headers, forGrab);
        if (info.contentType.length > 0) {
          candidate.contentType = info.contentType;
        }
        const isHtml: boolean =
          info.contentType.split(';')[0].trim().toLowerCase() === 'text/html';
        if (!isHtml && info.totalSize > 0) {
          candidate.estimatedBytes = info.totalSize;
        }
      } catch (e) {
        // 大小探不到不挡分辨率探测
      }
    }
    const pathOnly: string = candidate.url.split('#')[0].split('?')[0].toLowerCase();
    const looksVideo: boolean = candidate.contentType.toLowerCase().startsWith('video/') ||
      /\.(?:mp4|mov|m4v|webm|mkv|flv|ts)$/.test(pathOnly) ||
      ['mp4', 'mov', 'm4v', 'webm', 'mkv', 'flv'].includes(candidate.format.toLowerCase());
    if (!candidate.isAudio && !candidate.isHls && !candidate.isDash &&
      candidate.height <= 0 && looksVideo) {
      await PageMediaProbe.probeDirectDimensions(candidate, headers);
    }
  }

  /** Range 头/尾字节解析直链视频分辨率（服务器不支持 Range 时静默放弃） */
  private static async probeDirectDimensions(candidate: PageMediaCandidate,
    headers: Record<string, string>): Promise<void> {
    const limit: number = 262144;
    const total: number = candidate.estimatedBytes;
    const starts: number[] = [0];
    if (total > limit) {
      starts.push(total - limit);
    }
    for (const start of starts) {
      const end: number = total > 0 ? Math.min(total - 1, start + limit - 1) : start + limit - 1;
      if (end < start) {
        continue;
      }
      try {
        const buffer: ArrayBuffer =
          await HttpClient.fetchRange(candidate.url, start, end, headers);
        const dimensions: PageMediaDimensions =
          PageMediaDimensionParser.parse(new Uint8Array(buffer));
        if (dimensions.width > 0 && dimensions.height > 0) {
          candidate.width = dimensions.width;
          candidate.height = dimensions.height;
          return;
        }
      } catch (e) {
        // 403/不支持 Range/短读：换尾部再试，都失败则保持未知
      }
    }
  }

  private static async probeOne(candidate: PageMediaCandidate, state: ProbeState,
    single: boolean = false): Promise<void> {
    if ((candidate.isHls || candidate.isDash) && candidate.estimatedBytes > 0) {
      return;
    }
    // 单档直链：不走抓取熔断（forGrab）且补探分辨率，下载前确认必须标大小
    if (single && !candidate.isHls && !candidate.isDash) {
      try {
        await PageMediaProbe.probeDirectCandidate(candidate);
      } catch (e) {
        // 探不到由弹窗兜底文案说明，不挡确认
      }
      return;
    }
    try {
      const headers: Record<string, string> =
        HttpClient.downloadHeaders(candidate.referer, candidate.cookies, '', candidate.url);
      const info = await HttpClient.probe(candidate.url, headers, true);
      if (state.settled) {
        return;
      }
      if (info.contentType.length > 0) {
        candidate.contentType = info.contentType;
      }
      const contentType: string =
        info.contentType.split(';')[0].trim().toLowerCase();
      const isHtml: boolean = contentType === 'text/html';
      const manifest: boolean = candidate.isHls || candidate.isDash;
      // r787：清单候选探测拿到的是清单文件本身大小（几 KB），不得
      // 当媒体大小标「约几 KB」；仅当响应确为直链媒体类型（清单
      // 地址实际返回音视频/图片文件）才接受其 Content-Length。
      const manifestType: boolean = contentType.indexOf('mpegurl') >= 0 ||
        contentType === 'application/dash+xml';
      const directMediaType: boolean = !manifestType &&
        (contentType.startsWith('video/') ||
        contentType.startsWith('audio/') || contentType.startsWith('image/'));
      if (!isHtml && !manifestType && (!manifest || directMediaType) &&
        info.totalSize > 0) {
        candidate.estimatedBytes = info.totalSize;
      }
    } catch (e) {
    }
  }

  private static async probeSelectedCandidates(items: PageMediaCandidate[], single: boolean = false): Promise<void> {
    // 速度治理：不再串全局 probeChain（上一批慢探测堵住下一批）；
    // r785 P2：多候选软等 0.9 秒先出弹窗、慢条大小弹窗后台回填；
    // 单档保留 2.5 秒（大小/高度未知会触发可疑兜底嗅探，不能太早放行）。
    const task: Promise<void> = PageMediaProbe.probeBatch(items, single);
    let timerId: number = -1;
    const timeout: Promise<void> = new Promise<void>((resolve: () => void): void => {
      timerId = setTimeout((): void => {
        resolve();
      }, single ? 2500 : 900);
    });
    try {
      await Promise.race([task, timeout]);
    } finally {
      clearTimeout(timerId);
    }
  }

  private static sessionUserAgent(url: string): string {
    try {
      const settings: SettingsStore = SettingsStore.getInstance();
      const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(url);
      if (site !== null && site.userAgent.length > 0) {
        return site.userAgent;
      }
      let desktop: boolean = settings.desktopModeDefault;
      if (site !== null && site.desktopMode !== null) {
        desktop = site.desktopMode;
      }
      const ua: string = settings.getBrowserUserAgentFor(desktop, url);
      return ua.length > 0 ? ua : DEFAULT_USER_AGENT;
    } catch (e) {
      return DEFAULT_USER_AGENT;
    }
  }

  private static readCookies(url: string): string {
    try {
      return webview.WebCookieManager.fetchCookieSync(url) || '';
    } catch (e) {
      return '';
    }
  }

  private static async readPage(url: string, ua: string,
    headers: Record<string, string>): Promise<string> {
    const key: string = `${url}\n${ua}\n${JSON.stringify(headers)}`;
    const existing: Promise<string> | undefined = PageMediaProbe.readPageInFlight.get(key);
    if (existing !== undefined) {
      return existing;
    }
    const task: Promise<string> = PageMediaProbe.readPageInner(url, ua, headers);
    PageMediaProbe.readPageInFlight.set(key, task);
    const cleanup = (): void => {
      if (PageMediaProbe.readPageInFlight.get(key) === task) {
        PageMediaProbe.readPageInFlight.delete(key);
      }
    };
    task.then((): void => {
      cleanup();
    }, (): void => {
      cleanup();
    });
    return task;
  }

  private static async readPageInner(url: string, ua: string,
    headers: Record<string, string>): Promise<string> {
    const readOnce = async (): Promise<string> => {
      let timerId: number = -1;
      const timeout: Promise<string> = new Promise<string>(
        (_resolve: (value: string) => void, reject: (err: Error) => void) => {
          timerId = setTimeout((): void => {
            reject(new Error('读取页面超时'));
          }, PAGE_TIMEOUT);
        });
      try {
        const text: string = await Promise.race(
          [ShareParser.fetchText(url, ua, headers), timeout]);
        clearTimeout(timerId);
        return text;
      } finally {
        clearTimeout(timerId);
      }
    };
    try {
      return await readOnce();
    } catch (e) {
      const message: string = ((e as Error).message ?? '').toLowerCase();
      if (!message.includes('internal error')) {
        throw e as Error;
      }
      logWarn(`[${TAG}] 页面读取失败，自动重试一次 host=${hostnameOf(url)}`);
      await new Promise<void>((resolve: () => void) => {
        setTimeout((): void => {
          resolve();
        }, 600);
      });
      return await readOnce();
    }
  }

  private static async readPageViaUtls(url: string, ua: string, cookie: string,
    referer?: string): Promise<string> {
    const tmpPath: string = TempDirs.probeTempPath('page-probe');
    if (tmpPath.length === 0) {
      throw new Error('uTLS page probe temp path unavailable');
    }
    try {
      const bridge: typeof import('./UtlsProbeBridge') =
        await import('./UtlsProbeBridge');
      const result: string = await bridge.utlsFetchToFileText(url,
        referer !== undefined && referer.length > 0 ? referer : url, cookie, ua, tmpPath);
      let status: number = 0;
      let error: string = '';
      const lines: string[] = result.split(/\r?\n/);
      for (let i: number = 0; i < lines.length; i++) {
        const line: string = lines[i].trim();
        if (line.startsWith('STATUS:')) {
          status = parseInt(line.substring('STATUS:'.length).trim(), 10);
        } else if (line.startsWith('ERROR:')) {
          error = line.substring('ERROR:'.length).trim();
        }
      }
      if (error.length > 0 || !(status >= 200 && status < 300)) {
        logWarn(`[PageMediaProbe] r685 utls page host=${hostnameOf(url)} status=${status} bytes=0`);
        throw new Error(`uTLS page probe HTTP ${status} ${error}`);
      }
      const size: number = fs.statSync(tmpPath).size;
      const capped: number = Math.min(size, HTML_LIMIT);
      if (capped <= 0) {
        throw new Error('uTLS page probe empty file');
      }
      const buffer: ArrayBuffer = new ArrayBuffer(capped);
      const file: fs.File = fs.openSync(tmpPath, fs.OpenMode.READ_ONLY);
      let read: number = 0;
      try {
        read = fs.readSync(file.fd, buffer, { offset: 0, length: capped });
      } finally {
        fs.closeSync(file);
      }
      if (read <= 0) {
        throw new Error('uTLS page probe empty read');
      }
      const text: string = new util.TextDecoder()
        .decodeToString(new Uint8Array(buffer, 0, read));
      if (text.trim().length === 0) {
        throw new Error('uTLS page probe empty body');
      }
      logInfo(`[PageMediaProbe] r685 utls page host=${hostnameOf(url)} status=${status} bytes=${read}`);
      try {
        fs.unlinkSync(tmpPath);
      } catch (e) {
        // 删不掉由 finally 再试一次
      }
      return text;
    } finally {
      try {
        fs.unlinkSync(tmpPath);
      } catch (e) {
        // 临时文件可能已删或从未生成
      }
    }
  }

  private static scanDefinitions(html: string, ctx: ScanContext): void {
    const re: RegExp = /\bmediaDefinitions\b(?:\\?["'])?\s*[:=]\s*(?=\[)/g;
    const isMain: boolean = ctx.youPornVideoId.length > 0;
    if (isMain) {
      const playerVars: RegExpExecArray | null = /\bplayervars\b/i.exec(html);
      if (playerVars !== null) {
        re.lastIndex = playerVars.index + playerVars[0].length;
      }
    }
    const limit: number = isMain ? 1 : DEFINITION_LIMIT;
    for (let i: number = 0; i < limit; i++) {
      const m: RegExpExecArray | null = re.exec(html);
      if (m === null) {
        break;
      }
      const end: number = PageMediaProbe.balancedEnd(html, re.lastIndex, '[', ']', ARRAY_LIMIT);
      if (end < 0) {
        continue;
      }
      const inner: string = html.substring(re.lastIndex + 1, end);
      if (isMain) {
        ctx.scanningMainDefinitions = true;
        try {
          PageMediaProbe.scanObjects(inner, ctx);
        } finally {
          ctx.scanningMainDefinitions = false;
        }
      } else {
        PageMediaProbe.scanObjects(inner, ctx);
      }
      re.lastIndex = end + 1;
    }
  }

  private static scanEmbeddedMedia(html: string, ctx: ScanContext): void {
    const seen: Set<string> = new Set();
    const collect = (raw: string): void => {
      const value: string = raw.trim();
      if (value.length === 0 || !PageMediaProbe.isEmbeddedMediaUrl(value)) {
        return;
      }
      const url: string = PageMediaProbe.absoluteUrl(ctx.pageUrl, value);
      if (url.length === 0 || seen.has(url) || PageMediaProbe.isPageSelf(ctx.pageUrl, url)) {
        return;
      }
      seen.add(url);
      ctx.textMatches++;
      PageMediaProbe.addEmbeddedCandidate(ctx, url);
    };
    const keyRe: RegExp =
      /["'](?:url|view_url|play_url|video_url)["']\s*:\s*["']([^"'<>\\\s]+)["']/gi;
    let count: number = 0;
    let m: RegExpExecArray | null = keyRe.exec(html);
    while (m !== null && count < SCAN_LIMIT) {
      collect(m[1]);
      count++;
      m = keyRe.exec(html);
    }
    const proxyRe: RegExp =
      /(?:^|[\s"'`=(:,[\]<>])((?:(?:https?:)?\/\/[^/\s"'<>\\`]+)?\/media\/m3u8\?[^\s"'<>\\`]+)/gi;
    count = 0;
    m = proxyRe.exec(html);
    while (m !== null && count < SCAN_LIMIT) {
      collect(m[1]);
      count++;
      m = proxyRe.exec(html);
    }
  }

  private static async scanEpornerXhr(html: string, ctx: ScanContext, ua: string,
    cookie: string): Promise<void> {
    const host: string = hostnameOf(ctx.pageUrl).toLowerCase();
    if (host !== 'eporner.com' && !host.endsWith('.eporner.com')) {
      return;
    }
    try {
      const vidMatch: RegExpExecArray | null =
        /EP\.video\.player\.vid\s*=\s*['"]([a-zA-Z0-9_-]+)['"]/.exec(html);
      const hashMatch: RegExpExecArray | null =
        /EP\.video\.player\.hash\s*=\s*['"]([0-9a-fA-F]{32})['"]/.exec(html);
      if (vidMatch === null || hashMatch === null) {
        return;
      }
      const vid: string = vidMatch[1];
      const hash: string = hashMatch[1];
      let converted: string = '';
      for (let i: number = 0; i < 32; i += 8) {
        converted += parseInt(hash.substring(i, i + 8), 16).toString(36);
      }
      const xhrUrl: string = `https://www.eporner.com/xhr/video/${vid}?hash=${converted}` +
        '&device=generic&domain=www.eporner.com' +
        '&fallback=false&embed=false&supportedFormats=hls,dash,mp4';
      const headers: Record<string, string> = {
        'Referer': ctx.pageUrl,
        'Cookie': cookie,
        'X-Requested-With': 'XMLHttpRequest',
        'Accept': 'application/json'
      };
      const text: string = await PageMediaProbe.readPage(xhrUrl, ua, headers);
      if (!/"available"\s*:\s*true\b/.test(text)) {
        logWarn(`[${TAG}] eporner xhr available!=true`);
        return;
      }
      const srcRe: RegExp = /"src"\s*:\s*"([^"]+)"/g;
      const seen: Set<string> = new Set();
      let m: RegExpExecArray | null = srcRe.exec(text);
      while (m !== null) {
        const url: string = PageMediaProbe.unescapeUrl(m[1]);
        if (/^https?:\/\//i.test(url) && !seen.has(url)) {
          PageMediaProbe.addUrl(ctx, url);
          seen.add(url);
        }
        m = srcRe.exec(text);
      }
      if (seen.size > 0) {
        for (let i: number = ctx.items.length - 1; i >= 0; i--) {
          const item: PageMediaCandidate = ctx.items[i];
          if (item.url.split(/[?#]/)[0].includes('/dload/')) {
            ctx.byUrl.delete(item.url);
            ctx.items.splice(i, 1);
          }
        }
        logInfo(`[${TAG}] eporner xhr 提取真链 ${seen.size} 个，已移除 dload 登录墙候选`);
      }
    } catch (e) {
      logWarn(`[${TAG}] eporner xhr 失败: ${(e as Error).message}`);
    }
  }

  private static scanMeta(html: string, ctx: ScanContext): void {
    const re: RegExp = /<meta\b(?:[^>"']|"[^"]*"|'[^']*')*>/gi;
    for (let count: number = 0; count < SCAN_LIMIT; count++) {
      const m: RegExpExecArray | null = re.exec(html);
      if (m === null) {
        break;
      }
      const tag: string = m[0];
      const property: string = PageMediaProbe.attribute(tag, 'property').toLowerCase();
      const name: string = PageMediaProbe.attribute(tag, 'name').toLowerCase();
      const content: string = PageMediaProbe.attribute(tag, 'content');
      if (content.length === 0) {
        continue;
      }
      if ((property === 'og:title' || name === 'og:title') && ctx.ogTitle.length === 0) {
        ctx.ogTitle = content;
      }
      const key: string = (property.length > 0 ? property : name).trim().toLowerCase();
      if (key === 'og:video:width' || key === 'video:width' ||
        key === 'twitter:player:width') {
        const value: string = content.trim();
        if (/^\d+$/.test(value)) {
          const width: number = Number(value);
          if (width >= 256 && width <= 7680 && ctx.pageWidth === 0) {
            ctx.pageWidth = width;
          }
        }
      } else if (key === 'og:video:height' || key === 'video:height' ||
        key === 'twitter:player:height') {
        const value: string = content.trim();
        if (/^\d+$/.test(value)) {
          const height: number = Number(value);
          if (height >= 144 && height <= 4320 && ctx.pageHeight === 0) {
            ctx.pageHeight = height;
          }
        }
      }
      if (key === 'og:image:width' || key === 'twitter:image:width') {
        const v: number = PageMediaProbe.positiveInt(content.trim());
        if (v > 0 && ctx.ogImageWidth === 0) {
          ctx.ogImageWidth = v;
        }
      } else if (key === 'og:image:height' || key === 'twitter:image:height') {
        const v: number = PageMediaProbe.positiveInt(content.trim());
        if (v > 0 && ctx.ogImageHeight === 0) {
          ctx.ogImageHeight = v;
        }
      }
      if (key === 'og:image' || key === 'og:image:url' ||
        key === 'og:image:secure_url' || key === 'twitter:image' ||
        key === 'twitter:image:src') {
        const imgUrl: string = PageMediaProbe.absoluteUrl(ctx.pageUrl, content);
        if (imgUrl.length > 0 && !PageMediaProbe.isPageSelf(ctx.pageUrl, imgUrl) &&
          !PageMediaProbe.isJunkImageUrl(imgUrl)) {
          const img: PageMediaCandidate = new PageMediaCandidate();
          img.url = imgUrl;
          img.kind = 'image';
          img.format = PageMediaProbe.extension(imgUrl);
          img.referer = ctx.pageUrl;
          ctx.metadata++;
          PageMediaProbe.addCandidate(ctx, img);
        }
      }
      if (VIDEO_META.includes(property) || VIDEO_META.includes(name)) {
        const url: string = PageMediaProbe.absoluteUrl(ctx.pageUrl, content);
        if (url.length > 0 && !PageMediaProbe.isPageSelf(ctx.pageUrl, url)) {
          ctx.metadata++;
          if (PageMediaProbe.isHlsProxyUrl(url)) {
            PageMediaProbe.addEmbeddedCandidate(ctx, url);
          } else {
            PageMediaProbe.addUrl(ctx, url);
          }
        }
      }
    }
  }

  /** 正文大图 + 压缩包/安装包链接（限量去重；图片不逐图 HEAD） */
  private static scanPageAssets(html: string, ctx: ScanContext): void {
    const imgRe: RegExp = /<img\b(?:[^>"']|"[^"]*"|'[^']*')*>/gi;
    const hits: PageAssetImgHit[] = [];
    for (let count: number = 0; count < SCAN_LIMIT; count++) {
      const m: RegExpExecArray | null = imgRe.exec(html);
      if (m === null) {
        break;
      }
      const tag: string = m[0];
      let raw: string = PageMediaProbe.attribute(tag, 'src');
      const srcset: string = PageMediaProbe.attribute(tag, 'srcset');
      if (srcset.length > 0) {
        let bestW: number = -1;
        const parts: string[] = srcset.split(',');
        for (let i: number = 0; i < parts.length; i++) {
          const seg: string[] = parts[i].trim().split(/\s+/);
          if (seg.length === 0 || seg[0].length === 0) {
            continue;
          }
          let w: number = 0;
          if (seg.length > 1) {
            const wm: RegExpExecArray | null = /^(\d+)w$/.exec(seg[1]);
            if (wm !== null) {
              w = Number(wm[1]);
            }
          }
          if (w >= bestW) {
            bestW = w;
            raw = seg[0];
          }
        }
      }
      if (raw.length === 0) {
        raw = PageMediaProbe.attribute(tag, 'data-src') ||
          PageMediaProbe.attribute(tag, 'data-original');
      }
      if (raw.length === 0 || /^(?:data:|blob:|javascript:)/i.test(raw)) {
        continue;
      }
      const url: string = PageMediaProbe.absoluteUrl(ctx.pageUrl, raw);
      if (url.length === 0) {
        continue;
      }
      const ext: string = PageMediaProbe.extension(url);
      if (ext.length > 0 && !IMAGE_EXTENSIONS.includes(ext)) {
        continue;
      }
      if (PageMediaProbe.isJunkImageUrl(url)) {
        continue;
      }
      const w: number = PageMediaProbe.positiveInt(PageMediaProbe.attribute(tag, 'width'));
      const h: number = PageMediaProbe.positiveInt(PageMediaProbe.attribute(tag, 'height'));
      if (w > 0 && h > 0 && Math.max(w, h) < 200) {
        continue;
      }
      // 无扩展名 img 多为追踪像素/接口图：无大尺寸属性不进图片候选
      // （og:image 走 scanMeta 不受影响）
      if (ext.length === 0 && !(w >= 200 && h >= 100)) {
        continue;
      }
      const hit: PageAssetImgHit = new PageAssetImgHit();
      hit.url = url;
      hit.w = w;
      hit.h = h;
      hit.alt = PageMediaProbe.decodeTitle(PageMediaProbe.attribute(tag, 'alt'));
      hits.push(hit);
    }
    hits.sort((a: PageAssetImgHit, b: PageAssetImgHit): number => (b.w * b.h) - (a.w * a.h));
    for (let i: number = 0; i < hits.length && ctx.assetImages < IMAGE_LIMIT; i++) {
      const img: PageMediaCandidate = new PageMediaCandidate();
      img.url = hits[i].url;
      img.kind = 'image';
      img.format = PageMediaProbe.extension(hits[i].url);
      img.width = hits[i].w;
      img.height = hits[i].h;
      img.title = hits[i].alt;
      img.referer = ctx.pageUrl;
      const before: number = ctx.items.length;
      PageMediaProbe.addCandidate(ctx, img);
      if (ctx.items.length > before) {
        ctx.assetImages++;
      }
    }
    // GitHub 资产链接内含 svg+span，内文常超 200 字；放宽并按安装包>压缩包>图片优先，
    // 防源码包/图片先占满 FILE_LIMIT 把 .hap/.apk 挤掉
    const aRe: RegExp = /<a\b(?:[^>"']|"[^"]*"|'[^']*')*>([\s\S]{0,2000}?)<\/a>/gi;
    const anchorMatches: RegExpExecArray[] = [];
    for (let count: number = 0; count < SCAN_LIMIT; count++) {
      const m: RegExpExecArray | null = aRe.exec(html);
      if (m === null) {
        break;
      }
      anchorMatches.push(m);
    }
    anchorMatches.sort((a: RegExpExecArray, b: RegExpExecArray): number => {
      const prio = (match: RegExpExecArray): number => {
        const tagEnd: number = match[0].indexOf('>');
        const tag: string = tagEnd > 0 ? match[0].substring(0, tagEnd + 1) : match[0];
        const href: string = PageMediaProbe.attribute(tag, 'href');
        const ext: string = PageMediaProbe.extension(
          PageMediaProbe.absoluteUrl(ctx.pageUrl, href));
        // GitHub 发布资产（/releases/download/，含 zip 包裹的 .hap）最优先，
        // 源码包（/archive/refs/tags/）垫底
        if (/\/releases\/download\//i.test(href)) {
          return 0;
        }
        if (INSTALLER_EXTENSIONS.includes(ext)) {
          return 1;
        }
        if (/\/archive\/refs\/tags\//i.test(href)) {
          return 3;
        }
        return ARCHIVE_EXTENSIONS.includes(ext) ? 2 : 4;
      };
      return prio(a) - prio(b);
    });
    for (let count: number = 0; count < anchorMatches.length; count++) {
      const m: RegExpExecArray = anchorMatches[count];
      if (ctx.assetFiles >= FILE_LIMIT && ctx.assetImages >= IMAGE_LIMIT) {
        break;
      }
      const tagEnd: number = m[0].indexOf('>');
      const tag: string = tagEnd > 0 ? m[0].substring(0, tagEnd + 1) : m[0];
      const href: string = PageMediaProbe.attribute(tag, 'href');
      if (href.length === 0 || /^(?:javascript:|data:|blob:|mailto:|#)/i.test(href)) {
        continue;
      }
      const url: string = PageMediaProbe.absoluteUrl(ctx.pageUrl, href);
      if (url.length === 0) {
        continue;
      }
      const ext: string = PageMediaProbe.extension(url);
      const isArchive: boolean = ARCHIVE_EXTENSIONS.includes(ext);
      const isInstaller: boolean = INSTALLER_EXTENSIONS.includes(ext);
      const isImage: boolean = IMAGE_EXTENSIONS.includes(ext);
      const isReleaseAsset: boolean = /\/releases\/download\//i.test(url);
      if (!isArchive && !isInstaller && !isImage && !isReleaseAsset) {
        continue;
      }
      if (isImage && (ctx.assetImages >= IMAGE_LIMIT ||
        PageMediaProbe.isJunkImageUrl(url))) {
        continue;
      }
      const item: PageMediaCandidate = new PageMediaCandidate();
      item.url = url;
      // 发布资产 zip/rar 多为安装包包裹（如 HiSH entry-default.zip 内含 .hap），
      // 按安装包呈现；直链安装包同理
      item.kind = (isInstaller || /\/releases\/download\//i.test(url)) ?
        'installer' : isArchive ? 'archive' : 'image';
      item.format = ext;
      item.title = PageMediaProbe.decodeTitle(m[1].replace(/<[^>]*>/g, ' '));
      if (item.title.length === 0 && item.kind !== 'image') {
        const seg: string[] = PageMediaProbe.pathOf(url).split('/');
        item.title = seg.length > 0 ? seg[seg.length - 1] : '';
      }
      item.referer = ctx.pageUrl;
      const before: number = ctx.items.length;
      PageMediaProbe.addCandidate(ctx, item);
      if (ctx.items.length > before) {
        if (isImage) {
          ctx.assetImages++;
        } else {
          ctx.assetFiles++;
        }
      }
    }
    // og:image 尺寸回填
    for (let i: number = 0; i < ctx.items.length; i++) {
      const item: PageMediaCandidate = ctx.items[i];
      if (PageMediaProbe.kindOf(item) === 'image' && item.width === 0 &&
        ctx.ogImageWidth > 0) {
        item.width = ctx.ogImageWidth;
        item.height = ctx.ogImageHeight;
        break;
      }
    }
  }

  /**
   * GitHub Releases 资产是延迟片段（include-fragment expanded_assets），
   * 静态 HTML/DOM 里没有 .hap 链接，只有源码 zip/gz。主动拉片段再扫资产。
   */
  private static async scanDeferredAssetFragments(html: string, ctx: ScanContext,
    ua: string, headers: Record<string, string>): Promise<void> {
    const urls: string[] = [];
    const seen: Set<string> = new Set<string>();
    const tagRe: RegExp = /<include-fragment\b(?:[^>"']|"[^"]*"|'[^']*')*>/gi;
    let m: RegExpExecArray | null = tagRe.exec(html);
    while (m !== null && urls.length < 3) {
      const src: string = PageMediaProbe.attribute(m[0], 'src') ||
        PageMediaProbe.attribute(m[0], 'data-src');
      if (src.length > 0 && /expanded_assets|\/releases\/[^"']*\/assets/i.test(src)) {
        const url: string = PageMediaProbe.absoluteUrl(ctx.pageUrl, src);
        if (url.length > 0 && !seen.has(url)) {
          seen.add(url);
          urls.push(url);
        }
      }
      m = tagRe.exec(html);
    }
    if (urls.length === 0) {
      const bareRe: RegExp = /[^\s"'<>]*expanded_assets\/[^\s"'<>]+/gi;
      let b: RegExpExecArray | null = bareRe.exec(html);
      while (b !== null && urls.length < 3) {
        const url: string = PageMediaProbe.absoluteUrl(ctx.pageUrl, b[0]);
        if (url.length > 0 && !seen.has(url)) {
          seen.add(url);
          urls.push(url);
        }
        b = bareRe.exec(html);
      }
    }
    for (let i: number = 0; i < urls.length; i++) {
      try {
        const fragment: string = await PageMediaProbe.readPage(urls[i], ua, headers);
        const before: number = ctx.items.length;
        PageMediaProbe.scanPageAssets(fragment.substring(0, HTML_LIMIT), ctx);
        logInfo(`[${TAG}] 延迟资产片段扫描 added=${ctx.items.length - before} host=${hostnameOf(urls[i])}`);
      } catch (e) {
        logWarn(`[${TAG}] 延迟资产片段拉取失败 host=${hostnameOf(urls[i])} ` +
          `err=${e instanceof Error ? e.message : 'unknown'}`);
      }
    }
  }

  private static scanObjects(text: string, ctx: ScanContext): void {
    let quote: string = '';
    let escaped: boolean = false;
    let depth: number = 0;
    for (let i: number = 0; i < text.length; i++) {
      const ch: string = text.charAt(i);
      if (quote.length > 0) {
        if (escaped) {
          escaped = false;
        } else if (ch === '\\') {
          escaped = true;
        } else if (ch === quote) {
          quote = '';
        }
      } else if (ch === '"' || ch === '\'' || ch === '`') {
        quote = ch;
      } else if (ch === '[') {
        depth++;
      } else if (ch === ']') {
        depth--;
      } else if (ch === '{' && depth === 0) {
        const end: number = PageMediaProbe.balancedEnd(text, i, '{', '}', ARRAY_LIMIT);
        if (end < 0) {
          i += ARRAY_LIMIT;
        } else {
          PageMediaProbe.parseDefinition(text.substring(i, end + 1), ctx);
          i = end;
        }
      }
    }
  }

  /**
   * xhamster：window.initials 的 xplayerSettings.sources 不是明文直链，
   * 而是播放器混淆 token（自定义字母表 base64 + 种子 XOR 字节流，
   * 参数来自站点播放器脚本，可能随站点更新失效，失效时静默跳过）。
   * 实测（2026-12-19）：standard.h264 各档解码后均为
   * .../media=hls4/multi=.../<档位>.h264.mp4.m3u8，即高清只给 HLS；
   * 去掉 .m3u8 仍返回播放列表，改 media=mp4/去 multi 段均 403；
   * /movies/<id>/download/<档位> 各档 403（Premium）。故不假造
   * 1080 MP4：只补 HLS master（页面无明文候选时）与真 MP4（若站点
   * 将来在 standard 里给明文档位 mp4，自动补齐各档）。
   */
  private static scanXhamsterSources(html: string, ctx: ScanContext): void {
    const host: string = hostnameOf(ctx.pageUrl).toLowerCase();
    if (!/(^|\.)(xhamster\d*|xhday|xhvid)\.(com|one|desi|pro)$/.test(host) &&
      !host.includes('xhamster')) {
      return;
    }
    let hasHls: boolean = false;
    for (let i: number = 0; i < ctx.items.length; i++) {
      const path: string = PageMediaProbe.pathOf(ctx.items[i].url).toLowerCase();
      if (ctx.items[i].isHls || path.endsWith('.m3u8')) {
        hasHls = true;
        break;
      }
    }
    let masterUrl: string = '';
    const itemRe: RegExp =
      /\{"url":"([A-Za-z0-9_-]{40,})","fallback":"[A-Za-z0-9_-]*","quality":"([a-z0-9]+)"/g;
    let m: RegExpExecArray | null = itemRe.exec(html);
    let guard: number = 0;
    while (m !== null && guard < 24) {
      guard++;
      const quality: string = m[2];
      const url: string = PageMediaProbe.decipherXhamsterUrl(m[1]);
      m = itemRe.exec(html);
      if (!/^https?:\/\//i.test(url)) {
        continue;
      }
      ctx.xhamsterDeciphered++;
      const path: string = PageMediaProbe.pathOf(url).toLowerCase();
      if (path.endsWith('.mp4')) {
        const candidate: PageMediaCandidate = new PageMediaCandidate();
        candidate.url = url;
        candidate.format = 'mp4';
        candidate.mainVideo = true;
        candidate.height = PageMediaProbe.positiveInt(quality);
        candidate.referer = ctx.pageUrl;
        PageMediaProbe.addCandidate(ctx, candidate);
        ctx.xhamsterMp4++;
      } else if (path.endsWith('.m3u8') && quality === 'auto' && masterUrl.length === 0) {
        masterUrl = url;
      }
    }
    if (masterUrl.length === 0) {
      const hlsIndex: number = html.indexOf('"hls":{');
      if (hlsIndex >= 0) {
        const segment: string = html.substring(hlsIndex, hlsIndex + 4000);
        const urlRe: RegExp = /"url":"([A-Za-z0-9_-]{40,})"/g;
        let hm: RegExpExecArray | null = urlRe.exec(segment);
        let hGuard: number = 0;
        while (hm !== null && hGuard < 4 && masterUrl.length === 0) {
          hGuard++;
          const url: string = PageMediaProbe.decipherXhamsterUrl(hm[1]);
          hm = urlRe.exec(segment);
          if (/^https?:\/\//i.test(url) &&
            PageMediaProbe.pathOf(url).toLowerCase().endsWith('.m3u8')) {
            ctx.xhamsterDeciphered++;
            masterUrl = url;
          }
        }
      }
    }
    if (masterUrl.length > 0 && !hasHls) {
      const candidate: PageMediaCandidate = new PageMediaCandidate();
      candidate.url = masterUrl;
      candidate.format = 'hls';
      candidate.isHls = true;
      candidate.mainVideo = true;
      candidate.referer = ctx.pageUrl;
      PageMediaProbe.addCandidate(ctx, candidate);
    }
    if (ctx.xhamsterDeciphered > 0) {
      logInfo(`[${TAG}] xhamster sources 解码 ${ctx.xhamsterDeciphered} 条，` +
        `真 MP4 ${ctx.xhamsterMp4} 条（高清仅 HLS，MP4 下载需 Premium）`);
    }
  }

  private static decipherXhamsterUrl(token: string): string {
    const table: string =
      'mK5kEwoGMevnTQcqLdYz-jt394J6xy_10hSIPAROBW8lCUrZiHVDp2gNufsbX7aF';
    const key: number = 1237489019;
    const order: number[] = [4, 5, 1, 0, 2, 3];
    const bytes: number[] = [];
    for (let i: number = 0; i < token.length; i += 4) {
      const group: string = token.substring(i, i + 4);
      let value: number = 0;
      for (let j: number = 0; j < 4; j++) {
        const ch: string = j < group.length ? group.charAt(j) : table.charAt(0);
        const index: number = table.indexOf(ch);
        if (index < 0) {
          return '';
        }
        value = value * 64 + index;
      }
      const take: number = group.length - 1;
      const triple: number[] = [
        Math.floor(value / 65536) % 256,
        Math.floor(value / 256) % 256,
        value % 256
      ];
      for (let j: number = 0; j < take; j++) {
        bytes.push(triple[j]);
      }
    }
    if (bytes.length <= 4) {
      return '';
    }
    const tail: number = bytes.length - 4;
    const seed: number = ((bytes[tail] | (bytes[tail + 1] << 8) |
      (bytes[tail + 2] << 16) | (bytes[tail + 3] << 24)) ^ key) >>> 0;
    const algo: number = order[(Math.imul(seed, 0xe8980ba3) >>> 16) % 6];
    let state: number = (seed + key) >>> 0;
    let out: string = '';
    for (let i: number = 0; i < tail - 1; i++) {
      let result: number = 0;
      if (algo === 0) {
        state = (state + 0x8164d35d) >>> 0;
        let e: number = Math.imul(state ^ (state >>> 15), 0x37c82373) >>> 0;
        e = Math.imul(e ^ (e >>> 13), 0x0a4955d1) >>> 0;
        result = (e ^ (e >>> 16)) >>> 0;
      } else if (algo === 1) {
        state = (Math.imul(state, 0xc2569a5d) + 0x0299b133) >>> 0;
        result = ((state ^ (state >>> 17)) >>> (((state >>> 28) + 8) % 32)) >>> 0;
      } else if (algo === 2) {
        state = (state + 0x697d0bb7) >>> 0;
        const e: number = (state ^ (state << 7)) >>> 0;
        result = Math.imul(e ^ (e >>> 11), 0xfb43a483) >>> 19;
      } else if (algo === 3) {
        state = (state + 0xe5939839) >>> 0;
        const rotated: number = ((state << 11) | (state >>> 21)) >>> 0;
        const e: number = ((rotated ^ state) + 0x2965c351) >>> 0;
        result = Math.imul(e ^ (e >>> 12), 0x0228ce65) >>> 21;
      } else if (algo === 4) {
        state = (Math.imul(state, 0xaadad1e9) + 0xec5e86a1) >>> 0;
        const shift: number = (32 - (state >>> 27)) % 32;
        const base: number = (state ^ (state >>> 13)) >>> 0;
        result = shift === 0 ? base : ((base << shift) | (base >>> (32 - shift))) >>> 0;
      } else {
        state = (state + 0xa645b893) >>> 0;
        let e: number = Math.imul(state, 0x6a077c9d) >>> 0;
        e = Math.imul(e ^ (e >>> 16), 0xd6ea4269) >>> 0;
        result = (((e ^ (e >>> 12)) >>> 0) + (state >>> 7)) >>> 8;
      }
      out += String.fromCharCode(bytes[i] ^ (result & 0xff));
    }
    return out;
  }

  private static scanText(html: string, ctx: ScanContext): void {
    const text: string = PageMediaProbe.unescapeUrl(html);
    PageMediaProbe.scanEmbeddedMedia(text, ctx);
    const urlRe: RegExp = /https?:\/\/[^\s"'<>\\`]+/gi;
    let count: number = 0;
    let m: RegExpExecArray | null = urlRe.exec(text);
    while (m !== null && count < SCAN_LIMIT) {
      const url: string = pageMediaCleanTextUrl(m[0]);
      if (url.length > 0 && pageMediaIsSupportedUrl(url)) {
        ctx.textMatches++;
        count++;
        PageMediaProbe.addUrl(ctx, url);
      }
      m = urlRe.exec(text);
    }
    const attrRe: RegExp =
      /(?:^|[\s<])(src|href|data-src)\s*=\s*(?:"([^"]*)"|'([^']*)')/gi;
    for (count = 0; count < SCAN_LIMIT; count++) {
      const attr: RegExpExecArray | null = attrRe.exec(text);
      if (attr === null) {
        break;
      }
      const value: string = pageMediaCleanTextUrl(attr[2] || attr[3] || '');
      if (value.length === 0) {
        continue;
      }
      if (/^(?:javascript:|data:|blob:|about:|mailto:|#)/i.test(value)) {
        continue;
      }
      const url: string = PageMediaProbe.absoluteUrl(ctx.pageUrl, value);
      if (url.length === 0 || !pageMediaIsSupportedUrl(url)) {
        continue;
      }
      ctx.textMatches++;
      PageMediaProbe.addUrl(ctx, url);
    }
  }

  private static sorted(items: PageMediaCandidate[]): PageMediaCandidate[] {
    const indexed: IndexedCandidate[] = [];
    for (let i: number = 0; i < items.length; i++) {
      const entry: IndexedCandidate = new IndexedCandidate();
      entry.index = i;
      entry.item = items[i];
      indexed.push(entry);
    }
    return indexed.sort((a: IndexedCandidate, b: IndexedCandidate): number => {
      return (b.item.height - a.item.height) ||
        (b.item.estimatedBytes - a.item.estimatedBytes) ||
        (b.item.bandwidth - a.item.bandwidth) ||
        (a.index - b.index);
    }).map((entry: IndexedCandidate): PageMediaCandidate => entry.item);
  }

  private static topLevelRaw(raw: string, key: string): string {
    const re: RegExp = new RegExp(
      `^(?:"${key}"|'${key}'|${key})\\s*:\\s*` +
      `(?:("(?:\\\\.|[^"\\\\])*")|('(?:\\\\.|[^'\\\\])*')` +
      `|(true|false|null|-?\\d+(?:\\.\\d+)?|[{\\[]))`, 'i');
    let depth: number = 0;
    let quote: string = '';
    let escaped: boolean = false;
    let prev: string = '';
    for (let i: number = 0; i < raw.length; i++) {
      const ch: string = raw.charAt(i);
      if (quote.length > 0) {
        if (escaped) {
          escaped = false;
        } else if (ch === '\\') {
          escaped = true;
        } else if (ch === quote) {
          quote = '';
          prev = ch;
        }
      } else {
        if (depth === 1 && (prev === '{' || prev === ',') &&
          (ch === '"' || ch === '\'' || /[A-Za-z_$]/.test(ch))) {
          const m: RegExpExecArray | null = re.exec(raw.substring(i));
          if (m !== null) {
            return (m[1] || m[2] || m[3] || '').trim();
          }
        }
        if (ch === '"' || ch === '\'' || ch === '`') {
          quote = ch;
        } else if (ch === '{' || ch === '[') {
          depth++;
          prev = ch;
        } else if (ch === '}' || ch === ']') {
          depth--;
          prev = ch;
        } else if (!/\s/.test(ch)) {
          prev = ch;
        }
      }
    }
    return '';
  }

  private static unescapeUrl(value: string): string {
    return value.replace(/\\u([0-9a-fA-F]{4})/g,
      (_match: string, hex: string): string =>
        String.fromCharCode(parseInt(hex, 16)))
      .replace(/\\\//g, '/')
      .replace(/&amp;/gi, '&');
  }

  private static youPornHasOtherId(url: string, id: string): boolean {
    const parts: string[] = PageMediaProbe.pathOf(url).split(/[\/_.-]/);
    for (let i: number = 0; i < parts.length; i++) {
      const part: string = parts[i];
      if (part.length === id.length && part !== id && /^\d+$/.test(part)) {
        return true;
      }
    }
    return false;
  }

  private static youPornIdMatches(url: string, id: string): boolean {
    return new RegExp(`(?:^|/|_)${id}(?=$|/|_|\\.)`).test(PageMediaProbe.pathOf(url));
  }

  private static youPornVideoIdOf(url: string): string {
    const host: string = hostnameOf(url).toLowerCase();
    if (host !== 'youporn.com' && !host.endsWith('.youporn.com')) {
      return '';
    }
    const m: RegExpExecArray | null =
      /^\/(?:watch|embed)\/(\d+)(?:\/|$)/i.exec(PageMediaProbe.pathOf(url));
    return m === null ? '' : m[1];
  }

}
