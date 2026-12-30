#ifndef SPEEDCUT_MEDIA_DECODER_H
#define SPEEDCUT_MEDIA_DECODER_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

typedef struct {
    uint64_t bits;
} SCAtomicU64;

uint64_t SCAtomicLoadU64(const SCAtomicU64 *a);
void SCAtomicStoreU64(SCAtomicU64 *a, uint64_t v);

// Heap-allocated shared atomic state box to avoid Swift exclusivity violations
// when main/decode threads and the real-time audio render thread access fields concurrently.
typedef struct {
    SCAtomicU64 targetSample;
    SCAtomicU64 playheadSample;
    SCAtomicU64 mode;
    SCAtomicU64 playClipEndSample;
    SCAtomicU64 jumpRequestSample;
    SCAtomicU64 jumpSeq;
    SCAtomicU64 currentVelocity;
    SCAtomicU64 validSampleCount;
} SCScrubSharedState;

SCScrubSharedState *SCScrubSharedStateCreate(void);
void SCScrubSharedStateDestroy(SCScrubSharedState *state);
SCAtomicU64 *SCScrubValidSampleCountPtr(SCScrubSharedState *state);

typedef struct SCDecoder SCDecoder;
typedef struct {
    double duration;
    double fps;
    int width;
    int height;
    bool hasAudio;
    int rotation;     // Display rotation in degrees: 0, 90, 180, or 270
    bool isHD;        // True if display dimensions are HD (>= 1280 or >= 720)
    bool isPQ, isHLG;
    bool uses709Matrix, isDisplayP3, isSRGB, has709Primaries;
    bool isFullRange; // True if source pixel range is JPEG/full
} SCMediaInfo;

// Each handle owns a demuxer and one decoder. Use it on a single serial queue.
// Packet export only. The caller maps MOV edits into raw media timestamps.
SCDecoder *SCOpenRawVideo(const char *path, SCMediaInfo *info);
SCDecoder *SCOpen(const char *path, bool audio, SCMediaInfo *info);
void SCClose(SCDecoder *decoder);
double SCVideoFrameTime(const SCDecoder *decoder);
// Edge times in seconds relative to the first video PTS, before applying movie edits.
// One result per requested edge. Unreadable and non-sync samples stay zero.
void SCVideoSyncMask(const char *path, const double *edges, int count, uint8_t *results);
bool SCVideoCutsAreSync(const char *path, const double *edges, int count);
double SCNextVideoKeyframe(const SCDecoder *decoder, double seconds);
void SCConfigureScrubDecoder(SCDecoder *decoder);
bool SCReadVideo(SCDecoder *decoder, double seconds, uint8_t *bgra, int width, int height, int stride);
bool SCReadVideoFast(SCDecoder *decoder, double seconds, uint8_t *bgra, int width, int height, int stride);
bool SCReadVideoBiPlanar(SCDecoder *decoder, double seconds, bool hdr, uint8_t *yPlane, int yStride, uint8_t *uvPlane, int uvStride, int width, int height);
bool SCReadAudio(SCDecoder *decoder, int64_t firstSample, int frames, uint8_t *stereoPCM);
bool SCReadMonoAudio(SCDecoder *decoder, int64_t firstSample, int frames, float *monoPCM);
bool SCExtractWaveform(const char *path, double duration, int bins, float *outBins, bool (*shouldCancel)(void *ctx), void *ctx);
bool SCExtractPCMIntoMappedBuffer(
    const char *path,
    float *outMono48k,
    int64_t maxSamples,
    SCAtomicU64 *validSamplesAtomic,
    int64_t *outWrittenSamples,
    bool (*shouldCancel)(void *ctx),
    void *ctx
);
typedef struct SCPacketReader SCPacketReader;
typedef struct {
    uint8_t *bytes; // Borrowed until the next read or close.
    int size;
    int64_t start, duration;
    int timescale;
    bool sync;
    const uint8_t *configuration; // First packet and subsequent format switches only.
    size_t configurationSize;
} SCMediaPacket;
SCPacketReader *SCOpenPackets(const char *path, bool audio);
// Exact media-time sync index for zero-origin, non-reordered AVC only.
int SCVideoIndexScale(const SCPacketReader *reader);
int64_t SCVideoIndexSync(const SCPacketReader *reader, int64_t tick, bool backwards);
void SCFreePackets(SCPacketReader *reader);
// Returns 1 for a packet, 0 at EOF, -1 on failure or unsupported timing.
int SCReadPacket(SCPacketReader *reader, SCMediaPacket *packet);
#endif

