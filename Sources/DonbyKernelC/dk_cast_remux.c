#include "dk_cast_remux_internal.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <libavutil/channel_layout.h>
#include <libavutil/dict.h>
#include <libavutil/mathematics.h>
#include <libavutil/opt.h>
#include <libavutil/pixfmt.h>
#include <libavutil/time.h>

static int dk_cast_deadline_cb(void* opaque) { return av_gettime_relative() > *(const int64_t*)opaque ? 1 : 0; }

static int dk_cast_interrupt_cb(void* opaque) {
    DKCastRemuxer* r = (DKCastRemuxer*)opaque;
    return (!r || atomic_load_explicit(&r->aborted, memory_order_relaxed) != 0) ? 1 : 0;
}

static int dk_cast_avio_read(void* opaque, uint8_t* buf, int buf_size) {
    DKCastRemuxer* r = (DKCastRemuxer*)opaque;
    if (!r || !r->read_cb) return AVERROR_EOF;
    if (atomic_load_explicit(&r->aborted, memory_order_relaxed) != 0) return AVERROR_EXIT;
    return r->read_cb(r->io_opaque, buf, buf_size);
}

static int64_t dk_cast_avio_seek(void* opaque, int64_t offset, int whence) {
    DKCastRemuxer* r = (DKCastRemuxer*)opaque;
    if (!r || !r->seek_cb) return AVERROR(ENOSYS);
    if (atomic_load_explicit(&r->aborted, memory_order_relaxed) != 0) return AVERROR_EXIT;
    return r->seek_cb(r->io_opaque, offset, whence);
}

static bool dk_cast_is_annexb_extradata(const uint8_t* d, int n) {
    if (!d || n < 3) return false;
    return (d[0] == 0 && d[1] == 0 && d[2] == 1) || (n >= 4 && d[0] == 0 && d[1] == 0 && d[2] == 0 && d[3] == 1);
}

static bool dk_cast_stream_is_hdr(const AVCodecParameters* par) {
    if (!par) return false;
    if (par->color_trc == AVCOL_TRC_SMPTE2084 || par->color_trc == AVCOL_TRC_ARIB_STD_B67) return true;
    return (par->coded_side_data && par->nb_coded_side_data > 0 &&
            av_packet_side_data_get(par->coded_side_data, par->nb_coded_side_data, AV_PKT_DATA_DOVI_CONF) != NULL);
}

static void dk_cast_discard_out_fmt(AVFormatContext* out_fmt) {
    if (!out_fmt) return;
    if (out_fmt->pb) {
        uint8_t* discard = NULL;
        avio_close_dyn_buf(out_fmt->pb, &discard);
        av_free(discard);
        out_fmt->pb = NULL;
    }
    avformat_free_context(out_fmt);
}

static bool dk_cast_configure_swr(
    DKCastRemuxer* r, const AVChannelLayout* src_layout, enum AVSampleFormat src_fmt, int src_rate
) {
    AVChannelLayout in_layout = {0};
    const AVChannelLayout* chosen = (src_layout && src_layout->nb_channels > 0) ? src_layout
        : ((r->audio_dec && r->audio_dec->ch_layout.nb_channels > 0) ? &r->audio_dec->ch_layout : NULL);
    if (!chosen || av_channel_layout_copy(&in_layout, chosen) < 0) av_channel_layout_default(&in_layout, 2);

    int in_rate = src_rate > 0 ? src_rate
        : ((r->audio_dec && r->audio_dec->sample_rate > 0) ? r->audio_dec->sample_rate : DK_CAST_AAC_RATE);
    enum AVSampleFormat in_fmt = src_fmt != AV_SAMPLE_FMT_NONE ? src_fmt
        : ((r->audio_dec && r->audio_dec->sample_fmt != AV_SAMPLE_FMT_NONE) ? r->audio_dec->sample_fmt : AV_SAMPLE_FMT_FLTP);
    int in_ch = in_layout.nb_channels;

    if (r->swr && r->swr_in_rate == in_rate && r->swr_in_channels == in_ch && r->swr_in_fmt == in_fmt) {
        av_channel_layout_uninit(&in_layout);
        return true;
    }
    if (r->swr) swr_free(&r->swr);

    AVChannelLayout out_layout = {0};
    av_channel_layout_default(&out_layout, DK_CAST_AAC_CHANNELS);
    struct SwrContext* swr = NULL;
    int ret = swr_alloc_set_opts2(&swr, &out_layout, AV_SAMPLE_FMT_FLTP, DK_CAST_AAC_RATE,
                                  &in_layout, in_fmt, in_rate, 0, NULL);
    av_channel_layout_uninit(&out_layout);
    av_channel_layout_uninit(&in_layout);
    if (ret < 0 || !swr) return false;
    if (in_ch > 2) {
        av_opt_set_double(swr, "clev", 0.78, 0);
        av_opt_set_double(swr, "slev", 0.707, 0);
        av_opt_set_double(swr, "lfe_mix_level", 0.20, 0);
    }
    if (swr_init(swr) < 0) { swr_free(&swr); return false; }

    r->swr = swr;
    r->swr_in_rate = in_rate;
    r->swr_in_channels = in_ch;
    r->swr_in_fmt = in_fmt;
    return true;
}

static void dk_cast_free_audio_transcoder(DKCastRemuxer* r) {
    if (r->dec_frame) av_frame_free(&r->dec_frame);
    if (r->enc_frame) av_frame_free(&r->enc_frame);
    if (r->audio_fifo) { av_audio_fifo_free(r->audio_fifo); r->audio_fifo = NULL; }
    if (r->swr) swr_free(&r->swr);
    if (r->audio_enc) avcodec_free_context(&r->audio_enc);
    if (r->audio_dec) avcodec_free_context(&r->audio_dec);
}

