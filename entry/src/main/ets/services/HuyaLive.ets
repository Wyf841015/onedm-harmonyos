/**
 * 虎牙直播档位解析（r751 恢复，第7批分片C）。
 *
 * 虎牙嗅探到的流常是默认档（超清），原画档在房间页 HTML 的
 * sDisplayName / iBitRate 列表里（第一项即最高档）。拉房间页解析
 * 档位名与默认码率，供画质确认把嗅探候选标注/校准到真实档位；
 * 拉取或解析失败一律返回空结果，调用方保留嗅探候选不降级。
 */
import { HttpClient } from '../utils/HttpClient';
import { logInfo, logWarn } from '../utils/Logger';

/** fetchRateInfo 的结果：topName 为最高档名，names 为全部档位名（去重、页面序）。 */
export class HuyaRateInfo {
  topName: string = '';
  names: string[] = [];
  defaultBitRate: number = 0;
}

export class HuyaLive {
  /** 从虎牙房间页 URL 抠房间号（纯数字路径）；不是虎牙房间页返回空串。 */
  static roomIdOf(url: string): string {
    const m: RegExpExecArray | null =
      new RegExp('^https?://(?:m|www)\\.huya\\.com/(\\d+)(?:[/?#]|$)', 'i').exec(url);
    return m ? m[1] : '';
  }

  /**
   * 拉房间页解析档位：sDisplayName 列表（去重保序）+ 默认码率
   * （iWebDefaultBitRate 优先，缺了用 iDefaultLiveStreamBitRate）。
   * 无结果/拉取失败返回空 HuyaRateInfo（topName 为空）。
   */
  static async fetchRateInfo(roomId: string): Promise<HuyaRateInfo> {
    const empty: HuyaRateInfo = new HuyaRateInfo();
    try {
      const headers: Record<string, string> = {
        'Referer': `https://www.huya.com/${roomId}`,
        'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) ' +
          'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36'
      };
      const html: string = await HttpClient.fetchText(`https://www.huya.com/${roomId}`, headers);
      const names: string[] = [];
      const re: RegExp = new RegExp('"sDisplayName":"([^"]+)","iBitRate":(-?\\d+)', 'g');
      let m: RegExpExecArray | null = re.exec(html);
      while (m !== null) {
        if (!names.includes(m[1])) {
          names.push(m[1]);
        }
        m = re.exec(html);
      }
      let defaultBitRate: number = 0;
      const webDefault: RegExpExecArray | null =
        new RegExp('"iWebDefaultBitRate":(\\d+)').exec(html);
      const liveDefault: RegExpExecArray | null =
        new RegExp('"iDefaultLiveStreamBitRate":(\\d+)').exec(html);
      if (webDefault) {
        defaultBitRate = parseInt(webDefault[1], 10);
      } else if (liveDefault) {
        defaultBitRate = parseInt(liveDefault[1], 10);
      }
      if (names.length === 0) {
        logWarn(`虎牙档位解析无结果 rid=${roomId}（页面结构变化/未开播）`);
        return empty;
      }
      logInfo(`虎牙档位 rid=${roomId} 档位=${names.join(',')} 默认码率=${defaultBitRate}kbps`);
      const info: HuyaRateInfo = new HuyaRateInfo();
      info.topName = names[0];
      info.names = names;
      info.defaultBitRate = defaultBitRate;
      return info;
    } catch (e) {
      logWarn(`虎牙档位拉取失败，保留嗅探候选: ${(e as Error).message}`);
      return empty;
    }
  }
}
