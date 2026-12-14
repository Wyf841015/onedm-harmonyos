/**
 * FFmpeg 重封装 / 合并（C++，无 NAPI 依赖）
 * 只用 libavformat / libavcodec / libavutil，全部流复制（不解码、不编码），
 * 所以又快又无损；失败时把错误文本写进 errbuf 供上层展示。
 */
#ifndef FFMPEG_BRIDGE_H
#define FFMPEG_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/** 流复制重封装：input -> output（容器按 output 后缀猜）。成功返回 0，失败返回 <0 并写 errbuf。 */
int ffmpeg_remux(const char *input, const char *output, char *errbuf, size_t errbuf_size);

/** 扩展重封装：input_offset>0 时从本地输入该字节偏移起读（裁头直读，免整文件
 * 复制）；max_input_bytes>0 时至多读这么多输入字节（小样本探测）；
 * faststart=0 时 moov 留文件尾（省写尾二次搬移）。其余同 ffmpeg_remux。 */
int ffmpeg_remux_ex(const char *input, const char *output,
                    int64_t input_offset, int64_t max_input_bytes, int faststart,
                    char *errbuf, size_t errbuf_size);

/** 音视频合并（流复制）：video + audio -> output。成功返回 0，失败返回 <0 并写 errbuf。 */
int ffmpeg_merge(const char *video, const char *audio, const char *output,
                 char *errbuf, size_t errbuf_size);

/** r228：FFmpeg 直接拉 HLS（m3u8，HTTPS）并流复制转 MP4。headers 是
 * "Key: Value\r\n..." 串（Referer/Cookie/UA），空串表示不带头。成功返回 0，失败返回 <0 并写 errbuf。 */
int ffmpeg_download_hls(const char *url, const char *output, const char *headers,
                        char *errbuf, size_t errbuf_size);

/** r157：设置 native 里程碑追踪文件路径；ffmpeg_remux/ffmpeg_merge 的关键步骤会逐行追加写进该文件。 */
void ffmpeg_set_trace_path(const char *path);

#ifdef __cplusplus
}
#endif

#endif