static bool dk_cast_init_audio_transcoder(DKCastRemuxer* r) {
    AVStream* ast = r->in_fmt->streams[r->audio_idx];
    const AVCodec* dec = avcodec_find_decoder(ast->codecpar->codec_id);
    if (!dec || !(r->audio_dec = avcodec_alloc_context3(dec))) return false;
    if (avcodec_parameters_to_context(r->audio_dec, ast->codecpar) < 0) return false;
    r->audio_dec->pkt_timebase = ast->time_base;
    if (avcodec_open2(r->audio_dec, dec, NULL) < 0) return false;

    const AVCodec* enc = avcodec_find_encoder(AV_CODEC_ID_AAC);
    if (!enc || !(r->audio_enc = avcodec_alloc_context3(enc))) return false;
    r->audio_enc->bit_rate = DK_CAST_AAC_BITRATE;
    r->audio_enc->sample_rate = DK_CAST_AAC_RATE;
    r->audio_enc->sample_fmt = AV_SAMPLE_FMT_FLTP;
    r->audio_enc->profile = AV_PROFILE_AAC_LOW;
    r->audio_enc->time_base = (AVRational){1, DK_CAST_AAC_RATE};
    r->audio_enc->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    av_channel_layout_default(&r->audio_enc->ch_layout, DK_CAST_AAC_CHANNELS);
    if (avcodec_open2(r->audio_enc, enc, NULL) < 0) return false;

    r->audio_fifo = av_audio_fifo_alloc(AV_SAMPLE_FMT_FLTP, DK_CAST_AAC_CHANNELS, DK_CAST_AAC_RATE);
    r->dec_frame = av_frame_alloc();
    r->enc_frame = av_frame_alloc();
    if (!r->audio_fifo || !r->dec_frame || !r->enc_frame) return false;
    dk_cast_configure_swr(r, &r->audio_dec->ch_layout, r->audio_dec->sample_fmt, r->audio_dec->sample_rate);
    return true;
}

static void dk_cast_free_resources(DKCastRemuxer* r, bool invoke_close_cb) {
    if (!r) return;
    if (r->pending_pkt) av_packet_free(&r->pending_pkt);
    dk_cast_free_audio_transcoder(r);
    if (r->video_bsf) av_bsf_free(&r->video_bsf);
    if (r->in_fmt) { if (r->custom_avio) r->in_fmt->pb = NULL; avformat_close_input(&r->in_fmt); }
    if (r->custom_avio) { av_freep(&r->custom_avio->buffer); avio_context_free(&r->custom_avio); }
    if (invoke_close_cb && r->close_cb) {
        DKCustomIOCloseCallback cb = r->close_cb;
        r->close_cb = NULL;
        cb(r->io_opaque);
    }
}

static int dk_cast_select_video_stream(AVFormatContext* fmt) {
    int best = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (best >= 0 && !(fmt->streams[best]->disposition & AV_DISPOSITION_ATTACHED_PIC)) return best;
    int fallback = -1;
    int64_t best_px = -1;
    for (unsigned int i = 0; i < fmt->nb_streams; i++) {
        AVStream* st = fmt->streams[i];
        if (!st || !st->codecpar || st->codecpar->codec_type != AVMEDIA_TYPE_VIDEO) continue;
        if (st->disposition & AV_DISPOSITION_ATTACHED_PIC) continue;
        int64_t px = (int64_t)st->codecpar->width * (int64_t)st->codecpar->height;
        if (fallback < 0 || px > best_px) { fallback = (int)i; best_px = px; }
    }
    return fallback;
}

