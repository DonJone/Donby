#pragma once
#include "donby_cast_remux.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>

#include <libavcodec/avcodec.h>
#include <libavcodec/bsf.h>
#include <libavformat/avformat.h>
#include <libavutil/audio_fifo.h>
#include <libavutil/avutil.h>
#include <libswresample/swresample.h>

#define DK_CAST_AVIO_BUF_SIZE (64 * 1024)
#define DK_CAST_AAC_RATE      48000
#define DK_CAST_AAC_CHANNELS  2
#define DK_CAST_AAC_BITRATE   256000

struct DKCastRemuxer {
    pthread_mutex_t lock;
    _Atomic int aborted;
    _Atomic int closed;

    DKCustomIOReadCallback read_cb;
    DKCustomIOSeekCallback seek_cb;
    DKCustomIOAbortCallback abort_cb;
    DKCustomIOCloseCallback close_cb;
    void* io_opaque;

    AVFormatContext* in_fmt;
    AVIOContext* custom_avio;
    AVBSFContext* video_bsf;
    int video_idx, audio_idx;
    int64_t base_time_us;

    AVCodecContext* audio_dec;
    AVCodecContext* audio_enc;
    struct SwrContext* swr;
    AVAudioFifo* audio_fifo;
    AVFrame* dec_frame;
    AVFrame* enc_frame;
    int swr_in_rate, swr_in_channels;
    enum AVSampleFormat swr_in_fmt;
    int64_t audio_next_pts;

    AVPacket* pending_pkt;
    bool transcode_audio, audio_pts_initialized, has_pending_pkt, eof_reached;
    DKCastMediaProbe probe;
};

typedef struct {
    int64_t last_dts;
    bool has_last_dts;
} DKCastTrackClock;

void dk_cast_normalize_packet_ts(
    AVPacket* pkt, AVRational in_tb, AVRational out_tb,
    int64_t base_time_us, int64_t default_step, DKCastTrackClock* clock
);
int dk_cast_process_audio_packet(
    DKCastRemuxer* r, AVPacket* pkt, AVFormatContext* out_fmt,
    AVStream* out_ast, AVPacket* enc_pkt, DKCastTrackClock* aclock
);
void dk_cast_flush_audio_eof(
    DKCastRemuxer* r, AVFormatContext* out_fmt, AVStream* out_ast,
    AVPacket* enc_pkt, DKCastTrackClock* aclock
);
void dk_cast_reset_after_seek(DKCastRemuxer* r);
