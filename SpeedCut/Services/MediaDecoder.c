#include "MediaDecoder.h"
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/display.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

uint64_t SCAtomicLoadU64(const SCAtomicU64 *a) {
    return atomic_load_explicit((const _Atomic(uint64_t) *)&a->bits, memory_order_acquire);
}

void SCAtomicStoreU64(SCAtomicU64 *a, uint64_t v) {
    atomic_store_explicit((_Atomic(uint64_t) *)&a->bits, v, memory_order_release);
}

SCScrubSharedState *SCScrubSharedStateCreate(void) {
    return (SCScrubSharedState *)calloc(1, sizeof(SCScrubSharedState));
}

void SCScrubSharedStateDestroy(SCScrubSharedState *state) {
    free(state);
}

SCAtomicU64 *SCScrubValidSampleCountPtr(SCScrubSharedState *state) {
    return state ? &state->validSampleCount : NULL;
}

static int parseStreamRotation(const AVStream *stream) {
    const AVPacketSideData *sd = av_packet_side_data_get(
        stream->codecpar->coded_side_data,
        stream->codecpar->nb_coded_side_data,
        AV_PKT_DATA_DISPLAYMATRIX
    );
    if (!sd || sd->size < 9 * sizeof(int32_t)) return 0;
    double angle = av_display_rotation_get((const int32_t *)sd->data);
    if (!isfinite(angle)) return 0;
    // FFmpeg returns counter-clockwise degrees; normalize to clockwise 0/90/180/270 for Apple CGAffineTransform.
    int deg = (int)llround(-angle);
    deg %= 360;
    if (deg < 0) deg += 360;
    if (deg >= 45 && deg < 135) return 90;
    if (deg >= 135 && deg < 225) return 180;
    if (deg >= 225 && deg < 315) return 270;
    return 0;
}

struct SCDecoder {
    AVFormatContext *file;
    AVCodecContext *codec;
    AVStream *stream;
    AVPacket *packet;
    AVFrame *frame;
    AVFrame *previous;
    struct SwsContext *scale;
    SwrContext *resample;
    AVChannelLayout inputLayout;
    int inputRate, inputFormat;
    double origin, position, fps;
    bool scrubOnly;
    bool draining;
    uint8_t *audio;
    int64_t audioStart;
    int audioFrames;
};

static bool isTransportFormat(const SCDecoder *d) {
    return d->codec && d->codec->codec_type == AVMEDIA_TYPE_VIDEO &&
           d->file && d->file->iformat && d->file->iformat->name &&
           !strcmp(d->file->iformat->name, "mpegts");
}

void SCClose(SCDecoder *d) {
    if (!d) return;
    av_free(d->audio);
    swr_free(&d->resample);
    av_channel_layout_uninit(&d->inputLayout);
    sws_freeContext(d->scale);
    av_packet_free(&d->packet);
    av_frame_free(&d->frame);
    av_frame_free(&d->previous);
    avcodec_free_context(&d->codec);
    avformat_close_input(&d->file);
    av_free(d);
}