static DKCastRemuxer* dk_cast_remux_open_common(
    const char* path, bool use_custom_io,
    DKCustomIOReadCallback read_cb, DKCustomIOSeekCallback seek_cb,
    DKCustomIOAbortCallback abort_cb, DKCustomIOCloseCallback close_cb,
    void* opaque, int32_t preferred_audio_index, bool force_aac_audio, DKCastMediaProbe* out_probe
) {
    if ((use_custom_io && !read_cb) || (!use_custom_io && (!path || path[0] == '\0'))) return NULL;
    DKCastRemuxer* r = (DKCastRemuxer*)calloc(1, sizeof(DKCastRemuxer));
    if (!r) return NULL;
    if (pthread_mutex_init(&r->lock, NULL) != 0) { free(r); return NULL; }

    atomic_init(&r->aborted, 0); atomic_init(&r->closed, 0);
    r->read_cb = read_cb; r->seek_cb = seek_cb;
    r->abort_cb = abort_cb; r->close_cb = close_cb; r->io_opaque = opaque;
    r->video_idx = -1; r->audio_idx = -1; r->audio_next_pts = AV_NOPTS_VALUE;
    r->pending_pkt = av_packet_alloc();
    r->in_fmt = avformat_alloc_context();
    if (!r->pending_pkt || !r->in_fmt) goto fail;
    r->in_fmt->interrupt_callback.callback = dk_cast_interrupt_cb;
    r->in_fmt->interrupt_callback.opaque = r;

    if (use_custom_io) {
        uint8_t* avio_buf = (uint8_t*)av_malloc(DK_CAST_AVIO_BUF_SIZE);
        if (!avio_buf) goto fail;
        r->custom_avio = avio_alloc_context(avio_buf, DK_CAST_AVIO_BUF_SIZE, 0, r,
                                            dk_cast_avio_read, NULL, seek_cb ? dk_cast_avio_seek : NULL);
        if (!r->custom_avio) { av_free(avio_buf); goto fail; }
        r->in_fmt->pb = r->custom_avio;
        r->in_fmt->flags |= AVFMT_FLAG_CUSTOM_IO;
    }

    AVDictionary* opts = NULL;
    av_dict_set(&opts, "probesize", "2097152", 0);
    av_dict_set(&opts, "analyzeduration", "1000000", 0);
    av_dict_set(&opts, "fpsprobesize", "4", 0);
    int open_ret = avformat_open_input(&r->in_fmt, use_custom_io ? NULL : path, NULL, &opts);
    av_dict_free(&opts);
    if (open_ret < 0 || atomic_load(&r->aborted) != 0) goto fail;

    // Discard subtitle, attachment, data, and attached-pic streams before probe so PGS never stalls.
    for (unsigned int i = 0; i < r->in_fmt->nb_streams; i++) {
        AVStream* st = r->in_fmt->streams[i];
        if (!st || !st->codecpar) continue;
        enum AVMediaType mt = st->codecpar->codec_type;
        if ((mt != AVMEDIA_TYPE_VIDEO && mt != AVMEDIA_TYPE_AUDIO) ||
            (mt == AVMEDIA_TYPE_VIDEO && (st->disposition & AV_DISPOSITION_ATTACHED_PIC))) {
            st->discard = AVDISCARD_ALL;
        }
    }

    if (avformat_find_stream_info(r->in_fmt, NULL) < 0 || atomic_load(&r->aborted) != 0) goto fail;
    if ((r->video_idx = dk_cast_select_video_stream(r->in_fmt)) < 0) goto fail;

    if (preferred_audio_index >= 0 && (unsigned int)preferred_audio_index < r->in_fmt->nb_streams &&
        r->in_fmt->streams[preferred_audio_index]->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) {
        r->audio_idx = preferred_audio_index;
    } else {
        int best_a = av_find_best_stream(r->in_fmt, AVMEDIA_TYPE_AUDIO, -1, r->video_idx, NULL, 0);
        r->audio_idx = best_a >= 0 ? best_a : -1;
    }
    for (unsigned int i = 0; i < r->in_fmt->nb_streams; i++) {
        r->in_fmt->streams[i]->discard = ((int)i == r->video_idx || (int)i == r->audio_idx)
            ? AVDISCARD_DEFAULT : AVDISCARD_ALL;
    }

    r->base_time_us = (r->in_fmt->start_time != AV_NOPTS_VALUE) ? r->in_fmt->start_time : 0;
    AVStream* vst = r->in_fmt->streams[r->video_idx];
    const AVCodecParameters* vpar = vst->codecpar;
    const char* bsf_name = NULL;
    if (vpar->extradata_size > 0 && !dk_cast_is_annexb_extradata(vpar->extradata, vpar->extradata_size)) {
        if (vpar->codec_id == AV_CODEC_ID_H264) bsf_name = "h264_mp4toannexb";
        else if (vpar->codec_id == AV_CODEC_ID_HEVC) bsf_name = "hevc_mp4toannexb";
    }
    if (bsf_name) {
        const AVBitStreamFilter* bsf = av_bsf_get_by_name(bsf_name);
        if (!bsf || av_bsf_alloc(bsf, &r->video_bsf) < 0 ||
            avcodec_parameters_copy(r->video_bsf->par_in, vpar) < 0) goto fail;
        r->video_bsf->time_base_in = vst->time_base;
        if (av_bsf_init(r->video_bsf) < 0) goto fail;
    }

    if (r->audio_idx >= 0) {
        enum AVCodecID aid = r->in_fmt->streams[r->audio_idx]->codecpar->codec_id;
        bool native_ts = (aid == AV_CODEC_ID_AAC || aid == AV_CODEC_ID_AC3 ||
                          aid == AV_CODEC_ID_EAC3 || aid == AV_CODEC_ID_MP3);
        if (!native_ts || (force_aac_audio && aid != AV_CODEC_ID_AAC)) {
            r->transcode_audio = true;
            if (!dk_cast_init_audio_transcoder(r)) {
                dk_cast_free_audio_transcoder(r);
                r->audio_idx = -1;
                r->transcode_audio = false;
            }
        }
    }

    if (r->in_fmt->duration != AV_NOPTS_VALUE && r->in_fmt->duration > 0)
        r->probe.duration_sec = (double)r->in_fmt->duration / (double)AV_TIME_BASE;
    else if (vst->duration != AV_NOPTS_VALUE && vst->duration > 0)
        r->probe.duration_sec = (double)vst->duration * av_q2d(vst->time_base);
    r->probe.width = vpar->width; r->probe.height = vpar->height;
    const char* vname = avcodec_get_name(vpar->codec_id);
    snprintf(r->probe.video_codec, sizeof(r->probe.video_codec), "%s", vname ? vname : "unknown");
    if (r->audio_idx >= 0) {
        const char* aname = avcodec_get_name(r->in_fmt->streams[r->audio_idx]->codecpar->codec_id);
        snprintf(r->probe.audio_codec, sizeof(r->probe.audio_codec), "%s", aname ? aname : "");
    }
    r->probe.audio_needs_transcode = r->transcode_audio;
    r->probe.is_hevc = (vpar->codec_id == AV_CODEC_ID_HEVC);
    r->probe.is_hdr = dk_cast_stream_is_hdr(vpar);
    r->probe.video_stream_index = r->video_idx; r->probe.audio_stream_index = r->audio_idx;
    if (out_probe) *out_probe = r->probe;
    return r;

fail:
    dk_cast_free_resources(r, false);
    pthread_mutex_destroy(&r->lock);
    free(r);
    return NULL;
}

DKCastRemuxer* dk_cast_remux_open_path(const char* path, int32_t preferred_audio_index, bool force_aac_audio, DKCastMediaProbe* out_probe) {
    return dk_cast_remux_open_common(path, false, NULL, NULL, NULL, NULL, NULL, preferred_audio_index, force_aac_audio, out_probe);
}

DKCastRemuxer* dk_cast_remux_open_custom_io(
    DKCustomIOReadCallback read_cb, DKCustomIOSeekCallback seek_cb, DKCustomIOAbortCallback abort_cb, DKCustomIOCloseCallback close_cb,
    void* opaque, int32_t preferred_audio_index, bool force_aac_audio, DKCastMediaProbe* out_probe
) {
    return dk_cast_remux_open_common(NULL, true, read_cb, seek_cb, abort_cb, close_cb, opaque, preferred_audio_index, force_aac_audio, out_probe);
}

void dk_cast_remux_request_abort(DKCastRemuxer* remuxer) {
    if (!remuxer) return;
    atomic_store_explicit(&remuxer->aborted, 1, memory_order_release);
    if (atomic_load_explicit(&remuxer->closed, memory_order_acquire) == 0 && remuxer->abort_cb) remuxer->abort_cb(remuxer->io_opaque);
}

