#pragma once
#include <stdint.h>
#include <stdbool.h>
#include "donby_kernel.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct DKCastRemuxer DKCastRemuxer;

typedef struct {
    double duration_sec;
    int32_t width;
    int32_t height;
    char video_codec[32];
    char audio_codec[32];
    bool audio_needs_transcode;
    bool is_hevc;
    bool is_hdr;
    int32_t video_stream_index;
    int32_t audio_stream_index;
} DKCastMediaProbe;

DKCastRemuxer* dk_cast_remux_open_path(
    const char* path,
    int32_t preferred_audio_index,
    bool force_aac_audio,
    DKCastMediaProbe* out_probe
);

DKCastRemuxer* dk_cast_remux_open_custom_io(
    DKCustomIOReadCallback read_cb,
    DKCustomIOSeekCallback seek_cb,
    DKCustomIOAbortCallback abort_cb,
    DKCustomIOCloseCallback close_cb,
    void* opaque,
    int32_t preferred_audio_index,
    bool force_aac_audio,
    DKCastMediaProbe* out_probe
);

void dk_cast_remux_request_abort(DKCastRemuxer* remuxer);
void dk_cast_remux_close(DKCastRemuxer* remuxer);

int32_t dk_cast_remux_produce_ts_segment(
    DKCastRemuxer* remuxer,
    double start_sec,
    double duration_sec,
    bool need_seek,
    uint8_t** out_buf,
    int32_t* out_len,
    double* out_actual_duration
);

typedef int (*DKCastStreamWriteCallback)(void* opaque, const uint8_t* data, int len);

// Streams lossless video-copy Fragmented MP4 (hvc1/avc1 + AAC/passthrough) from start_sec into write_cb.
// Returns 0 on EOF, AVERROR_EXIT on abort/disconnect, or negative FFmpeg error code.
int32_t dk_cast_remux_stream_fmp4(
    DKCastRemuxer* remuxer,
    double start_sec,
    DKCastStreamWriteCallback write_cb,
    void* write_opaque
);

// Streams real-time VideoToolbox H.264 hardware-transcoded MPEG-TS with libass subtitle burn-in.
// Returns 0 on EOF, AVERROR_EXIT on abort/disconnect, or negative FFmpeg error code.
int32_t dk_cast_remux_stream_burnin_ts(
    DKCastRemuxer* remuxer,
    double start_sec,
    const uint8_t* ass_data,
    int32_t ass_len,
    int32_t max_height,
    DKCastStreamWriteCallback write_cb,
    void* write_opaque
);

void dk_cast_remux_free_buffer(uint8_t* buf);

// Extracts an embedded text subtitle track (SRT/ASS/SSA/WebVTT/MOV_TEXT) from a local file into UTF-8 SRT.
// Returns 0 on success (caller frees *out_buf with dk_cast_remux_free_buffer), or negative error code.
int32_t dk_cast_extract_subtitle_srt_path(
    const char* path,
    int32_t stream_index,
    uint8_t** out_buf,
    int32_t* out_len
);

#ifdef __cplusplus
}
#endif
