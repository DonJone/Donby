#include "dk_cast_remux_internal.h"

#include <math.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>

#include <ass/ass.h>
#include <libavutil/dict.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libavutil/mathematics.h>
#include <libavutil/opt.h>
#include <libswscale/swscale.h>

typedef struct {
    DKCastRemuxer* remuxer;
    DKCastStreamWriteCallback write_cb;
    void* write_opaque;
    bool write_failed;
} DKCastBurnInWriteCtx;

typedef struct {
    AVCodecContext* vdec;
    AVBufferRef* hw_dev;
    AVCodecContext* venc;
    struct SwsContext* sws;
    ASS_Library* ass_lib;
    ASS_Renderer* ass_ren;
    ASS_Track* ass_track;
    AVFormatContext* out_fmt;
    AVIOContext* out_avio;
    AVStream* out_vst;
    AVStream* out_ast;
    AVFrame* raw_frame;
    AVFrame* sw_frame;
    AVFrame* enc_frame;
    AVPacket* enc_pkt;
    int out_w;
    int out_h;
    int64_t saved_base_us;
    int64_t default_v_step;
    int64_t last_enc_pts;
    bool has_last_enc_pts;
    bool did_rebase;
    DKCastBurnInWriteCtx wctx;
} DKCastBurnInState;

static void dk_cast_ass_quiet_cb(int level, const char* fmt, va_list args, void* data) {
    (void)level; (void)fmt; (void)args; (void)data;
}

