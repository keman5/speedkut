#include "MediaDecoder.h"
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
#include <math.h>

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

bool SCReadVideoNV12(SCDecoder *d, double seconds, uint8_t *yPlane, int yStride, uint8_t *uvPlane, int uvStride, int width, int height) {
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
        if (!seekTo(d, fmax(0, first / 48000.0 - 0.25))) return false;
    }
    int64_t end = first + frames;
    while (first < end) {
        if (first >= d->audioStart + d->audioFrames || !d->audioFrames) {
            int status = decodeAudio(d);
            if (status < 0) return status == AVERROR_EOF;
        }
        if (d->audioStart >= end) break;
        int64_t from = FFMAX(first, d->audioStart);
        int64_t to = FFMIN(end, d->audioStart + d->audioFrames);
        if (to <= from) continue;
        memcpy(output, d->audio + (from - d->audioStart) * 4, (size_t)(to - from) * 4);
        output += (to - first) * 4;
        first = to;
    }
    return true;
}
