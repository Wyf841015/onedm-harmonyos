import { HttpClient } from '../utils/HttpClient';
import { formatSize, resolveUrl } from '../utils/UrlUtils';
import { HlsDownloader } from './HlsDownloader';
import { listDashQualities } from './MpdParser';

/** 下载前画质确认里的一档：label/subLabel 含分辨率、码率与估算大小，不得丢弃。 */
export class QualityOption {
  key: string = '';
  bandwidth: number = 0;
  width: number = 0;
  height: number = 0;
  estimatedBytes: number = 0;
  label: string = '';
  subLabel: string = '';
  groupKey: string = '';
}

export class QualityFetchResult {
  options: QualityOption[] = [];
  playlistText: string = '';
}

export class QualityProbe {
  static formatResolution(width: number, height: number): string {
    if (width > 0 && height > 0) {
      return `${width}×${height}`;
    }
    if (height > 0) {
      return `${height}p`;
    }
    return '画质档';
  }

  static formatBandwidth(bandwidth: number): string {
    if (bandwidth >= 1000000) {
      return `${(bandwidth / 1000000).toFixed(1)} Mbps`;
    }
    if (bandwidth > 0) {
      return `${Math.round(bandwidth / 1000)} kbps`;
    }
    return '码率未知';
  }

  static createOption(key: string, bandwidth: number, width: number, height: number,
    estimatedBytes: number, isBest: boolean): QualityOption {
    const option: QualityOption = new QualityOption();
    option.key = key;
    option.bandwidth = bandwidth;
    option.width = width;
    option.height = height;
    option.estimatedBytes = estimatedBytes;
    const resolution: string = QualityProbe.formatResolution(width, height);
    const bandwidthText: string = QualityProbe.formatBandwidth(bandwidth);
    option.label = `${resolution} · ${bandwidthText}`;
    if (estimatedBytes > 0) {
      option.subLabel = `约 ${formatSize(estimatedBytes)}`;
    }
    if (isBest) {
      option.subLabel = option.subLabel.length > 0 ? `${option.subLabel} · 最高画质` : '最高画质';
    }
    return option;
  }

  /** 累加媒体清单里全部 #EXTINF 时长（秒）。 */
  static parseHlsDuration(text: string): number {
    const lines: string[] = text.split('\n');
    let total: number = 0;
    for (let i: number = 0; i < lines.length; i++) {
      const line: string = lines[i].trim();
      if (!line.startsWith('#EXTINF:')) {
        continue;
      }
      const value: number = parseFloat(line.substring(8).split(',')[0].trim());
      if (Number.isFinite(value) && value > 0) {
        total += value;
      }
    }
    return total;
  }

  /** 清单没给码率时按高度估的码率（bps），只用于估算大小。 */
  static getHlsEstimateBandwidth(height: number): number {
    if (height >= 2160) {
      return 16000000;
    }
    if (height >= 1440) {
      return 10000000;
    }
    if (height >= 1080) {
      return 6000000;
    }
    if (height >= 720) {
      return 3500000;
    }
    if (height >= 480) {
      return 1500000;
    }
    if (height >= 360) {
      return 800000;
    }
    if (height >= 240) {
      return 400000;
    }
    if (height > 0) {
      return 200000;
    }
    return 2000000;
  }

  static estimateHlsBytesFromText(text: string, bandwidth: number = 0, height: number = 0): number {
    const duration: number = QualityProbe.parseHlsDuration(text);
    if (!Number.isFinite(duration) || duration <= 0) {
      return 0;
    }
    const estimateBandwidth: number = Number.isFinite(bandwidth) && bandwidth > 0 ?
      bandwidth : QualityProbe.getHlsEstimateBandwidth(height);
    const bytes: number = duration * estimateBandwidth / 8;
    if (!Number.isFinite(bytes) || bytes <= 0) {
      return 0;
    }
    return Math.round(bytes);
  }