void dk_cast_remux_close(DKCastRemuxer* remuxer) {
    if (!remuxer) return;
    atomic_store_explicit(&remuxer->aborted, 1, memory_order_release);
    if (remuxer->abort_cb) remuxer->abort_cb(remuxer->io_opaque);
    pthread_mutex_lock(&remuxer->lock);
    atomic_store_explicit(&remuxer->closed, 1, memory_order_release);
    dk_cast_free_resources(remuxer, true);
    pthread_mutex_unlock(&remuxer->lock);
    pthread_mutex_destroy(&remuxer->lock);
    free(remuxer);
}

void dk_cast_remux_free_buffer(uint8_t* buf) { if (buf) av_free(buf); }

void dk_cast_normalize_packet_ts(
    AVPacket* pkt, AVRational in_tb, AVRational out_tb,
    int64_t base_time_us, int64_t default_step, DKCastTrackClock* clock
) {
    int64_t base_in = av_rescale_q(base_time_us, AV_TIME_BASE_Q, in_tb);
    int64_t pts = (pkt->pts != AV_NOPTS_VALUE) ? av_rescale_q(pkt->pts - base_in, in_tb, out_tb) : AV_NOPTS_VALUE;
    int64_t dts = (pkt->dts != AV_NOPTS_VALUE) ? av_rescale_q(pkt->dts - base_in, in_tb, out_tb) : AV_NOPTS_VALUE;
    if (pts == AV_NOPTS_VALUE && dts != AV_NOPTS_VALUE) pts = dts;
    if (dts == AV_NOPTS_VALUE && pts != AV_NOPTS_VALUE) dts = pts;
    if (dts == AV_NOPTS_VALUE) { dts = clock->has_last_dts ? (clock->last_dts + default_step) : 0; pts = dts; }
    if (dts < 0) dts = 0;
    if (clock->has_last_dts && dts <= clock->last_dts) dts = clock->last_dts + 1;
    if (pts < dts) pts = dts;
    pkt->dts = dts; pkt->pts = pts; pkt->pos = -1;
    if (pkt->duration > 0) pkt->duration = av_rescale_q(pkt->duration, in_tb, out_tb);
    clock->last_dts = dts; clock->has_last_dts = true;
}

static int dk_cast_swr_push(DKCastRemuxer* r, const uint8_t** src_data, int src_nb, int out_nb) {
    if (out_nb <= 0) return 0;
    uint8_t** conv = NULL;
    int linesize = 0;
    if (av_samples_alloc_array_and_samples(&conv, &linesize, DK_CAST_AAC_CHANNELS, out_nb, AV_SAMPLE_FMT_FLTP, 0) < 0) {
        return AVERROR(ENOMEM);
    }
    int produced = swr_convert(r->swr, conv, out_nb, src_data, src_nb);
    int ret = 0;
    if (produced > 0) {
        if (av_audio_fifo_realloc(r->audio_fifo, av_audio_fifo_size(r->audio_fifo) + produced) < 0) ret = AVERROR(ENOMEM);
        else if (av_audio_fifo_write(r->audio_fifo, (void**)conv, produced) < produced) ret = AVERROR(EIO);
    }
    av_freep(&conv[0]); av_freep(&conv);
    return ret;
}

static int dk_cast_drain_aac(
    DKCastRemuxer* r, AVFormatContext* out_fmt, AVStream* out_ast, AVPacket* enc_pkt, DKCastTrackClock* aclock
) {
    int ret = 0;
    while ((ret = avcodec_receive_packet(r->audio_enc, enc_pkt)) == 0) {
        enc_pkt->stream_index = out_ast->index;
        dk_cast_normalize_packet_ts(enc_pkt, r->audio_enc->time_base, out_ast->time_base, 0, 1920, aclock);
        int wret = av_interleaved_write_frame(out_fmt, enc_pkt);
        av_packet_unref(enc_pkt);
        if (wret < 0) return wret;
    }
    return (ret == AVERROR(EAGAIN) || ret == AVERROR_EOF) ? 0 : ret;
}

static int dk_cast_encode_fifo(
    DKCastRemuxer* r, AVFormatContext* out_fmt, AVStream* out_ast,
    AVPacket* enc_pkt, DKCastTrackClock* aclock, bool flush_partial
) {
    if (!r->audio_enc) return AVERROR(EINVAL);
    int frame_size = r->audio_enc->frame_size > 0 ? r->audio_enc->frame_size : 1024;
    while (av_audio_fifo_size(r->audio_fifo) >= frame_size ||
           (flush_partial && av_audio_fifo_size(r->audio_fifo) > 0)) {
        int avail = av_audio_fifo_size(r->audio_fifo);
        int read_n = avail >= frame_size ? frame_size : avail;
        av_frame_unref(r->enc_frame);
        r->enc_frame->nb_samples = frame_size;
        r->enc_frame->format = AV_SAMPLE_FMT_FLTP;
        r->enc_frame->sample_rate = DK_CAST_AAC_RATE;
        if (av_channel_layout_copy(&r->enc_frame->ch_layout, &r->audio_enc->ch_layout) < 0 ||
            av_frame_get_buffer(r->enc_frame, 0) < 0) return AVERROR(ENOMEM);
        if (av_audio_fifo_read(r->audio_fifo, (void**)r->enc_frame->data, read_n) < read_n) return AVERROR(EIO);
        if (read_n < frame_size) {
            av_samples_set_silence(r->enc_frame->data, read_n, frame_size - read_n, DK_CAST_AAC_CHANNELS, AV_SAMPLE_FMT_FLTP);
        }
        if (!r->audio_pts_initialized) { r->audio_next_pts = 0; r->audio_pts_initialized = true; }
        r->enc_frame->pts = r->audio_next_pts;
        r->audio_next_pts += read_n;

        int sret = avcodec_send_frame(r->audio_enc, r->enc_frame);
        if (sret < 0 && sret != AVERROR(EAGAIN)) return sret;
        int dret = dk_cast_drain_aac(r, out_fmt, out_ast, enc_pkt, aclock);
        if (dret < 0) return dret;
    }
    return 0;
}