static int dk_cast_burnin_avio_write(void* opaque, const uint8_t* buf, int buf_size) {
    DKCastBurnInWriteCtx* ctx = (DKCastBurnInWriteCtx*)opaque;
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

static void dk_cast_blend_ass_frame(AVFrame* frame, ASS_Image* img) {
    if (!frame || !img) return;
    const bool is_nv12 = (frame->format == AV_PIX_FMT_NV12);
    const bool is_yuv420p = (frame->format == AV_PIX_FMT_YUV420P);
    if (!is_nv12 && !is_yuv420p) return;

    const int fw = frame->width;
    const int fh = frame->height;
    for (ASS_Image* im = img; im != NULL; im = im->next) {
        if (im->w <= 0 || im->h <= 0 || !im->bitmap) continue;
        const int opacity = 255 - (int)(im->color & 0xFFu);
        if (opacity <= 0) continue;

        const int r = (int)((im->color >> 24) & 0xFFu);
        const int g = (int)((im->color >> 16) & 0xFFu);
        const int b = (int)((im->color >> 8) & 0xFFu);
        const int y_c = ((47 * r + 157 * g + 16 * b + 128) >> 8) + 16;
        const int u_c = ((-26 * r - 87 * g + 112 * b + 128) >> 8) + 128;
        const int v_c = ((112 * r - 102 * g - 10 * b + 128) >> 8) + 128;

        const int x0 = im->dst_x < 0 ? -im->dst_x : 0;
        const int y0 = im->dst_y < 0 ? -im->dst_y : 0;
        const int x1 = (im->dst_x + im->w > fw) ? (fw - im->dst_x) : im->w;
        const int y1 = (im->dst_y + im->h > fh) ? (fh - im->dst_y) : im->h;
        if (x0 >= x1 || y0 >= y1) continue;

        for (int sy = y0; sy < y1; sy++) {
            const int dy = im->dst_y + sy;
            const uint8_t* src = im->bitmap + sy * im->stride;
            uint8_t* dst_y = frame->data[0] + dy * frame->linesize[0];
            const bool chroma_row = ((dy & 1) == 0);
            uint8_t* dst_uv = is_nv12 ? (frame->data[1] + (dy >> 1) * frame->linesize[1]) : NULL;
            uint8_t* dst_u = is_yuv420p ? (frame->data[1] + (dy >> 1) * frame->linesize[1]) : NULL;
            uint8_t* dst_v = is_yuv420p ? (frame->data[2] + (dy >> 1) * frame->linesize[2]) : NULL;

            for (int sx = x0; sx < x1; sx++) {
                const int m = src[sx];
                if (m == 0) continue;
                const int a = (opacity * m + 127) / 255;
                if (a == 0) continue;
                const int inv_a = 255 - a;
                const int dx = im->dst_x + sx;
                dst_y[dx] = (uint8_t)((dst_y[dx] * inv_a + y_c * a + 127) / 255);
                if (chroma_row && ((dx & 1) == 0)) {
                    if (is_nv12) {
                        dst_uv[dx] = (uint8_t)((dst_uv[dx] * inv_a + u_c * a + 127) / 255);
                        dst_uv[dx + 1] = (uint8_t)((dst_uv[dx + 1] * inv_a + v_c * a + 127) / 255);
                    } else {
                        const int cx = dx >> 1;
                        dst_u[cx] = (uint8_t)((dst_u[cx] * inv_a + u_c * a + 127) / 255);
                        dst_v[cx] = (uint8_t)((dst_v[cx] * inv_a + v_c * a + 127) / 255);
                    }
                }
            }
        }
    }
}

static int dk_cast_burnin_open_decoder(AVStream* in_vst, AVCodecContext** out_dec, AVBufferRef** out_hw) {
    const AVCodec* dec = avcodec_find_decoder(in_vst->codecpar->codec_id);
    if (!dec) return AVERROR_DECODER_NOT_FOUND;

    // Try VideoToolbox hardware decode first; fall back seamlessly to multithreaded software decode.
    for (int attempt = 0; attempt < 2; attempt++) {
        AVCodecContext* ctx = avcodec_alloc_context3(dec);
        if (!ctx) return AVERROR(ENOMEM);
        int ret = avcodec_parameters_to_context(ctx, in_vst->codecpar);
        if (ret < 0) { avcodec_free_context(&ctx); return ret; }

        AVBufferRef* hw = NULL;
        if (attempt == 0) {
            if (av_hwdevice_ctx_create(&hw, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0) == 0 && hw) {
                ctx->hw_device_ctx = av_buffer_ref(hw);
            } else {
                avcodec_free_context(&ctx);
                continue;
            }
        } else {
            ctx->thread_count = 0;
        }

        ret = avcodec_open2(ctx, dec, NULL);
        if (ret == 0) {
            *out_dec = ctx;
            *out_hw = hw;
            return 0;
        }
        av_buffer_unref(&hw);
        avcodec_free_context(&ctx);
    }
    return AVERROR_EXTERNAL;
}

static int dk_cast_burnin_open_encoder(
    AVStream* in_vst, AVFormatContext* in_fmt, int out_w, int out_h,
    AVCodecContext** out_enc, int64_t* out_default_step
) {
    const AVCodec* enc = avcodec_find_encoder_by_name("h264_videotoolbox");
    bool is_vt = (enc != NULL);
    if (!enc) enc = avcodec_find_encoder_by_name("libx264");
    if (!enc) enc = avcodec_find_encoder(AV_CODEC_ID_H264);
    if (!enc) return AVERROR_ENCODER_NOT_FOUND;

    AVCodecContext* ctx = avcodec_alloc_context3(enc);
    if (!ctx) return AVERROR(ENOMEM);

    AVRational fps = av_guess_frame_rate(in_fmt, in_vst, NULL);
    double fps_d = (fps.num > 0 && fps.den > 0) ? av_q2d(fps) : 0.0;
    if (fps_d < 5.0 || fps_d > 120.0) {
        fps = (AVRational){24000, 1001};
        fps_d = 23.976;
    }

    ctx->width = out_w;
    ctx->height = out_h;
    ctx->pix_fmt = is_vt ? AV_PIX_FMT_NV12 : AV_PIX_FMT_YUV420P;
    ctx->time_base = (AVRational){1, 90000};
    ctx->framerate = fps;
    int gop = (int)llround(fps_d * 2.0);
    if (gop < 24) gop = 24;
    if (gop > 120) gop = 120;
    ctx->gop_size = gop;
    ctx->max_b_frames = 0;
    ctx->bit_rate = (out_h >= 1080) ? 10000000 : 6000000;
    ctx->color_range = AVCOL_RANGE_MPEG;
    ctx->colorspace = AVCOL_SPC_BT709;
    ctx->color_primaries = AVCOL_PRI_BT709;
    ctx->color_trc = AVCOL_TRC_BT709;

    if (is_vt) {
        av_opt_set(ctx->priv_data, "realtime", "1", 0);
        av_opt_set(ctx->priv_data, "allow_sw", "1", 0);
        av_opt_set(ctx->priv_data, "profile", "high", 0);
    } else {
        av_opt_set(ctx->priv_data, "preset", "veryfast", 0);
        av_opt_set(ctx->priv_data, "tune", "zerolatency", 0);
        av_opt_set(ctx->priv_data, "profile", "high", 0);
    }

    int ret = avcodec_open2(ctx, enc, NULL);
    if (ret < 0 && is_vt) {
        avcodec_free_context(&ctx);
        enc = avcodec_find_encoder_by_name("libx264");
        if (!enc) enc = avcodec_find_encoder(AV_CODEC_ID_H264);
        if (!enc) return ret;
        ctx = avcodec_alloc_context3(enc);
        if (!ctx) return AVERROR(ENOMEM);
        ctx->width = out_w;
        ctx->height = out_h;
        ctx->pix_fmt = AV_PIX_FMT_YUV420P;
        ctx->time_base = (AVRational){1, 90000};
        ctx->framerate = fps;
        ctx->gop_size = gop;
        ctx->max_b_frames = 0;
        ctx->bit_rate = (out_h >= 1080) ? 8000000 : 5000000;
        av_opt_set(ctx->priv_data, "preset", "veryfast", 0);
        av_opt_set(ctx->priv_data, "tune", "zerolatency", 0);
        ret = avcodec_open2(ctx, enc, NULL);
    }
    if (ret < 0) { avcodec_free_context(&ctx); return ret; }

    *out_enc = ctx;
    int64_t step = (int64_t)llround(90000.0 / fps_d);
    *out_default_step = step > 0 ? step : 3750;
    return 0;
}

static int dk_cast_burnin_setup_muxer(DKCastRemuxer* r, DKCastBurnInState* st) {
    int ret = avformat_alloc_output_context2(&st->out_fmt, NULL, "mpegts", NULL);
    if (ret < 0 || !st->out_fmt) return ret < 0 ? ret : AVERROR(ENOMEM);

    uint8_t* avio_buf = (uint8_t*)av_malloc(DK_CAST_AVIO_BUF_SIZE);
    if (!avio_buf) return AVERROR(ENOMEM);
    st->out_avio = avio_alloc_context(
        avio_buf, DK_CAST_AVIO_BUF_SIZE, 1, &st->wctx, NULL, dk_cast_burnin_avio_write, NULL
    );
    if (!st->out_avio) { av_free(avio_buf); return AVERROR(ENOMEM); }
    st->out_avio->seekable = 0;
    st->out_fmt->pb = st->out_avio;
    st->out_fmt->flags |= AVFMT_FLAG_CUSTOM_IO;

    st->out_vst = avformat_new_stream(st->out_fmt, NULL);
    if (!st->out_vst) return AVERROR(ENOMEM);
    if ((ret = avcodec_parameters_from_context(st->out_vst->codecpar, st->venc)) < 0) return ret;
    st->out_vst->time_base = (AVRational){1, 90000};
    st->out_vst->avg_frame_rate = st->venc->framerate;
    st->out_vst->r_frame_rate = st->venc->framerate;

    if (r->audio_idx >= 0) {
        st->out_ast = avformat_new_stream(st->out_fmt, NULL);
        if (!st->out_ast) return AVERROR(ENOMEM);
        ret = (r->transcode_audio && r->audio_enc)
            ? avcodec_parameters_from_context(st->out_ast->codecpar, r->audio_enc)
            : avcodec_parameters_copy(st->out_ast->codecpar, r->in_fmt->streams[r->audio_idx]->codecpar);
        if (ret < 0) return ret;
        st->out_ast->codecpar->codec_tag = 0;
        st->out_ast->time_base = (AVRational){1, 90000};
    }

    AVDictionary* opts = NULL;
    av_dict_set(&opts, "mpegts_flags", "resend_headers", 0);
    ret = avformat_write_header(st->out_fmt, &opts);
    av_dict_free(&opts);
    return ret;
}

static int dk_cast_burnin_drain_encoder(DKCastBurnInState* st) {
    while (true) {
        int rret = avcodec_receive_packet(st->venc, st->enc_pkt);
        if (rret == AVERROR(EAGAIN) || rret == AVERROR_EOF) return 0;
        if (rret < 0) return rret;
        st->enc_pkt->stream_index = st->out_vst->index;
        av_packet_rescale_ts(st->enc_pkt, st->venc->time_base, st->out_vst->time_base);
        int wret = av_interleaved_write_frame(st->out_fmt, st->enc_pkt);
        av_packet_unref(st->enc_pkt);
        if (wret < 0 || st->wctx.write_failed) {
            return st->wctx.write_failed ? AVERROR_EXIT : wret;
        }
    }
}

static int dk_cast_burnin_encode_frame(DKCastRemuxer* r, DKCastBurnInState* st, AVStream* in_vst) {
    AVFrame* src = st->raw_frame;
    if (src->format == AV_PIX_FMT_VIDEOTOOLBOX) {
        av_frame_unref(st->sw_frame);
        int tret = av_hwframe_transfer_data(st->sw_frame, src, 0);
        if (tret < 0) return tret;
        st->sw_frame->best_effort_timestamp = src->best_effort_timestamp;
        st->sw_frame->pts = src->pts;
        src = st->sw_frame;
    }

    int64_t ts = (src->best_effort_timestamp != AV_NOPTS_VALUE) ? src->best_effort_timestamp : src->pts;
    int64_t frame_us = (ts != AV_NOPTS_VALUE)
        ? av_rescale_q(ts, in_vst->time_base, AV_TIME_BASE_Q)
        : r->base_time_us;
    if (!st->did_rebase) {
        r->base_time_us = frame_us;
        st->did_rebase = true;
    }

    st->sws = sws_getCachedContext(
        st->sws,
        src->width, src->height, (enum AVPixelFormat)src->format,
        st->out_w, st->out_h, st->venc->pix_fmt,
        SWS_FAST_BILINEAR, NULL, NULL, NULL
    );
    if (!st->sws) return AVERROR(ENOMEM);

    int mret = av_frame_make_writable(st->enc_frame);
    if (mret < 0) return mret;
    sws_scale(
        st->sws,
        (const uint8_t* const*)src->data, src->linesize, 0, src->height,
        st->enc_frame->data, st->enc_frame->linesize
    );

    if (st->ass_ren && st->ass_track) {
        int64_t abs_ms = (frame_us - st->saved_base_us) / 1000;
        if (abs_ms < 0) abs_ms = 0;
        ASS_Image* img = ass_render_frame(st->ass_ren, st->ass_track, (long long)abs_ms, NULL);
        if (img) dk_cast_blend_ass_frame(st->enc_frame, img);
    }

    int64_t rel_pts = av_rescale_q(frame_us - r->base_time_us, AV_TIME_BASE_Q, st->venc->time_base);
    if (rel_pts < 0) rel_pts = 0;
    if (st->has_last_enc_pts && rel_pts <= st->last_enc_pts) {
        rel_pts = st->last_enc_pts + st->default_v_step;
    }
    st->last_enc_pts = rel_pts;
    st->has_last_enc_pts = true;
    st->enc_frame->pts = rel_pts;
    st->enc_frame->pict_type = AV_PICTURE_TYPE_NONE;

    int sret = avcodec_send_frame(st->venc, st->enc_frame);
    if (sret < 0) return sret;
    return dk_cast_burnin_drain_encoder(st);
}

static void dk_cast_burnin_cleanup(DKCastBurnInState* st) {
    if (st->out_fmt) { st->out_fmt->pb = NULL; avformat_free_context(st->out_fmt); }
    if (st->out_avio) { av_freep(&st->out_avio->buffer); avio_context_free(&st->out_avio); }
    if (st->sws) sws_freeContext(st->sws);
    if (st->ass_track) ass_free_track(st->ass_track);
    if (st->ass_ren) ass_renderer_done(st->ass_ren);
    if (st->ass_lib) ass_library_done(st->ass_lib);
    avcodec_free_context(&st->venc);
    avcodec_free_context(&st->vdec);
    av_buffer_unref(&st->hw_dev);
    av_frame_free(&st->raw_frame);
    av_frame_free(&st->sw_frame);
    av_frame_free(&st->enc_frame);
    av_packet_free(&st->enc_pkt);
}

int32_t dk_cast_remux_stream_burnin_ts(
    DKCastRemuxer* remuxer,
    double start_sec,
    const uint8_t* ass_data,
    int32_t ass_len,
    int32_t max_height,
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

    DKCastBurnInState st;
    memset(&st, 0, sizeof(st));
    st.saved_base_us = remuxer->base_time_us;
    st.wctx.remuxer = remuxer;
    st.wctx.write_cb = write_cb;
    st.wctx.write_opaque = write_opaque;

    dk_cast_reset_after_seek(remuxer);

    int64_t target_us = st.saved_base_us + (int64_t)(start_sec * (double)AV_TIME_BASE);
    int sret = av_seek_frame(remuxer->in_fmt, -1, target_us, AVSEEK_FLAG_BACKWARD);
    if (sret < 0 && start_sec > 0.01) {
        sret = avformat_seek_file(remuxer->in_fmt, -1, INT64_MIN, target_us, target_us, 0);
    }
    if (sret < 0 && start_sec > 0.01) {
        pthread_mutex_unlock(&remuxer->lock);
        return sret;
    }

    AVStream* in_vst = remuxer->in_fmt->streams[remuxer->video_idx];
    int src_w = in_vst->codecpar->width;
    int src_h = in_vst->codecpar->height;
    if (src_w <= 0 || src_h <= 0) {
        pthread_mutex_unlock(&remuxer->lock);
        return AVERROR(EINVAL);
    }

    int target_h = (max_height > 0 && src_h > max_height) ? max_height : src_h;
    st.out_h = (target_h & ~1);
    st.out_w = (int)(((int64_t)src_w * st.out_h / src_h) & ~1);
    if (st.out_h < 64) st.out_h = 64;
    if (st.out_w < 64) st.out_w = 64;

    AVPacket *pkt = av_packet_alloc(), *aux_pkt = av_packet_alloc();
    st.raw_frame = av_frame_alloc();
    st.sw_frame = av_frame_alloc();
    st.enc_frame = av_frame_alloc();
    st.enc_pkt = av_packet_alloc();
    int ret = (!pkt || !aux_pkt || !st.raw_frame || !st.sw_frame || !st.enc_frame || !st.enc_pkt)
        ? AVERROR(ENOMEM) : 0;

    if (ret == 0) ret = dk_cast_burnin_open_decoder(in_vst, &st.vdec, &st.hw_dev);
    if (ret == 0) ret = dk_cast_burnin_open_encoder(in_vst, remuxer->in_fmt, st.out_w, st.out_h, &st.venc, &st.default_v_step);
    if (ret == 0) {
        st.enc_frame->format = st.venc->pix_fmt;
        st.enc_frame->width = st.out_w;
        st.enc_frame->height = st.out_h;
        ret = av_frame_get_buffer(st.enc_frame, 32);
    }
    if (ret == 0 && ass_data && ass_len > 0) {
        st.ass_lib = ass_library_init();
        if (st.ass_lib) {
            ass_set_message_cb(st.ass_lib, dk_cast_ass_quiet_cb, NULL);
            st.ass_ren = ass_renderer_init(st.ass_lib);
            if (st.ass_ren) {
                ass_set_frame_size(st.ass_ren, st.out_w, st.out_h);
                ass_set_storage_size(st.ass_ren, st.out_w, st.out_h);
                ass_set_fonts(st.ass_ren, NULL, "PingFang SC", ASS_FONTPROVIDER_AUTODETECT, NULL, 1);
                st.ass_track = ass_read_memory(st.ass_lib, (char*)ass_data, (size_t)ass_len, NULL);
            }
        }
    }
    if (ret == 0) ret = dk_cast_burnin_setup_muxer(remuxer, &st);
    if (ret < 0) goto cleanup;

    bool waiting_keyframe = true;
    DKCastTrackClock aclock = {0, false};

    while (true) {
        if (st.wctx.write_failed || atomic_load_explicit(&remuxer->aborted, memory_order_relaxed) != 0) {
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
            int send_ret = avcodec_send_packet(st.vdec, pkt);
            av_packet_unref(pkt);
            if (send_ret < 0 && send_ret != AVERROR(EAGAIN)) continue;
            while (true) {
                int dec_ret = avcodec_receive_frame(st.vdec, st.raw_frame);
                if (dec_ret == AVERROR(EAGAIN) || dec_ret == AVERROR_EOF) break;
                if (dec_ret < 0) { ret = dec_ret; goto cleanup; }
                int eret = dk_cast_burnin_encode_frame(remuxer, &st, in_vst);
                av_frame_unref(st.raw_frame);
                if (eret < 0) { ret = eret; goto cleanup; }
            }
        } else if (pkt->stream_index == remuxer->audio_idx && st.out_ast != NULL) {
            if (!st.did_rebase) { av_packet_unref(pkt); continue; }
            int aret = dk_cast_process_audio_packet(remuxer, pkt, st.out_fmt, st.out_ast, aux_pkt, &aclock);
            if (aret < 0 || st.wctx.write_failed) {
                ret = st.wctx.write_failed ? AVERROR_EXIT : aret;
                goto cleanup;
            }
        } else {
            av_packet_unref(pkt);
        }
    }

    if (!st.wctx.write_failed && ret == 0) {
        avcodec_send_packet(st.vdec, NULL);
        while (avcodec_receive_frame(st.vdec, st.raw_frame) == 0) {
            int eret = dk_cast_burnin_encode_frame(remuxer, &st, in_vst);
            av_frame_unref(st.raw_frame);
            if (eret < 0) { ret = eret; goto cleanup; }
        }
        avcodec_send_frame(st.venc, NULL);
        ret = dk_cast_burnin_drain_encoder(&st);
        if (ret == 0 && remuxer->eof_reached) {
            dk_cast_flush_audio_eof(remuxer, st.out_fmt, st.out_ast, aux_pkt, &aclock);
        }
        if (ret == 0 && !st.wctx.write_failed) {
            av_write_trailer(st.out_fmt);
            if (st.out_avio) avio_flush(st.out_avio);
        }
    }

cleanup:
    remuxer->base_time_us = st.saved_base_us;
    dk_cast_burnin_cleanup(&st);
    av_packet_free(&pkt);
    av_packet_free(&aux_pkt);
    pthread_mutex_unlock(&remuxer->lock);
    return ret;
}
