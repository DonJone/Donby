#include "dk_cast_remux_internal.h"

#include <stdlib.h>
#include <string.h>

#include <libavutil/dict.h>
#include <libavutil/mathematics.h>

typedef struct {
    DKCastRemuxer* remuxer;
    DKCastStreamWriteCallback write_cb;
    void* write_opaque;
    bool write_failed;
} DKCastFMP4WriteCtx;

static int dk_cast_fmp4_avio_write(void* opaque, const uint8_t* buf, int buf_size) {
    DKCastFMP4WriteCtx* ctx = (DKCastFMP4WriteCtx*)opaque;
    if (!ctx || !ctx->write_cb || !ctx->remuxer) return AVERROR_EXIT;
    if (atomic_load_explicit(&ctx->remuxer->aborted, memory_order_relaxed) != 0) {
        ctx->write_failed = true;
        return AVERROR_EXIT;
    }
    if (buf_size <= 0) return 0;
    int written = ctx->write_cb(ctx->write_opaque, buf, buf_size);
    if (written < 0) {
        ctx->write_failed = true;
        return AVERROR_EXIT;
    }
    return written;
}

static uint32_t dk_cast_fmp4_video_tag(enum AVCodecID codec_id) {
    if (codec_id == AV_CODEC_ID_HEVC) return MKTAG('h', 'v', 'c', '1');
    if (codec_id == AV_CODEC_ID_H264) return MKTAG('a', 'v', 'c', '1');
    return 0;
}

static int dk_cast_setup_fmp4_muxer(
    DKCastRemuxer* r,
    DKCastFMP4WriteCtx* wctx,
    AVFormatContext** out_fmt_ptr,
    AVStream** out_vst_ptr,
    AVStream** out_ast_ptr,
    AVIOContext** out_avio_ptr
) {
    AVFormatContext* out_fmt = NULL;
    int ret = avformat_alloc_output_context2(&out_fmt, NULL, "mp4", NULL);
    if (ret < 0 || !out_fmt) return ret < 0 ? ret : AVERROR(ENOMEM);

    uint8_t* avio_buf = (uint8_t*)av_malloc(DK_CAST_AVIO_BUF_SIZE);
    if (!avio_buf) { avformat_free_context(out_fmt); return AVERROR(ENOMEM); }

    AVIOContext* avio = avio_alloc_context(
        avio_buf, DK_CAST_AVIO_BUF_SIZE, 1, wctx, NULL, dk_cast_fmp4_avio_write, NULL
    );
    if (!avio) { av_free(avio_buf); avformat_free_context(out_fmt); return AVERROR(ENOMEM); }
    avio->seekable = 0;
    out_fmt->pb = avio;
    out_fmt->flags |= AVFMT_FLAG_CUSTOM_IO;

    AVStream* in_vst = r->in_fmt->streams[r->video_idx];
    AVStream* out_vst = avformat_new_stream(out_fmt, NULL);
    if (!out_vst) { ret = AVERROR(ENOMEM); goto fail; }
    if ((ret = avcodec_parameters_copy(out_vst->codecpar, in_vst->codecpar)) < 0) goto fail;
    out_vst->codecpar->codec_tag = dk_cast_fmp4_video_tag(in_vst->codecpar->codec_id);
    out_vst->time_base = (AVRational){1, 90000};
    out_vst->sample_aspect_ratio = in_vst->sample_aspect_ratio;
    out_vst->avg_frame_rate = in_vst->avg_frame_rate;
    out_vst->r_frame_rate = in_vst->r_frame_rate;

    AVStream* out_ast = NULL;
    if (r->audio_idx >= 0) {
        out_ast = avformat_new_stream(out_fmt, NULL);
        if (!out_ast) { ret = AVERROR(ENOMEM); goto fail; }
        ret = (r->transcode_audio && r->audio_enc)
            ? avcodec_parameters_from_context(out_ast->codecpar, r->audio_enc)
            : avcodec_parameters_copy(out_ast->codecpar, r->in_fmt->streams[r->audio_idx]->codecpar);
        if (ret < 0) goto fail;
        out_ast->codecpar->codec_tag = 0;
        out_ast->time_base = (AVRational){1, DK_CAST_AAC_RATE};
    }

    AVDictionary* opts = NULL;
    av_dict_set(&opts, "movflags", "frag_keyframe+empty_moov+default_base_moof", 0);
    ret = avformat_write_header(out_fmt, &opts);
    av_dict_free(&opts);
    if (ret < 0) goto fail;

    *out_fmt_ptr = out_fmt;
    *out_vst_ptr = out_vst;
    *out_ast_ptr = out_ast;
    *out_avio_ptr = avio;
    return 0;

fail:
    out_fmt->pb = NULL;
    avformat_free_context(out_fmt);
    av_freep(&avio->buffer);
    avio_context_free(&avio);
    return ret;
}