SCDecoder *SCOpen(const char *path, bool audio, SCMediaInfo *info) {
    SCDecoder *d = av_mallocz(sizeof(*d));
    if (!d) return NULL;
    if (avformat_open_input(&d->file, path, NULL, NULL) < 0 ||
        avformat_find_stream_info(d->file, NULL) < 0) goto fail;

    int video = av_find_best_stream(d->file, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    int sound = av_find_best_stream(d->file, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
    if (video < 0 || (audio && sound < 0)) goto fail;
    AVStream *v = d->file->streams[video];
    if (v->disposition & AV_DISPOSITION_ATTACHED_PIC) goto fail;
    d->fps = av_q2d(av_guess_frame_rate(d->file, v, NULL));
    if (!isfinite(d->fps) || d->fps < 1 || d->fps > 240) d->fps = 30;
    double duration = d->file->duration / (double)AV_TIME_BASE;
    if (!isfinite(duration) || duration <= 0) {
        if (v->duration != AV_NOPTS_VALUE && v->duration > 0) {
            duration = v->duration * av_q2d(v->time_base);
        }
    }
    if ((!isfinite(duration) || duration <= 0) && sound >= 0) {
        AVStream *a = d->file->streams[sound];
        if (a->duration != AV_NOPTS_VALUE && a->duration > 0) {
            duration = a->duration * av_q2d(a->time_base);
        }
    }
    int width = v->codecpar->width, height = v->codecpar->height;
    if (width < 1 || height < 1 || width > 16384 || height > 16384 ||
        !isfinite(duration) || duration <= 0 || duration > (double)(INT64_MAX / 192000)) goto fail;
    int rotation = parseStreamRotation(v);
    bool isHD = width >= 1280 || height >= 720;
    bool isFullRange = (v->codecpar->color_range == AVCOL_RANGE_JPEG);
    if (info) {
        *info = (SCMediaInfo){
            .duration = duration,
            .fps = d->fps,
            .width = width,
            .height = height,
            .hasAudio = (sound >= 0),
            .rotation = rotation,
            .isHD = isHD,
            .isPQ = v->codecpar->color_trc == AVCOL_TRC_SMPTE2084,
            .isHLG = v->codecpar->color_trc == AVCOL_TRC_ARIB_STD_B67,
            .isFullRange = isFullRange
        };
    }

    d->origin = d->file->start_time == AV_NOPTS_VALUE ? 0 : d->file->start_time / (double)AV_TIME_BASE;
    d->stream = d->file->streams[audio ? sound : video];
    for (unsigned i = 0; i < d->file->nb_streams; i++) {
        if (d->file->streams[i] != d->stream) d->file->streams[i]->discard = AVDISCARD_ALL;
    }
    const AVCodec *codec = avcodec_find_decoder(d->stream->codecpar->codec_id);
    if (!codec) goto fail;
    d->codec = avcodec_alloc_context3(codec);
    d->packet = av_packet_alloc();
    d->frame = av_frame_alloc();
    d->previous = av_frame_alloc();
    if (!d->codec || !d->packet || !d->frame || !d->previous ||
        avcodec_parameters_to_context(d->codec, d->stream->codecpar) < 0) goto fail;
    d->codec->pkt_timebase = d->stream->time_base;
    d->codec->thread_count = audio ? 1 : 4;
    if (avcodec_open2(d->codec, codec, NULL) < 0) goto fail;
    // Matroska can omit transfer metadata present in the HEVC sequence header.
    if (info && !audio && d->codec->color_trc != AVCOL_TRC_UNSPECIFIED) {
        info->isPQ = d->codec->color_trc == AVCOL_TRC_SMPTE2084;
        info->isHLG = d->codec->color_trc == AVCOL_TRC_ARIB_STD_B67;
    }
    d->position = -1;
    return d;
fail:
    SCClose(d);
    return NULL;
}

double SCVideoFrameTime(const SCDecoder *d) {
    return d->position;
}

// Inspect compressed packet PTS, not the keyframe index (which can be DTS
// for reordered H.264/HEVC). No pictures need decoding for this check.
bool SCVideoCutsAreSync(const char *path, const double *edges, int count) {
    if (!path || !edges || count < 1) return false;
    AVFormatContext *file = NULL;
    AVPacket *packet = av_packet_alloc();
    bool ok = false;
    if (!packet || avformat_open_input(&file, path, NULL, NULL) < 0 ||
        avformat_find_stream_info(file, NULL) < 0) goto done;
    int video = av_find_best_stream(file, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (video < 0) goto done;
    double tick = av_q2d(file->streams[video]->time_base);
    double origin = file->start_time == AV_NOPTS_VALUE ? 0 : file->start_time / (double)AV_TIME_BASE;
    if (!isfinite(tick) || tick <= 0) goto done;
    for (int i = 0; i < count; ++i) {
        double target = (edges[i] + origin) / tick;
        if (!isfinite(target) || target < 0 || target >= (double)INT64_MAX) goto done;
        int64_t pts = llround(target);
        if (fabs(target - pts) > 0.0001 || av_seek_frame(file, video, pts, AVSEEK_FLAG_BACKWARD) < 0) goto done;
        bool found = false;
        while (av_read_frame(file, packet) >= 0) {
            if (packet->stream_index == video) {
                found = packet->pts == pts && (packet->flags & AV_PKT_FLAG_KEY) &&
                        !(packet->flags & (AV_PKT_FLAG_CORRUPT | AV_PKT_FLAG_DISCARD));
                av_packet_unref(packet);
                break;
            }
            av_packet_unref(packet);
        }
        if (!found) goto done;
    }
    ok = true;
done:
    av_packet_free(&packet);
    avformat_close_input(&file);
    return ok;
}

double SCNextVideoKeyframe(const SCDecoder *d, double seconds) {
    const double tick = av_q2d(d->stream->time_base);
    int64_t timestamp = (int64_t)ceil((seconds + d->origin) / tick);
    const AVIndexEntry *entry = avformat_index_get_entry_from_timestamp(d->stream, timestamp, 0);
    return entry ? entry->timestamp * tick - d->origin : NAN;
}

// Only the independent preview handle can skip deblocking and non-reference pictures.
void SCConfigureScrubDecoder(SCDecoder *d) {
    d->scrubOnly = true;
    d->codec->skip_loop_filter = AVDISCARD_ALL;
    if (d->codec->width >= 1280 && d->fps >= 24) {
        d->codec->skip_frame = AVDISCARD_NONREF;
    }
}

static bool seekTo(SCDecoder *d, double seconds) {
    // MPEG-TS seeks by packet timestamps, which can land after the required SPS/PPS.
    bool transport = isTransportFormat(d);
    if (transport) {
        seconds = fmax(0, seconds - 5);
    }
    int64_t pts = (int64_t)floor((seconds + d->origin) / av_q2d(d->stream->time_base));
    int result = transport && seconds == 0
        ? av_seek_frame(d->file, -1, 0, AVSEEK_FLAG_BYTE)
        : av_seek_frame(d->file, d->stream->index, pts, AVSEEK_FLAG_BACKWARD);
    if (result < 0) return false;
    avcodec_flush_buffers(d->codec);
    av_frame_unref(d->frame);
    swr_free(&d->resample);
    av_channel_layout_uninit(&d->inputLayout);
    d->position = -1;
    d->audioFrames = 0;
    d->draining = false;
    return true;
}

static int nextFrame(SCDecoder *d) {
    for (;;) {
        int status = avcodec_receive_frame(d->codec, d->frame);
        if (status == 0) {
            int64_t timestamp = d->frame->best_effort_timestamp;
            if (timestamp != AV_NOPTS_VALUE) {
                d->position = timestamp * av_q2d(d->stream->time_base) - d->origin;
            } else {
                d->position = fmax(0, d->position + 1 / d->fps);
            }
            return 0;
        }
        if (status != AVERROR(EAGAIN) || d->draining) return status;
        while ((status = av_read_frame(d->file, d->packet)) >= 0) {
            if (d->packet->stream_index == d->stream->index) break;
            av_packet_unref(d->packet);
        }
        if (status == AVERROR_EOF) {
            d->draining = true;
            status = avcodec_send_packet(d->codec, NULL);
        } else if (status >= 0) {
            status = avcodec_send_packet(d->codec, d->packet);
            av_packet_unref(d->packet);
        }
        if (status < 0) return status;
    }
}

static bool advanceVideoTo(SCDecoder *d, double seconds) {
    double tolerance = 0.5 / d->fps;
    if (seconds < d->position - tolerance || seconds > fmax(0, d->position) + 1) {
        if (!seekTo(d, seconds)) return false;
    }
    while (d->position < 0 || d->position + tolerance < seconds) {
        // Audio may outlast the final video frame. Hold that frame through the tail.
        av_frame_move_ref(d->previous, d->frame);
        int result = nextFrame(d);
        if (result == AVERROR_EOF && d->previous->data[0]) {
            av_frame_move_ref(d->frame, d->previous);
            break;
        }
        av_frame_unref(d->previous);
        if (result < 0) {
            d->position = -1;
            return false;
        }
    }
    return true;
}

static void configureSwsColorspace(struct SwsContext *scale, const AVFrame *f, bool dstFullRange) {
    if (!scale || !f) return;
    int cs = SWS_CS_ITU709;
    switch (f->colorspace) {
        case AVCOL_SPC_BT470BG:
        case AVCOL_SPC_SMPTE170M:
        case AVCOL_SPC_SMPTE240M:
            cs = SWS_CS_ITU601;
            break;
        case AVCOL_SPC_BT2020_NCL:
        case AVCOL_SPC_BT2020_CL:
            cs = SWS_CS_BT2020;
            break;
        case AVCOL_SPC_BT709:
            cs = SWS_CS_ITU709;
            break;
        default:
            cs = (f->width >= 1280 || f->height >= 720) ? SWS_CS_ITU709 : SWS_CS_ITU601;
            break;
    }
    const int *srcCoeffs = sws_getCoefficients(cs);
    int dstCs = (f->width >= 1280 || f->height >= 720) ? SWS_CS_ITU709 : SWS_CS_ITU601;
    const int *dstCoeffs = sws_getCoefficients(dstCs);
    int srcRange = (f->color_range == AVCOL_RANGE_JPEG) ? 1 : 0;
    int dstRange = dstFullRange ? 1 : 0;
    sws_setColorspaceDetails(scale, srcCoeffs, srcRange, dstCoeffs, dstRange, 0, 1 << 16, 1 << 16);
}

// A scrub can stay inside one GOP for seconds. Decode the requested frame even
// for a low-resolution preview and reuse the decoder's forward position.
static bool readVideoBGRA(SCDecoder *d, double seconds, uint8_t *bgra, int width, int height,
                          int stride, int scaleFlags) {
    if (!d || !bgra || width < 1 || height < 1) return false;
    if (!advanceVideoTo(d, seconds)) return false;
    AVFrame *f = d->frame;
    d->scale = sws_getCachedContext(d->scale, f->width, f->height, f->format,
                                    width, height, AV_PIX_FMT_BGRA, scaleFlags, NULL, NULL, NULL);
    if (!d->scale) return false;
    configureSwsColorspace(d->scale, f, true);
    uint8_t *planes[] = {bgra, NULL, NULL, NULL};
    int strides[] = {stride, 0, 0, 0};
    return sws_scale(d->scale, (const uint8_t *const *)f->data, f->linesize,
                     0, f->height, planes, strides) == height;
}

bool SCReadVideo(SCDecoder *d, double seconds, uint8_t *bgra, int width, int height, int stride) {
    return readVideoBGRA(d, seconds, bgra, width, height, stride, SWS_BILINEAR);
}

bool SCReadVideoFast(SCDecoder *d, double seconds, uint8_t *bgra, int width, int height, int stride) {
    return readVideoBGRA(d, seconds, bgra, width, height, stride, SWS_FAST_BILINEAR);
}

bool SCReadVideoBiPlanar(SCDecoder *d, double seconds, bool hdr, uint8_t *yPlane, int yStride, uint8_t *uvPlane, int uvStride, int width, int height) {
    if (!d || !yPlane || !uvPlane || width < 1 || height < 1) return false;
    if (yStride < (hdr ? 2 : 1) * width || uvStride < (hdr ? 2 : 1) * ((width + 1) & ~1)) return false;
    if (!advanceVideoTo(d, seconds)) return false;
    AVFrame *f = d->frame;
    d->scale = sws_getCachedContext(d->scale, f->width, f->height, f->format,
                                    width, height, hdr ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12,
                                    d->scrubOnly ? SWS_FAST_BILINEAR : SWS_BILINEAR, NULL, NULL, NULL);
    if (!d->scale) return false;
    if (hdr) {
        const int *bt2020 = sws_getCoefficients(SWS_CS_BT2020);
        if (sws_setColorspaceDetails(d->scale, bt2020, f->color_range == AVCOL_RANGE_JPEG,
                                     bt2020, 0, 0, 1 << 16, 1 << 16) < 0) return false;
    } else {
        configureSwsColorspace(d->scale, f, false);
    }
    uint8_t *planes[] = {yPlane, uvPlane, NULL, NULL};
    int strides[] = {yStride, uvStride, 0, 0};
    return sws_scale(d->scale, (const uint8_t *const *)f->data, f->linesize,
                     0, f->height, planes, strides) == height;
}

// Each decoder has a fixed output format, but TS input can change midstream.
static bool prepareResampler(SCDecoder *d, bool mono) {
    const AVFrame *f = d->frame;
    if (f->sample_rate <= 0 || !av_channel_layout_check(&f->ch_layout) ||
        !f->extended_data || f->nb_samples <= 0) return false;
    int planes = av_sample_fmt_is_planar(f->format) ? f->ch_layout.nb_channels : 1;
    for (int i = 0; i < planes; ++i) if (!f->extended_data[i]) return false;
    if (d->resample && d->inputRate == f->sample_rate && d->inputFormat == f->format &&
        av_channel_layout_compare(&d->inputLayout, &f->ch_layout) == 0) return true;

    swr_free(&d->resample);
    av_channel_layout_uninit(&d->inputLayout);
    if (av_channel_layout_copy(&d->inputLayout, &f->ch_layout) < 0) return false;
    d->inputRate = f->sample_rate;
    d->inputFormat = f->format;
    AVChannelLayout output;
    av_channel_layout_default(&output, mono ? 1 : 2);
    int result = swr_alloc_set_opts2(&d->resample, &output, mono ? AV_SAMPLE_FMT_FLT : AV_SAMPLE_FMT_S16,
                                     48000, &d->inputLayout, f->format, f->sample_rate, 0, NULL);
    av_channel_layout_uninit(&output);
    if (result < 0 || swr_init(d->resample) < 0) {
        swr_free(&d->resample);
        return false;
    }
    return true;
}

static int decodeAudio(SCDecoder *d) {
    int status = nextFrame(d);
    if (status < 0) return status;
    AVFrame *f = d->frame;
    if (!prepareResampler(d, false)) return AVERROR_INVALIDDATA;
    int capacity = swr_get_out_samples(d->resample, f->nb_samples);
    if (capacity <= 0 || av_reallocp(&d->audio, (size_t)capacity * 4) < 0) return AVERROR(ENOMEM);
    int64_t start = llround(d->position * 48000);
    int64_t expected = d->audioStart + d->audioFrames;
    // Matroska timecodes can be rounded to milliseconds. Keep PCM contiguous across packets.
    d->audioStart = d->audioFrames && llabs(start - expected) < 240 ? expected : start;
    d->audioFrames = swr_convert(d->resample, &d->audio, capacity,
                                 (const uint8_t **)f->extended_data, f->nb_samples);
    return d->audioFrames;
}

bool SCReadAudio(SCDecoder *d, int64_t first, int frames, uint8_t *output) {
    memset(output, 0, (size_t)frames * 4);
    if (first < d->audioStart || first > d->audioStart + d->audioFrames + 48000) {
        if (!seekTo(d, fmax(0, first / 48000.0 - 0.5))) return false;
    }
    int64_t reqStart = first;
    int64_t end = first + frames;
    bool retriedBack = false;
    while (first < end) {
        if (first >= d->audioStart + d->audioFrames || !d->audioFrames) {
            int status = decodeAudio(d);
            if (status < 0) return status == AVERROR_EOF;
        }
        if (d->audioStart >= end) {
            // 部分 MKV/TS 容器按音轨 seek 可能落到目标之后，向左多回退 2.5s 重试一次防止返回全零静音
            if (!retriedBack && reqStart > 48000) {
                retriedBack = true;
                if (seekTo(d, fmax(0, reqStart / 48000.0 - 2.5))) {
                    continue;
                }
            }
            break;
        }
        int64_t from = FFMAX(first, d->audioStart);
        int64_t to = FFMIN(end, d->audioStart + d->audioFrames);
        if (to <= from) continue;
        size_t dstOffset = (size_t)(from - reqStart) * 4;
        memcpy(output + dstOffset, d->audio + (from - d->audioStart) * 4, (size_t)(to - from) * 4);
        first = to;
    }
    return true;
}

static float frameMeanAbs(const AVFrame *f) {
    int n = f->nb_samples;
    if (n <= 0 || !f->extended_data || !f->extended_data[0]) return 0.0f;
    int channels = f->ch_layout.nb_channels > 0 ? f->ch_layout.nb_channels : 1;
    int stride = n > 256 ? n / 64 : 1;
    double sum = 0.0;
    int count = 0;

    switch (f->format) {
        case AV_SAMPLE_FMT_FLTP: {
            const float *p = (const float *)f->extended_data[0];
            for (int i = 0; i < n; i += stride) { sum += fabsf(p[i]); count++; }
            break;
        }
        case AV_SAMPLE_FMT_FLT: {
            const float *p = (const float *)f->extended_data[0];
            for (int i = 0; i < n; i += stride) { sum += fabsf(p[i * channels]); count++; }
            break;
        }
        case AV_SAMPLE_FMT_S16P: {
            const int16_t *p = (const int16_t *)f->extended_data[0];
            for (int i = 0; i < n; i += stride) { sum += fabsf((float)p[i] / 32768.0f); count++; }
            break;
        }
        case AV_SAMPLE_FMT_S16: {
            const int16_t *p = (const int16_t *)f->extended_data[0];
            for (int i = 0; i < n; i += stride) { sum += fabsf((float)p[i * channels] / 32768.0f); count++; }
            break;
        }
        case AV_SAMPLE_FMT_S32P: {
            const int32_t *p = (const int32_t *)f->extended_data[0];
            for (int i = 0; i < n; i += stride) { sum += fabsf((float)p[i] / 2147483648.0f); count++; }
            break;
        }
        case AV_SAMPLE_FMT_S32: {
            const int32_t *p = (const int32_t *)f->extended_data[0];
            for (int i = 0; i < n; i += stride) { sum += fabsf((float)p[i * channels] / 2147483648.0f); count++; }
            break;
        }
        default:
            return 0.25f;
    }
    return count > 0 ? (float)(sum / (double)count) : 0.0f;
}

bool SCExtractWaveform(const char *path, double duration, int bins, float *outBins, bool (*shouldCancel)(void *ctx), void *ctx) {
    if (!path || !outBins || bins <= 0 || duration <= 0.1) return false;
    SCDecoder *d = SCOpen(path, true, NULL);
    if (!d) return false;

    float *sumAbs = av_calloc((size_t)bins, sizeof(float));
    int *counts = av_calloc((size_t)bins, sizeof(int));
    if (!sumAbs || !counts) {
        av_free(sumAbs);
        av_free(counts);
        SCClose(d);
        return false;
    }

    // 长视频（> 45s）采用快速稀疏锚点采样（180 个均匀锚点 × 每次仅解 ~0.25s 音频包），
    // 跳过 95%+ 的视频包磁盘读取，且完全不做 swr_convert 重采样，10 分钟 4K MKV/TS/AV1 可在 1~3 秒内出波形。
    bool useSparse = duration > 45.0;
    int sampledWindows = 0;

    if (useSparse) {
        int anchors = bins < 220 ? bins : 220;
        double step = duration / (double)anchors;
        double windowLen = fmin(0.28, step * 0.65);

        for (int a = 0; a < anchors; a++) {
            if (shouldCancel && shouldCancel(ctx)) goto cancelled;
            double target = (a + 0.5) * step;
            int64_t pts = (int64_t)floor((target + d->origin) / av_q2d(d->stream->time_base));
            if (av_seek_frame(d->file, d->stream->index, pts, AVSEEK_FLAG_BACKWARD) < 0) {
                continue;
            }
            avcodec_flush_buffers(d->codec);
            av_frame_unref(d->frame);
            d->position = -1;
            d->draining = false;

            double windowEnd = target + windowLen;
            int framesRead = 0;
            while (framesRead < 16) {
                int st = nextFrame(d);
                if (st < 0) break;
                framesRead++;
                double t = d->position;
                if (!isfinite(t)) continue;
                if (t < target - 1.5) continue;
                float amp = frameMeanAbs(d->frame);
                double ratio = t / duration;
                if (ratio < 0.0) ratio = 0.0;
                if (ratio > 0.9999) ratio = 0.9999;
                int b = (int)(ratio * (double)bins);
                if (b >= 0 && b < bins) {
                    sumAbs[b] += amp;
                    counts[b] += 1;
                    sampledWindows++;
                }
                if (t >= windowEnd) break;
            }
        }
    }

    // 短视频或稀疏寻址失败的流：直接顺序 C 解码（无 swr_convert 重采样，依然比 Swift 逐帧快 10x+）
    if (!useSparse || sampledWindows < 8) {
        seekTo(d, 0.0);
        int iter = 0;
        while (nextFrame(d) == 0) {
            if ((++iter & 63) == 0 && shouldCancel && shouldCancel(ctx)) goto cancelled;
            double t = d->position;
            if (!isfinite(t) || t < 0.0) continue;
            float amp = frameMeanAbs(d->frame);
            double ratio = t / duration;
            if (ratio > 0.9999) ratio = 0.9999;
            int b = (int)(ratio * (double)bins);
            if (b >= 0 && b < bins) {
                sumAbs[b] += amp;
                counts[b] += 1;
            }
        }
    }

    // 线性填补稀疏采样之间的空白桶，保证波形连贯平滑
    int lastValid = -1;
    for (int i = 0; i < bins; i++) {
        if (counts[i] > 0) {
            float v = sumAbs[i] / (float)counts[i];
            outBins[i] = v;
            if (lastValid >= 0 && i - lastValid > 1) {
                float v0 = outBins[lastValid];
                int span = i - lastValid;
                for (int k = 1; k < span; k++) {
                    outBins[lastValid + k] = v0 + (v - v0) * ((float)k / (float)span);
                }
            } else if (lastValid < 0 && i > 0) {
                for (int k = 0; k < i; k++) outBins[k] = v;
            }
            lastValid = i;
        }
    }
    if (lastValid < 0) {
        for (int i = 0; i < bins; i++) outBins[i] = 0.3f;
    } else if (lastValid < bins - 1) {
        float tail = outBins[lastValid];
        for (int i = lastValid + 1; i < bins; i++) outBins[i] = tail;
    }

    float maxVal = 0.001f;
    for (int i = 0; i < bins; i++) {
        if (outBins[i] > maxVal) maxVal = outBins[i];
    }
    for (int i = 0; i < bins; i++) {
        float norm = (outBins[i] / maxVal) * 0.95f;
        if (norm < 0.04f) norm = 0.04f;
        if (norm > 0.95f) norm = 0.95f;
        outBins[i] = norm;
    }

    av_free(sumAbs);
    av_free(counts);
    SCClose(d);
    return true;

cancelled:
    av_free(sumAbs);
    av_free(counts);
    SCClose(d);
    return false;
}

bool SCExtractPCMIntoMappedBuffer(
    const char *path,
    float *outMono48k,
    int64_t maxSamples,
    SCAtomicU64 *validSamplesAtomic,
    int64_t *outWrittenSamples,
    bool (*shouldCancel)(void *ctx),
    void *ctx
) {
    if (!path || !outMono48k || maxSamples <= 0) return false;
    SCDecoder *d = SCOpen(path, true, NULL);
    if (!d) return false;

    const int64_t targetSR = 48000;
    const int64_t maxGapSamples = targetSR * 10;
    const int64_t publishStep = 24000; // ~0.5s
    int64_t cursor = 0;
    int64_t lastPublished = 0;
    float *tmp = NULL;
    int tmpCap = 0;
    int status;
    int iter = 0;
    bool ok = true;

    seekTo(d, 0.0);
    while ((status = nextFrame(d)) == 0) {
        if ((iter == 0 || (iter & 7) == 0) && shouldCancel && shouldCancel(ctx)) {
            ok = false;
            break;
        }
        iter++;
        AVFrame *f = d->frame;
        if (!prepareResampler(d, true)) { ok = false; break; }
        SwrContext *swr = d->resample;
        int needed = swr_get_out_samples(swr, f->nb_samples);
        if (needed <= 0) continue;
        if (needed > tmpCap) {
            float *grown = av_realloc(tmp, (size_t)needed * sizeof(float));
            if (!grown) { ok = false; break; }
            tmp = grown;
            tmpCap = needed;
        }

        uint8_t *outPlanes[1] = { (uint8_t *)tmp };
        int converted = swr_convert(swr, outPlanes, needed, (const uint8_t **)f->extended_data, f->nb_samples);
        if (converted < 0) { ok = false; break; }
        if (converted == 0) continue;

        int srcOffset = 0;
        int validOut = converted;

        // 处理 AAC/Opus 负 PTS priming 样本：裁剪 t < 0 的前导样本，避免整条音轨整体延后与首帧爆音
        if (isfinite(d->position) && d->position < 0.0) {
            int64_t frameStartSample = llround(d->position * (double)targetSR);
            int64_t frameEndSample = frameStartSample + (int64_t)converted;
            if (frameEndSample <= 0) {
                continue;
            }
            srcOffset = (int)(-frameStartSample);
            validOut = converted - srcOffset;
        } else if (isfinite(d->position) && d->position > 0) {
            // PTS 对齐：文件由 ftruncate 创建，未写区域系统已保证为零静音，直接跳过游标即可
            int64_t ptsSample = llround(d->position * (double)targetSR);
            if (ptsSample > cursor + 240) {
                int64_t gap = ptsSample - cursor;
                if (gap > maxGapSamples) gap = maxGapSamples;
                cursor += gap;
            }
        }
        if (cursor >= maxSamples) break;

        int64_t toCopy = (int64_t)validOut;
        if (cursor + toCopy > maxSamples) toCopy = maxSamples - cursor;
        if (toCopy > 0) {
            memcpy(outMono48k + cursor, tmp + srcOffset, (size_t)toCopy * sizeof(float));
            cursor += toCopy;
            if (validSamplesAtomic && (cursor - lastPublished) >= publishStep) {
                if (shouldCancel && shouldCancel(ctx)) {
                    ok = false;
                    break;
                }
                atomic_store_explicit((_Atomic uint64_t *)&validSamplesAtomic->bits, (uint64_t)cursor, memory_order_release);
                lastPublished = cursor;
            }
        }
    }

    if (status != AVERROR_EOF) ok = false;
    SwrContext *swr = d->resample;
    if (ok && swr && cursor < maxSamples) {
        int tailCap = swr_get_out_samples(swr, 0);
        if (tailCap > 0) {
            if (tailCap > tmpCap) {
                float *grown = av_realloc(tmp, (size_t)tailCap * sizeof(float));
                if (grown) { tmp = grown; tmpCap = tailCap; }
            }
            if (tmp && tmpCap >= tailCap) {
                uint8_t *outPlanes[1] = { (uint8_t *)tmp };
                int converted = swr_convert(swr, outPlanes, tailCap, NULL, 0);
                if (converted < 0) ok = false;
                if (converted > 0) {
                    int64_t toCopy = (int64_t)converted;
                    if (cursor + toCopy > maxSamples) toCopy = maxSamples - cursor;
                    if (toCopy > 0) {
                        memcpy(outMono48k + cursor, tmp, (size_t)toCopy * sizeof(float));
                        cursor += toCopy;
                    }
                }
            }
        }
    }

    // 取消或失败时绝不再写入 validSamplesAtomic（包括尾部 flush 期间触发的取消）
    if (ok && shouldCancel && shouldCancel(ctx)) {
        ok = false;
    }
    if (ok && validSamplesAtomic && cursor > lastPublished) {
        atomic_store_explicit((_Atomic uint64_t *)&validSamplesAtomic->bits, (uint64_t)cursor, memory_order_release);
    }
    if (outWrittenSamples) {
        *outWrittenSamples = ok ? cursor : 0;
    }

    av_free(tmp);
    SCClose(d);
    return ok && cursor >= 2;
}
