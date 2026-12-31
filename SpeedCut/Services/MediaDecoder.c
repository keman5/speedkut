#include "MediaDecoder.h"
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdocumentation"
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/display.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
#pragma clang diagnostic pop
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
    bool monoOutput;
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

static bool fullRange(int format, enum AVColorRange range) {
    return range == AVCOL_RANGE_JPEG || format == AV_PIX_FMT_YUVJ420P || format == AV_PIX_FMT_YUVJ422P ||
           format == AV_PIX_FMT_YUVJ444P || format == AV_PIX_FMT_YUVJ440P || format == AV_PIX_FMT_YUVJ411P;
}

static SCDecoder *openDecoder(const char *path, bool audio, SCMediaInfo *info, bool rawVideo) {
    SCDecoder *d = av_mallocz(sizeof(*d));
    if (!d) return NULL;
    AVDictionary *options = NULL;
    if (rawVideo && av_dict_set(&options, "ignore_editlist", "1", 0) < 0) goto fail;
    if (avformat_open_input(&d->file, path, NULL, rawVideo ? &options : NULL) < 0 || options ||
        avformat_find_stream_info(d->file, NULL) < 0) goto fail;

    int video = av_find_best_stream(d->file, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    int sound = av_find_best_stream(d->file, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
    if (video < 0 || (audio && sound < 0)) goto fail;
    AVStream *v = d->file->streams[video];
    if (v->disposition & AV_DISPOSITION_ATTACHED_PIC) goto fail;
    d->fps = av_q2d(av_guess_frame_rate(d->file, v, NULL));
    if (!isfinite(d->fps) || d->fps < 1 || d->fps > 240) d->fps = 30;
    d->origin = d->file->start_time == AV_NOPTS_VALUE ? 0 : d->file->start_time / (double)AV_TIME_BASE;
    double duration = d->file->duration / (double)AV_TIME_BASE;
    if (rawVideo) {
        if (v->start_time != 0 || v->duration <= 0) goto fail;
        d->origin = 0;
        duration = v->duration * av_q2d(v->time_base);
    }
    // A negative AAC lead-in can set the container start before movie zero.
    // Keep a common origin for both decoders and preserve genuinely shifted video.
    if (d->origin < 0 && v->start_time == 0 && sound >= 0) {
        const AVStream *a = d->file->streams[sound];
        if (a->codecpar->codec_id == AV_CODEC_ID_AAC && a->start_time != AV_NOPTS_VALUE &&
            a->start_time < 0 && a->codecpar->sample_rate > 0 &&
            fabs(a->start_time * av_q2d(a->time_base) - d->origin) <= 1.0 / AV_TIME_BASE &&
            -d->origin <= 2112.0 / a->codecpar->sample_rate + av_q2d(a->time_base)) {
            // Only shorten a duration measured from the negative start (e.g. TS).
            if (v->duration > 0 && duration + d->origin >= v->duration * av_q2d(v->time_base))
                duration += d->origin;
            d->origin = 0;
        }
    }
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
    bool isFullRange = fullRange(v->codecpar->format, v->codecpar->color_range);
    int matrix = v->codecpar->color_space;
    bool uses709 = matrix == AVCOL_SPC_BT709 ||
        (matrix != AVCOL_SPC_BT470BG && matrix != AVCOL_SPC_SMPTE170M && matrix != AVCOL_SPC_SMPTE240M && isHD);
    if (info) {
        *info = (SCMediaInfo){
            .duration = duration,
            .fps = d->fps,
            .width = width,
            .height = height,
            .hasAudio = (sound >= 0),
            .rotation = rotation,
            .isHD = isHD,
            .uses709Matrix = uses709,
            .isDisplayP3 = v->codecpar->color_primaries == AVCOL_PRI_SMPTE432,
            .isSRGB = v->codecpar->color_trc == AVCOL_TRC_IEC61966_2_1,
            .has709Primaries = v->codecpar->color_primaries == AVCOL_PRI_BT709 ||
                               (v->codecpar->color_primaries == AVCOL_PRI_UNSPECIFIED && uses709),
            .isPQ = v->codecpar->color_trc == AVCOL_TRC_SMPTE2084,
            .isHLG = v->codecpar->color_trc == AVCOL_TRC_ARIB_STD_B67,
            .isFullRange = isFullRange
        };
    }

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
    av_dict_free(&options);
    SCClose(d);
    return NULL;
}

SCDecoder *SCOpen(const char *path, bool audio, SCMediaInfo *info) {
    return openDecoder(path, audio, info, false);
}

SCDecoder *SCOpenRawVideo(const char *path, SCMediaInfo *info) {
    return openDecoder(path, false, info, true);
}

double SCVideoFrameTime(const SCDecoder *d) {
    return d ? d->position : NAN;
}

// Inspect compressed packet PTS, not the keyframe index (which can be DTS
// for reordered H.264/HEVC). No pictures need decoding for this check.
static bool checkVideoCuts(const char *path, const double *edges, int count, uint8_t *results) {
    if (!path || !edges || count < 1) return false;
    AVFormatContext *file = NULL;
    AVPacket *packet = av_packet_alloc();
    AVDictionary *options = NULL;
    bool ok = false;
    // The caller has already mapped the movie edit list into media time.
    if (!packet || av_dict_set(&options, "ignore_editlist", "1", 0) < 0 ||
        avformat_open_input(&file, path, NULL, &options) < 0 ||
        avformat_find_stream_info(file, NULL) < 0) goto done;
    int video = av_find_best_stream(file, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (video < 0) goto done;
    const AVStream *stream = file->streams[video];
    double tick = av_q2d(stream->time_base);
    if (!isfinite(tick) || tick <= 0 || stream->start_time == AV_NOPTS_VALUE) goto done;
    ok = true;
    for (int i = 0; i < count; ++i) {
        double target = edges[i] / tick;
        if (!isfinite(target) || target < 0 || target >= (double)INT64_MAX) goto rejected;
        int64_t offset = llround(target);
        if (fabs(target - offset) > 0.0001 || stream->start_time > INT64_MAX - offset) goto rejected;
        int64_t pts = stream->start_time + offset;
        // MPEG-TS seeks by DTS and may otherwise skip a reordered sync picture.
        int64_t seek = pts;
        if (!strcmp(file->iformat->name, "mpegts")) {
            int64_t lead = av_rescale_q(1, (AVRational){1, 1}, stream->time_base);
            seek -= FFMIN(offset, lead);
        }
        if (av_seek_frame(file, video, seek, AVSEEK_FLAG_BACKWARD) < 0) goto rejected;
        bool found = false;
        // A backward seek may land in the preceding GOP. DTS is monotonic, PTS is not.
        int remaining = 600;
        while (remaining > 0 && av_read_frame(file, packet) >= 0) {
            if (packet->stream_index == video) {
                --remaining;
                if (packet->pts == pts || (packet->dts != AV_NOPTS_VALUE && packet->dts > pts)) {
                    found = packet->pts == pts && (packet->flags & AV_PKT_FLAG_KEY) &&
                            !(packet->flags & (AV_PKT_FLAG_CORRUPT | AV_PKT_FLAG_DISCARD));
                    av_packet_unref(packet);
                    break;
                }
            }
            av_packet_unref(packet);
        }
        if (found) {
            if (results) results[i] = 1;
            continue;
        }
    rejected:
        ok = false;
        if (!results) break;
    }
done:
    av_dict_free(&options);
    av_packet_free(&packet);
    avformat_close_input(&file);
    return ok;
}

bool SCVideoCutsAreSync(const char *path, const double *edges, int count) {
    return checkVideoCuts(path, edges, count, NULL);
}

void SCVideoSyncMask(const char *path, const double *edges, int count, uint8_t *results) {
    if (!results || count < 1) return;
    memset(results, 0, (size_t)count);
    checkVideoCuts(path, edges, count, results);
}

double SCNextVideoKeyframe(const SCDecoder *d, double seconds) {
    if (!d || !d->stream || !isfinite(seconds)) return NAN;
    const double tick = av_q2d(d->stream->time_base);
    double target = ceil((seconds + d->origin) / tick);
    if (!(tick > 0) || !isfinite(tick) || !isfinite(target) || fabs(target) >= 0x1p63) return NAN;
    int64_t timestamp = (int64_t)target;
    const AVIndexEntry *entry = avformat_index_get_entry_from_timestamp(d->stream, timestamp, 0);
    return entry ? entry->timestamp * tick - d->origin : NAN;
}

// Only the independent preview handle can skip deblocking and non-reference pictures.
void SCConfigureScrubDecoder(SCDecoder *d) {
    if (!d || !d->codec) return;
    d->scrubOnly = true;
    d->codec->skip_loop_filter = AVDISCARD_ALL;
    // HEVC hierarchical B pictures can leave 100 ms gaps in a 50 ms preview grid.
    if (d->codec->codec_id != AV_CODEC_ID_HEVC && d->codec->width >= 1280 && d->fps >= 24) {
        d->codec->skip_frame = AVDISCARD_NONREF;
    }
}

static bool seekTo(SCDecoder *d, double seconds) {
    // MPEG-TS seeks by packet timestamps, which can land after the required SPS/PPS.
    if (!d || !d->stream || !d->file || !isfinite(seconds)) return false;
    bool transport = isTransportFormat(d);
    if (transport) {
        seconds = fmax(0, seconds - 5);
    }
    double tick = av_q2d(d->stream->time_base);
    double target = floor((seconds + d->origin) / tick);
    if (!(tick > 0) || !isfinite(tick) || !isfinite(target) || fabs(target) >= 0x1p63) return false;
    int64_t pts = (int64_t)target;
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
    const int *dstCoeffs = srcCoeffs;
    int srcRange = fullRange(f->format, f->color_range) ? 1 : 0;
    int dstRange = dstFullRange ? 1 : 0;
    sws_setColorspaceDetails(scale, srcCoeffs, srcRange, dstCoeffs, dstRange, 0, 1 << 16, 1 << 16);
}

// A scrub can stay inside one GOP for seconds. Decode the requested frame even
// for a low-resolution preview and reuse the decoder's forward position.
static bool readVideoBGRA(SCDecoder *d, double seconds, uint8_t *bgra, int width, int height,
                          int stride, int scaleFlags) {
    if (!d || !bgra || !isfinite(seconds) || width < 1 || height < 1 ||
        stride < (int64_t)width * 4 || (int64_t)stride * height > INT_MAX) return false;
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
    int64_t row = (hdr ? 2LL : 1LL) * width;
    if (!isfinite(seconds) || (width & 1) || (height & 1) || yStride < row || uvStride < row ||
        (int64_t)yStride * height > INT_MAX || (int64_t)uvStride * height > INT_MAX) return false;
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
    if (!prepareResampler(d, d->monoOutput)) return AVERROR_INVALIDDATA;
    int capacity = swr_get_out_samples(d->resample, f->nb_samples);
    int previous = d->audioFrames;
    d->audioFrames = 0;
    if (!isfinite(d->position) || fabs(d->position * 48000) >= 0x1p61) return AVERROR_INVALIDDATA;
    if (capacity <= 0 || av_reallocp(&d->audio, (size_t)capacity * 4) < 0) return AVERROR(ENOMEM);
    int64_t start = llround(d->position * 48000);
    int64_t expected = d->audioStart + previous;
    // Matroska timecodes can be rounded to milliseconds. Keep PCM contiguous across packets.
    d->audioStart = previous && llabs(start - expected) < 240 ? expected : start;
    int converted = swr_convert(d->resample, &d->audio, capacity,
                                 (const uint8_t **)f->extended_data, f->nb_samples);
    if (converted >= 0) d->audioFrames = converted;
    return converted;
}

// Stereo Int16 and mono Float32 both occupy four bytes per frame.
// Each consumer owns a separate decoder with a fixed output format.
static bool readAudio(SCDecoder *d, int64_t first, int frames, uint8_t *output, bool mono) {
    if (!d || !output || first < 0 || frames <= 0 || first > INT64_MAX - frames) return false;
    if (d->resample && d->monoOutput != mono) return false;
    d->monoOutput = mono;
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

bool SCReadAudio(SCDecoder *d, int64_t first, int frames, uint8_t *output) {
    return readAudio(d, first, frames, output, false);
}

bool SCReadMonoAudio(SCDecoder *d, int64_t first, int frames, float *output) {
    return readAudio(d, first, frames, (uint8_t *)output, true);
}

// A failed mmap must not bring back a sparse or interpolated waveform.
// The low-memory path reduces the very same timestamp-aligned mono samples.
static void storeAudio(float *pcm, float *peaks, int bins, int64_t capacity,
                       int64_t start, const float *src, int64_t length) {
    if (pcm) {
        memcpy(pcm + start, src, (size_t)length * sizeof(float));
        return;
    }
    for (int64_t i = 0; i < length; i++) {
        int bin = (int)(((start + i + 1) * bins - 1) / capacity);
        peaks[bin] = fmaxf(peaks[bin], fabsf(src[i]));
    }
}

static bool extractAudio(
    float *peaks, int bins,
    const char *path,
    float *outMono48k,
    int64_t maxSamples,
    SCAtomicU64 *validSamplesAtomic,
    int64_t *outWrittenSamples,
    bool (*shouldCancel)(void *ctx),
    void *ctx
) {
    if (!path || (!outMono48k && !peaks) || maxSamples <= 0) return false;
    SCDecoder *d = SCOpen(path, true, NULL);
    if (!d) return false;

    const int64_t targetSR = 48000;
    const int64_t publishStep = 24000; // ~0.5s
    int64_t cursor = 0;
    int64_t lastPublished = 0;
    float *tmp = NULL;
    int tmpCap = 0;
    int status;
    int iter = 0;
    bool ok = true;

    // A fresh demuxer already has the first packets buffered. Seeking to zero
    // on a delayed Matroska track can land in the following cluster instead.
    // The fallback analysis may bridge isolated bad packets. Never certify a
    // damaged stream as a complete playback cache, or swallow I/O/cancel errors.
    int badPackets = 0, consecutive = 0;
    int64_t gapStart = -1;
    for (;;) {
        status = nextFrame(d);
        if (peaks && status == AVERROR_INVALIDDATA && ++badPackets <= 16 && ++consecutive <= 3) {
            if (shouldCancel && shouldCancel(ctx)) { ok = false; break; }
            if (gapStart < 0) gapStart = cursor;
            continue;
        }
        if (status != 0) break;
        consecutive = 0;
        if (gapStart >= 0 && d->frame->best_effort_timestamp == AV_NOPTS_VALUE) { ok = false; break; }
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

        if (!isfinite(d->position) || fabs(d->position * targetSR) >= 0x1p61) { ok = false; break; }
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
            double sample = d->position * (double)targetSR;
            int64_t ptsSample = sample >= (double)maxSamples ? maxSamples : llround(sample);
            if (ptsSample - cursor > 240) cursor = ptsSample;
        }
        if (gapStart >= 0) {
            // Keep the gap and its boundary bins out of silence detection.
            int first = (int)(gapStart * bins / maxSamples);
            int last = (int)(cursor * bins / maxSamples);
            for (int i = first; i <= last && i < bins; ++i) peaks[i] = INFINITY;
            gapStart = -1;
        }
        if (cursor >= maxSamples) {
            status = AVERROR_EOF; // Audio can outlast the video timeline.
            break;
        }

        int64_t toCopy = (int64_t)validOut;
        if (cursor + toCopy > maxSamples) toCopy = maxSamples - cursor;
        if (toCopy > 0) {
            storeAudio(outMono48k, peaks, bins, maxSamples, cursor, tmp + srcOffset, toCopy);
            cursor += toCopy;
            if (cursor == maxSamples) { status = AVERROR_EOF; break; }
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

    if (status != AVERROR_EOF || gapStart >= 0) ok = false;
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
                        storeAudio(outMono48k, peaks, bins, maxSamples, cursor, tmp, toCopy);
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

bool SCExtractPCMIntoMappedBuffer(const char *path, float *pcm, int64_t maxSamples,
                                  SCAtomicU64 *valid, int64_t *written,
                                  bool (*shouldCancel)(void *), void *ctx) {
    return extractAudio(NULL, 0, path, pcm, maxSamples, valid, written, shouldCancel, ctx);
}

bool SCExtractWaveform(const char *path, double duration, int bins, float *outBins,
                       bool (*shouldCancel)(void *), void *ctx) {
    if (!outBins || bins <= 0 || !isfinite(duration) || duration <= 0 ||
        ceil(duration * 48000) >= INT64_MAX / bins) return false;
    memset(outBins, 0, (size_t)bins * sizeof(float));
    return extractAudio(outBins, bins, path, NULL, (int64_t)ceil(duration * 48000),
                        NULL, NULL, shouldCancel, ctx);
}

// PacketMovie maps both tracks' edits itself. Applying video edits here
// would return discarded preroll with negative DTS for a trimmed source.
struct SCPacketReader {
    AVFormatContext *file;
    AVPacket *packet;
    int index;
    int64_t next;
};

void SCFreePackets(SCPacketReader *r) {
    if (!r) return;
    av_packet_free(&r->packet);
    avformat_close_input(&r->file);
    av_free(r);
}

SCPacketReader *SCOpenPackets(const char *path, bool audio) {
    SCPacketReader *r = av_mallocz(sizeof(*r));
    if (!r) return NULL;
    const AVInputFormat *mov = av_find_input_format("mov");
    AVDictionary *options = NULL;
    if (!mov || av_dict_set(&options, "ignore_editlist", "1", 0) < 0 ||
        avformat_open_input(&r->file, path, mov, &options) < 0 || options ||
        !(r->packet = av_packet_alloc())) goto fail;
    r->index = -1;
    for (unsigned i = 0; i < r->file->nb_streams; i++) {
        AVStream *stream = r->file->streams[i];
        if (stream->codecpar->codec_type != (audio ? AVMEDIA_TYPE_AUDIO : AVMEDIA_TYPE_VIDEO)) {
            stream->discard = AVDISCARD_ALL;
            continue;
        }
        if (r->index >= 0 || stream->codecpar->codec_id != (audio ? AV_CODEC_ID_AAC : AV_CODEC_ID_H264) ||
            stream->time_base.num != 1 || stream->time_base.den <= 0 || stream->codecpar->video_delay ||
            (stream->disposition & AV_DISPOSITION_ATTACHED_PIC)) goto fail;
        r->index = i;
    }
    if (r->index < 0) goto fail;
    if (!audio) {
        // Fragmented MOV may expose no reordering information until FFmpeg
        // parses the first GOP. Stream probing queues the packets for the reader.
        r->file->max_analyze_duration = AV_TIME_BASE;
        r->file->probesize = 1024 * 1024;
        if (avformat_find_stream_info(r->file, NULL) < 0 ||
            r->file->streams[r->index]->codecpar->video_delay) goto fail;
    }
    return r;
fail:
    av_dict_free(&options);
    SCFreePackets(r);
    return NULL;
}

int SCVideoIndexScale(const SCPacketReader *r) {
    if (!r) return 0;
    AVStream *s = r->file->streams[r->index];
    const AVIndexEntry *first = avformat_index_get_entry(s, 0);
    if (s->codecpar->codec_id != AV_CODEC_ID_H264 || s->codecpar->video_delay ||
        s->start_time != 0 || !first || first->timestamp != 0 ||
        !(first->flags & AVINDEX_KEYFRAME)) return 0;
    return s->time_base.den;
}

int64_t SCVideoIndexSync(const SCPacketReader *r, int64_t tick, bool backwards) {
    if (!SCVideoIndexScale(r) || tick < 0) return -1;
    AVStream *s = r->file->streams[r->index];
    const AVIndexEntry *entry = avformat_index_get_entry_from_timestamp(
        s, tick, backwards ? AVSEEK_FLAG_BACKWARD : 0);
    return entry && (entry->flags & AVINDEX_KEYFRAME) && !(entry->flags & AVINDEX_DISCARD_FRAME)
        ? entry->timestamp : -1;
}

int SCReadPacket(SCPacketReader *r, SCMediaPacket *out) {
    if (!out) return -1;
    *out = (SCMediaPacket){0};
    if (!r || !r->packet || !r->file) return -1;
    AVPacket *p = r->packet;
    for (;;) {
        av_packet_unref(p);
        int result = av_read_frame(r->file, p);
        if (result == AVERROR_EOF) return 0;
        if (result < 0) return -1;
        if (p->stream_index == r->index) break;
    }
    if (p->pts != p->dts || p->dts != r->next || p->duration <= 0 ||
        p->duration > INT64_MAX - r->next || p->size <= 0 || !p->data ||
        (p->flags & (AV_PKT_FLAG_CORRUPT | AV_PKT_FLAG_DISCARD))) return -1;
    AVStream *stream = r->file->streams[r->index];
    size_t configSize = 0;
    const uint8_t *config = av_packet_get_side_data(p, AV_PKT_DATA_NEW_EXTRADATA, &configSize);
    if (config && (!(p->flags & AV_PKT_FLAG_KEY) || stream->codecpar->codec_id != AV_CODEC_ID_H264 ||
                   !configSize)) return -1;
    if (!config && !r->next && stream->codecpar->codec_id == AV_CODEC_ID_H264) {
        if (stream->codecpar->extradata_size <= 0 || !stream->codecpar->extradata) return -1;
        config = stream->codecpar->extradata;
        configSize = stream->codecpar->extradata_size;
    }
    r->next += p->duration;
    *out = (SCMediaPacket){p->data, p->size, p->dts, p->duration,
        stream->time_base.den, (p->flags & AV_PKT_FLAG_KEY) != 0, config, configSize};
    return 1;
}