static int dk_cast_resample_and_push(DKCastRemuxer* r, AVFrame* frame) {
    if (!dk_cast_configure_swr(r, &frame->ch_layout, (enum AVSampleFormat)frame->format, frame->sample_rate)) {
        return AVERROR(EINVAL);
    }
    AVStream* in_ast = r->in_fmt->streams[r->audio_idx];
    int64_t raw_ts = frame->best_effort_timestamp != AV_NOPTS_VALUE ? frame->best_effort_timestamp : frame->pts;
    if (raw_ts != AV_NOPTS_VALUE) {
        int64_t base_in = av_rescale_q(r->base_time_us, AV_TIME_BASE_Q, in_ast->time_base);
        int64_t pts_48k = av_rescale_q(raw_ts - base_in, in_ast->time_base, (AVRational){1, DK_CAST_AAC_RATE});
        if (pts_48k < 0) pts_48k = 0;
        int64_t queued = av_audio_fifo_size(r->audio_fifo);
        if (!r->audio_pts_initialized) { r->audio_next_pts = pts_48k; r->audio_pts_initialized = true; }
        else if (llabs(pts_48k - (r->audio_next_pts + queued)) > (DK_CAST_AAC_RATE / 10)) {
            int64_t adj = pts_48k - queued;
            r->audio_next_pts = adj >= 0 ? adj : 0;
        }
    }
    int out_nb = (int)av_rescale_rnd(swr_get_delay(r->swr, r->swr_in_rate) + frame->nb_samples,
                                     DK_CAST_AAC_RATE, r->swr_in_rate, AV_ROUND_UP);
    return dk_cast_swr_push(r, (const uint8_t**)frame->extended_data, frame->nb_samples, out_nb);
}

int dk_cast_process_audio_packet(
    DKCastRemuxer* r, AVPacket* pkt, AVFormatContext* out_fmt,
    AVStream* out_ast, AVPacket* enc_pkt, DKCastTrackClock* aclock
) {
    if (!r->transcode_audio) {
        AVStream* in_ast = r->in_fmt->streams[r->audio_idx];
        pkt->stream_index = out_ast->index;
        dk_cast_normalize_packet_ts(pkt, in_ast->time_base, out_ast->time_base, r->base_time_us, 1920, aclock);
        int wret = av_interleaved_write_frame(out_fmt, pkt);
        av_packet_unref(pkt);
        return wret;
    }
    int sret = avcodec_send_packet(r->audio_dec, pkt);
    av_packet_unref(pkt);
    if (sret < 0 && sret != AVERROR(EAGAIN) && sret != AVERROR_EOF) return 0;
    while (avcodec_receive_frame(r->audio_dec, r->dec_frame) == 0) {
        int pret = dk_cast_resample_and_push(r, r->dec_frame);
        av_frame_unref(r->dec_frame);
        if (pret < 0) return pret;
        int eret = dk_cast_encode_fifo(r, out_fmt, out_ast, enc_pkt, aclock, false);
        if (eret < 0) return eret;
    }
    return 0;
}

void dk_cast_flush_audio_eof(
    DKCastRemuxer* r, AVFormatContext* out_fmt, AVStream* out_ast, AVPacket* enc_pkt, DKCastTrackClock* aclock
) {
    if (!r->transcode_audio || !r->audio_dec || !r->audio_enc || !out_ast) return;
    avcodec_send_packet(r->audio_dec, NULL);
    while (avcodec_receive_frame(r->audio_dec, r->dec_frame) == 0) {
        dk_cast_resample_and_push(r, r->dec_frame);
        av_frame_unref(r->dec_frame);
    }
    if (r->swr) dk_cast_swr_push(r, NULL, 0, (int)swr_get_out_samples(r->swr, 0));
    dk_cast_encode_fifo(r, out_fmt, out_ast, enc_pkt, aclock, true);
    avcodec_send_frame(r->audio_enc, NULL);
    dk_cast_drain_aac(r, out_fmt, out_ast, enc_pkt, aclock);
}

static int dk_cast_write_video_packet(
    DKCastRemuxer* r, AVPacket* pkt, AVFormatContext* out_fmt,
    AVStream* out_vst, AVPacket* bsf_pkt, DKCastTrackClock* vclock
) {
    AVStream* in_vst = r->in_fmt->streams[r->video_idx];
    if (!r->video_bsf) {
        pkt->stream_index = out_vst->index;
        dk_cast_normalize_packet_ts(pkt, in_vst->time_base, out_vst->time_base, r->base_time_us, 3750, vclock);
        int wret = av_interleaved_write_frame(out_fmt, pkt);
        av_packet_unref(pkt);
        return wret;
    }
    int sret = av_bsf_send_packet(r->video_bsf, pkt);
    av_packet_unref(pkt);
    if (sret < 0) return sret;
    int rret = 0;
    while ((rret = av_bsf_receive_packet(r->video_bsf, bsf_pkt)) == 0) {
        bsf_pkt->stream_index = out_vst->index;
        dk_cast_normalize_packet_ts(bsf_pkt, r->video_bsf->time_base_out, out_vst->time_base, r->base_time_us, 3750, vclock);
        int wret = av_interleaved_write_frame(out_fmt, bsf_pkt);
        av_packet_unref(bsf_pkt);
        if (wret < 0) return wret;
    }
    return (rret == AVERROR(EAGAIN) || rret == AVERROR_EOF) ? 0 : rret;
}

