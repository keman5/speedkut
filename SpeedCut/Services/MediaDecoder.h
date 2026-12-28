#ifndef SPEEDCUT_MEDIA_DECODER_H
#define SPEEDCUT_MEDIA_DECODER_H

#include <stdint.h>
#include <stdbool.h>

typedef struct {
    uint64_t bits;
} SCAtomicU64;

uint64_t SCAtomicLoadU64(const SCAtomicU64 *a);
void SCAtomicStoreU64(SCAtomicU64 *a, uint64_t v);

typedef struct SCDecoder SCDecoder;
typedef struct {
    double duration;
    double fps;
    int width;
    int height;
    bool hasAudio;
} SCMediaInfo;

// Each handle owns a demuxer and one decoder. Use it on a single serial queue.
SCDecoder *SCOpen(const char *path, bool audio, SCMediaInfo *info);
void SCClose(SCDecoder *decoder);
bool SCReadVideo(SCDecoder *decoder, double seconds, uint8_t *bgra, int width, int height, int stride);
bool SCReadVideoFast(SCDecoder *decoder, double seconds, uint8_t *bgra, int width, int height, int stride);
bool SCReadVideoNV12(SCDecoder *decoder, double seconds, uint8_t *yPlane, int yStride, uint8_t *uvPlane, int uvStride, int width, int height);
bool SCReadAudio(SCDecoder *decoder, int64_t firstSample, int frames, uint8_t *stereoPCM);
bool SCExtractWaveform(const char *path, double duration, int bins, float *outBins, bool (*shouldCancel)(void *ctx), void *ctx);
bool SCExtractPCMToFile(const char *mediaPath, const char *pcmPath, double duration, int waveBins, float *outWaveBins);
bool SCExtractPCMIntoMappedBuffer(
    const char *path,
    float *outMono48k,
    int64_t maxSamples,
    SCAtomicU64 *validSamplesAtomic,
    int64_t *outWrittenSamples,
    bool (*shouldCancel)(void *ctx),
    void *ctx
);
#endif

