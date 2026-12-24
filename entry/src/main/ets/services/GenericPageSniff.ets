/**
 * GenericPageSniff：通用网页媒体嗅探（r751 恢复，第4b批）。
 *
 * 在 SniffHost 宿主 Web 里载入目标页，注入播放请求钩子（PLAYBACK_HOOK_SCRIPT，
 * 页面早期由 SniffHost.armEarlyScript 登记、载入后补注入），轮询注入
 * SNIFF_SCRIPT 收集媒体 URL/标题/视频尺寸/播放候选；识别到人机验证
 * （challenge）时延长等待并在验证通过后留宽限期继续收集；已抓到清单但
 * 画质偏低时注入 BOOST_SCRIPT/QUALITY_SCRIPT 尝试切到高画质再收集一轮。
 * 全程受 deadline 约束，同一时刻只允许一个嗅探占用宿主（sniffOwner）。
 */
import webview from '@ohos.web.webview';
import { logInfo, logWarn } from '../utils/Logger';
import { hostnameOf } from '../utils/UrlUtils';
import { SettingsStore } from './SettingsStore';
import { SiteSettings, SiteSettingsStore } from './SiteSettingsStore';
import { SniffHost } from './SniffHost';

/** 播放请求钩子收集到的一条流候选（宽度/高度/码率未知为 0）。 */
export class GenericPageSniffCandidate {
  url: string = '';
  width: number = 0;
  height: number = 0;
  bandwidth: number = 0;
  field: string = '';
}

/** sniff() 的结果：urls 为已确认的媒体地址，画质信息供下载前确认使用。 */
export class GenericPageSniffResult {
  urls: string[] = [];
  title: string = '';
  videoWidth: number = 0;
  videoHeight: number = 0;
  maxVideoHeight: number = 0;
  playbackCandidates: GenericPageSniffCandidate[] = [];
  playbackRequests: number = 0;
  playbackAfterSwitch: number = 0;
  playbackDiag: string = '';
  playbackHooked: boolean = false;
  playbackPerformanceCount: number = 0;
  challengePending: boolean = false;
}

/** SNIFF_SCRIPT 返回 JSON 清洗后的结构（内部用）。 */
class GenericSniffParseResult {
  urls: string[] = [];
  duration: number = 0;
  ready: boolean = false;
  title: string = '';
  challenge: boolean = false;
  challengeEvidence: string = '';
  readyState: string = '';
  normalContent: boolean = false;
  qualityAttempted: boolean = false;
  videoWidth: number = 0;
  videoHeight: number = 0;
  playbackCandidates: GenericPageSniffCandidate[] = [];
  playbackRequests: number = 0;
  playbackAfterSwitch: number = 0;
  playbackDiag: string = '';
  playbackHooked: boolean = false;
  playbackPerformanceCount: number = 0;
  videoCount: number = 0;
  iframeCount: number = 0;
  perfTotal: number = 0;
  embeddedCount: number = 0;
  docUrl: string = '';
  bodyTextLength: number = 0;
  challengeWeak: string = '';
}

/** BOOST_SCRIPT 返回的视口/视频诊断（内部用）。 */
class GenericBoostResult {
  innerW: number = 0;
  innerH: number = 0;
  screenW: number = 0;
  screenH: number = 0;
  dpr: number = 0;
  videoRectW: number = 0;
  videoRectH: number = 0;
  videoWidth: number = 0;
  videoHeight: number = 0;
  mseHevc: boolean = false;
  playbackCount: number = 0;
}

export class GenericPageSniff {
  private static readonly TAG: string = 'GenericPageSniff';
  private static sniffOwnerSeq: number = 0;
  private static sniffOwner: number = 0;
  /** r785 P2：投机并行嗅探取消标记（静态结果已够用时由调用方置位，
   * 轮询下一轮即收尾释放宿主，不跑满预算） */
  private static cancelOwner: number = 0;

  /** 取消当前嗅探（仅投机竞速落败时调用；无嗅探在跑则无操作） */
  static cancelCurrentSniff(owner: number = 0): void {
    if (GenericPageSniff.sniffOwner !== 0 &&
      (owner === 0 || owner === GenericPageSniff.sniffOwner)) {
      GenericPageSniff.cancelOwner = GenericPageSniff.sniffOwner;
      logInfo(`[GenericPageSniff] cancel requested owner=${GenericPageSniff.sniffOwner}`);
    }
  }