static bool dk_cast_reopen_audio_encoder(DKCastRemuxer* r) {
    if (!r || !r->transcode_audio) return true;
    const AVCodec* enc = avcodec_find_encoder(AV_CODEC_ID_AAC);
    AVCodecContext* cand = enc ? avcodec_alloc_context3(enc) : NULL;
    if (!cand) { avcodec_free_context(&r->audio_enc); return false; }
    cand->bit_rate = DK_CAST_AAC_BITRATE; cand->sample_rate = DK_CAST_AAC_RATE;
    cand->sample_fmt = AV_SAMPLE_FMT_FLTP; cand->profile = AV_PROFILE_AAC_LOW;
    cand->time_base = (AVRational){1, DK_CAST_AAC_RATE}; cand->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    av_channel_layout_default(&cand->ch_layout, DK_CAST_AAC_CHANNELS);
    if (avcodec_open2(cand, enc, NULL) != 0) { avcodec_free_context(&cand); avcodec_free_context(&r->audio_enc); return false; }
    avcodec_free_context(&r->audio_enc); r->audio_enc = cand;
    return true;
}

void dk_cast_reset_after_seek(DKCastRemuxer* r) {
    av_packet_unref(r->pending_pkt);
    r->has_pending_pkt = false; r->eof_reached = false;
    if (r->video_bsf) av_bsf_flush(r->video_bsf);
    if (r->audio_dec) avcodec_flush_buffers(r->audio_dec);
    if (r->transcode_audio && r->audio_enc) { dk_cast_reopen_audio_encoder(r); }
    if (r->audio_fifo) av_audio_fifo_reset(r->audio_fifo);
    if (r->swr) swr_init(r->swr);
    r->audio_next_pts = AV_NOPTS_VALUE; r->audio_pts_initialized = false;
}

static int dk_cast_setup_output_muxer(DKCastRemuxer* r, AVFormatContext** out_fmt_ptr, AVStream** out_vst_ptr, AVStream** out_ast_ptr) {
    AVFormatContext* out_fmt = NULL;
    int ret = avformat_alloc_output_context2(&out_fmt, NULL, "mpegts", NULL);
    if (ret < 0 || !out_fmt) return ret < 0 ? ret : AVERROR(ENOMEM);

    AVStream *in_vst = r->in_fmt->streams[r->video_idx], *out_vst = avformat_new_stream(out_fmt, NULL);
    if (!out_vst) { ret = AVERROR(ENOMEM); goto fail; }
    if ((ret = avcodec_parameters_copy(out_vst->codecpar, r->video_bsf ? r->video_bsf->par_out : in_vst->codecpar)) < 0) goto fail;
    out_vst->codecpar->codec_tag = 0;
    out_vst->time_base = (AVRational){1, 90000};
    out_vst->sample_aspect_ratio = in_vst->sample_aspect_ratio;
    out_vst->avg_frame_rate = in_vst->avg_frame_rate;
    out_vst->r_frame_rate = in_vst->r_frame_rate;

    AVStream* out_ast = NULL;
    if (r->audio_idx >= 0) {
        if (!(out_ast = avformat_new_stream(out_fmt, NULL))) { ret = AVERROR(ENOMEM); goto fail; }
        if (r->transcode_audio && !r->audio_enc) { ret = AVERROR(ENOMEM); goto fail; }
        ret = r->transcode_audio
            ? avcodec_parameters_from_context(out_ast->codecpar, r->audio_enc)
            : avcodec_parameters_copy(out_ast->codecpar, r->in_fmt->streams[r->audio_idx]->codecpar);
        if (ret < 0) goto fail;
        out_ast->codecpar->codec_tag = 0;
        out_ast->time_base = (AVRational){1, 90000};
    }

    if ((ret = avio_open_dyn_buf(&out_fmt->pb)) < 0) goto fail;
    AVDictionary* mux_opts = NULL;
    av_dict_set(&mux_opts, "mpegts_flags", "resend_headers", 0);
    av_dict_set(&mux_opts, "mpegts_copyts", "1", 0);
    av_dict_set(&mux_opts, "muxdelay", "0", 0);
    av_dict_set(&mux_opts, "muxpreload", "0", 0);
    ret = avformat_write_header(out_fmt, &mux_opts);
    av_dict_free(&mux_opts);
    if (ret < 0) goto fail;

    *out_fmt_ptr = out_fmt; *out_vst_ptr = out_vst; *out_ast_ptr = out_ast;
    return 0;
fail:
    dk_cast_discard_out_fmt(out_fmt);
    return ret;
}