int32_t dk_cast_remux_stream_fmp4(
    DKCastRemuxer* remuxer,
    double start_sec,
    DKCastStreamWriteCallback write_cb,
    void* write_opaque
) {
    if (!remuxer || !write_cb) return AVERROR(EINVAL);
    if (start_sec < 0.0) start_sec = 0.0;

    pthread_mutex_lock(&remuxer->lock);
    if (atomic_load_explicit(&remuxer->aborted, memory_order_acquire) != 0 ||
        atomic_load_explicit(&remuxer->closed, memory_order_acquire) != 0) {
        pthread_mutex_unlock(&remuxer->lock);
        return AVERROR_EXIT;
    }

    int64_t saved_base_us = remuxer->base_time_us;
    dk_cast_reset_after_seek(remuxer);

    int64_t target_us = saved_base_us + (int64_t)(start_sec * (double)AV_TIME_BASE);
    int sret = av_seek_frame(remuxer->in_fmt, -1, target_us, AVSEEK_FLAG_BACKWARD);
    if (sret < 0 && start_sec > 0.01) {
        sret = avformat_seek_file(remuxer->in_fmt, -1, INT64_MIN, target_us, target_us, 0);
    }
    if (sret < 0 && start_sec > 0.01) {
        pthread_mutex_unlock(&remuxer->lock);
        return sret;
    }

    DKCastFMP4WriteCtx wctx = {
        .remuxer = remuxer,
        .write_cb = write_cb,
        .write_opaque = write_opaque,
        .write_failed = false
    };
    AVFormatContext* out_fmt = NULL;
    AVStream *out_vst = NULL, *out_ast = NULL;
    AVIOContext* out_avio = NULL;
    AVPacket *pkt = av_packet_alloc(), *aux_pkt = av_packet_alloc();
    int ret = (!pkt || !aux_pkt)
        ? AVERROR(ENOMEM)
        : dk_cast_setup_fmp4_muxer(remuxer, &wctx, &out_fmt, &out_vst, &out_ast, &out_avio);
    if (ret < 0) goto cleanup;

    AVStream* in_vst = remuxer->in_fmt->streams[remuxer->video_idx];
    bool waiting_keyframe = true;
    bool did_rebase = false;
    DKCastTrackClock vclock = {0, false}, aclock = {0, false};

    while (true) {
        if (wctx.write_failed || atomic_load_explicit(&remuxer->aborted, memory_order_relaxed) != 0) {
            ret = AVERROR_EXIT;
            goto cleanup;
        }
        int rret = av_read_frame(remuxer->in_fmt, pkt);
        if (rret < 0) {
            if (rret == AVERROR_EOF) { remuxer->eof_reached = true; ret = 0; break; }
            ret = rret;
            goto cleanup;
        }

        if (pkt->stream_index == remuxer->video_idx) {
            bool is_kf = (pkt->flags & AV_PKT_FLAG_KEY) != 0;
            if (waiting_keyframe && !is_kf) { av_packet_unref(pkt); continue; }
            waiting_keyframe = false;
            if (!did_rebase) {
                int64_t kf_ts = (pkt->dts != AV_NOPTS_VALUE) ? pkt->dts : pkt->pts;
                if (kf_ts != AV_NOPTS_VALUE) {
                    remuxer->base_time_us = av_rescale_q(kf_ts, in_vst->time_base, AV_TIME_BASE_Q);
                }
                did_rebase = true;
            }
            pkt->stream_index = out_vst->index;
            dk_cast_normalize_packet_ts(pkt, in_vst->time_base, out_vst->time_base, remuxer->base_time_us, 3750, &vclock);
            int wret = av_interleaved_write_frame(out_fmt, pkt);
            av_packet_unref(pkt);
            if (wret < 0 || wctx.write_failed) { ret = wctx.write_failed ? AVERROR_EXIT : wret; goto cleanup; }
        } else if (pkt->stream_index == remuxer->audio_idx && out_ast != NULL) {
            if (waiting_keyframe) { av_packet_unref(pkt); continue; }
            int aret = dk_cast_process_audio_packet(remuxer, pkt, out_fmt, out_ast, aux_pkt, &aclock);
            if (aret < 0 || wctx.write_failed) { ret = wctx.write_failed ? AVERROR_EXIT : aret; goto cleanup; }
        } else {
            av_packet_unref(pkt);
        }
    }

    if (!wctx.write_failed && ret == 0) {
        if (remuxer->eof_reached) dk_cast_flush_audio_eof(remuxer, out_fmt, out_ast, aux_pkt, &aclock);
        av_write_trailer(out_fmt);
        if (out_avio) avio_flush(out_avio);
    }

cleanup:
    remuxer->base_time_us = saved_base_us;
    if (out_fmt) {
        out_fmt->pb = NULL;
        avformat_free_context(out_fmt);
    }
    if (out_avio) {
        av_freep(&out_avio->buffer);
        avio_context_free(&out_avio);
    }
    av_packet_free(&pkt);
    av_packet_free(&aux_pkt);
    pthread_mutex_unlock(&remuxer->lock);
    return ret;
}