  static currentSniffOwner(): number {
    return GenericPageSniff.sniffOwner;
  }
  private static readonly POLL_INTERVAL_MS: number = 800;
  private static readonly QUALITY_MIN_REMAIN_MS: number = 6000;
  private static readonly QUALITY_INJECT_TIMEOUT_MS: number = 1500;
  private static readonly QUALITY_COLLECT_MS: number = 8000;
  private static readonly BOOST_INJECT_TIMEOUT_MS: number = 1500;
  private static readonly QUALITY_POLL_INTERVAL_MS: number = 250;
  private static readonly PLAYBACK_HOOK_SCRIPT: string = `
    (function () {
      try {
        if (window.__onedmPlaybackHook689) return 'already';
        // B-L40：安装标记在钩子实际装好后才置位，失败可重试；
        // 重试复用既有 state，不丢已收集 streams。
        var state = window.__onedmPlayback689 || (window.__onedmPlayback689 = {
          requests: [],
          streams: [],
          seq: 0,
          requestTotal: 0,
          afterSwitchTotal: 0,
          phase: 'initial',
          diag: '',
          topKeys: '',
          streamsKeys: ''
        });

        var MAX_TEXT = 2 * 1024 * 1024;
        var MAX_STREAMS = 32;
        var MAX_DEPTH = 8;
        var MAX_NODES = 2000;
        var seenStreams = new Set();
        for (var si = 0; si < state.streams.length; si++) {
          seenStreams.add(state.streams[si].url);
        }
        var xhrMeta = new WeakMap();

        function clean(value) {
          try {
            return String(value == null ? '' : value)
              .replace(/[^A-Za-z0-9_.-]/g, '')
              .slice(0, 40);
          } catch (e) {
            return '';
          }
        }

        function cleanKeys(keys) {
          try {
            return keys.map(clean).filter(function (key) {
              return !!key;
            });
          } catch (e) {
            return [];
          }
        }

        function unique(items) {
          try {
            return Array.from(new Set(items));
          } catch (e) {
            return [];
          }
        }

        function parsePlaybackURL(input) {
          try {
            var raw = input && typeof input === 'object' &&
              typeof input.url === 'string' ? input.url : String(input);
            var url = new URL(raw, document.baseURI);
            return url.pathname.indexOf('/playback') !== -1 ? url : null;
          } catch (e) {
            return null;
          }
        }

        function getBodyKeys(body) {
          try {
            if (body == null) return [];

            if (typeof FormData !== 'undefined' && body instanceof FormData) {
              var formKeys = [];
              body.forEach(function (value, key) {
                formKeys.push(key);
              });
              return unique(cleanKeys(formKeys));
            }

            if (typeof URLSearchParams !== 'undefined' &&
                body instanceof URLSearchParams) {
              var paramKeys = [];
              body.forEach(function (value, key) {
                paramKeys.push(key);
              });
              return unique(cleanKeys(paramKeys));
            }

            if (typeof body === 'string') {
              try {
                var parsed = JSON.parse(body);
                if (parsed !== null && typeof parsed === 'object') {
                  return cleanKeys(Object.keys(parsed));
                }
                return [parsed === null ? 'null' : typeof parsed];
              } catch (e) {
                return ['string'];
              }
            }

            if (typeof body === 'object') {
              var tag = Object.prototype.toString.call(body).slice(8, -1);
              if (tag === 'Object' || tag === 'Array') {
                return cleanKeys(Object.keys(body));
              }
              return [clean(tag)];
            }

            return [clean(typeof body)];
          } catch (e) {
            return [];
          }
        }

        function rebuildDiag() {
      try {
        var methods = [];
        var templates = [];
        var queryKeys = [];
        var bodyKeys = [];
        // B-M148：计数用累计值，明细只遍历保留窗口（最近32条）。
        var afterSwitch = typeof state.afterSwitchTotal === 'number' ?
          state.afterSwitchTotal : 0;

        state.requests.forEach(function (req) {
          try {
            methods.push(clean(req.method));
            templates.push(req.template);
            queryKeys = queryKeys.concat(req.queryKeys);
            bodyKeys = bodyKeys.concat(req.bodyKeys);
          } catch (e) {}
        });

        var streamFields = state.streams.map(function (stream) {
          try {
            return stream.field + ':' + (stream.height || 0);
          } catch (e) {
            return '';
          }
        }).filter(function (item) {
          return !!item;
        });

        state.diag = (
          'req=' + (typeof state.requestTotal === 'number' ?
            state.requestTotal : state.requests.length) +
          ' afterSwitch=' + afterSwitch +
          ' methods=' + unique(methods).join(',') +
          ' templates=' + unique(templates).join(',') +
          ' queryKeys=' + unique(queryKeys).join(',') +
          ' bodyKeys=' + unique(bodyKeys).join(',') +
          ' topKeys=' + state.topKeys +
          ' streamsKeys=' + state.streamsKeys +
          ' streamFields=' + unique(streamFields).join(',')
        ).slice(0, 900);
      } catch (e) {}
    }
        function recordRequest(method, url, body) {
          try {
            var queryKeys = [];
            url.searchParams.forEach(function (value, key) {
              queryKeys.push(key);
            });

            state.requestTotal = (state.requestTotal || 0) + 1;
            if (state.phase !== 'initial') {
              state.afterSwitchTotal = (state.afterSwitchTotal || 0) + 1;
            }
            state.requests.push({
              seq: ++state.seq,
              phase: state.phase,
              method: clean(String(method || 'GET').toUpperCase()),
              template: url.pathname.replace(/\\d+/g, ':id'),
              queryKeys: unique(cleanKeys(queryKeys)),
              bodyKeys: getBodyKeys(body)
            });
            // B-M148：只保留最近32条，防高频 playback 无限累积。
            while (state.requests.length > 32) state.requests.shift();

            rebuildDiag();
          } catch (e) {}
        }

        function getNumber(obj, key) {
          try {
            if (!obj || typeof obj !== 'object') return 0;
            var value = obj[key];
            return typeof value === 'number' &&
              isFinite(value) && value > 0 ? value : 0;
          } catch (e) {
            return 0;
          }
        }

        function inferSize(field, pathname, width, height) {
          try {
            var text = field + ' ' + pathname;
            var sizeMap = {
              2160: 3840,
              1080: 1920,
              720: 1280,
              480: 854,
              360: 640
            };

            var dimensions = text.match(/(?:^|[^0-9])(\\d{3,5})[xX](\\d{3,5})(?=$|[^0-9])/);

            if (dimensions) {
              if (!width) width = Number(dimensions[1]);
              if (!height) height = Number(dimensions[2]);
            }

            if (!height) {
              var resolution = text.match(/(?:^|[^0-9])(2160|1080|720|480|360)[pP](?=$|[^0-9])/);
              if (!resolution) {
                resolution = text.match(/\\/(2160|1080|720|480|360)(?:\\/|$)/);
              }
              if (resolution) height = Number(resolution[1]);
            }

            if (!width && height && sizeMap[height]) {
              width = sizeMap[height];
            }

            if (!height && width) {
              var heights = Object.keys(sizeMap);
              for (var i = 0; i < heights.length; i++) {
                if (sizeMap[heights[i]] === width) {
                  height = Number(heights[i]);
                  break;
                }
              }
            }
          } catch (e) {}

          return {
            width: width || 0,
            height: height || 0
          };
        }

        function collectStream(value, field, parent) {
      try {
        if (typeof value !== 'string') return;

        var raw = value.trim();
        if (!raw) return;

        var url = new URL(raw, document.baseURI);
        if (url.protocol !== 'http:' && url.protocol !== 'https:') return;

        var href = url.href;
        var pathname = url.pathname;

        // B-M150：/media/m3u8 代理路径下的分片/密钥/字幕不是清单候选。
        if (/\\.(ts|m4s|m4f|cmfv|cmfa|key|vtt|webvtt|srt|ass|ssa|ttml|jpg|jpeg|png|gif|webp|bmp|svg|ico|avif|html|htm|js|mjs|css|json|xml)$/i.test(pathname)) return;
        // r743：OneDrive/SharePoint 播放流常无后缀（videomanifest 清单/
        // download.aspx 原文件），限微软域认特征路径，防普通站误报。
        var msHost = /(^|\\.)(onedrive\\.com|onedrive\\.live\\.com|sharepoint\\.com|sharepointonline\\.com|microsoftpersonalcontent\\.com|1drv\\.com|onedriveusercontent\\.com)$/i.test(url.hostname);
        var msStream = msHost &&
          (/videomanifest/i.test(pathname) ||
           /\\/download\\.aspx$/i.test(pathname));
        if (!msStream &&
            !/\\.(m3u8|mp4|mpd|mp3|m4a|aac|ogg|oga|opus|wav|flac|weba)$/i.test(pathname) &&
            !/\\/media\\/m3u8/i.test(pathname)) return;

        var width = getNumber(parent, 'width');
        var height = getNumber(parent, 'height');
        var bandwidth = getNumber(parent, 'bandwidth') ||
          getNumber(parent, 'bitrate');

        var size = inferSize(field, pathname, width, height);

        // B-M151：只按 URL 去重，同址后到字段只补齐尺寸/码率，不占新名额。
        if (seenStreams.has(href)) {
          for (var di = 0; di < state.streams.length; di++) {
            if (state.streams[di].url === href) {
              if (!state.streams[di].width && size.width) {
                state.streams[di].width = size.width;
              }
              if (!state.streams[di].height && size.height) {
                state.streams[di].height = size.height;
              }
              if (!state.streams[di].bandwidth && bandwidth) {
                state.streams[di].bandwidth = bandwidth;
              }
              break;
            }
          }
          return;
        }

        // B-M149：容量满时不再永久停收；新流更高时淘汰最低档，
        // 切档后才出现的高清流仍能补充进来。
        if (state.streams.length >= MAX_STREAMS) {
          var lowIndex = -1;
          var lowHeight = Infinity;
          for (var li = 0; li < state.streams.length; li++) {
            var lh = state.streams[li].height || 0;
            // astra方案：未知高度可能是有效清单，不当最低档淘汰。
            if (lh > 0 && lh < lowHeight) {
              lowHeight = lh;
              lowIndex = li;
            }
          }
          if (lowIndex < 0 || (size.height || 0) <= lowHeight) return;
          seenStreams.delete(state.streams[lowIndex].url);
          state.streams.splice(lowIndex, 1);
        }

        seenStreams.add(href);
        state.streams.push({
          url: href,
          width: size.width,
          height: size.height,
          bandwidth: bandwidth,
          field: field
        });
      } catch (e) {}
    }
        // B-M152：超长/截断 JSON 解析失败时正则扫描媒体 URL，不整丢。
        function scanTextForStreams(text) {
          try {
            var bounded = text.slice(0, MAX_TEXT);
            var unescaped = bounded.replace(/\\\\\\//g, '/')
              .replace(/\\\\u002[fF]/g, '/');
            var re = /https?:\\/\\/[^\\s"'<>\\\\]+/g;
            var m = null;
            var scanned = 0;
            while ((m = re.exec(unescaped)) !== null && scanned < 200) {
              scanned++;
              var candidate = m[0].replace(/[),.;]+$/, '');
              // 截断尾部不完整 URL（无媒体后缀）由 collectStream 过滤。
              collectStream(candidate, 'text-scan', null);
            }
            rebuildDiag();
          } catch (e) {}
        }

        function processResponse(response) {
          try {
            var data = response;

            if (typeof data === 'string') {
              if (data.length > MAX_TEXT) {
                scanTextForStreams(data);
                return;
              }
              try {
                data = JSON.parse(data);
              } catch (parseError) {
                scanTextForStreams(data);
                return;
              }
            }

            if (!data || typeof data !== 'object') return;

            state.topKeys = cleanKeys(Object.keys(data)).join(',');

            var streams = null;

            if (data.data && typeof data.data === 'object' &&
                data.data.streams && typeof data.data.streams === 'object') {
              streams = data.data.streams;
            } else if (data.streams && typeof data.streams === 'object') {
              streams = data.streams;
            }

            state.streamsKeys = streams ?
              cleanKeys(Object.keys(streams)).join(',') : 'none';

            var nodes = 0;
            var visited = new WeakSet();

            function walk(value, field, parent, depth) {
              try {
                // B-M149：候选满不再停止遍历，后出现的高清仍可淘汰低档。
                if (depth > MAX_DEPTH || nodes >= MAX_NODES) return;

                nodes++;

                if (typeof value === 'string') {
                  collectStream(value, field, parent);
                  return;
                }

                if (!value || typeof value !== 'object') return;
                if (depth >= MAX_DEPTH) return;
                if (visited.has(value)) return;

                visited.add(value);

                if (Array.isArray(value)) {
                  for (var i = 0; i < value.length; i++) {
                    if (nodes >= MAX_NODES) break;

                    walk(value[i], field + '[]', value, depth + 1);
                  }
                } else {
                  var keys = Object.keys(value);

                  for (var j = 0; j < keys.length; j++) {
                    if (nodes >= MAX_NODES) break;

                    var key = keys[j];
                    var safeKey = clean(key);
                    var nextField = field ?
                      field + '.' + safeKey : safeKey;

                    try {
                      walk(value[key], nextField, value, depth + 1);
                    } catch (e) {}
                  }
                }
              } catch (e) {}
            }

            walk(data, '', null, 0);
            rebuildDiag();
          } catch (e) {}
        }

        var fetchHooked = !!(window.fetch &&
          window.fetch.__onedmWrapped689);
        try {
          var originalFetch = window.fetch;

          if (!fetchHooked && typeof originalFetch === 'function') {
            var fetchWrapper = function () {
              var input = arguments[0];
              var init = arguments[1];
              var playbackURL = null;

              try {
                playbackURL = parsePlaybackURL(input);

                if (playbackURL) {
                  var method = (init && init.method) ||
                    (input && input.method) || 'GET';
                  var body = init && init.body !== undefined ?
                    init.body : null;

                  recordRequest(method, playbackURL, body);
                }
              } catch (e) {}

              var promise = originalFetch.apply(this, arguments);

              try {
                if (playbackURL) {
                  promise.then(function (response) {
                    try {
                      // B-M153：媒体本体不读；清单/JSON 流式限读到上限，
                      // 不再 cloned.text() 全量进内存。超长仍限读前缀
                      // 交 B-M152 正则扫描挽救，不因长度直接跳过。
                      var ctype = '';
                      try {
                        ctype = (response.headers.get('content-type') || '')
                          .toLowerCase();
                      } catch (e) {}
                      if (/^(video|audio|image)\\//.test(ctype)) return;
                      var cloned = response.clone();
                      if (cloned.body &&
                          typeof cloned.body.getReader === 'function' &&
                          typeof TextDecoder !== 'undefined') {
                        var reader = cloned.body.getReader();
                        var decoder = new TextDecoder();
                        var chunks = [];
                        var total = 0;
                        var pump = function () {
                          reader.read().then(function (part) {
                            try {
                              if (part.done || total > MAX_TEXT) {
                                try { reader.cancel(); } catch (e) {}
                                chunks.push(decoder.decode());
                                processResponse(chunks.join(''));
                                return;
                              }
                              total += part.value ? part.value.length : 0;
                              if (part.value) {
                                chunks.push(decoder.decode(part.value,
                                  { stream: true }));
                              }
                              pump();
                            } catch (e) {}
                          }).catch(function () {});
                        };
                        pump();
                      } else {
                        var clen = 0;
                        try {
                          clen = Number(response.headers.get(
                            'content-length')) || 0;
                        } catch (e) {}
                        if (clen > MAX_TEXT) return;
                        cloned.text().then(function (text) {
                          try {
                            processResponse(text);
                          } catch (e) {}
                        }).catch(function () {});
                      }
                    } catch (e) {}
                  }).catch(function () {});
                }
              } catch (e) {}

              return promise;
            };
            fetchWrapper.__onedmWrapped689 = true;
            window.fetch = fetchWrapper;
            fetchHooked = window.fetch === fetchWrapper;
          }
        } catch (e) {}

        var xhrHooked = !!(window.XMLHttpRequest &&
          window.XMLHttpRequest.prototype &&
          window.XMLHttpRequest.prototype.open &&
          window.XMLHttpRequest.prototype.open.__onedmWrapped689 &&
          window.XMLHttpRequest.prototype.send &&
          window.XMLHttpRequest.prototype.send.__onedmWrapped689);
        try {
          var xhrProto = window.XMLHttpRequest &&
            window.XMLHttpRequest.prototype;

          if (!xhrHooked && xhrProto) {
            var originalOpen = xhrProto.open;
            var originalSend = xhrProto.send;

            var openWrapper = function () {
              var result = originalOpen.apply(this, arguments);

              try {
                var previous = xhrMeta.get(this);

                if (previous && previous.listener) {
                  try {
                    this.removeEventListener('load', previous.listener);
                  } catch (e) {}
                }

                xhrMeta.set(this, {
                  method: arguments[0] || 'GET',
                  url: parsePlaybackURL(arguments[1]),
                  listener: null
                });
              } catch (e) {}

              return result;
            };

            var sendWrapper = function () {
              try {
                var xhr = this;
                var meta = xhrMeta.get(xhr);

                if (meta && meta.url) {
                  recordRequest(meta.method, meta.url, arguments[0]);

                  if (meta.listener) {
                    try {
                      xhr.removeEventListener('load', meta.listener);
                    } catch (e) {}
                  }

                  meta.listener = function () {
                    try {
                      xhr.removeEventListener('load', meta.listener);
                      meta.listener = null;

                      var responseType = xhr.responseType || '';

                      if (responseType === '' || responseType === 'text') {
                        var text = xhr.responseText;
                        if (typeof text === 'string') {
                          processResponse(text);
                        }
                      } else if (responseType === 'json') {
                        processResponse(xhr.response);
                      } else {
                        var response = xhr.response;

                        if (typeof response === 'string') {
                          processResponse(response);
                        } else if (response &&
                                   Object.prototype.toString.call(response) === '[object Object]') {
                          processResponse(response);
                        }
                      }
                    } catch (e) {}
                  };

                  xhr.addEventListener('load', meta.listener);
                }
              } catch (e) {}

              return originalSend.apply(this, arguments);
            };
            openWrapper.__onedmWrapped689 = true;
            sendWrapper.__onedmWrapped689 = true;
            xhrProto.open = openWrapper;
            xhrProto.send = sendWrapper;
            xhrHooked = xhrProto.open === openWrapper &&
              xhrProto.send === sendWrapper;
          }
        } catch (e) {}

        // B-L40：fetch/XHR 任一可用钩子装不上都不置已安装标记，
        // 后续注入可重试补装（已装的靠 wrapper 标记防重复包装）。
        var fetchAvailable = typeof window.fetch === 'function';
        var xhrAvailable = !!(window.XMLHttpRequest &&
          window.XMLHttpRequest.prototype);
        if ((!fetchAvailable || fetchHooked) &&
            (!xhrAvailable || xhrHooked) &&
            (fetchHooked || xhrHooked)) {
          window.__onedmPlaybackHook689 = true;
          return 'installed';
        }
        return 'partial';
      } catch (e) {}
    })();
  `;
  private static readonly SNIFF_SCRIPT: string = `
    (function () {
      var urls = [];
      var seen = new Set();
      var duration = 0;
      var ready = false;
      var buttonClicked = false;
      var qualityAttempted = false;
      var videoWidth = 0;
      var videoHeight = 0;
      var mainArea = -1;
      var mainDuration = 0;
      var videoCount = 0;
      var iframeCount = 0;
      var perfTotal = 0;
      var embeddedCount = 0;

      function addUrl(value, doc) {
        try {
          if (typeof value !== 'string' || !value.trim()) {
            return;
          }

          var url = new URL(value.trim(), doc.baseURI);

          if (url.protocol !== 'http:' && url.protocol !== 'https:') {
            return;
          }

          var href = url.href;

          if (!seen.has(href)) {
            seen.add(href);
            urls.push(href);
          }
        } catch (e) {
        }
      }

      function scanVideos(doc) {
        try {
          var videos = doc.querySelectorAll('video,audio');
          videoCount += videos.length;

          for (var i = 0; i < videos.length; i++) {
            var video = videos[i];

            try {
              if (!ready) {
                ready = true;
                if (Number.isFinite(video.duration) && video.duration > 0) {
                  duration = video.duration;
                }
              }

              // B-M163：只报可见面积最大的主视频高度，广告视频不挡切档。
              var vrect = video.getBoundingClientRect();
              var visW = Math.max(0, Math.min(vrect.right,
                window.innerWidth) - Math.max(0, vrect.left));
              var visH = Math.max(0, Math.min(vrect.bottom,
                window.innerHeight) - Math.max(0, vrect.top));
              var area = visW * visH;
              var dur = Number.isFinite(video.duration) &&
                video.duration > 0 ? video.duration : 0;
              if (area > mainArea ||
                  (area === mainArea && area > 0 && dur > mainDuration)) {
                mainArea = area;
                mainDuration = dur;
                videoHeight = video.videoHeight;
                videoWidth = video.videoWidth;
              }

              video.muted = true;
              try { video.playsInline = true; } catch (e) {}
              // r721：隐藏宿主视口小，播放器常在折叠下方，
              // 播放按钮可见性检查因此全灭；先把首个媒体滚入视口。
              try {
                if (i === 0 &&
                    !doc.documentElement.hasAttribute('data-onedm-scrolled')) {
                  doc.documentElement.setAttribute('data-onedm-scrolled', '1');
                  video.scrollIntoView({ block: 'center' });
                }
              } catch (e) {}
              // r721：data-src 懒加载播放器未激活时 src 为空，
              // 把 data-src 补回 src 并 load 一次促其请求媒体。
              try {
                var lazySrc = video.getAttribute('data-src') ||
                  video.getAttribute('data-video-src') || '';
                if (lazySrc && !video.currentSrc && !video.src &&
                    !video.querySelector('source[src]') &&
                    !video.hasAttribute('data-onedm-lazy-loaded')) {
                  video.setAttribute('data-onedm-lazy-loaded', '1');
                  video.src = lazySrc;
                  video.load();
                }
                addUrl(lazySrc, doc);
              } catch (e) {}

              if (video.paused) {
                try {
                  var promise = video.play();
                  if (promise && typeof promise.catch === 'function') {
                    promise.catch(function () {});
                  }
                } catch (e) {
                }
              }

              addUrl(video.currentSrc, doc);
              addUrl(video.src, doc);

              var sources = video.querySelectorAll('source[src]');

              for (var j = 0; j < sources.length; j++) {
                addUrl(sources[j].src, doc);
                addUrl(sources[j].getAttribute('data-src'), doc);
              }
            } catch (e) {
            }
          }
        } catch (e) {
        }
      }

      function scanResources(win, doc) {
        try {
          if (!win.performance ||
              typeof win.performance.getEntriesByType !== 'function') {
            return;
          }

          var entries = win.performance.getEntriesByType('resource');
          perfTotal += entries.length;

          for (var i = 0; i < entries.length; i++) {
            try {
              var name = entries[i].name;

              if (typeof name !== 'string' || !name) {
                continue;
              }

              var path = name.split(/[?#]/)[0].toLowerCase();

              // r743：OneDrive 无后缀流特征（限微软域，见播放钩子同口径）
              var msStream = /(onedrive\\.com|onedrive\\.live\\.com|sharepoint\\.com|sharepointonline\\.com|microsoftpersonalcontent\\.com|1drv\\.com|onedriveusercontent\\.com)\\//.test(path) &&
                (path.indexOf('videomanifest') !== -1 ||
                 path.endsWith('/download.aspx'));

              if (msStream ||
                  /\\.(m3u8|mp4|mpd|mp3|m4a|aac|ogg|oga|opus|wav|flac|weba)$/.test(path) ||
                  (path.indexOf('/media/m3u8') !== -1 &&
                   !/\\.(ts|m4s|m4f|cmfv|cmfa|key|vtt|webvtt|srt|ass|ssa|ttml|jpg|jpeg|png|gif|webp|bmp|svg|ico|avif|html|htm|js|mjs|css|json|xml)$/.test(path))) {
                addUrl(name, doc);
              }
            } catch (e) {
            }
          }
        } catch (e) {
        }
      }

      function clickPlayButton(win, doc) {
        try {
          // B-M154：全局最多尝试 3 次、每元素只试一次，误点不永久封死。
          var attempts = Number(doc.documentElement.getAttribute(
            'data-onedm-play-attempted')) || 0;
          if (buttonClicked || attempts >= 3) {
            return;
          }

          var videos = doc.querySelectorAll('video,audio');

          for (var i = 0; i < videos.length; i++) {
            if (!videos[i].paused && !videos[i].ended) {
              return;
            }
          }

          var selector = [
            'button[class*="play" i]',
            'button[id*="play" i]',
            'button[aria-label*="play" i]',
            'button[title*="play" i]',
            'button[aria-label*="播放"]',
            'button[title*="播放"]',
            'div[class*="play" i]',
            'div[id*="play" i]',
            'div[role="button"][aria-label*="play" i]',
            'div[role="button"][aria-label*="播放"]'
          ].join(',');

          var buttons = doc.querySelectorAll(selector);
          var fallbackButton = null;

          for (var j = 0; j < buttons.length; j++) {
            try {
              var button = buttons[j];

              if (button.disabled ||
                  button.getAttribute('aria-disabled') === 'true' ||
                  button.getAttribute('aria-hidden') === 'true' ||
                  button.hasAttribute('data-onedm-play-tried') ||
                  button.closest('a[href]')) {
                continue;
              }

              var label = [
                button.getAttribute('class') || '',
                button.id || '',
                button.getAttribute('aria-label') || '',
                button.getAttribute('title') || ''
              ].join(' ').toLowerCase();

              if (/pause|playlist|playback|autoplay|replay|download|暂停|列表|下载/.test(label)) {
                continue;
              }

              // B-M154：button 与 div 同口径，play 须词界分段，
              // display-mode 等含 play 子串的控件不再误点。
              if (!/(^|[\\s_\\-:.()\\[\\]])play($|[\\s_\\-:.()\\[\\]])|playbtn|playbutton|playicon|bigplay|播放/.test(label)) {
                continue;
              }

              var style = win.getComputedStyle(button);
              var rect = button.getBoundingClientRect();

              if (style.display === 'none' ||
                  style.visibility === 'hidden' ||
                  style.visibility === 'collapse' ||
                  style.pointerEvents === 'none' ||
                  Number(style.opacity) <= 0 ||
                  rect.width <= 0 ||
                  rect.height <= 0 ||
                  rect.bottom <= 0 ||
                  rect.right <= 0 ||
                  rect.top >= win.innerHeight ||
                  rect.left >= win.innerWidth) {
                continue;
              }

              var x = (Math.max(0, rect.left) +
                       Math.min(win.innerWidth, rect.right)) / 2;
              var y = (Math.max(0, rect.top) +
                       Math.min(win.innerHeight, rect.bottom)) / 2;

              var topElement = doc.elementFromPoint(x, y);

              if (!topElement ||
                  (topElement !== button && !button.contains(topElement))) {
                // r721：隐藏宿主里覆盖层/缩放常使 elementFromPoint
                // 不命中按钮本身；记为兜底候选，无严格命中时再点。
                if (!fallbackButton) {
                  fallbackButton = button;
                }
                continue;
              }

              buttonClicked = true;
              button.setAttribute('data-onedm-play-tried', '1');
              doc.documentElement.setAttribute('data-onedm-play-attempted',
                String(attempts + 1));
              button.click();
              return;
            } catch (e) {
            }
          }

          if (!buttonClicked && fallbackButton) {
            try {
              buttonClicked = true;
              fallbackButton.setAttribute('data-onedm-play-tried', '1');
              doc.documentElement.setAttribute('data-onedm-play-attempted',
                String(attempts + 1));
              fallbackButton.click();
            } catch (e) {
            }
          }
        } catch (e) {
        }
      }

      // r721：有界嵌入媒体扫描。播放器未激活/跨域 iframe 时
      // DOM video 与 performance 都是空，但直链常已写在
      // meta/script 配置/iframe 参数/播放器局部 HTML 里。
      // 节流：每文档 5 秒一次；文本总量有界，防 r686 全扫阻塞。
      function extractMediaUrls(text, doc) {
        var found = 0;
        try {
          if (typeof text !== 'string' || !text) {
            return 0;
          }
          var cleaned = text
            .replace(/\\//g, '/')
            .replace(/\\u002[fF]/g, '/')
            .replace(/\\u0026/g, '&')
            .replace(/&amp;/g, '&');
          var re = /(?:https?:)?\\/\\/[^\\s\"'<>\\\\]+?\\.(?:mp4|m4v|webm|m3u8|mpd|mov|mp3|m4a|aac|ogg|opus|flac)(?:\\?[^\\s\"'<>\\\\]*)?/gi;
          var match;
          var guard = 0;
          while ((match = re.exec(cleaned)) !== null && guard < 64) {
            guard++;
            var raw = match[0];
            // 编码嵌套参数里的截断假链跳过，decode 后那遍会抓到真链。
            if (/%2f/i.test(raw)) {
              continue;
            }
            if (raw.indexOf('//') === 0) {
              raw = 'https:' + raw;
            }
            var before = urls.length;
            addUrl(raw, doc);
            if (urls.length > before) {
              found++;
              embeddedCount++;
            }
            if (embeddedCount >= 24) {
              break;
            }
          }
        } catch (e) {
        }
        return found;
      }

      function scanEmbeddedMedia(doc) {
        try {
          var nowMs = Date.now();
          var lastMs = Number(doc.documentElement.getAttribute(
            'data-onedm-embedded-at')) || 0;
          if (nowMs - lastMs < 5000) {
            return;
          }
          doc.documentElement.setAttribute(
            'data-onedm-embedded-at', String(nowMs));

          // meta 播放器直链
          var metas = doc.querySelectorAll(
            'meta[property="og:video"], meta[property="og:video:url"], ' +
            'meta[property="og:video:secure_url"], ' +
            'meta[name="twitter:player:stream"], ' +
            'meta[property="og:audio"]');
          for (var mi = 0; mi < metas.length; mi++) {
            addUrl(metas[mi].getAttribute('content'), doc);
          }

          // iframe：跨域读不到 DOM，但 src/data-src 参数里
          // 常嵌媒体直链或播放器地址中的直链。
          var frames = doc.querySelectorAll('iframe');
          iframeCount += frames.length;
          for (var fi = 0; fi < frames.length && fi < 16; fi++) {
            try {
              var fsrc = frames[fi].getAttribute('src') || '';
              var fdata = frames[fi].getAttribute('data-src') || '';
              extractMediaUrls(fsrc, doc);
              extractMediaUrls(fdata, doc);
              try {
                extractMediaUrls(
                  decodeURIComponent(fsrc + ' ' + fdata), doc);
              } catch (e) {
              }
            } catch (e) {
            }
          }

          // a[href] 媒体直链（下载按钮类）
          var anchors = doc.querySelectorAll(
            'a[href*=".mp4"], a[href*=".m3u8"], a[href*=".mpd"], ' +
            'a[href*=".webm"], a[href*=".mp3"], a[href*=".m4a"]');
          for (var ai = 0; ai < anchors.length && ai < 32; ai++) {
            addUrl(anchors[ai].href, doc);
          }

          // 内联 script 配置（播放器 JSON），累计有界
          var scripts = doc.querySelectorAll('script:not([src])');
          var budget = 512 * 1024;
          for (var si = 0; si < scripts.length && budget > 0; si++) {
            try {
              var stext = scripts[si].textContent || '';
              if (stext.length < 16) {
                continue;
              }
              if (stext.length > budget) {
                stext = stext.slice(0, budget);
              }
              budget -= stext.length;
              if (stext.indexOf('.mp4') !== -1 ||
                  stext.indexOf('.m3u8') !== -1 ||
                  stext.indexOf('.mpd') !== -1 ||
                  stext.indexOf('.webm') !== -1 ||
                  stext.indexOf('.mp3') !== -1 ||
                  stext.indexOf('.m4a') !== -1) {
                extractMediaUrls(stext, doc);
              }
              if (embeddedCount >= 24) {
                return;
              }
            } catch (e) {
            }
          }

          // 播放器局部 HTML（video 祖先 3 层，有界）
          var vids = doc.querySelectorAll('video,audio');
          for (var vi = 0; vi < vids.length && vi < 4; vi++) {
            try {
              var node = vids[vi];
              for (var d = 0; d < 3 && node; d++) {
                node = node.parentElement;
              }
              if (node && node.outerHTML &&
                  node.outerHTML.length <= 128 * 1024) {
                extractMediaUrls(node.outerHTML, doc);
              }
            } catch (e) {
            }
          }

          // 仍无候选且页面不大时扫 body innerHTML（节流已限频）
          if (urls.length === 0 && doc.body && doc.body.innerHTML &&
              doc.body.innerHTML.length <= 800 * 1024) {
            extractMediaUrls(doc.body.innerHTML, doc);
          }
        } catch (e) {
        }
      }

      function scanPageAssets(doc) {
        try {
          var metas = doc.querySelectorAll(
            'meta[property="og:image"], meta[property="og:image:url"], ' +
            'meta[property="og:image:secure_url"], meta[name="twitter:image"]');
          for (var mi = 0; mi < metas.length && mi < 4; mi++) {
            var msrc = metas[mi].getAttribute('content') || '';
            if (!/(logo|icon|avatar|profile_images|sprite|favicon|placeholder|blank|tracking|pixel|screenshot-thumbnails|thumbnail-drive)/i.test(msrc)) {
              addUrl(msrc, doc);
            }
          }
          var imgs = doc.querySelectorAll('img');
          var imgAdded = 0;
          for (var ii = 0; ii < imgs.length && ii < 300 && imgAdded < 12; ii++) {
            try {
              var img = imgs[ii];
              var nw = img.naturalWidth || 0;
              var nh = img.naturalHeight || 0;
              if (nw > 0 && nh > 0 && Math.max(nw, nh) < 200) {
                continue;
              }
              var src = img.currentSrc || img.src ||
                img.getAttribute('data-src') ||
                img.getAttribute('data-original') || '';
              if (!src || /^(data:|blob:)/i.test(src)) {
                continue;
              }
              var ipath = src.split(/[?#]/)[0].toLowerCase();
              if (/(logo|icon|avatar|profile_images|sprite|favicon|placeholder|blank|tracking|pixel|app[_-]?download|download[_-]?(tab|btn|button|icon|app|banner)|[_\/-]tab@|qrcode|app[_-]?icon|badge)/.test(ipath)) {
                continue;
              }
              if (/\.(jpg|jpeg|png|gif|webp|avif|bmp)$/.test(ipath) ||
                  nw >= 400) {
                var beforeImg = urls.length;
                addUrl(src, doc);
                if (urls.length > beforeImg) {
                  imgAdded++;
                }
              }
            } catch (e) {}
          }
          // GitHub Releases 资产在折叠 details 的延迟片段里，先展开触发加载，
          // 后续轮询即可扫到 .hap/.apk（静态 DOM 只有源码 zip/gz）
          try {
            var detailsList = doc.querySelectorAll('details:not([open])');
            for (var di = 0; di < detailsList.length && di < 8; di++) {
              if (detailsList[di].querySelector('include-fragment')) {
                detailsList[di].open = true;
              }
            }
          } catch (e) {}
          var anchors = doc.querySelectorAll('a[href]');
          var fileAdded = 0;
          // 安装包优先两遍扫，锚点上限放宽（Releases 页资产在 500 个链接之后）
          for (var pass = 0; pass < 2 && fileAdded < 24; pass++) {
            for (var ai = 0; ai < anchors.length && ai < 3000 && fileAdded < 24; ai++) {
              try {
                var href = anchors[ai].href || '';
                var apath = href.split(/[?#]/)[0].toLowerCase();
                var isInstaller = /\.(apk|hap|apks|aab|xapk|apkm|ipa|app|hsp|har|exe|dmg|msi|pkg|deb|rpm|appimage|msix|appx|msixbundle|appxbundle|flatpak|snap)$/.test(apath) ||
                  apath.indexOf('/releases/download/') >= 0;
                var isArchive = /\.(zip|rar|7z|tar|gz|bz2|xz|tgz|iso)$/.test(apath) &&
                  apath.indexOf('/archive/refs/tags/') < 0;
                if ((pass === 0 && isInstaller) || (pass === 1 && isArchive)) {
                  var beforeFile = urls.length;
                  addUrl(href, doc);
                  if (urls.length > beforeFile) {
                    fileAdded++;
                  }
                }
              } catch (e) {}
            }
          }
        } catch (e) {
        }
      }

      function scanWindow(win, depth) {
        try {
          var doc = win.document;

          if (!doc) {
            return;
          }

          scanVideos(doc);
          scanResources(win, doc);
          clickPlayButton(win, doc);
          if (depth === 0) {
            scanPageAssets(doc);
          }
          if (depth === 0 && urls.length === 0) {
            scanEmbeddedMedia(doc);
          }

          if (depth >= 5) {
            return;
          }

          var frames = doc.querySelectorAll('iframe');

          for (var i = 0; i < frames.length; i++) {
            try {
              var frame = frames[i];

              if (frame.contentDocument && frame.contentWindow) {
                scanWindow(frame.contentWindow, depth + 1);
              }
            } catch (e) {
            }
          }
        } catch (e) {
        }
      }

      try {
        scanWindow(window, 0);
      } catch (e) {
      }

      // SNIFF_SCRIPT：替换原 return JSON.stringify(...) 段。
      // 以下为注入 WebView 页面执行的 JavaScript。

      var title = '';
      var challenge = false;
      var challengeEvidence = '';
      var readyState = '';
      var normalContent = false;
      var docUrl = '';
      var bodyTextLength = 0;
      var challengeWeak = '';

      try {
        title = String(document.title || '').trim();
        readyState = String(document.readyState || '');
        try {
          docUrl = String(location.href || '').slice(0, 160);
        } catch (eUrl) {
        }

        var lowerTitle = title.toLowerCase();
        var titleHit =
          lowerTitle.indexOf('just a moment') !== -1 ||
          lowerTitle.indexOf('checking your browser') !== -1 ||
          lowerTitle.indexOf('verifying you are human') !== -1 ||
          lowerTitle.indexOf('security verification') !== -1 ||
          lowerTitle.indexOf('attention required') !== -1 ||
          lowerTitle.indexOf('please wait') !== -1 ||
          lowerTitle.indexOf('403 forbidden') !== -1 ||
          lowerTitle.indexOf('403 - forbidden') !== -1 ||
          lowerTitle.indexOf('access denied') !== -1 ||
          lowerTitle.indexOf('请稍候') !== -1 ||
          lowerTitle.indexOf('正在验证') !== -1 ||
          lowerTitle.indexOf('安全验证') !== -1 ||
          lowerTitle.indexOf('請稍候') !== -1 ||
          lowerTitle.indexOf('正在驗證') !== -1 ||
          lowerTitle.indexOf('安全驗證') !== -1;

        // r720：现代 CF 托管挑战标记分级。强 DOM 直接命中；
        // challenge-platform 脚本/_cf_chl_opt 须组合命中；
        // Turnstile 组件只作弱信号，不单独判挑战（正常页也有）。
        var challengeDom = !!document.querySelector(
          '#challenge-form, #cf-challenge-running, ' +
          '#challenge-running, #challenge-stage, ' +
          '#cf-challenge-body, #challenge-error-title, ' +
          '#challenge-error-text, #cf-please-wait, ' +
          '.cf-browser-verification');
        var challengeScript = !!document.querySelector(
          'script[src*="/cdn-cgi/challenge-platform/"]');
        var challengeOpt = false;
        try {
          challengeOpt = typeof window._cf_chl_opt !== 'undefined';
        } catch (eOpt) {
        }
        var bodyText = '';
        try {
          bodyText = String(
            (document.body && document.body.innerText) || ''
          ).slice(0, 4000).toLowerCase();
        } catch (eBody) {
        }
        var textHit =
          bodyText.indexOf('verify you are human') !== -1 ||
          bodyText.indexOf('verifying you are human') !== -1 ||
          bodyText.indexOf('checking if the site connection is secure') !== -1 ||
          bodyText.indexOf('needs to review the security of your connection') !== -1 ||
          bodyText.indexOf('enable javascript and cookies to continue') !== -1 ||
          bodyText.indexOf('performing security verification') !== -1 ||
          bodyText.indexOf('验证您是真人') !== -1 ||
          bodyText.indexOf('驗證您是真人') !== -1;
        // r721：容器存在不等于挑战已过（CF 挑战页也有 main）。
        // 须有媒体元素，或正文足够长且无挑战脚本/DOM。
        normalContent = !challengeDom &&
          (!!document.querySelector('video, audio') ||
           (!challengeScript &&
            !!document.querySelector('[data-video-id]')) ||
           (!challengeScript && !challengeOpt &&
            bodyText.length > 500 &&
            !!document.querySelector('main article, main, article')));

        if (challengeDom) {
          challenge = true;
          challengeEvidence = 'dom';
        } else if (challengeOpt && challengeScript && !normalContent) {
          challenge = true;
          challengeEvidence = 'opt+script';
        } else if (titleHit && (textHit || challengeScript || challengeOpt)) {
          challenge = true;
          challengeEvidence = 'title+combo';
        } else if (textHit && challengeScript && !normalContent) {
          challenge = true;
          challengeEvidence = 'text+script';
        } else if (titleHit && !normalContent) {
          // 旧口径保留：强标题且无正常内容仍判挑战。
          challenge = true;
          challengeEvidence = 'title';
        } else if (challengeScript && !normalContent &&
          bodyText.length < 500) {
          // challenge-platform 脚本只出现在 CF 挑战页（Turnstile 是
          // challenges.cloudflare.com 另一域名）；标题未就绪时也判挑战。
          challenge = true;
          challengeEvidence = 'script-only';
        }
        bodyTextLength = bodyText.length;
        challengeWeak =
          (challengeDom ? 'dom ' : '') +
          (challengeScript ? 'script ' : '') +
          (challengeOpt ? 'opt ' : '') +
          (titleHit ? 'title ' : '') +
          (textHit ? 'text' : '');
        challengeWeak = challengeWeak.trim();
      } catch (e) {
        title = '';
        challenge = false;
        challengeEvidence = '';
      }

      var playbackCandidates = [];
      var playbackRequests = 0;
      var playbackAfterSwitch = 0;
      var playbackDiag = '';
      var playbackHooked = false;
      var playbackPerformanceCount = 0;

      try {
        playbackHooked = window.__onedmPlaybackHook689 === true;
      } catch (e) {
        playbackHooked = false;
      }

      try {
        var playbackSnapshot = window.__onedmPlayback689;

        if (playbackSnapshot && typeof playbackSnapshot === 'object') {
          try {
            var playbackRequestList = playbackSnapshot.requests;

            if (Array.isArray(playbackRequestList)) {
              // B-M148：优先累计计数（requests 已限长32）。
              playbackRequests =
                typeof playbackSnapshot.requestTotal === 'number' &&
                Number.isFinite(playbackSnapshot.requestTotal)
                  ? playbackSnapshot.requestTotal
                  : playbackRequestList.length;

              for (var pri = 0; pri < playbackRequestList.length; pri++) {
                try {
                  var playbackRequest = playbackRequestList[pri];

                  if (!playbackRequest ||
                      typeof playbackRequest !== 'object') {
                    continue;
                  }

                  var playbackPhase = playbackRequest.phase;

                  // 兼容 afterSwitch、after-switch、after_switch。
                  if (typeof playbackPhase === 'string' &&
                      playbackPhase.toLowerCase().replace(/[-_]/g, '') === 'afterswitch') {
                    playbackAfterSwitch++;
                  }
                  if (typeof playbackSnapshot.afterSwitchTotal === 'number' &&
                      Number.isFinite(playbackSnapshot.afterSwitchTotal)) {
                    playbackAfterSwitch = playbackSnapshot.afterSwitchTotal;
                  }
                } catch (e) {
                }
              }
            }
          } catch (e) {
            playbackRequests = 0;
            playbackAfterSwitch = 0;
          }

          try {
            if (typeof playbackSnapshot.diag === 'string') {
              playbackDiag = playbackSnapshot.diag.slice(0, 900);
            }
          } catch (e) {
            playbackDiag = '';
          }

          try {
            var playbackStreamList = playbackSnapshot.streams;

            if (Array.isArray(playbackStreamList)) {
              for (var psi = 0;
                   psi < playbackStreamList.length && playbackCandidates.length < 32;
                   psi++) {
                try {
                  var playbackStream = playbackStreamList[psi];

                  if (!playbackStream ||
                      typeof playbackStream !== 'object') {
                    continue;
                  }

                  var playbackUrl = playbackStream.url;

                  if (typeof playbackUrl !== 'string' ||
                      !/^https?:\\/\\//i.test(playbackUrl)) {
                    continue;
                  }

                  var playbackWidth =
                    typeof playbackStream.width === 'number' &&
                    Number.isFinite(playbackStream.width) &&
                    playbackStream.width >= 0
                      ? playbackStream.width
                      : 0;

                  var playbackHeight =
                    typeof playbackStream.height === 'number' &&
                    Number.isFinite(playbackStream.height) &&
                    playbackStream.height >= 0
                      ? playbackStream.height
                      : 0;

                  var playbackBandwidth =
                    typeof playbackStream.bandwidth === 'number' &&
                    Number.isFinite(playbackStream.bandwidth) &&
                    playbackStream.bandwidth >= 0
                      ? playbackStream.bandwidth
                      : 0;

                  var playbackField =
                    typeof playbackStream.field === 'string'
                      ? playbackStream.field.slice(0, 120)
                      : '';

                  playbackCandidates.push({
                    url: playbackUrl,
                    width: playbackWidth,
                    height: playbackHeight,
                    bandwidth: playbackBandwidth,
                    field: playbackField
                  });
                } catch (e) {
                }
              }
            }
          } catch (e) {
            playbackCandidates = [];
          }
        }
      } catch (e) {
        playbackCandidates = [];
        playbackRequests = 0;
        playbackAfterSwitch = 0;
        playbackDiag = '';
      }

      try {
        if (typeof performance !== 'undefined' &&
            typeof performance.getEntriesByType === 'function') {
          var playbackEntries = performance.getEntriesByType('resource');

          for (var pei = 0; pei < playbackEntries.length; pei++) {
            try {
              var playbackEntry = playbackEntries[pei];

              if (!playbackEntry ||
                  typeof playbackEntry.name !== 'string') {
                continue;
              }

              var playbackEntryUrl = new URL(
                playbackEntry.name,
                document.baseURI
              );

              if (playbackEntryUrl.pathname.indexOf('/playback') !== -1) {
                playbackPerformanceCount++;
              }
            } catch (e) {
            }
          }
        }
      } catch (e) {
        playbackPerformanceCount = 0;
      }

      return JSON.stringify({
        urls: urls,
        duration: duration,
        ready: ready,
        title: title,
        challenge: challenge,
        challengeEvidence: challengeEvidence,
        readyState: readyState,
        normalContent: normalContent,
        qualityAttempted: qualityAttempted,
        videoWidth: videoWidth,
        videoHeight: videoHeight,
        playbackCandidates: playbackCandidates,
        playbackRequests: playbackRequests,
        playbackAfterSwitch: playbackAfterSwitch,
        playbackDiag: playbackDiag,
        playbackHooked: playbackHooked,
        playbackPerformanceCount: playbackPerformanceCount,
        videoCount: videoCount,
        iframeCount: iframeCount,
        perfTotal: perfTotal,
        embeddedCount: embeddedCount,
        docUrl: docUrl,
        bodyTextLength: bodyTextLength,
        challengeWeak: challengeWeak
      });
    })();
  `;
  private static readonly BOOST_SCRIPT: string = `
(() => {
  const result = {
    innerW: 0, innerH: 0, screenW: 0, screenH: 0, dpr: 1,
    videoRectW: 0, videoRectH: 0, videoWidth: 0, videoHeight: 0,
    mseHevc: false, playbackCount: 0
  };
  try {
    result.innerW = window.innerWidth;
    result.innerH = window.innerHeight;
    result.screenW = window.screen.width;
    result.screenH = window.screen.height;
    result.dpr = window.devicePixelRatio || 1;
  } catch (_) {}
  try {
    const videos = document.querySelectorAll('video,audio');
    const count = Math.min(videos.length, 64);
    // B-M163：放大前按可见面积定主视频，高度只报主视频。
    let mainIndex = -1;
    let mainArea = -1;
    let mainDuration = 0;
    for (let mi = 0; mi < count; mi++) {
      try {
        const mr = videos[mi].getBoundingClientRect();
        const mw = Math.max(0, Math.min(mr.right, window.innerWidth) -
          Math.max(0, mr.left));
        const mh = Math.max(0, Math.min(mr.bottom, window.innerHeight) -
          Math.max(0, mr.top));
        const mArea = mw * mh;
        const mDur = Number.isFinite(videos[mi].duration) &&
          videos[mi].duration > 0 ? videos[mi].duration : 0;
        if (mArea > mainArea ||
            (mArea === mainArea && mArea > 0 && mDur > mainDuration)) {
          mainArea = mArea;
          mainDuration = mDur;
          mainIndex = mi;
        }
      } catch (_) {}
    }
    const visited = new Set();
    for (let i = 0; i < count; i++) {
      try {
        const video = videos[i];
        let node = video;
        for (let depth = 0; node && depth <= 4; depth++) {
          if (!visited.has(node)) {
            visited.add(node);
            const style = node.style;
            style.setProperty('width', '1920px', 'important');
            style.setProperty('height', '1080px', 'important');
            style.setProperty('min-width', '1920px', 'important');
            style.setProperty('min-height', '1080px', 'important');
            style.setProperty('max-width', 'none', 'important');
            style.setProperty('max-height', 'none', 'important');
          }
          node = node.parentElement;
        }
        try {
          video.muted = true;
          video.playbackRate = 2;
          const promise = video.play();
          if (promise && typeof promise.catch === 'function') {
            promise.catch(() => {});
          }
        } catch (_) {}
        try {
          const duration = video.duration;
          const current = video.currentTime;
          if (!video.hasAttribute('data-boost-seeked') &&
              Number.isFinite(duration) && duration > 60 &&
              Number.isFinite(current)) {
            video.currentTime = Math.min(duration - 5, current + 30);
            video.setAttribute('data-boost-seeked', '1');
          }
        } catch (_) {}
        if (i === mainIndex) {
          const rect = video.getBoundingClientRect();
          result.videoRectW = rect.width;
          result.videoRectH = rect.height;
          result.videoWidth = video.videoWidth;
          result.videoHeight = video.videoHeight;
        }
      } catch (_) {}
    }
  } catch (_) {}
  try {
    if (typeof MediaSource !== 'undefined' &&
        typeof MediaSource.isTypeSupported === 'function') {
      result.mseHevc = [
        'video/mp4; codecs="hvc1.1.6.L93.B0"',
        'video/mp4; codecs="hev1.1.6.L93.B0"',
        'video/mp4; codecs="hvc1"',
        'video/mp4; codecs="hev1"'
      ].some(type => {
        try { return MediaSource.isTypeSupported(type); } catch (_) { return false; }
      });
    }
  } catch (_) {}
  try {
    const entries = performance.getEntriesByType('resource');
    for (let i = 0; i < entries.length; i++) {
      try {
        const path = new URL(entries[i].name, document.baseURI).pathname;
        if (path.includes('/api/videos/') && path.includes('/playback')) {
          result.playbackCount++;
        }
      } catch (_) {}
    }
  } catch (_) {}
  return JSON.stringify(result);
})();
  `;
  private static readonly QUALITY_SCRIPT: string = `
(function () {
  try {
    var SELECTOR = [
      '[class*="quality" i]', '[class*="setting" i]', '[class*="gear" i]',
      '[aria-label*="quality" i]', '[aria-label*="画质"]',
      '[aria-label*="清晰度"]', '[aria-label*="设置"]',
      '[title*="quality" i]', '[title*="画质"]',
      '[data-quality]', '[data-resolution]',
      '[role="menuitem"]', '[role="option"]', 'button', 'li'
    ].join(',');
    var MAX_CHECKS = 700;
    var checked = 0;
    var roots = [];
    var videos = document.querySelectorAll('video');
    var completed = false;
    var re2160 = /(?:^|[^0-9])2160(?:p|P)?(?![0-9])|(?:^|[^a-z0-9])4\\s*k(?![a-z0-9])/i;
    var re1080 = /(?:^|[^0-9])1080(?:p|P)?(?![0-9])/i;
    var reQuality = /quality|resolution|画质|清晰度|分辨率/i;
    var reSetting = /setting|gear|设置|齿轮/i;
    function addRoot(node) {
      if (!node || node === document.body || node === document.documentElement) return;
      if (roots.indexOf(node) === -1) roots.push(node);
    }
    for (var depth = 1; depth <= 5; depth++) {
      for (var v = 0; v < videos.length && checked < 60; v++) {
        var parent = videos[v];
        for (var d = 0; d < depth && parent; d++) parent = parent.parentElement;
        if (parent && parent !== document.body && parent !== document.documentElement) {
          checked++;
          addRoot(parent);
        }
      }
    }
    function attr(el, name) { return el.getAttribute(name) || ''; }
    function visible(el, option) {
      try {
        if (!el || !el.isConnected || el.disabled ||
            attr(el, 'aria-disabled') === 'true') return false;
        var rect = el.getBoundingClientRect();
        if (rect.width <= 0 || rect.height <= 0) return false;
        var style = window.getComputedStyle(el);
        if (style.display === 'none' || style.visibility === 'hidden' ||
            style.visibility === 'collapse') return false;
        if (option) return true;
        return style.opacity !== '0' && style.pointerEvents !== 'none' &&
          rect.bottom > 0 && rect.right > 0 &&
          rect.top < window.innerHeight && rect.left < window.innerWidth;
      } catch (_) { return false; }
    }
    function clickNode(el) {
      try {
        if (!el || !el.isConnected) return false;
        if (typeof el.click === 'function') { el.click(); return true; }
        el.dispatchEvent(new MouseEvent('click', {
          bubbles: true, cancelable: true, view: window
        }));
        return true;
      } catch (_) { return false; }
    }
    function inspect(el, result, allowMenu, allowOption, strictOption) {
      try {
        var dq = attr(el, 'data-quality');
        var dr = attr(el, 'data-resolution');
        var title = attr(el, 'title');
        var aria = attr(el, 'aria-label');
        var cls = attr(el, 'class');
        var role = attr(el, 'role');
        var text = (el.textContent || '').replace(/\\s+/g, ' ').trim();
        if (text.length > 100) text = '';
        var explicit = [dq, dr, title, aria].join(' ');
        var label = [explicit, text].join(' ');
        var entry = [title, aria, cls, text].join(' ');
        var has2160 = re2160.test(label);
        var has1080 = re1080.test(label);
        var isOption = !!dq || !!dr || role === 'menuitem' ||
          role === 'option' || el.tagName === 'LI';
        // B-M157：全文档选项须在菜单/弹层容器内，推荐区文本不算选项。
        var optionContext = !strictOption || !!el.closest(
          '[role="menu"],[role="listbox"],[role="dialog"]') ||
          /menu|popup|dropdown|quality|setting|画质|清晰度/.test(
            (cls + ' ' + attr(el, 'id')).toLowerCase());
        if (allowOption && optionContext && has2160 !== has1080) {
          var quality = has2160 ? 2160 : 1080;
          var isContainer = !isOption && el.tagName !== 'BUTTON' &&
            !re2160.test(explicit) && !re1080.test(explicit) &&
            el.childElementCount > 2;
          if (!isContainer && visible(el, true)) {
            var score = quality * 100;
            if (dq || dr) score += 40;
            if (role === 'menuitem' || role === 'option') score += 30;
            if (el.tagName === 'LI') score += 20;
            if (el.tagName === 'BUTTON') score += 10;
            if (/^(?:2160p?|1080p?|4\\s*k)$/i.test(text)) score += 15;
            if (score > result.score) {
              result.score = score;
              result.option = el;
              result.quality = quality;
            }
            return;
          }
        }
        if (!allowMenu) return;
        var menuScore = 0;
        if (reQuality.test(entry)) menuScore = 30;
        else if (reSetting.test(entry)) menuScore = 20;
        if (menuScore > 0 && visible(el, false)) {
          if (el.tagName === 'BUTTON' || role === 'button') menuScore += 15;
          if (reQuality.test(title + ' ' + aria)) menuScore += 10;
          if (attr(el, 'aria-haspopup')) menuScore += 5;
          if (menuScore > result.menuScore) {
            result.menuScore = menuScore;
            result.menu = el;
          }
        }
      } catch (_) {}
    }
    function createResult() {
      return { option: null, quality: 0, score: -1, menu: null, menuScore: -1 };
    }
    function scan(root, result, seen, limit, allowMenu, allowOption, strictOption) {
      if (!root || checked >= limit || checked >= MAX_CHECKS) return;
      try {
        var nodes = root.querySelectorAll(SELECTOR);
        for (var i = 0; i < nodes.length; i++) {
          if (checked >= limit || checked >= MAX_CHECKS) break;
          var el = nodes[i];
          if (seen.has(el)) continue;
          seen.add(el);
          checked++;
          inspect(el, result, allowMenu, allowOption, strictOption);
        }
      } catch (_) {}
    }
    function scanPlayers(result, seen, limit, allowMenu, allowOption, strictOption) {
      for (var i = 0; i < roots.length; i++) {
        if (checked >= limit || checked >= MAX_CHECKS) break;
        scan(roots[i], result, seen, limit, allowMenu, allowOption, strictOption);
      }
    }
    function selectOption(result) {
      if (result.option && clickNode(result.option)) {
        completed = true;
        return result.quality === 2160 ? 'clicked-2160' : 'clicked-1080';
      }
      return '';
    }
    function retry(limit) {
      try {
        if (completed || checked >= MAX_CHECKS) return;
        var result = createResult();
        var seen = new Set();
        scanPlayers(result, seen, limit, false, true, false);
        if (!selectOption(result)) {
          // B-M155：Portal 菜单挂在 document.body 下，retry 补全文档
          // 严格选项扫描（B-M157 容器约束防推荐区误点）。
          var docResult = createResult();
          scan(document, docResult, seen, limit, false, true, true);
          selectOption(docResult);
        }
      } catch (_) {}
    }
    function tryPlayerApi(player) {
      if (!player) return false;
      var list = null;
      try {
        if (player.options && Array.isArray(player.options.quality)) {
          list = player.options.quality;
        } else if (player.option && Array.isArray(player.option.quality)) {
          list = player.option.quality;
        } else if (Array.isArray(player.qualities)) {
          list = player.qualities;
        }
        if (list && typeof player.switchQuality === 'function') {
          // B-M156：先找 2160 档，没有再退 1080，不再只切 1080。
          var idx2160 = -1;
          var idx1080 = -1;
          for (var i = 0; i < list.length && checked < MAX_CHECKS; i++) {
            checked++;
            var item = list[i];
            if (!item) continue;
            var name = typeof item === 'object'
              ? [item.name, item.label, item.height, item.resolution,
                 item.quality].join(' ')
              : String(item);
            if (idx2160 < 0 && re2160.test(name)) idx2160 = i;
            if (idx1080 < 0 && re1080.test(name)) idx1080 = i;
          }
          if (idx2160 >= 0 && player.switchQuality(idx2160) !== false) {
            return true;
          }
          if (idx1080 >= 0 && player.switchQuality(idx1080) !== false) {
            return true;
          }
        }
      } catch (_) {}
      try {
        if (typeof player.setQuality === 'function' &&
            player.setQuality(1080) !== false) return true;
      } catch (_) {}
      try {
        if (typeof player.quality === 'function' &&
            player.quality(1080) !== false) return true;
      } catch (_) {}
      try {
        if (!list && typeof player.switchQuality === 'function' &&
            player.switchQuality(1080) !== false) return true;
      } catch (_) {}
      return false;
    }
    function tryApis() {
      try {
        if (typeof window.artplayer !== 'undefined' &&
            tryPlayerApi(window.artplayer)) return true;
      } catch (_) {}
      try {
        if (typeof window.dp !== 'undefined' &&
            tryPlayerApi(window.dp)) return true;
      } catch (_) {}
      try {
        if (typeof window.player !== 'undefined' &&
            tryPlayerApi(window.player)) return true;
      } catch (_) {}
      try {
        if (typeof window.videojs !== 'undefined' && window.videojs &&
            typeof window.videojs.getPlayers === 'function') {
          var players = window.videojs.getPlayers();
          if (players) {
            var keys = Object.keys(players);
            for (var i = 0; i < keys.length && checked < MAX_CHECKS; i++) {
              checked++;
              if (tryPlayerApi(players[keys[i]])) return true;
            }
          }
        }
      } catch (_) {}
      return false;
    }
    var result = createResult();
    var seen = new Set();
    scanPlayers(result, seen, 300, true, true, false);
    var status = selectOption(result);
    if (status) return status;
    var playerMenu = result.menu;
    var documentResult = createResult();
    // B-M157：全文档首轮只找菜单不点选项，推荐区 1080p 不抢先。
    scan(document, documentResult, seen, 420, true, false, true);
    var menu = playerMenu || documentResult.menu;
    if (!menu) {
      // 无菜单可开时才全文档严格选项兜底。
      var fallbackResult = createResult();
      scan(document, fallbackResult, seen, 560, false, true, true);
      status = selectOption(fallbackResult);
      if (status) return status;
    }
    if (menu && clickNode(menu)) {
      setTimeout(function () { retry(560); }, 500);
      setTimeout(function () { retry(700); }, 1200);
      return 'menu-opened';
    }
    if (tryApis()) return 'api-1080';
    return 'not-found';
  } catch (_) {
    return 'error';
  }
})();
  `;