int32_t dk_cast_remux_produce_ts_segment(
    DKCastRemuxer* remuxer, double start_sec, double duration_sec, bool need_seek,
    uint8_t** out_buf, int32_t* out_len, double* out_actual_duration
) {
    if (!remuxer || !out_buf || !out_len) return AVERROR(EINVAL);
    *out_buf = NULL; *out_len = 0;
    if (out_actual_duration) *out_actual_duration = 0.0;
    if (duration_sec <= 0.1) duration_sec = 4.0;
    if (start_sec < 0.0) start_sec = 0.0;

    pthread_mutex_lock(&remuxer->lock);
    if (atomic_load_explicit(&remuxer->aborted, memory_order_acquire) != 0 ||
        atomic_load_explicit(&remuxer->closed, memory_order_acquire) != 0) { pthread_mutex_unlock(&remuxer->lock); return AVERROR_EXIT; }
    if (!need_seek && remuxer->eof_reached && !remuxer->has_pending_pkt) { pthread_mutex_unlock(&remuxer->lock); return AVERROR_EOF; }

    if (need_seek) {
        dk_cast_reset_after_seek(remuxer);
        if (remuxer->transcode_audio && !remuxer->audio_enc) { pthread_mutex_unlock(&remuxer->lock); return AVERROR(ENOMEM); }
        int64_t target_us = remuxer->base_time_us + (int64_t)(start_sec * (double)AV_TIME_BASE);
        int sret = av_seek_frame(remuxer->in_fmt, -1, target_us, AVSEEK_FLAG_BACKWARD);
        if (sret < 0 && start_sec > 0.01) sret = avformat_seek_file(remuxer->in_fmt, -1, INT64_MIN, target_us, target_us, 0);
        if (sret < 0 && start_sec > 0.01) { pthread_mutex_unlock(&remuxer->lock); return sret; }
    }

    AVFormatContext* out_fmt = NULL;
    AVStream *out_vst = NULL, *out_ast = NULL;
    AVPacket *pkt = av_packet_alloc(), *aux_pkt = av_packet_alloc();
    int ret = (!pkt || !aux_pkt) ? AVERROR(ENOMEM) : dk_cast_setup_output_muxer(remuxer, &out_fmt, &out_vst, &out_ast);
    if (ret < 0) goto cleanup;

    AVStream* in_vst = remuxer->in_fmt->streams[remuxer->video_idx];
    bool waiting_keyframe = need_seek, has_seg_origin = false;
    double seg_origin_sec = start_sec, max_video_sec = start_sec, last_video_dur_sec = 0.04, boundary_sec = -1.0;
    int video_frames_written = 0;
    int64_t video_base_in = av_rescale_q(remuxer->base_time_us, AV_TIME_BASE_Q, in_vst->time_base);
    double v_tb_sec = av_q2d(in_vst->time_base);
    DKCastTrackClock vclock = {0, false}, aclock = {0, false};

    while (true) {
        if (atomic_load_explicit(&remuxer->aborted, memory_order_relaxed) != 0) { ret = AVERROR_EXIT; goto cleanup; }
        if (remuxer->has_pending_pkt) { av_packet_move_ref(pkt, remuxer->pending_pkt); remuxer->has_pending_pkt = false; }
        else {
            int rret = av_read_frame(remuxer->in_fmt, pkt);
            if (rret < 0) { if (rret == AVERROR_EOF) { remuxer->eof_reached = true; break; } ret = rret; goto cleanup; }
        }

        if (pkt->stream_index == remuxer->video_idx) {
            bool is_kf = (pkt->flags & AV_PKT_FLAG_KEY) != 0;
            if (waiting_keyframe && !is_kf) { av_packet_unref(pkt); continue; }
            waiting_keyframe = false;

            int64_t ts = (pkt->pts != AV_NOPTS_VALUE) ? pkt->pts : pkt->dts;
            double pkt_sec = (ts != AV_NOPTS_VALUE) ? (double)(ts - video_base_in) * v_tb_sec : (max_video_sec + last_video_dur_sec);
            if (!has_seg_origin) { seg_origin_sec = pkt_sec; max_video_sec = pkt_sec; has_seg_origin = true; }
            else if (video_frames_written > 0) {
                double target_end = seg_origin_sec + duration_sec - 0.15;
                double safety_cap = seg_origin_sec + fmax(duration_sec * 1.8, duration_sec + 4.0);
                if ((is_kf && pkt_sec >= target_end) || pkt_sec >= safety_cap) {
                    av_packet_unref(remuxer->pending_pkt);
                    av_packet_move_ref(remuxer->pending_pkt, pkt);
                    remuxer->has_pending_pkt = true;
                    boundary_sec = pkt_sec;
                    break;
                }
            }
            if (pkt_sec > max_video_sec) max_video_sec = pkt_sec;
            if (pkt->duration > 0) { double d = (double)pkt->duration * v_tb_sec; if (d > 0.001 && d < 2.0) last_video_dur_sec = d; }
            if ((ret = dk_cast_write_video_packet(remuxer, pkt, out_fmt, out_vst, aux_pkt, &vclock)) < 0) goto cleanup;
            video_frames_written++;
        } else if (pkt->stream_index == remuxer->audio_idx && out_ast != NULL) {
            if (waiting_keyframe) { av_packet_unref(pkt); continue; }
            if ((ret = dk_cast_process_audio_packet(remuxer, pkt, out_fmt, out_ast, aux_pkt, &aclock)) < 0) goto cleanup;
        } else {
            av_packet_unref(pkt);
        }
    }

    if (video_frames_written == 0) { ret = remuxer->eof_reached ? AVERROR_EOF : AVERROR(EIO); goto cleanup; }
    if (remuxer->eof_reached) dk_cast_flush_audio_eof(remuxer, out_fmt, out_ast, aux_pkt, &aclock);
    if ((ret = av_write_trailer(out_fmt)) < 0) goto cleanup;

    uint8_t* dyn_buf = NULL;
    int dyn_len = avio_close_dyn_buf(out_fmt->pb, &dyn_buf);
    out_fmt->pb = NULL;
    if (dyn_len <= 0 || !dyn_buf) { av_free(dyn_buf); ret = AVERROR(EIO); goto cleanup; }

    *out_buf = dyn_buf; *out_len = (int32_t)dyn_len;
    if (out_actual_duration) {
        double actual = (boundary_sec > seg_origin_sec) ? (boundary_sec - seg_origin_sec) : ((max_video_sec - seg_origin_sec) + last_video_dur_sec);
        *out_actual_duration = (actual > 0.01) ? actual : duration_sec;
    }
    ret = 0;

cleanup:
    dk_cast_discard_out_fmt(out_fmt);
    av_packet_free(&pkt); av_packet_free(&aux_pkt);
    pthread_mutex_unlock(&remuxer->lock);
    return ret;
}

typedef struct {
    char* data;
    size_t len;
    size_t cap;
} DKCastStrBuf;

static bool dk_cast_sb_append(DKCastStrBuf* sb, const char* s, size_t n) {
    if (!n) return true;
    if (sb->len + n + 1 > sb->cap) {
        size_t next = sb->cap ? sb->cap * 2 : 16384;
        while (next < sb->len + n + 1) next *= 2;
        char* p = (char*)av_realloc(sb->data, next);
        if (!p) return false;
        sb->data = p;
        sb->cap = next;
    }
    memcpy(sb->data + sb->len, s, n);
    sb->len += n;
    sb->data[sb->len] = '\0';
    return true;
}

static void dk_cast_format_srt_ts(int64_t ms, char out[32]) {
    if (ms < 0) ms = 0;
    int64_t h = ms / 3600000;
    int64_t m = (ms % 3600000) / 60000;
    int64_t s = (ms % 60000) / 1000;
    int64_t r = ms % 1000;
    snprintf(out, 32, "%02lld:%02lld:%02lld,%03lld",
             (long long)h, (long long)m, (long long)s, (long long)r);
}

