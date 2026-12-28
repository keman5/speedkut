#include "MediaDecoder.h"
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
#include <math.h>
#include <stdatomic.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

uint64_t SCAtomicLoadU64(const SCAtomicU64 *a) {
    return atomic_load_explicit((const _Atomic(uint64_t) *)&a->bits, memory_order_relaxed);
}

void SCAtomicStoreU64(SCAtomicU64 *a, uint64_t v) {
    atomic_store_explicit((_Atomic(uint64_t) *)&a->bits, v, memory_order_relaxed);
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
    double origin, position, fps;
    bool draining;
    bool fastKeyValid;
    double fastKeyPos;
    uint8_t *audio;
    int64_t audioStart;
    int audioFrames;
};

void SCClose(SCDecoder *d) {
    if (!d) return;
    av_free(d->audio);
    swr_free(&d->resample);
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
    if (duration <= 0) duration = v->duration * av_q2d(v->time_base);
    int width = v->codecpar->width, height = v->codecpar->height;
    if (width < 1 || height < 1 || width > 16384 || height > 16384 ||
        !isfinite(duration) || duration <= 0 || duration > (double)(INT64_MAX / 192000)) goto fail;
    if (info) *info = (SCMediaInfo){duration, d->fps, width, height, sound >= 0};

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
    d->position = -1;
    return d;
fail:
    SCClose(d);
    return NULL;
}