  static stripQuery(url: string): string {
    const queryIndex: number = url.indexOf('?');
    const hashIndex: number = url.indexOf('#');
    let end: number = url.length;
    if (queryIndex >= 0 && queryIndex < end) {
      end = queryIndex;
    }
    if (hashIndex >= 0 && hashIndex < end) {
      end = hashIndex;
    }
    return url.substring(0, end);
  }

  /**
   * 拉各变体媒体清单算时长：key 为去 query 的变体地址，媒体清单本身记在 '' 键。
   * 最多 8 条变体、4 并发，budgetMs（deadlineMs 推导，缺省 15 秒）到点即返回已有结果。
   */
  static async fetchHlsDurations(text: string, baseUrl: string, headers: Record<string, string>,
    deadlineMs: number = 0): Promise<Map<string, number>> {
    const durations: Map<string, number> = new Map<string, number>();
    try {
      if (text.indexOf('#EXT-X-STREAM-INF:') < 0) {
        const duration: number = QualityProbe.parseHlsDuration(text);
        if (duration > 0) {
          durations.set('', duration);
        }
        return durations;
      }
      const lines: string[] = text.split('\n');
      const variantUrls: string[] = [];
      const seen: Set<string> = new Set<string>();
      let expectVariant: boolean = false;
      for (let i: number = 0; i < lines.length; i++) {
        const line: string = lines[i].trim();
        if (line.startsWith('#EXT-X-STREAM-INF:')) {
          expectVariant = true;
          continue;
        }
        if (!expectVariant || line.length === 0 || line.startsWith('#')) {
          continue;
        }
        expectVariant = false;
        try {
          const resolved: string = resolveUrl(baseUrl, line);
          const key: string = QualityProbe.stripQuery(resolved);
          if (resolved.length > 0 && !seen.has(key)) {
            seen.add(key);
            variantUrls.push(resolved);
          }
        } catch (e) {
          continue;
        }
        if (variantUrls.length >= 8) {
          break;
        }
      }
      if (variantUrls.length === 0) {
        return durations;
      }
      const budgetMs: number = deadlineMs > 0 ? deadlineMs - Date.now() : 15000;
      if (budgetMs <= 0) {
        return durations;
      }
      return new Promise<Map<string, number>>((resolve: (value: Map<string, number>) => void) => {
        let settled: boolean = false;
        let nextIndex: number = 0;
        let active: number = 0;
        const budgetTimer: number = setTimeout(() => {
          if (!settled) {
            settled = true;
            resolve(durations);
          }
        }, budgetMs);
        const finishIfDone: () => void = () => {
          if (!settled && nextIndex >= variantUrls.length && active === 0) {
            settled = true;
            clearTimeout(budgetTimer);
            resolve(durations);
          }
        };
        const worker: () => Promise<void> = async (): Promise<void> => {
          while (!settled && nextIndex < variantUrls.length) {
            const url: string = variantUrls[nextIndex];
            nextIndex++;
            active++;
            try {
              const variantText: string = await HttpClient.fetchText(url, headers);
              if (!settled) {
                const duration: number = QualityProbe.parseHlsDuration(variantText);
                if (duration > 0) {
                  durations.set(QualityProbe.stripQuery(url), duration);
                }
              }
            } catch (e) {
              // 单条变体拉不到就跳过，不拖垮整批时长探测
            }
            active--;
          }
          finishIfDone();
        };
        const workerCount: number = Math.min(4, variantUrls.length);
        for (let i: number = 0; i < workerCount; i++) {
          worker();
        }
      });
    } catch (e) {
      return durations;
    }
  }

  static durationFor(durations: Map<string, number>, key: string): number {
    const direct: number | undefined = durations.get(key);
    if (direct !== undefined && direct > 0) {
      return direct;
    }
    let fallback: number = 0;
    durations.forEach((value: number): void => {
      if (fallback === 0 && value > 0) {
        fallback = value;
      }
    });
    return fallback;
  }