  /**
   * 通用嗅探：载入页面并轮询收集媒体 URL。
   * timeoutMs 为总预算（suspectChallenge 时先按 8 秒短预算跑，确认
   * challenge 后再延长）；宿主被占用/无控制器/预算非法时直接返回空结果。
   */
  static async sniff(pageUrl: string, timeoutMs: number = 20000,
    suspectChallenge: boolean = false): Promise<GenericPageSniffResult> {
    const urls: string[] = [];
    const seen: Set<string> = new Set<string>();
    const result: GenericPageSniffResult = new GenericPageSniffResult();
    result.urls = urls;
    result.playbackCandidates = [];
    if (GenericPageSniff.sniffOwner !== 0) {
      logWarn(`[GenericPageSniff] B-H16 busy skip owner=${GenericPageSniff.sniffOwner}`);
      return result;
    }
    GenericPageSniff.sniffOwnerSeq = GenericPageSniff.sniffOwnerSeq + 1;
    const owner: number = GenericPageSniff.sniffOwnerSeq;
    GenericPageSniff.sniffOwner = owner;
    const challengeReloadWaitMs: number = 6000;
    let host: string = '';
    let blankOnDone: boolean = false;
    let restoreController: webview.WebviewController | null = null;
    let hasManifest: boolean = false;
    let hasMp4: boolean = false;
    let qualitySwitchStarted: boolean = false;
    let qualityAttempted: boolean = false;
    let qualityCollectDeadline: number = 0;
    let boostAttempted: boolean = false;
    let boostResult: GenericBoostResult | null = null;
    let qualityResultText: string = '';
    let countBeforeSwitch: number = 0;
    let challengeWait: boolean = false;
    let challengeWaitSince: number = 0;
    let challengeDocument: boolean = false;
    let challengeActive: boolean = false;
    let challengeSeen: boolean = false;
    let challengeCleared: boolean = false;
    let clearStreak: number = 0;
    let lastSuspectLogAt: number = 0;
    let videoCount: number = 0;
    let iframeCount: number = 0;
    let perfTotal: number = 0;
    let embeddedCount: number = 0;
    let reloaded: boolean = false;
    let playbackReloadArmed: boolean = true;
    let playbackReloaded: boolean = false;
    let beforeSwitchRequests: number = -1;
    let earlyArmed: boolean = false;
    let pollParsedCount: number = 0;
    let loadCompleted: boolean = false;
    let loadMs: number = -1;
    let pollCount: number = 0;
    let meaningfulDoc: boolean = false;
    let emptyDocExit: boolean = false;
    let lastPollLogAt: number = 0;
    let lastDocTitle: string = '';
    let lastDocUrl: string = '';
    let uaApplied: boolean = false;
    try {
      if (!SniffHost.hasController()) {
        return result;
      }
      if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) {
        return result;
      }
      const controller: webview.WebviewController | null = SniffHost.getController();
      if (controller === null) {
        return result;
      }
      const startAt: number = Date.now();
      let deadline: number = startAt + (suspectChallenge ? 8000 : timeoutMs);
      if (suspectChallenge) {
        challengeWait = true;
        challengeWaitSince = startAt;
      }
      host = hostnameOf(pageUrl);
      logInfo(`[GenericPageSniff] trigger host=${host} timeoutMs=${deadline - startAt} suspectChallenge=${suspectChallenge}`);
      blankOnDone = true;
      restoreController = controller;
      const uaMode: string = GenericPageSniff.applyBrowserUa(controller, pageUrl);
      uaApplied = true;
      SniffHost.armEarlyScript(GenericPageSniff.PLAYBACK_HOOK_SCRIPT, host);
      earlyArmed = true;
      let remainMs: number = deadline - Date.now();
      if (remainMs <= 0) {
        return result;
      }
      let loaded: boolean = false;
      // r785 P2：载页改 loadPageEarly（文档上下文就绪即放行进轮询，
      // 不等整页子资源；轮询/挑战/质量阶段仍按原 deadline 收尾，
      // 重定向不命中时提前放行不触发、退回等待者原口径）。
      // 挑战页（如 Cloudflare Just a moment）onPageEnd 可能永不触发，
      // loadPage 等满预算会让轮询/挑战检测根本跑不起来（2026-12-20
      // 18jav 真机：20 秒全耗在载页、challengeSeen=false）。
      // 载页等待封顶 5 秒，超时也进轮询看文档；注意 withTimeout 只是
      // 竞速放行，底层 loadPage 仍占导航锁（最长 25 秒），超时后再
      // 发起的 retry/reload 只会在锁后排队、白耗预算，故仅快速失败
      // （HTTP 错误等 failWaiter 提前结算）才走 native UA 重试。
      const loadCapMs: number = Math.max(0,
        Math.min(remainMs, 5000, remainMs - 4000));
      const loadStartAt: number = Date.now();
      try {
        loaded = await GenericPageSniff.withTimeout(
          SniffHost.loadPageEarly(pageUrl), loadCapMs, false);
      } catch (e) {
        loaded = false;
      }
      loadMs = Date.now() - loadStartAt;
      logInfo(`[GenericPageSniff] load host=${host} loaded=${loaded} loadMs=${loadMs} capMs=${loadCapMs} uaMode=${uaMode}`);
      const loadTimedOut: boolean = !loaded && loadMs >= loadCapMs - 500;
      if (!loaded && uaMode === 'custom' && !loadTimedOut &&
        deadline - Date.now() > 6000) {
        logWarn(`[GenericPageSniff] r683 load failed mode=custom retry=native host=${host}`);
        try {
          controller.setCustomUserAgent('');
          remainMs = deadline - Date.now();
          const retryCapMs: number = Math.max(0,
            Math.min(remainMs, 4000, remainMs - 4000));
          if (retryCapMs > 0) {
            loaded = await GenericPageSniff.withTimeout(
              SniffHost.loadPageEarly(pageUrl), retryCapMs, false);
          }
        } catch (e) {
          loaded = false;
        }
        if (loaded) {
          try {
            SettingsStore.getInstance().setUaModeForUrl(pageUrl, 'native');
            logInfo(`[GenericPageSniff] r683 retry=native ok remembered host=${host}`);
          } catch (e) {
            logWarn(`[GenericPageSniff] r683 retry=native ok remember failed host=${host}`);
          }
        } else {
          logWarn(`[GenericPageSniff] r683 retry=native failed host=${host}`);
        }
      }
      loadCompleted = loaded;
      if (Date.now() >= deadline) {
        return result;
      }
      if (!loaded) {
        challengeWait = true;
        challengeWaitSince = Date.now();
        logWarn(`[GenericPageSniff] r684 challenge-wait host=${host} reason=load-failed remainingMs=${deadline - challengeWaitSince}`);
      }
      if (deadline - Date.now() > 0) {
        await SniffHost.runPlaybackJavaScript(GenericPageSniff.PLAYBACK_HOOK_SCRIPT,
          Math.min(1500, deadline - Date.now()));
      }
      const hookAt: number = Date.now();
      const mp4QualityAt: number = Math.min(deadline, hookAt + 4000);
      while (Date.now() < deadline) {
        if (GenericPageSniff.cancelOwner === owner) {
          logInfo(`[GenericPageSniff] cancelled host=${host} polls=${pollCount}`);
          break;
        }
        const pollStartAt: number = Date.now();
        const pollRemainMs: number = deadline - pollStartAt;
        if (pollRemainMs <= 0) {
          break;
        }
        pollCount = pollCount + 1;
        try {
          // 单轮注入封顶 2.5 秒：页面未提交/JS 队列堵住时不吃光预算。
          const raw: string = await GenericPageSniff.withTimeout(
            controller.runJavaScript(GenericPageSniff.SNIFF_SCRIPT),
            Math.min(pollRemainMs, 2500), '');
          const parsed: GenericSniffParseResult | null =
            GenericPageSniff.parseResult(raw);
          if (parsed !== null) {
            pollParsedCount = pollParsedCount + 1;
            lastDocTitle = parsed.title;
            lastDocUrl = parsed.docUrl;
            if (parsed.title.length > 0 || parsed.normalContent ||
              parsed.challenge || parsed.videoCount > 0 ||
              parsed.iframeCount > 0 || parsed.perfTotal > 0 ||
              parsed.embeddedCount > 0 || parsed.urls.length > 0 ||
              parsed.bodyTextLength > 500) {
              meaningfulDoc = true;
            }
            if (pollParsedCount <= 3 ||
              Date.now() - lastPollLogAt >= 4000) {
              lastPollLogAt = Date.now();
              logInfo(`[GenericPageSniff] poll host=${host} n=${pollCount} elapsedMs=${Date.now() - startAt} title=${parsed.title.substring(0, 40)} ready=${parsed.readyState} challenge=${parsed.challenge} weak=${parsed.challengeWeak} normal=${parsed.normalContent} videos=${parsed.videoCount} iframes=${parsed.iframeCount} perf=${parsed.perfTotal} bodyLen=${parsed.bodyTextLength} urls=${parsed.urls.length} docUrl=${parsed.docUrl.substring(0, 80)}`);
            }
            if (!parsed.challenge && parsed.title.length > 0) {
              result.title = parsed.title;
            }
            if (parsed.videoWidth > 0) {
              result.videoWidth = parsed.videoWidth;
            }
            if (parsed.videoHeight > 0) {
              result.videoHeight = parsed.videoHeight;
              result.maxVideoHeight =
                Math.max(result.maxVideoHeight, parsed.videoHeight);
            }
            challengeActive = parsed.challenge;
            videoCount = parsed.videoCount;
            iframeCount = parsed.iframeCount;
            perfTotal = parsed.perfTotal;
            embeddedCount = parsed.embeddedCount;
            if (parsed.challenge) {
              challengeDocument = true;
              clearStreak = 0;
              // 自动可过的 JS 挑战在真 WebView 里通常数秒内清掉；
              // 总封顶 12 秒，托管挑战到点即出「打开验证」兜底，
              // 不再白等 30/60 秒（2026-12-20 18jav 复测仍等满）。
              const extendDeadline: number =
                startAt + (suspectChallenge ? 10000 : 12000);
              if (!challengeSeen || challengeCleared) {
                challengeSeen = true;
                challengeCleared = false;
                logInfo(`[GenericPageSniff] r720 challenge detected host=${host} evidence=${parsed.challengeEvidence} ready=${parsed.readyState} extendDeadlineMs=${extendDeadline - startAt} no-reload`);
              }
              // 挑战未清且无候选时把总预算收紧到封顶（原预算 20 秒
              // 大于封顶时只延长不收紧是旧逻辑白等的主因之一）。
              if (urls.length === 0 && deadline > extendDeadline) {
                deadline = Math.max(extendDeadline, Date.now());
              } else if (deadline < extendDeadline) {
                deadline = extendDeadline;
              }
              if (!challengeWait) {
                challengeWait = true;
                challengeWaitSince = Date.now();
                logInfo(`[GenericPageSniff] r684 challenge-wait host=${host} reason=document remainingMs=${Math.max(0, deadline - challengeWaitSince)}`);
              }
            } else if (challengeSeen && !challengeCleared) {
              if ((parsed.readyState === 'complete' ||
                parsed.readyState === 'interactive') &&
                (parsed.title.length > 0 || parsed.normalContent)) {
                clearStreak = clearStreak + 1;
              } else {
                clearStreak = 0;
              }
              if (clearStreak >= 3) {
                challengeCleared = true;
                challengeWait = false;
                challengeDocument = false;
                deadline = suspectChallenge ?
                  Date.now() + 5000 : Date.now() + 10000;
                logInfo(`[GenericPageSniff] r720 challenge cleared host=${host} graceMs=${Math.max(0, deadline - Date.now())}`);
              }
            } else if (!suspectChallenge && challengeWait && !challengeSeen) {
              challengeWait = false;
              challengeDocument = false;
            }
            if (suspectChallenge && !challengeSeen && urls.length === 0 &&
              Date.now() - lastSuspectLogAt >= 4000) {
              lastSuspectLogAt = Date.now();
              logInfo(`[GenericPageSniff] r720 suspect-wait host=${host} elapsedMs=${Date.now() - startAt} hasTitle=${parsed.title.length > 0} ready=${parsed.readyState} normalContent=${parsed.normalContent} videos=${parsed.videoCount} iframes=${parsed.iframeCount} perfTotal=${parsed.perfTotal} embedded=${parsed.embeddedCount} remainMs=${Math.max(0, deadline - Date.now())}`);
            }
            for (let i: number = 0; i < parsed.playbackCandidates.length; i++) {
              const candidate: GenericPageSniffCandidate =
                parsed.playbackCandidates[i];
              let merged: boolean = false;
              for (let j: number = 0; j < result.playbackCandidates.length; j++) {
                const existing: GenericPageSniffCandidate =
                  result.playbackCandidates[j];
                if (existing.url !== candidate.url) {
                  continue;
                }
                if (existing.width === 0 && candidate.width > 0) {
                  existing.width = candidate.width;
                }
                if (existing.height === 0 && candidate.height > 0) {
                  existing.height = candidate.height;
                }
                if (existing.bandwidth === 0 && candidate.bandwidth > 0) {
                  existing.bandwidth = candidate.bandwidth;
                }
                if (existing.field.length === 0 && candidate.field.length > 0) {
                  existing.field = candidate.field;
                }
                merged = true;
                break;
              }
              if (!merged && result.playbackCandidates.length < 32) {
                result.playbackCandidates.push(candidate);
              } else if (!merged && candidate.height > 0) {
                let replaceIndex: number = -1;
                let replaceHeight: number = candidate.height;
                for (let j: number = 0; j < result.playbackCandidates.length; j++) {
                  const height: number = result.playbackCandidates[j].height;
                  if (height > 0 && height < replaceHeight) {
                    replaceHeight = height;
                    replaceIndex = j;
                  }
                }
                if (replaceIndex >= 0) {
                  result.playbackCandidates[replaceIndex] = candidate;
                }
              }
            }
            result.playbackRequests = parsed.playbackRequests;
            result.playbackAfterSwitch = parsed.playbackAfterSwitch;
            result.playbackDiag = parsed.playbackDiag;
            result.playbackHooked = parsed.playbackHooked;
            result.playbackPerformanceCount = parsed.playbackPerformanceCount;
            for (let i: number = 0; i < parsed.playbackCandidates.length; i++) {
              parsed.urls.push(parsed.playbackCandidates[i].url);
            }
            for (let i: number = 0; i < parsed.urls.length; i++) {
              const item: Object = parsed.urls[i];
              if (typeof item !== 'string') {
                continue;
              }
              const url: string = (item as string).trim();
              if (!GenericPageSniff.isHttpUrl(url) || seen.has(url)) {
                continue;
              }
              seen.add(url);
              urls.push(url);
              const path: string = GenericPageSniff.getUrlPath(url);
              if (path.endsWith('.m3u8') || path.endsWith('.mpd') ||
                ((path.indexOf('/media/m3u8/') >= 0 ||
                path.endsWith('/media/m3u8')) &&
                !/\.(ts|m4s|m4f|cmfv|cmfa|key|vtt|webvtt|srt|ass|ssa|ttml|jpg|jpeg|png|gif|webp|bmp|svg|ico|avif|html|htm|js|mjs|css|json|xml)$/i.test(path))) {
                hasManifest = true;
              } else if (path.endsWith('.mp4')) {
                hasMp4 = true;
              }
            }
          }
        } catch (e) {
          // 单轮注入失败不终止嗅探，下一轮继续
        }
        const now: number = Date.now();
        // 空文档早退（2026-12-20 18jav 复测真因）：载页返回成功但
        // 轮询文档始终空标题/无正常内容/无媒体迹象（错误页或未识别
        // 的挑战页），旧判定不算待验证、轮询满 20 秒。10 秒仍无
        // 任何有意义文档即按待验证收尾出「打开验证」兜底；正常慢页
        // 标题/正文先到（meaningfulDoc）不受影响，继续原预算。
        if (urls.length === 0 && !meaningfulDoc &&
          now - startAt >= 10000) {
          emptyDocExit = true;
          logWarn(`[GenericPageSniff] empty-document exit host=${host} elapsedMs=${now - startAt} polls=${pollCount} parsed=${pollParsedCount} loaded=${loadCompleted} loadMs=${loadMs} lastTitle=${lastDocTitle.substring(0, 40)} lastDocUrl=${lastDocUrl.substring(0, 80)}`);
          break;
        }
        if (playbackReloadArmed && result.playbackPerformanceCount > 0 &&
          result.playbackRequests === 0 && !playbackReloaded &&
          deadline - now > 12000) {
          playbackReloadArmed = false;
          playbackReloaded = true;
          logInfo(`[GenericPageSniff] r689 playback missed initial reload host=${host}`);
          try {
            await GenericPageSniff.withTimeout(
              SniffHost.reloadPage(pageUrl), deadline - Date.now(), false);
            if (deadline - Date.now() > 0) {
              await SniffHost.runPlaybackJavaScript(
                GenericPageSniff.PLAYBACK_HOOK_SCRIPT,
                Math.min(1500, deadline - Date.now()));
            }
          } catch (e) {
            // 重载失败不终止嗅探，继续轮询
          }
          continue;
        }
        if (result.playbackPerformanceCount > 0 || result.playbackRequests > 0) {
          playbackReloadArmed = false;
        }
        if (qualityAttempted) {
          if (GenericPageSniff.hasHighQualityPath(urls) ||
            (result.videoHeight >= 1080 && urls.length > countBeforeSwitch) ||
            now >= qualityCollectDeadline) {
            break;
          }
        } else if (hasManifest || (hasMp4 && now >= mp4QualityAt)) {
          const qualityRemainMs: number = deadline - now;
          if (qualitySwitchStarted || urls.length === 0 ||
            GenericPageSniff.hasHighQualityPath(urls) ||
            result.videoHeight >= 1080 ||
            qualityRemainMs <= GenericPageSniff.QUALITY_MIN_REMAIN_MS) {
            logInfo(`[GenericPageSniff] r688 quality-switch skipped host=${host} remainMs=${qualityRemainMs} count=${urls.length} maxVideoHeight=${result.maxVideoHeight}`);
            break;
          }
          qualitySwitchStarted = true;
          countBeforeSwitch = urls.length;
          beforeSwitchRequests = result.playbackRequests;
          if (deadline - Date.now() > 0) {
            await SniffHost.runPlaybackJavaScript(
              'window.__onedmPlayback689 && ' +
              '(window.__onedmPlayback689.phase=\'after-switch\')',
              Math.min(1500, deadline - Date.now()));
          }
          if (!boostAttempted && deadline - Date.now() > 6000) {
            boostAttempted = true;
            try {
              const boostRaw: string = await GenericPageSniff.withTimeout(
                controller.runJavaScript(GenericPageSniff.BOOST_SCRIPT),
                Math.min(GenericPageSniff.BOOST_INJECT_TIMEOUT_MS,
                  deadline - Date.now()), '');
              boostResult = GenericPageSniff.parseBoostResult(boostRaw);
              if (boostResult !== null) {
                if (boostResult.videoWidth > 0) {
                  result.videoWidth = boostResult.videoWidth;
                }
                if (boostResult.videoHeight > 0) {
                  result.videoHeight = boostResult.videoHeight;
                  result.maxVideoHeight =
                    Math.max(result.maxVideoHeight, boostResult.videoHeight);
                }
              }
            } catch (e) {
              boostResult = null;
            }
          }
          let qualityText: string = '';
          try {
            const qualityRaw: string = await GenericPageSniff.withTimeout(
              controller.runJavaScript(GenericPageSniff.QUALITY_SCRIPT),
              Math.min(GenericPageSniff.QUALITY_INJECT_TIMEOUT_MS,
                deadline - Date.now()), '');
            qualityText = qualityRaw.trim().replace(/^"|"$/g, '');
          } catch (e) {
            qualityText = 'error';
          }
          qualityResultText = qualityText;
          logInfo(`[GenericPageSniff] r688 quality-switch attempted host=${host} result=${qualityText} count=${urls.length} maxVideoHeight=${result.maxVideoHeight}`);
          qualityAttempted = true;
          const collectMs: number = (qualityText === 'clicked-1080' ||
            qualityText === 'clicked-2160' || qualityText === 'menu-opened' ||
            qualityText === 'api-1080' || host.indexOf('91porna') >= 0 ||
            result.videoHeight >= 720) ?
            GenericPageSniff.QUALITY_COLLECT_MS : 3000;
          qualityCollectDeadline = Math.min(deadline, Date.now() + collectMs);
          if (qualityCollectDeadline <= Date.now()) {
            break;
          }
          await GenericPageSniff.sleep(Math.min(
            GenericPageSniff.QUALITY_POLL_INTERVAL_MS,
            qualityCollectDeadline - Date.now()));
          continue;
        }
        if (now >= deadline) {
          break;
        }
        const hasMedia: boolean = hasManifest || hasMp4 ||
          result.playbackCandidates.length > 0;
        if (challengeWait && !challengeDocument && !suspectChallenge &&
          meaningfulDoc &&
          !reloaded && !hasMedia && now - challengeWaitSince >= challengeReloadWaitMs) {
          const reloadRemainMs: number = deadline - Date.now();
          if (reloadRemainMs <= 0) {
            break;
          }
          reloaded = true;
          logInfo(`[GenericPageSniff] r684 reload host=${host} waitedMs=${now - challengeWaitSince} remainingMs=${reloadRemainMs}`);
          try {
            const reloadOk: boolean = await GenericPageSniff.withTimeout(
              SniffHost.reloadPage(pageUrl),
              Math.min(reloadRemainMs, 4000), false);
            if (!reloadOk) {
              logWarn(`[GenericPageSniff] r684 reload failed host=${host} remainingMs=${Math.max(0, deadline - Date.now())}`);
            }
          } catch (e) {
            logWarn(`[GenericPageSniff] r684 reload interrupted host=${host}`);
          }
          continue;
        }
        let nextWakeAt: number = pollStartAt + (qualityAttempted ?
          GenericPageSniff.QUALITY_POLL_INTERVAL_MS :
          GenericPageSniff.POLL_INTERVAL_MS);
        nextWakeAt = Math.min(nextWakeAt, qualityAttempted ?
          Math.min(deadline, qualityCollectDeadline) : deadline);
        if (hasMp4 && now < mp4QualityAt) {
          nextWakeAt = Math.min(nextWakeAt, mp4QualityAt);
        }
        if (challengeWait && !challengeDocument && !suspectChallenge &&
          !reloaded && !hasMedia) {
          const reloadAt: number = challengeWaitSince + challengeReloadWaitMs;
          if (reloadAt > now) {
            nextWakeAt = Math.min(nextWakeAt, reloadAt);
          }
        }
        const sleepMs: number = nextWakeAt - Date.now();
        if (sleepMs > 0) {
          await GenericPageSniff.sleep(sleepMs);
        }
      }
    } catch (e) {
      logWarn(`[GenericPageSniff] sniff interrupted host=${host} count=${urls.length}`);
    } finally {
      try {
        // 载页未完成且轮询一次都没拿到文档（挑战页 onPageEnd 不触发、
        // 文档不可读）同样按待验证处理，让兜底弹窗给「打开验证」引导，
        // 而不是笼统的「未找到可下载媒体」。
        const noDocument: boolean = !loadCompleted && pollParsedCount === 0;
        result.challengePending = GenericPageSniff.cancelOwner !== owner &&
          urls.length === 0 && (challengeActive ||
          (challengeSeen && !challengeCleared) ||
          (suspectChallenge && !challengeCleared) || noDocument ||
          emptyDocExit || !meaningfulDoc);
        if (result.challengePending) {
          logWarn(`[GenericPageSniff] challenge-pending host=${host} reason=${emptyDocExit ? 'empty-document' : (noDocument ? 'load-incomplete-no-document' : (challengeSeen || challengeActive ? 'challenge-document' : 'no-meaningful-document'))} polls=${pollCount} parsed=${pollParsedCount} loaded=${loadCompleted} loadMs=${loadMs}`);
        }
        logInfo(`[GenericPageSniff] r688 diag host=${host} inner=${boostResult === null ? 'N/A' : `${boostResult.innerW}x${boostResult.innerH}`} screen=${boostResult === null ? 0 : boostResult.screenW}x${boostResult === null ? 0 : boostResult.screenH} dpr=${boostResult === null ? 0 : boostResult.dpr} rect=${boostResult === null ? 0 : Math.round(boostResult.videoRectW)}x${boostResult === null ? 0 : Math.round(boostResult.videoRectH)} video=${result.videoWidth}x${result.videoHeight} mseHevc=${boostResult === null ? 'unknown' : boostResult.mseHevc} playbackCount=${boostResult === null ? -1 : boostResult.playbackCount} quality=${qualityResultText} captured=${urls.length} maxVideoHeight=${result.maxVideoHeight}`);
      } catch (e) {
        // 诊断日志失败不影响结果
      }
      try {
        let topStreamHeight: number = 0;
        for (let i: number = 0; i < result.playbackCandidates.length; i++) {
          if (result.playbackCandidates[i].height > topStreamHeight) {
            topStreamHeight = result.playbackCandidates[i].height;
          }
        }
        logInfo(`[GenericPageSniff] r689 playback host=${host} hooked=${result.playbackHooked} requests=${result.playbackRequests} beforeSwitch=${beforeSwitchRequests} afterSwitch=${result.playbackAfterSwitch} performance=${result.playbackPerformanceCount} candidates=${result.playbackCandidates.length} topStreamHeight=${topStreamHeight} diag=${result.playbackDiag.length > 0 ? result.playbackDiag : 'none'}`);
      } catch (e) {
        // 诊断日志失败不影响结果
      }
      if (GenericPageSniff.sniffOwner === owner) {
        try {
          try {
            if (earlyArmed) {
              SniffHost.disarmEarlyScript();
            }
          } catch (e) {
            // 撤销 early script 失败不影响结果
          }
          try {
            if (blankOnDone) {
              SniffHost.blank('generic-sniff-done');
            }
          } catch (e) {
            // 清空宿主页失败不影响结果
          }
          try {
            if (uaApplied && restoreController !== null) {
              const restoreUa: string =
                SettingsStore.getInstance().getBrowserUserAgent(false);
              restoreController.setCustomUserAgent(restoreUa);
              logInfo(`[GenericPageSniff] r682 restoreBrowserUa mode=${restoreUa.length === 0 ? 'native' : 'custom'}`);
            }
          } catch (e) {
            logWarn('[GenericPageSniff] r682 restoreBrowserUa failed');
          }
          try {
            logInfo(`[GenericPageSniff] done host=${host} count=${urls.length} hasTitle=${result.title.length > 0} challengeWait=${challengeWait} challengeSeen=${challengeSeen} challengeCleared=${challengeCleared} challengePending=${result.challengePending} videos=${videoCount} iframes=${iframeCount} perfTotal=${perfTotal} embedded=${embeddedCount} reloaded=${reloaded} polls=${pollCount} parsed=${pollParsedCount} loaded=${loadCompleted} loadMs=${loadMs} meaningfulDoc=${meaningfulDoc} emptyDocExit=${emptyDocExit}`);
          } catch (e) {
            // 完成日志失败不影响结果
          }
        } finally {
          if (GenericPageSniff.sniffOwner === owner) {
            GenericPageSniff.sniffOwner = 0;
          }
        }
      }
    }
    return result;
  }

  /**
   * 按站点设置/全局设置给宿主控制器下发 UA，返回模式：
   * site-custom（站点单独 UA）/desktop/custom/native/unknown（失败）。
   */
  private static applyBrowserUa(controller: webview.WebviewController,
    pageUrl: string): string {
    try {
      const settings: SettingsStore = SettingsStore.getInstance();
      const site: SiteSettings | null =
        SiteSettingsStore.getInstance().getForUrl(pageUrl);
      let desktopMode: boolean = settings.desktopModeDefault;
      const siteDesktopMode: boolean | null =
        site !== null ? site.desktopMode : null;
      if (siteDesktopMode !== null) {
        desktopMode = siteDesktopMode;
      }
      let ua: string = '';
      let mode: string = 'native';
      if (site !== null && site.userAgent.length > 0) {
        ua = site.userAgent;
        mode = 'site-custom';
      } else {
        ua = settings.getBrowserUserAgentFor(desktopMode, pageUrl);
        if (ua.length === 0) {
          mode = 'native';
        } else if (desktopMode) {
          mode = 'desktop';
        } else {
          mode = 'custom';
        }
      }
      controller.setCustomUserAgent(ua);
      logInfo(`[GenericPageSniff] r682 applyBrowserUa mode=${mode}`);
      return mode;
    } catch (e) {
      logWarn('[GenericPageSniff] r682 applyBrowserUa failed');
      return 'unknown';
    }
  }

  /** 解析 SNIFF_SCRIPT 的返回（可能是双重 JSON 编码的字符串），逐字段清洗。 */
  private static parseResult(raw: Object): GenericSniffParseResult | null {
    try {
      if (typeof raw !== 'string') {
        return null;
      }
      let text: string = (raw as string).trim();
      if (text.length === 0 || text === 'null' || text === 'undefined') {
        return null;
      }
      if (text.startsWith('"')) {
        const parsedText: Object = JSON.parse(text) as Object;
        if (typeof parsedText !== 'string') {
          return null;
        }
        text = (parsedText as string).trim();
        if (text.length === 0 || text === 'null' || text === 'undefined') {
          return null;
        }
      }
      const parsedObject: Object | null = JSON.parse(text) as Object | null;
      if (parsedObject === null || typeof parsedObject !== 'object' ||
        Array.isArray(parsedObject)) {
        return null;
      }
      const obj: Record<string, Object> =
        parsedObject as Record<string, Object>;
      const urls: string[] = [];
      if (Array.isArray(obj['urls'])) {
        const rawUrls: Object[] = obj['urls'] as Object[];
        for (let i: number = 0; i < rawUrls.length; i++) {
          const item: Object = rawUrls[i];
          if (typeof item === 'string' && (item as string).length > 0) {
            urls.push(item as string);
          }
        }
      }
      const result: GenericSniffParseResult = new GenericSniffParseResult();
      result.urls = urls;
      result.duration = typeof obj['duration'] === 'number' &&
        Number.isFinite(obj['duration'] as number) &&
        (obj['duration'] as number) >= 0 ? obj['duration'] as number : 0;
      result.ready = typeof obj['ready'] === 'boolean' ?
        obj['ready'] as boolean : false;
      result.title = typeof obj['title'] === 'string' ?
        (obj['title'] as string).trim() : '';
      result.challenge = typeof obj['challenge'] === 'boolean' ?
        obj['challenge'] as boolean : false;
      result.challengeEvidence = typeof obj['challengeEvidence'] === 'string' ?
        (obj['challengeEvidence'] as string).slice(0, 40) : '';
      result.readyState = typeof obj['readyState'] === 'string' ?
        (obj['readyState'] as string).slice(0, 20) : '';
      result.normalContent = typeof obj['normalContent'] === 'boolean' ?
        obj['normalContent'] as boolean : false;
      result.qualityAttempted = typeof obj['qualityAttempted'] === 'boolean' ?
        obj['qualityAttempted'] as boolean : false;
      result.videoWidth = typeof obj['videoWidth'] === 'number' &&
        Number.isFinite(obj['videoWidth'] as number) &&
        (obj['videoWidth'] as number) >= 0 ? obj['videoWidth'] as number : 0;
      result.videoHeight = typeof obj['videoHeight'] === 'number' &&
        Number.isFinite(obj['videoHeight'] as number) &&
        (obj['videoHeight'] as number) >= 0 ? obj['videoHeight'] as number : 0;
      result.playbackCandidates =
        GenericPageSniff.sanitizePlaybackCandidates(obj['playbackCandidates']);
      result.playbackRequests =
        GenericPageSniff.sanitizePlaybackCount(obj['playbackRequests']);
      result.playbackAfterSwitch =
        GenericPageSniff.sanitizePlaybackCount(obj['playbackAfterSwitch']);
      result.playbackDiag = typeof obj['playbackDiag'] === 'string' ?
        (obj['playbackDiag'] as string).slice(0, 900) : '';
      result.playbackHooked = typeof obj['playbackHooked'] === 'boolean' ?
        obj['playbackHooked'] as boolean : false;
      result.playbackPerformanceCount =
        GenericPageSniff.sanitizePlaybackCount(obj['playbackPerformanceCount']);
      result.videoCount =
        GenericPageSniff.sanitizePlaybackCount(obj['videoCount']);
      result.iframeCount =
        GenericPageSniff.sanitizePlaybackCount(obj['iframeCount']);
      result.perfTotal =
        GenericPageSniff.sanitizePlaybackCount(obj['perfTotal']);
      result.embeddedCount =
        GenericPageSniff.sanitizePlaybackCount(obj['embeddedCount']);
      result.docUrl = typeof obj['docUrl'] === 'string' ?
        (obj['docUrl'] as string).slice(0, 160) : '';
      result.bodyTextLength =
        GenericPageSniff.sanitizePlaybackCount(obj['bodyTextLength']);
      result.challengeWeak = typeof obj['challengeWeak'] === 'string' ?
        (obj['challengeWeak'] as string).slice(0, 40) : '';
      return result;
    } catch (e) {
      return null;
    }
  }

  /** 解析 BOOST_SCRIPT 的返回，字段类型不全则整份丢弃。 */
  private static parseBoostResult(raw: Object): GenericBoostResult | null {
    if (typeof raw !== 'string' || (raw as string).trim().length === 0) {
      return null;
    }
    try {
      let text: string = (raw as string).trim();
      if (text.startsWith('"')) {
        const parsedText: Object = JSON.parse(text) as Object;
        if (typeof parsedText !== 'string') {
          return null;
        }
        text = (parsedText as string).trim();
      }
      if (!text.startsWith('{') || !text.endsWith('}')) {
        return null;
      }
      const obj: Record<string, Object> =
        JSON.parse(text) as Record<string, Object>;
      if (typeof obj['innerW'] !== 'number' ||
        typeof obj['innerH'] !== 'number' ||
        typeof obj['screenW'] !== 'number' ||
        typeof obj['screenH'] !== 'number' ||
        typeof obj['dpr'] !== 'number' ||
        typeof obj['videoRectW'] !== 'number' ||
        typeof obj['videoRectH'] !== 'number' ||
        typeof obj['videoWidth'] !== 'number' ||
        typeof obj['videoHeight'] !== 'number' ||
        typeof obj['mseHevc'] !== 'boolean' ||
        typeof obj['playbackCount'] !== 'number') {
        return null;
      }
      const result: GenericBoostResult = new GenericBoostResult();
      result.innerW = obj['innerW'] as number;
      result.innerH = obj['innerH'] as number;
      result.screenW = obj['screenW'] as number;
      result.screenH = obj['screenH'] as number;
      result.dpr = obj['dpr'] as number;
      result.videoRectW = obj['videoRectW'] as number;
      result.videoRectH = obj['videoRectH'] as number;
      result.videoWidth = obj['videoWidth'] as number;
      result.videoHeight = obj['videoHeight'] as number;
      result.mseHevc = obj['mseHevc'] as boolean;
      result.playbackCount = obj['playbackCount'] as number;
      return result;
    } catch (e) {
      return null;
    }
  }

  /** 清洗播放候选数组：只留 http(s) URL，最多 32 条。 */
  private static sanitizePlaybackCandidates(
    value: Object): GenericPageSniffCandidate[] {
    const candidates: GenericPageSniffCandidate[] = [];
    if (!Array.isArray(value)) {
      return candidates;
    }
    const httpPattern: RegExp = /^https?:\/\//i;
    const items: Object[] = value as Object[];
    for (let i: number = 0; i < items.length && candidates.length < 32; i++) {
      const item: Object | null = items[i];
      if (item === null || typeof item !== 'object' || Array.isArray(item)) {
        continue;
      }
      const record: Record<string, Object> = item as Record<string, Object>;
      const url: Object = record['url'];
      if (typeof url !== 'string' || !httpPattern.test(url as string)) {
        continue;
      }
      const candidate: GenericPageSniffCandidate =
        new GenericPageSniffCandidate();
      candidate.url = url as string;
      candidate.width =
        GenericPageSniff.sanitizePlaybackNumber(record['width']);
      candidate.height =
        GenericPageSniff.sanitizePlaybackNumber(record['height']);
      candidate.bandwidth =
        GenericPageSniff.sanitizePlaybackNumber(record['bandwidth']);
      candidate.field = typeof record['field'] === 'string' ?
        (record['field'] as string).slice(0, 120) : '';
      candidates.push(candidate);
    }
    return candidates;
  }

  /** 计数清洗：非负整数才保留，否则 0。 */
  private static sanitizePlaybackCount(value: Object): number {
    if (typeof value !== 'number') {
      return 0;
    }
    const count: number = value as number;
    if (!Number.isFinite(count) || !Number.isInteger(count) || count < 0) {
      return 0;
    }
    return count;
  }

  /** 数值清洗：非负有限数才保留，否则 0。 */
  private static sanitizePlaybackNumber(value: Object): number {
    if (typeof value !== 'number') {
      return 0;
    }
    const num: number = value as number;
    if (!Number.isFinite(num) || num < 0) {
      return 0;
    }
    return num;
  }

  /** 已抓到的 URL 里是否已有 1080/2160 画质路径。 */
  private static hasHighQualityPath(urls: string[]): boolean {
    for (let i: number = 0; i < urls.length; i++) {
      const path: string = GenericPageSniff.getUrlPath(urls[i]);
      if (/(^|[^0-9])(1080|2160)p([^0-9a-z]|$)/i.test(path) ||
        /(^|[^0-9])(1920x1080|3840x2160|1080x1920|2160x3840)([^0-9]|$)/i.test(path) ||
        /[_\-](1080|2160)([_\-.]|$)/i.test(path)) {
        return true;
      }
    }
    return false;
  }

  /** 取 URL 的小写路径部分（去掉 query/fragment）。 */
  private static getUrlPath(url: string): string {
    let end: number = url.length;
    const queryIndex: number = url.indexOf('?');
    if (queryIndex >= 0 && queryIndex < end) {
      end = queryIndex;
    }
    const hashIndex: number = url.indexOf('#');
    if (hashIndex >= 0 && hashIndex < end) {
      end = hashIndex;
    }
    return url.substring(0, end).toLowerCase();
  }

  private static isHttpUrl(url: string): boolean {
    return /^https?:\/\/[^\/\s?#]+(?:[\/?#][^\s]*)?$/i.test(url);
  }

  /** 带超时竞速：超时或抛错都返回 fallback，timeoutMs<=0 直接 fallback。 */
  private static async withTimeout<T>(promise: Promise<T>, timeoutMs: number,
    fallback: T): Promise<T> {
    if (timeoutMs <= 0) {
      return fallback;
    }
    let timerId: number = -1;
    try {
      const timeout: Promise<T> = new Promise<T>(
        (resolve: (value: T) => void) => {
          timerId = setTimeout(() => {
            resolve(fallback);
          }, timeoutMs);
        });
      return await Promise.race([promise, timeout]);
    } catch (e) {
      return fallback;
    } finally {
      if (timerId !== -1) {
        clearTimeout(timerId);
      }
    }
  }

  private static async sleep(ms: number): Promise<void> {
    if (ms <= 0) {
      return;
    }
    await new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }
}