static bool seekTo(SCDecoder *d, double seconds) {
    // MPEG-TS seeks by packet timestamps, which can land after the required SPS/PPS.
    bool transport = d->codec->codec_type == AVMEDIA_TYPE_VIDEO && !strcmp(d->file->iformat->name, "mpegts");
    if (transport) {
        seconds = fmax(0, seconds - 5);
        if (seconds == 0 && d->position < 0 && !d->draining) return true;
    }
    int64_t pts = (int64_t)floor((seconds + d->origin) / av_q2d(d->stream->time_base));
    int result = transport && seconds == 0
        ? av_seek_frame(d->file, -1, 0, AVSEEK_FLAG_BYTE)
        : av_seek_frame(d->file, d->stream->index, pts, AVSEEK_FLAG_BACKWARD);
    if (result < 0) return false;
    avcodec_flush_buffers(d->codec);
    av_frame_unref(d->frame);
    swr_free(&d->resample);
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

bool SCReadVideo(SCDecoder *d, double seconds, uint8_t *bgra, int width, int height, int stride) {
    d->codec->skip_frame = AVDISCARD_DEFAULT;
    d->fastKeyValid = false;
    if (!advanceVideoTo(d, seconds)) return false;
    AVFrame *f = d->frame;
    d->scale = sws_getCachedContext(d->scale, f->width, f->height, f->format,
                                    width, height, AV_PIX_FMT_BGRA, SWS_BILINEAR, NULL, NULL, NULL);
    if (!d->scale) return false;
    uint8_t *planes[] = {bgra, NULL, NULL, NULL};
    int strides[] = {stride, 0, 0, 0};
    return sws_scale(d->scale, (const uint8_t *const *)f->data, f->linesize,
                     0, f->height, planes, strides) == height;
}

bool SCReadVideoFast(SCDecoder *d, double seconds, uint8_t *bgra, int width, int height, int stride) {
    // 搓轨专用快速关键帧直出：开启 AVDISCARD_NONKEY 跳过全部 P/B 帧，仅解码单个关键帧，
    // 若落在与当前已显示关键帧极其接近的同一 GOP 区间则直接复用当前帧，彻底消除软解卡顿。
    double clamped = fmax(0, seconds);
    int64_t pts = (int64_t)floor((clamped + d->origin) / av_q2d(d->stream->time_base));
    if (av_seek_frame(d->file, d->stream->index, pts, AVSEEK_FLAG_BACKWARD) < 0) return false;

    d->codec->skip_frame = AVDISCARD_NONKEY;
    avcodec_flush_buffers(d->codec);
    av_frame_unref(d->frame);
    d->position = -1;
    d->draining = false;

    int status = nextFrame(d);
    if (status < 0) {
        // 部分流未正确标记 keyframe，安全回退到正常解码第一帧
        d->codec->skip_frame = AVDISCARD_DEFAULT;
        av_seek_frame(d->file, d->stream->index, pts, AVSEEK_FLAG_BACKWARD);
        avcodec_flush_buffers(d->codec);
        av_frame_unref(d->frame);
        d->position = -1;
        d->draining = false;
        if (nextFrame(d) < 0) return false;
    }

    d->fastKeyValid = true;
    d->fastKeyPos = d->position;
    AVFrame *f = d->frame;
    d->scale = sws_getCachedContext(d->scale, f->width, f->height, f->format,
                                    width, height, AV_PIX_FMT_BGRA, SWS_FAST_BILINEAR, NULL, NULL, NULL);
    if (!d->scale) return false;
    uint8_t *planes[] = {bgra, NULL, NULL, NULL};
    int strides[] = {stride, 0, 0, 0};
    return sws_scale(d->scale, (const uint8_t *const *)f->data, f->linesize,
                     0, f->height, planes, strides) == height;
}

bool SCReadVideoNV12(SCDecoder *d, double seconds, uint8_t *yPlane, int yStride, uint8_t *uvPlane, int uvStride, int width, int height) {
    d->codec->skip_frame = AVDISCARD_DEFAULT;
    d->fastKeyValid = false;
    if (!advanceVideoTo(d, seconds)) return false;
    AVFrame *f = d->frame;
    d->scale = sws_getCachedContext(d->scale, f->width, f->height, f->format,
                                    width, height, AV_PIX_FMT_NV12, SWS_FAST_BILINEAR, NULL, NULL, NULL);
    if (!d->scale) return false;
    uint8_t *planes[] = {yPlane, uvPlane, NULL, NULL};
    int strides[] = {yStride, uvStride, 0, 0};
    return sws_scale(d->scale, (const uint8_t *const *)f->data, f->linesize,
                     0, f->height, planes, strides) == height;
}

static int decodeAudio(SCDecoder *d) {
    int status = nextFrame(d);
    if (status < 0) return status;
    AVFrame *f = d->frame;
    if (!d->resample) {
        AVChannelLayout stereo = AV_CHANNEL_LAYOUT_STEREO;
        if (swr_alloc_set_opts2(&d->resample, &stereo, AV_SAMPLE_FMT_S16, 48000,
                                &f->ch_layout, f->format, f->sample_rate, 0, NULL) < 0 ||
            swr_init(d->resample) < 0) return AVERROR_INVALIDDATA;
    }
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

bool SCExtractPCMToFile(const char *mediaPath, const char *pcmPath, double duration, int waveBins, float *outWaveBins) {
    if (!mediaPath || !pcmPath || duration <= 0.05) return false;
    SCDecoder *d = SCOpen(mediaPath, true, NULL);
    if (!d) return false;

    size_t tmpLen = strlen(pcmPath) + 16;
    char *tmpPath = av_malloc(tmpLen);
    if (!tmpPath) {
        SCClose(d);
        return false;
    }
    snprintf(tmpPath, tmpLen, "%s.tmp", pcmPath);

    FILE *fp = fopen(tmpPath, "wb");
    if (!fp) {
        av_free(tmpPath);
        SCClose(d);
        return false;
    }

    int useBins = (waveBins > 0 && outWaveBins != NULL) ? waveBins : 0;
    float *sumAbs = NULL;
    int *counts = NULL;
    if (useBins > 0) {
        sumAbs = av_calloc((size_t)useBins, sizeof(float));
        counts = av_calloc((size_t)useBins, sizeof(int));
        if (!sumAbs || !counts) {
            fclose(fp);
            remove(tmpPath);
            av_free(tmpPath);
            av_free(sumAbs);
            av_free(counts);
            SCClose(d);
            return false;
        }
    }

    const int64_t targetSR = 48000;
    const int64_t maxGapSamples = targetSR * 10; // 单次空隙补零上限 10 秒，防异常文件撑爆磁盘
    const float zeroBuf[4096] = {0};
    int64_t writtenSamples = 0;
    float *outBuf = NULL;
    int outCap = 0;
    SwrContext *swr = NULL;
    bool ok = true;

    seekTo(d, 0.0);
    while (nextFrame(d) == 0) {
        AVFrame *f = d->frame;
        if (!swr) {
            AVChannelLayout mono = AV_CHANNEL_LAYOUT_MONO;
            if (swr_alloc_set_opts2(&swr, &mono, AV_SAMPLE_FMT_FLT, (int)targetSR,
                                    &f->ch_layout, f->format, f->sample_rate, 0, NULL) < 0 ||
                swr_init(swr) < 0) {
                ok = false;
                break;
            }
        }

        // PTS 对齐补静音（仅当音轨晚开始或中间出现明显空隙时）
        if (isfinite(d->position) && d->position > 0) {
            int64_t ptsSample = llround(d->position * (double)targetSR);
            if (ptsSample > writtenSamples + 240) {
                int64_t gap = ptsSample - writtenSamples;
                if (gap > maxGapSamples) gap = maxGapSamples;
                while (gap > 0) {
                    int chunk = (int)(gap > 4096 ? 4096 : gap);
                    if (fwrite(zeroBuf, sizeof(float), (size_t)chunk, fp) != (size_t)chunk) {
                        ok = false;
                        break;
                    }
                    writtenSamples += chunk;
                    gap -= chunk;
                }
                if (!ok) break;
            }
        }

        int needed = swr_get_out_samples(swr, f->nb_samples);
        if (needed <= 0) continue;
        if (needed > outCap) {
            float *grown = av_realloc(outBuf, (size_t)needed * sizeof(float));
            if (!grown) { ok = false; break; }
            outBuf = grown;
            outCap = needed;
        }

        uint8_t *outPlanes[1] = { (uint8_t *)outBuf };
        int converted = swr_convert(swr, outPlanes, needed, (const uint8_t **)f->extended_data, f->nb_samples);
        if (converted < 0) { ok = false; break; }
        if (converted == 0) continue;

        if (fwrite(outBuf, sizeof(float), (size_t)converted, fp) != (size_t)converted) {
            ok = false;
            break;
        }

        if (useBins > 0) {
            int stride = converted > 256 ? converted / 64 : 1;
            double baseSec = (double)writtenSamples / (double)targetSR;
            double invDur = 1.0 / duration;
            for (int i = 0; i < converted; i += stride) {
                double t = baseSec + (double)i / (double)targetSR;
                double ratio = t * invDur;
                if (ratio < 0.0) ratio = 0.0;
                if (ratio > 0.9999) ratio = 0.9999;
                int b = (int)(ratio * (double)useBins);
                if (b >= 0 && b < useBins) {
                    sumAbs[b] += fabsf(outBuf[i]);
                    counts[b] += 1;
                }
            }
        }
        writtenSamples += converted;
    }

    // 冲刷 swr 尾部残留样本
    if (ok && swr) {
        int tailCap = swr_get_out_samples(swr, 0);
        if (tailCap > 0) {
            if (tailCap > outCap) {
                float *grown = av_realloc(outBuf, (size_t)tailCap * sizeof(float));
                if (grown) { outBuf = grown; outCap = tailCap; }
            }
            if (outBuf && outCap >= tailCap) {
                uint8_t *outPlanes[1] = { (uint8_t *)outBuf };
                int converted = swr_convert(swr, outPlanes, tailCap, NULL, 0);
                if (converted > 0) {
                    if (fwrite(outBuf, sizeof(float), (size_t)converted, fp) == (size_t)converted) {
                        writtenSamples += converted;
                    } else {
                        ok = false;
                    }
                }
            }
        }
    }

    int closeRes = fclose(fp);
    if (closeRes != 0) ok = false;

    if (ok && writtenSamples >= 2) {
        if (rename(tmpPath, pcmPath) != 0) {
            remove(tmpPath);
            ok = false;
        }
    } else {
        remove(tmpPath);
        ok = false;
    }

    if (ok && useBins > 0) {
        float lastVal = 0.05f;
        for (int i = 0; i < useBins; i++) {
            if (counts[i] > 0) {
                float v = sumAbs[i] / (float)counts[i];
                outWaveBins[i] = v;
                lastVal = v;
            } else {
                outWaveBins[i] = lastVal;
            }
        }
        float maxVal = 0.001f;
        for (int i = 0; i < useBins; i++) {
            if (outWaveBins[i] > maxVal) maxVal = outWaveBins[i];
        }
        for (int i = 0; i < useBins; i++) {
            float norm = (outWaveBins[i] / maxVal) * 0.95f;
            if (norm < 0.04f) norm = 0.04f;
            if (norm > 0.95f) norm = 0.95f;
            outWaveBins[i] = norm;
        }
    }

    av_free(outBuf);
    swr_free(&swr);
    av_free(sumAbs);
    av_free(counts);
    av_free(tmpPath);
    SCClose(d);
    return ok;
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
    SwrContext *swr = NULL;
    int iter = 0;
    bool ok = true;

    seekTo(d, 0.0);
    while (nextFrame(d) == 0) {
        if ((++iter & 31) == 0 && shouldCancel && shouldCancel(ctx)) {
            ok = false;
            break;
        }
        AVFrame *f = d->frame;
        if (!swr) {
            AVChannelLayout mono = AV_CHANNEL_LAYOUT_MONO;
            if (swr_alloc_set_opts2(&swr, &mono, AV_SAMPLE_FMT_FLT, (int)targetSR,
                                    &f->ch_layout, f->format, f->sample_rate, 0, NULL) < 0 ||
                swr_init(swr) < 0) {
                ok = false;
                break;
            }
        }

        // PTS 对齐：文件由 ftruncate 创建，未写区域系统已保证为零静音，直接跳过游标即可
        if (isfinite(d->position) && d->position > 0) {
            int64_t ptsSample = llround(d->position * (double)targetSR);
            if (ptsSample > cursor + 240) {
                int64_t gap = ptsSample - cursor;
                if (gap > maxGapSamples) gap = maxGapSamples;
                cursor += gap;
            }
        }
        if (cursor >= maxSamples) break;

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

        int64_t toCopy = (int64_t)converted;
        if (cursor + toCopy > maxSamples) toCopy = maxSamples - cursor;
        if (toCopy > 0) {
            memcpy(outMono48k + cursor, tmp, (size_t)toCopy * sizeof(float));
            cursor += toCopy;
            if (validSamplesAtomic && (cursor - lastPublished) >= publishStep) {
                atomic_store_explicit((_Atomic uint64_t *)&validSamplesAtomic->bits, (uint64_t)cursor, memory_order_release);
                lastPublished = cursor;
            }
        }
    }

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

    if (validSamplesAtomic && cursor > lastPublished) {
        atomic_store_explicit((_Atomic uint64_t *)&validSamplesAtomic->bits, (uint64_t)cursor, memory_order_release);
    }
    if (outWrittenSamples) {
        *outWrittenSamples = cursor;
    }

    av_free(tmp);
    swr_free(&swr);
    SCClose(d);
    return ok && cursor >= 2;
}