static bool dk_cast_is_text_subtitle_codec(enum AVCodecID id) {
    return id == AV_CODEC_ID_SUBRIP || id == AV_CODEC_ID_SRT || id == AV_CODEC_ID_TEXT
        || id == AV_CODEC_ID_WEBVTT || id == AV_CODEC_ID_ASS || id == AV_CODEC_ID_SSA
        || id == AV_CODEC_ID_MOV_TEXT;
}

int32_t dk_cast_extract_subtitle_srt_path(
    const char* path,
    int32_t stream_index,
    uint8_t** out_buf,
    int32_t* out_len
) {
    if (!path || !out_buf || !out_len || stream_index < 0) return AVERROR(EINVAL);
    *out_buf = NULL;
    *out_len = 0;

    AVFormatContext* fmt = avformat_alloc_context();
    if (!fmt) return AVERROR(ENOMEM);
    int64_t deadline = av_gettime_relative() + 15000000LL;
    fmt->interrupt_callback = (AVIOInterruptCB){ dk_cast_deadline_cb, &deadline };
    AVPacket* pkt = NULL;
    DKCastStrBuf sb = {0};
    AVDictionary* opts = NULL;
    av_dict_set(&opts, "probesize", "2097152", 0);
    av_dict_set(&opts, "analyzeduration", "1000000", 0);
    int ret = avformat_open_input(&fmt, path, NULL, &opts);
    av_dict_free(&opts);
    if (ret < 0) return ret;
    if ((unsigned)stream_index >= fmt->nb_streams) { ret = AVERROR(EINVAL); goto done; }
    AVStream* st = fmt->streams[stream_index];
    if (!st || !st->codecpar || st->codecpar->codec_type != AVMEDIA_TYPE_SUBTITLE
        || !dk_cast_is_text_subtitle_codec(st->codecpar->codec_id)) { ret = AVERROR(ENOTSUP); goto done; }
    for (unsigned i = 0; i < fmt->nb_streams; i++) {
        AVCodecParameters* cp = fmt->streams[i]->codecpar;
        if ((int32_t)i != stream_index) fmt->streams[i]->discard = AVDISCARD_ALL;
        if (cp && (cp->codec_id == AV_CODEC_ID_HDMV_PGS_SUBTITLE || cp->codec_id == AV_CODEC_ID_DVD_SUBTITLE)
            && (!cp->width || !cp->height)) { cp->width = 1920; cp->height = 1080; }
    }
    if ((ret = avformat_find_stream_info(fmt, NULL)) < 0) goto done;

    enum AVCodecID cid = st->codecpar->codec_id;
    bool is_ass = (cid == AV_CODEC_ID_ASS || cid == AV_CODEC_ID_SSA);
    bool is_mov_text = (cid == AV_CODEC_ID_MOV_TEXT);
    pkt = av_packet_alloc();
    if (!pkt) { ret = AVERROR(ENOMEM); goto done; }

    int cue_index = 0;
    while (av_read_frame(fmt, pkt) >= 0) {
        if (pkt->stream_index != stream_index || !pkt->data || pkt->size <= 0) {
            av_packet_unref(pkt);
            continue;
        }
        int64_t pts = (pkt->pts != AV_NOPTS_VALUE) ? pkt->pts : pkt->dts;
        if (pts == AV_NOPTS_VALUE) { av_packet_unref(pkt); continue; }
        int64_t start_ms = av_rescale_q(pts, st->time_base, (AVRational){1, 1000});
        int64_t dur_ms = (pkt->duration > 0)
            ? av_rescale_q(pkt->duration, st->time_base, (AVRational){1, 1000})
            : 2500;
        if (dur_ms < 200) dur_ms = 200;
        int64_t end_ms = start_ms + dur_ms;

        const uint8_t* raw = pkt->data;
        int raw_len = pkt->size;
        if (is_mov_text && raw_len >= 2) {
            int txt_len = ((int)raw[0] << 8) | (int)raw[1];
            if (txt_len > 0 && txt_len <= raw_len - 2) { raw += 2; raw_len = txt_len; }
        } else if (is_ass) {
            // Matroska ASS/SSA packet payload: ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text
            int commas = 0;
            int pos = 0;
            while (pos < raw_len && commas < 8) {
                if (raw[pos] == ',') commas++;
                pos++;
            }
            if (commas == 8 && pos < raw_len) { raw += pos; raw_len -= pos; }
        }
        while (raw_len > 0 && (raw[raw_len - 1] == '\0' || raw[raw_len - 1] == '\r' || raw[raw_len - 1] == '\n')) {
            raw_len--;
        }
        if (raw_len > 0) {
            cue_index++;
            char s_ts[32], e_ts[32], hdr[96];
            dk_cast_format_srt_ts(start_ms, s_ts);
            dk_cast_format_srt_ts(end_ms, e_ts);
            int hlen = snprintf(hdr, sizeof(hdr), "%d\r\n%s --> %s\r\n", cue_index, s_ts, e_ts);
            if (hlen <= 0
                || !dk_cast_sb_append(&sb, hdr, (size_t)hlen)
                || !dk_cast_sb_append(&sb, (const char*)raw, (size_t)raw_len)
                || !dk_cast_sb_append(&sb, "\r\n\r\n", 4)) {
                ret = AVERROR(ENOMEM);
                av_packet_unref(pkt);
                goto done;
            }
        }
        av_packet_unref(pkt);
    }

    if (cue_index == 0 || !sb.data || sb.len == 0) {
        ret = AVERROR_EOF;
        goto done;
    }
    *out_buf = (uint8_t*)sb.data;
    *out_len = (int32_t)sb.len;
    sb.data = NULL;
    ret = 0;

done:
    av_packet_free(&pkt);
    if (sb.data) av_free(sb.data);
    if (fmt) avformat_close_input(&fmt);
    return ret;
}