  static estimateHlsBytes(bandwidth: number, durationSec: number): number {
    if (!Number.isFinite(bandwidth) || bandwidth <= 0 ||
      !Number.isFinite(durationSec) || durationSec <= 0) {
      return 0;
    }
    return Math.round(bandwidth * durationSec / 8);
  }

  /** 已有 HLS 清单正文时直接解析画质档（带估算大小），不重新拉主清单。 */
  static async parseOptionsFromText(text: string, url: string, headers?: Record<string, string>,
    deadlineMs: number = 0): Promise<QualityFetchResult> {
    const result: QualityFetchResult = new QualityFetchResult();
    result.playlistText = text;
    if (!text.trim().startsWith('#EXTM3U')) {
      result.options = [];
      return result;
    }
    const qualities = HlsDownloader.listQualities(text, url);
    const durations: Map<string, number> = await QualityProbe.fetchHlsDurations(text, url, headers ?? {},
      deadlineMs > 0 ? deadlineMs : Date.now() + 15000);
    for (let i: number = 0; i < qualities.length; i++) {
      const quality = qualities[i];
      const estimatedBytes: number = QualityProbe.estimateHlsBytes(quality.bandwidth,
        QualityProbe.durationFor(durations, quality.key));
      result.options.push(QualityProbe.createOption(quality.key, quality.bandwidth, quality.width,
        quality.height, estimatedBytes, i === 0));
    }
    return result;
  }

  /** 拉清单并解析画质档；15 秒超时，extraHeaders 大小写不敏感地覆盖默认下载头。 */
  static async fetchOptions(url: string, isDash: boolean,
    extraHeaders?: Record<string, string>): Promise<QualityFetchResult> {
    const headers: Record<string, string> = HttpClient.downloadHeaders('', '', '', url);
    if (extraHeaders !== undefined) {
      for (const key of Object.keys(extraHeaders)) {
        const value: string = extraHeaders[key];
        if (key.length === 0) {
          continue;
        }
        let existingKey: string = key;
        for (const existing of Object.keys(headers)) {
          if (existing.toLowerCase() === key.toLowerCase()) {
            existingKey = existing;
            break;
          }
        }
        headers[existingKey] = value;
      }
    }
    const deadlineMs: number = Date.now() + 15000;
    let timerId: number = -1;
    const timeoutPromise: Promise<string> = new Promise<string>(
      (_resolve: (value: string) => void, reject: (err: Error) => void) => {
        timerId = setTimeout(() => {
          reject(new Error('读取画质超时'));
        }, 15000);
      });
    let text: string = '';
    try {
      text = await Promise.race([HttpClient.fetchText(url, headers), timeoutPromise]);
    } finally {
      if (timerId >= 0) {
        clearTimeout(timerId);
      }
    }
    if (text.trim().length === 0) {
      throw new Error('清单为空');
    }
    const result: QualityFetchResult = new QualityFetchResult();
    result.playlistText = text;
    if (!isDash && !text.trim().startsWith('#EXTM3U')) {
      result.options = [];
      return result;
    }
    if (isDash) {
      const qualities = listDashQualities(text, url);
      for (let i: number = 0; i < qualities.length; i++) {
        const quality = qualities[i];
        result.options.push(QualityProbe.createOption(quality.key, quality.bandwidth, quality.width,
          quality.height, quality.estimatedBytes, i === 0));
      }
    } else {
      const qualities = HlsDownloader.listQualities(text, url);
      const durations: Map<string, number> =
        await QualityProbe.fetchHlsDurations(text, url, headers, deadlineMs);
      for (let i: number = 0; i < qualities.length; i++) {
        const quality = qualities[i];
        const estimatedBytes: number = QualityProbe.estimateHlsBytes(quality.bandwidth,
          QualityProbe.durationFor(durations, quality.key));
        result.options.push(QualityProbe.createOption(quality.key, quality.bandwidth, quality.width,
          quality.height, estimatedBytes, i === 0));
      }
    }
    return result;
  }
}
