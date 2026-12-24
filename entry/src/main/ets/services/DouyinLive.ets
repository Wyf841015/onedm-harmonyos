/**
 * 抖音直播间信息（r931 本地接入，与解析服务器 worker.js 同口径）。
 *
 * 免登录接口 webcast/room/reflow/info：room_id 从 reflow 页 /
 * live.douyin.com 链接 / room_id 查询参数抠；status=2 直播中，
 * 其余已结束/未开播。直播中 stream_url.flv_pull_url 给
 * FULL_HD1/HD1/SD2/SD1 四档 FLV 直链（同一路流不同画质，
 * 高到低排列），resolution_name 给档位中文名。
 * 本地解析（ShareParser.douyinLiveResult）与直播录制断流刷新
 * （LiveRecorder.refreshDouyinUrl）共用本文件一份口径。
 */
import { HttpClient } from '../utils/HttpClient';
import { logInfo, logWarn } from '../utils/Logger';

/** 一档直播 FLV：rateName 档位中文名（蓝光/超清/高清/标清），url 直链。 */
export class DouyinLiveRate {
  rateName: string = '';
  url: string = '';
}

/** 一次直播间查询结果：error 非空即失败（ended=true 为已结束/未开播）。 */
export class DouyinLiveInfo {
  error: string = '';
  ended: boolean = false;
  title: string = '';
  author: string = '';
  cover: string = '';
  rates: DouyinLiveRate[] = [];
}

function asRecord(v: Object | undefined): Record<string, Object> | null {
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}

function asText(v: Object | undefined): string {
  return typeof v === 'string' ? v : '';
}

export class DouyinLive {
  /**
   * 从链接抠直播间 room_id：reflow 页路径、room_id 查询参数、
   * live.douyin.com/<id>（纯数字段，排除常见非房间路径）。
   * 不是直播链接返回空串。
   */
  static roomIdOf(url: string): string {
    let m: RegExpExecArray | null =
      new RegExp('webcast/reflow/(\\d{6,})', 'i').exec(url);
    if (m) {
      return m[1];
    }
    m = new RegExp('[?&]room_id=(\\d{6,})', 'i').exec(url);
    if (m) {
      return m[1];
    }
    m = new RegExp('^https?://live\\.douyin\\.com/(\\d{6,})(?:[/?#]|$)', 'i').exec(url);
    return m ? m[1] : '';
  }

  /**
   * r950：live.douyin.com/<数字> 是 web_rid 不是 room_id（服务器
   * 2026-12-24 实测，本地此前直用会报参数错误）；短数字先拉房间页
   * 抠真实 roomId（15 位以上）再调 reflow/info。reflow/room_id
   * 链接本身即真 id 直用；抠不到回原值让接口如实报错。
   */
  static async resolveRoomId(url: string, roomId: string): Promise<string> {
    if (roomId.length === 0 || roomId.length >= 15 ||
      url.indexOf('live.douyin.com') < 0) {
      return roomId;
    }
    try {
      const html: string = await HttpClient.fetchText(
        `https://live.douyin.com/${roomId}`, {
          'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) ' +
            'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36'
        });
      const m: RegExpExecArray | null =
        new RegExp('roomId[^0-9]{0,15}([0-9]{15,})').exec(html);
      if (m) {
        logInfo(`[r950] douyin webRid=${roomId} room=${m[1]}`);
        return m[1];
      }
      logWarn(`[r950] douyin webRid=${roomId} roomId 未找到 htmlLen=${html.length}`);
    } catch (e) {
      logWarn(`[r950] douyin webRid=${roomId} resolve failed: ${(e as Error).message}`);
    }
    return roomId;
  }

  /** reflow 页地址（候选/任务 referer 口径，与服务器一致）。 */
  static reflowUrl(roomId: string): string {
    return `https://webcast.amemv.com/douyin/webcast/reflow/${roomId}`;
  }

  /**
   * 查直播间：成功且直播中 rates 为四档（缺档跳过、高到低）；
   * 已结束/未开播 ended=true；接口失败 error 带原因。不抛错。
   */
  static async fetchInfo(roomId: string, referer: string): Promise<DouyinLiveInfo> {
    const out: DouyinLiveInfo = new DouyinLiveInfo();
    const api: string = 'https://webcast.amemv.com/webcast/room/reflow/info/' +
      `?room_id=${roomId}&type_id=0&live_id=1&version_code=99.99.99&app_id=1128`;
    let text: string = '';
    try {
      text = await HttpClient.fetchText(api, {
        'User-Agent': 'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 ' +
          '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36',
        'Referer': referer.length > 0 ? referer : DouyinLive.reflowUrl(roomId)
      });
    } catch (e) {
      out.error = `抖音直播间信息获取失败：${(e as Error).message}`;
      logWarn(`[r931] douyin live info failed room=${roomId} msg=${(e as Error).message}`);
      return out;
    }
    let room: Record<string, Object> | null = null;
    try {
      const root: Record<string, Object> | null =
        asRecord(JSON.parse(text) as Object);
      const data: Record<string, Object> | null =
        root ? asRecord(root['data']) : null;
      room = data ? asRecord(data['room']) : null;
    } catch (e) {
      room = null;
    }
    if (room === null) {
      out.error = '抖音直播间信息获取失败';
      logWarn(`[r931] douyin live info no-room room=${roomId}`);
      return out;
    }
    const status: number = typeof room['status'] === 'number' ?
      room['status'] as number : -1;
    if (status !== 2) {
      out.ended = true;
      out.error = '抖音直播已结束/未开播';
      logInfo(`[r931] douyin live ended room=${roomId} status=${status}`);
      return out;
    }
    out.title = asText(room['title']).trim();
    const owner: Record<string, Object> | null = asRecord(room['owner']);
    out.author = owner ? asText(owner['nickname']).trim() : '';
    const cover: Record<string, Object> | null = asRecord(room['cover']);
    const coverList: Object | undefined = cover ? cover['url_list'] : undefined;
    if (Array.isArray(coverList) && coverList.length > 0) {
      out.cover = asText((coverList as Object[])[0]);
    }
    const streamUrl: Record<string, Object> | null = asRecord(room['stream_url']);
    const flv: Record<string, Object> | null =
      streamUrl ? asRecord(streamUrl['flv_pull_url']) : null;
    const names: Record<string, Object> | null =
      streamUrl ? asRecord(streamUrl['resolution_name']) : null;
    const keys: string[] = ['FULL_HD1', 'HD1', 'SD2', 'SD1'];
    const fallbackNames: string[] = ['蓝光', '超清', '高清', '标清'];
    for (let i: number = 0; i < keys.length; i++) {
      const url: string = flv ? asText(flv[keys[i]]) : '';
      if (!url.startsWith('http')) {
        continue;
      }
      const rate: DouyinLiveRate = new DouyinLiveRate();
      const named: string = names ? asText(names[keys[i]]).trim() : '';
      rate.rateName = named.length > 0 ? named : fallbackNames[i];
      // r932：flv_pull_url 是 http 明文，鸿蒙端响应头到但 0B 无数据，升 https
      rate.url = url.startsWith('http://') ? 'https://' + url.substring(7) : url;
      out.rates.push(rate);
    }
    if (out.rates.length === 0) {
      out.error = '抖音直播未给出可录制的 FLV 直链';
    }
    logInfo(`[r931] douyin live info room=${roomId} rates=${out.rates.length}`);
    return out;
  }
}
