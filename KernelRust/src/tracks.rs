use crate::abi::{cchar_array_to_string, DKChapterInfo, DKTrackInfo};
use crate::clock::{load_f64, store_f64};
use crate::emit_log;
use crate::ffi::{
    dk_shim_close_codec, dk_shim_close_swr, dk_shim_format_summary, dk_shim_get_chapter_info,
    dk_shim_get_stream_meta, dk_shim_open_audio_decoder, AvPacket, DKShimStreamMeta,
};
use crate::player::{AudioCodecState, DKPlayer};
use std::collections::VecDeque;
use std::ffi::{c_char, c_int, c_void};
use std::ptr;
use std::sync::atomic::Ordering;
use std::thread;

pub(crate) fn score_auto_subtitle_stream(meta: &DKShimStreamMeta) -> i32 {
    if meta.codec_type != 2 {
        return -1;
    }
    let lang = cchar_array_to_string(&meta.language).to_lowercase();
    let title = cchar_array_to_string(&meta.title).to_lowercase();
    let combined = format!("{lang} {title}");
    let tokens: Vec<&str> = combined
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|t| !t.is_empty())
        .collect();
    let lang_tokens: Vec<&str> = lang
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|t| !t.is_empty())
        .collect();
    let has_token = |tok: &str| tokens.iter().any(|&t| t == tok);
    let has_lang_token = |tok: &str| lang_tokens.iter().any(|&t| t == tok);

    let mut score = 0;

    let is_chs = has_token("chs")
        || has_token("sc")
        || combined.contains("zh-cn")
        || combined.contains("zh_cn")
        || combined.contains("zh-sg")
        || combined.contains("zh_sg")
        || combined.contains("zh-hans")
        || has_token("hans")
        || combined.contains('简')
        || combined.contains('簡');
    let is_cht = has_token("cht")
        || has_token("tc")
        || has_token("big5")
        || combined.contains("zh-tw")
        || combined.contains("zh_tw")
        || combined.contains("zh-hk")
        || combined.contains("zh_hk")
        || combined.contains("zh-mo")
        || combined.contains("zh_mo")
        || combined.contains("zh-hant")
        || has_token("hant")
        || combined.contains('繁');
    let is_zh = is_chs
        || is_cht
        || has_lang_token("chi")
        || has_lang_token("zho")
        || has_lang_token("zh")
        || has_lang_token("yue")
        || has_token("yue")
        || combined.contains("粤语")
        || combined.contains("粵語")
        || combined.contains('中')
        || combined.contains("双语")
        || combined.contains("雙語");

    let has_foreign_lang = has_token("eng")
        || has_token("en")
        || has_token("english")
        || has_token("jpn")
        || has_token("ja")
        || has_token("jp")
        || has_token("jap")
        || has_token("japanese")
        || has_token("kor")
        || has_token("ko")
        || has_token("kr")
        || has_token("korean")
        || has_token("fra")
        || has_token("fr")
        || has_token("french")
        || has_token("ger")
        || has_token("de")
        || has_token("deu")
        || has_token("german")
        || has_token("spa")
        || has_token("es")
        || has_token("spanish")
        || has_token("rus")
        || has_token("ru")
        || has_token("russian")
        || combined.contains('英')
        || combined.contains('日')
        || combined.contains('韩')
        || combined.contains('韓');

    let is_bilingual = combined.contains("简英")
        || combined.contains("簡英")
        || combined.contains("繁英")
        || combined.contains("繁中英")
        || combined.contains("中英")
        || combined.contains("中/英")
        || combined.contains("简中/英")
        || combined.contains("简/英")
        || combined.contains("繁/英")
        || combined.contains("中日")
        || combined.contains("简日")
        || combined.contains("繁日")
        || combined.contains("简中/日")
        || combined.contains("繁中/日")
        || combined.contains("中韩")
        || combined.contains("中韓")
        || combined.contains("简韩")
        || combined.contains("繁韩")
        || combined.contains("繁韓")
        || combined.contains("双语")
        || combined.contains("雙語")
        || has_token("bilingual")
        || (is_zh && has_foreign_lang);

    let is_commentary = has_token("commentary")
        || combined.contains("评论")
        || combined.contains("評論")
        || combined.contains("解说")
        || combined.contains("解說")
        || combined.contains("评述")
        || combined.contains("評述");

    let is_forced = meta.disp_forced
        || has_token("forced")
        || combined.contains("强制")
        || combined.contains("強制");

    let is_signs_songs = combined.contains("signs & songs")
        || combined.contains("signs&songs")
        || combined.contains("signs/songs")
        || combined.contains("op/ed")
        || has_token("oped")
        || has_token("signs")
        || has_token("lyrics");

    if !is_commentary && !is_forced && !is_signs_songs && is_bilingual && is_chs {
        score += 200;
    } else if !is_commentary && !is_forced && !is_signs_songs && is_bilingual && is_zh {
        score += 160;
    } else if is_chs {
        score += 100;
    } else if is_zh && !is_cht {
        score += 80;
    } else if is_cht {
        score += 65;
    }

    if meta.is_ass_or_ssa {
        score += 15;
    } else if meta.is_subrip_or_text {
        score += 12;
    }
    if meta.disp_default {
        score += 6;
    }

    if is_commentary {
        score -= 120;
    }
    if is_forced {
        score -= 50;
    }
    if is_signs_songs {
        score -= 80;
    }
    score
}

impl DKPlayer {
    pub(crate) fn clear_sub_pkt_history(&self) {
        if let Ok(mut hist) = self.sub_hist_mtx.lock() {
            hist.pkts.clear();
            hist.pkts.shrink_to_fit();
            hist.bytes = 0;
        }
        self.sub_hist_trimmed.store(false, Ordering::Relaxed);
    }

    pub(crate) fn record_sub_pkt_history(&self, pkt: &AvPacket) {
        let sz = pkt.size();
        if sz <= 0 {
            return;
        }
        let Some(clone) = pkt.clone_pkt() else { return };
        const MAX_SUB_HIST_BYTES: usize = 4 * 1024 * 1024;
        const MAX_SUB_HIST_PKTS: usize = 2500;
        if let Ok(mut hist) = self.sub_hist_mtx.lock() {
            hist.bytes += sz as usize;
            hist.pkts.push_back(clone);
            while hist.pkts.len() > MAX_SUB_HIST_PKTS || hist.bytes > MAX_SUB_HIST_BYTES {
                if let Some(old) = hist.pkts.pop_front() {
                    let old_sz = old.size().max(0) as usize;
                    hist.bytes = hist.bytes.saturating_sub(old_sz);
                }
                self.sub_hist_trimmed.store(true, Ordering::Relaxed);
            }
        }
    }

    pub(crate) fn replay_sub_pkt_history(&self, target_stream_idx: i32, is_secondary: bool) {
        if target_stream_idx < 0 {
            return;
        }
        let mut clones = Vec::new();
        if let Ok(hist) = self.sub_hist_mtx.lock() {
            for src in &hist.pkts {
                if src.stream_index() == target_stream_idx {
                    if let Some(cp) = src.clone_pkt() {
                        clones.push(cp);
                    }
                }
            }
        }
        if clones.is_empty() {
            return;
        }
        let fmt = self.format_ctx.load(Ordering::Acquire);
        if let Ok(mut sub) = self.sub_mtx.lock() {
            for cp in &clones {
                sub.decode_packet_for_slot(fmt, cp.0, target_stream_idx, is_secondary);
            }
            sub.mark_replayed();
        }
    }

    pub(crate) unsafe fn get_track_count(&self, track_type: c_int) -> c_int {
        let fmt = self.format_ctx.load(Ordering::Acquire);
        if fmt.is_null() {
            return 0;
        }
        let target = match track_type {
            0 => 0,
            1 => 1,
            _ => 2,
        };
        let mut nb = 0u32;
        dk_shim_format_summary(fmt, ptr::null(), &mut nb, ptr::null_mut(), ptr::null_mut(), ptr::null_mut());
        let mut count = 0;
        for i in 0..nb {
            let mut m = DKShimStreamMeta::default();
            if dk_shim_get_stream_meta(fmt, i, &mut m) && m.codec_type == target {
                count += 1;
            }
        }
        count
    }

    pub(crate) unsafe fn get_track_info(
        &self,
        track_type: c_int,
        ordinal: c_int,
        out_info: *mut DKTrackInfo,
    ) -> bool {
        let fmt = self.format_ctx.load(Ordering::Acquire);
        if fmt.is_null() || out_info.is_null() || ordinal < 0 {
            return false;
        }
        *out_info = std::mem::zeroed();
        let target = match track_type {
            0 => 0,
            1 => 1,
            _ => 2,
        };
        let mut nb = 0u32;
        dk_shim_format_summary(fmt, ptr::null(), &mut nb, ptr::null_mut(), ptr::null_mut(), ptr::null_mut());
        let mut seen = 0;
        for i in 0..nb {
            let mut m = DKShimStreamMeta::default();
            if !dk_shim_get_stream_meta(fmt, i, &mut m) || m.codec_type != target {
                continue;
            }
            if seen == ordinal {
                let idx = i as i32;
                (*out_info).stream_index = idx;
                (*out_info).channels = m.channels;
                (*out_info).is_default = m.disp_default;
                (*out_info).is_forced = m.disp_forced;
                (*out_info).is_selected = match track_type {
                    0 => self.video_stream_idx.load(Ordering::Relaxed) == idx,
                    1 => self.audio_stream_idx.load(Ordering::Relaxed) == idx,
                    _ => self.sub_stream_idx.load(Ordering::Relaxed) == idx,
                };
                (*out_info).codec = m.codec_name;
                (*out_info).language = m.language;
                (*out_info).title = m.title;
                return true;
            }
            seen += 1;
        }
        false
    }

    pub(crate) unsafe fn get_chapter_count(&self) -> c_int {
        let fmt = self.format_ctx.load(Ordering::Acquire);
        if fmt.is_null() {
            return 0;
        }
        let disc = self.disc_ctx.load(Ordering::Acquire);
        let mut nb_ch = 0u32;
        dk_shim_format_summary(fmt, disc, ptr::null_mut(), &mut nb_ch, ptr::null_mut(), ptr::null_mut());
        nb_ch as c_int
    }

    pub(crate) unsafe fn get_chapter_info(
        &self,
        ordinal: c_int,
        out_info: *mut DKChapterInfo,
    ) -> bool {
        let fmt = self.format_ctx.load(Ordering::Acquire);
        if fmt.is_null() || out_info.is_null() || ordinal < 0 {
            return false;
        }
        let disc = self.disc_ctx.load(Ordering::Acquire);
        dk_shim_get_chapter_info(fmt, disc, ordinal as u32, out_info)
    }

    pub(crate) unsafe fn select_track(&self, track_type: c_int, mut stream_index: c_int) {
        let fmt = self.format_ctx.load(Ordering::Acquire);

        if track_type == 1 {
            if fmt.is_null() || stream_index < 0 {
                return;
            }
            let mut m = DKShimStreamMeta::default();
            if !dk_shim_get_stream_meta(fmt, stream_index as u32, &mut m) || m.codec_type != 1 {
                return;
            }
            if self.audio_stream_idx.load(Ordering::Acquire) == stream_index {
                return;
            }
            let cur_pts = self.get_master_clock().max(0.0);
            let Ok(mut ac) = self.audio_codec_mtx.lock() else { return };

            // Determine exact next sample PTS already queued ahead of the running AudioQueue
            // so a seamless zero-seek switch aligns sample-accurately without resetting CoreAudio.
            let aq_running = self.audio_queue_started.load(Ordering::Acquire);
            let next_aq_pts = if aq_running {
                self.audio_chunks_mtx
                    .lock()
                    .ok()
                    .and_then(|ach| {
                        ach.front()
                            .map(|c| c.pts + ((c.read_offset / 2) as f64) / 48_000.0)
                    })
                    .unwrap_or(cur_pts + 0.085)
            } else {
                cur_pts
            };

            // Extract cached packets for `stream_index` from the sliding unselected-audio ring buffer
            let mut extracted: Vec<AvPacket> = Vec::new();
            let mut extracted_first_pts = f64::INFINITY;
            let mut extracted_last_pts = -1.0f64;
            if let Ok(mut hist) = self.audio_hist_mtx.lock() {
                let mut keep = VecDeque::with_capacity(hist.pkts.len());
                while let Some(item) = hist.pkts.pop_front() {
                    if item.stream_idx == stream_index {
                        let sz = item.pkt.size().max(0) as usize;
                        hist.bytes = hist.bytes.saturating_sub(sz);
                        if item.pts_sec >= next_aq_pts - 0.5 {
                            if item.pts_sec < extracted_first_pts {
                                extracted_first_pts = item.pts_sec;
                            }
                            if item.pts_sec > extracted_last_pts {
                                extracted_last_pts = item.pts_sec;
                            }
                            extracted.push(item.pkt);
                        }
                    } else {
                        keep.push_back(item);
                    }
                }
                hist.pkts = keep;
            }

            let demux_pts = load_f64(&self.last_demuxed_pts_bits);
            let hist_trimmed = self.audio_hist_trimmed.load(Ordering::Relaxed);
            let can_seamless_switch = !self.is_seeking()
                && !self.demux_eof.load(Ordering::Relaxed)
                && ((!extracted.is_empty() && extracted_first_pts <= next_aq_pts + 0.25)
                    || (!hist_trimmed && demux_pts <= next_aq_pts + 0.15));

            if !can_seamless_switch {
                self.stop_reset_audio_queue();
            }
            if let Ok(mut apkts) = self.audio_pkt_mtx.lock() {
                for item in VecDeque::drain(&mut *apkts, ..) {
                    if let Some(pkt) = item {
                        self.queued_pkt_bytes.fetch_sub(pkt.size() as i64, Ordering::Relaxed);
                    }
                }
                if can_seamless_switch {
                    for pkt in extracted {
                        let sz = pkt.size() as i64;
                        apkts.push_back(Some(pkt));
                        self.queued_pkt_bytes.fetch_add(sz, Ordering::Relaxed);
                    }
                }
                self.audio_pkt_count.store(apkts.len(), Ordering::Relaxed);
            }
            if let Ok(mut ach) = self.audio_chunks_mtx.lock() {
                ach.clear();
            }
            self.buffered_audio_samples.store(0, Ordering::Release);
            if !can_seamless_switch {
                self.clock.reset_to(cur_pts);
            }
            if let Ok(mut vad) = self.vad_mtx.lock() {
                vad.clear();
            }

            let mut old_swr = ac.swr_ctx as *mut c_void;
            let mut old_ctx = ac.codec_ctx as *mut c_void;
            dk_shim_close_swr(&mut old_swr);
            dk_shim_close_codec(&mut old_ctx);
            *ac = AudioCodecState::default();

            let mut new_ctx: *mut c_void = ptr::null_mut();
            let mut new_swr: *mut c_void = ptr::null_mut();
            let mut s_fmt = -1;
            let mut s_rate = 0;
            let mut s_ch = 0;
            let mut dec_name = [0 as c_char; 32];
            if dk_shim_open_audio_decoder(
                fmt,
                stream_index,
                &mut new_ctx,
                &mut new_swr,
                &mut s_fmt,
                &mut s_rate,
                &mut s_ch,
                dec_name.as_mut_ptr(),
            ) == 0
                && !new_ctx.is_null()
            {
                self.audio_stream_idx.store(stream_index, Ordering::Release);
                ac.codec_ctx = new_ctx as usize;
                ac.swr_ctx = new_swr as usize;
                ac.swr_fmt = s_fmt;
                ac.swr_rate = s_rate;
                ac.swr_ch = s_ch;
                if !self.has_audio_queue() {
                    self.init_audio_queue();
                }
                if let Ok(mut st) = self.stats_mtx.lock() {
                    st.audio_codec = dec_name;
                }
                let mut spawn_failed = false;
                let was_no_worker = self.workers_mtx.lock().map(|w| w.audio.is_none()).unwrap_or(false);
                if was_no_worker {
                    let p_addr = self as *const Self as usize;
                    match self.workers_mtx.lock() {
                        Ok(mut w) if w.audio.is_none() => {
                            match thread::Builder::new().name("donby-audio".into()).spawn(move || {
                                (*(p_addr as *const DKPlayer)).audio_decode_worker();
                            }) {
                                Ok(handle) => w.audio = Some(handle),
                                Err(_) => spawn_failed = true,
                            }
                        }
                        Err(_) => spawn_failed = true,
                        _ => {}
                    }
                }
                if can_seamless_switch && !spawn_failed {
                    store_f64(&self.audio_seek_drop_bits, next_aq_pts);
                }
                if spawn_failed {
                    drop(ac);
                    self.abort_requested.store(true, Ordering::Release);
                    self.audio_decode_cv.notify_all();
                    self.demux_cv.notify_all();
                    self.video_decode_cv.notify_all();
                    self.video_frame_cv.notify_all();
                    self.close_session();
                    return;
                }
            } else {
                self.audio_stream_idx.store(-1, Ordering::Release);
            }
            drop(ac);
            if can_seamless_switch {
                self.audio_decode_cv.notify_all();
                self.demux_cv.notify_one();
                emit_log(
                    0,
                    &format!(
                        "DKEngine: Audio track switched seamlessly to stream #{} at {:.2}s (zero-seek)",
                        stream_index, next_aq_pts
                    ),
                );
            } else {
                self.signal_seek_request(cur_pts, true);
            }
        } else if track_type == 2 {
            if stream_index < 0 {
                stream_index = -1;
            }
            if stream_index >= 0 {
                if fmt.is_null() {
                    return;
                }
                let mut m = DKShimStreamMeta::default();
                if !dk_shim_get_stream_meta(fmt, stream_index as u32, &mut m) || m.codec_type != 2 {
                    emit_log(1, &format!("DKEngine: Ignored invalid subtitle stream index {stream_index}"));
                    return;
                }
            }
            if stream_index >= 0 && self.sub_stream_idx.load(Ordering::Relaxed) == stream_index {
                return;
            }
            let cur_pts = self.get_master_clock().max(0.0);
            let (vw, vh) = self.stats_mtx.lock().map(|s| (s.width, s.height)).unwrap_or((0, 0));
            let mut is_bitmap = false;
            if let Ok(mut sub) = self.sub_mtx.lock() {
                self.sub_stream_idx.store(stream_index, Ordering::Release);
                sub.open_stream_decoder(fmt, stream_index, false, vw, vh);
                is_bitmap = sub.has_bitmap_subs;
            }
            if stream_index >= 0 {
                self.replay_sub_pkt_history(stream_index, false);
                let demux_ahead = load_f64(&self.last_demuxed_pts_bits) - cur_pts;
                if self.sub_hist_trimmed.load(Ordering::Relaxed) && (is_bitmap || demux_ahead > 2.0) {
                    self.signal_seek_request(cur_pts, true);
                }
            } else {
                emit_log(0, "DKEngine: Subtitles disabled by user");
            }
        }
    }

    pub(crate) unsafe fn select_secondary_subtitle_track(&self, mut stream_index: c_int) {
        let fmt = self.format_ctx.load(Ordering::Acquire);
        if stream_index < 0 {
            stream_index = -1;
        }
        if stream_index >= 0 {
            if fmt.is_null() {
                return;
            }
            let mut m = DKShimStreamMeta::default();
            if !dk_shim_get_stream_meta(fmt, stream_index as u32, &mut m) || m.codec_type != 2 {
                emit_log(
                    1,
                    &format!("DKEngine: Ignored invalid secondary subtitle stream index {stream_index}"),
                );
                return;
            }
            if self.secondary_sub_stream_idx.load(Ordering::Relaxed) == stream_index {
                return;
            }
        }
        let cur_pts = self.get_master_clock().max(0.0);
        let (vw, vh) = self.stats_mtx.lock().map(|s| (s.width, s.height)).unwrap_or((0, 0));
        if let Ok(mut sub) = self.sub_mtx.lock() {
            self.secondary_sub_stream_idx.store(stream_index, Ordering::Release);
            sub.secondary_time_scale = 1.0;
            sub.open_stream_decoder(fmt, stream_index, true, vw, vh);
        }
        if stream_index >= 0 {
            self.replay_sub_pkt_history(stream_index, true);
            let demux_ahead = load_f64(&self.last_demuxed_pts_bits) - cur_pts;
            if self.sub_hist_trimmed.load(Ordering::Relaxed) && demux_ahead > 2.0 {
                self.signal_seek_request(cur_pts, true);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn copy_cstr<const N: usize>(dst: &mut [c_char; N], src: &str) {
        for (slot, b) in dst.iter_mut().zip(src.as_bytes().iter()) {
            *slot = *b as c_char;
        }
    }

    fn make_sub_meta(
        lang: &str,
        title: &str,
        is_ass: bool,
        is_srt: bool,
        disp_default: bool,
        disp_forced: bool,
    ) -> DKShimStreamMeta {
        let mut m = DKShimStreamMeta::default();
        m.codec_type = 2;
        copy_cstr(&mut m.language, lang);
        copy_cstr(&mut m.title, title);
        m.is_ass_or_ssa = is_ass;
        m.is_subrip_or_text = is_srt;
        m.disp_default = disp_default;
        m.disp_forced = disp_forced;
        m
    }

    #[test]
    fn score_auto_subtitle_prefers_bilingual_and_penalizes_commentary_and_forced() {
        let pgs_chs_bi = make_sub_meta("chi", "简英双语", false, false, false, false);
        let pgs_cht_bi = make_sub_meta("chi", "繁英雙語", false, false, false, false);
        let srt_zh_jp_bi = make_sub_meta("zho", "中日双语", false, true, false, false);
        let ass_chs_single = make_sub_meta("chi", "简体中文", true, false, true, false);
        let srt_zh_generic = make_sub_meta("chi", "Chinese", false, true, false, false);
        let srt_cht_single = make_sub_meta("chi", "繁体中文", false, true, false, false);
        let chs_commentary = make_sub_meta("chi", "简体中文 导演评论", true, false, false, false);
        let chs_forced = make_sub_meta("chi", "简体中文 强制", true, false, false, true);

        assert_eq!(score_auto_subtitle_stream(&pgs_chs_bi), 200);
        assert_eq!(score_auto_subtitle_stream(&pgs_cht_bi), 160);
        assert_eq!(score_auto_subtitle_stream(&srt_zh_jp_bi), 172);
        assert_eq!(score_auto_subtitle_stream(&ass_chs_single), 121);
        assert_eq!(score_auto_subtitle_stream(&srt_zh_generic), 92);
        assert_eq!(score_auto_subtitle_stream(&srt_cht_single), 77);
        assert_eq!(score_auto_subtitle_stream(&chs_commentary), -5);
        assert_eq!(score_auto_subtitle_stream(&chs_forced), 65);

        assert!(score_auto_subtitle_stream(&pgs_chs_bi) > score_auto_subtitle_stream(&ass_chs_single));
        assert!(score_auto_subtitle_stream(&pgs_cht_bi) > score_auto_subtitle_stream(&ass_chs_single));
        assert!(score_auto_subtitle_stream(&ass_chs_single) > score_auto_subtitle_stream(&srt_zh_generic));
        assert!(score_auto_subtitle_stream(&srt_zh_generic) > score_auto_subtitle_stream(&srt_cht_single));
        assert!(score_auto_subtitle_stream(&chs_commentary) < 0);
        assert!(score_auto_subtitle_stream(&chs_forced) < score_auto_subtitle_stream(&srt_cht_single));
    }

    #[test]
    fn score_auto_subtitle_gates_bilingual_on_forced_commentary_and_matches_word_boundaries() {
        let bi_forced = make_sub_meta("chi", "简英 强制", false, true, false, false);
        let clean_chs = make_sub_meta("chi", "简体中文", true, false, false, false);
        assert!(score_auto_subtitle_stream(&clean_chs) > score_auto_subtitle_stream(&bi_forced));

        let bi_commentary = make_sub_meta("chi", "简英 评述", true, false, false, false);
        let clean_zh = make_sub_meta("chi", "中文", false, true, false, false);
        assert!(score_auto_subtitle_stream(&clean_zh) > score_auto_subtitle_stream(&bi_commentary));

        // Word-boundary false positives must not score as Chinese
        let nacht = make_sub_meta("deu", "Nacht", false, true, false, false);
        let architect = make_sub_meta("eng", "Architect", false, true, false, false);
        let sechs = make_sub_meta("deu", "Sechs", false, true, false, false);
        let desc_sub = make_sub_meta("eng", "Desc Subtitles", false, true, false, false);
        assert_eq!(score_auto_subtitle_stream(&nacht), 12);
        assert_eq!(score_auto_subtitle_stream(&architect), 12);
        assert_eq!(score_auto_subtitle_stream(&sechs), 12);
        assert_eq!(score_auto_subtitle_stream(&desc_sub), 12);

        // New token coverage & signs/songs penalty
        let zh_sg = make_sub_meta("zh-SG", "", false, true, false, false);
        let zh_mo = make_sub_meta("zh-MO", "", false, true, false, false);
        let yue = make_sub_meta("yue", "粤语", false, true, false, false);
        let zh_en_comma = make_sub_meta("zh-CN,en", "Movie (zh-CN,en)", false, true, false, false);
        let zh_slash_en = make_sub_meta("chi", "简中/英", false, true, false, false);
        let signs_songs = make_sub_meta("chi", "Signs & Songs", true, false, true, false);
        assert_eq!(score_auto_subtitle_stream(&zh_sg), 112);
        assert_eq!(score_auto_subtitle_stream(&zh_mo), 77);
        assert_eq!(score_auto_subtitle_stream(&yue), 92);
        assert_eq!(score_auto_subtitle_stream(&zh_en_comma), 212);
        assert_eq!(score_auto_subtitle_stream(&zh_slash_en), 212);
        assert!(score_auto_subtitle_stream(&clean_zh) > score_auto_subtitle_stream(&signs_songs));
    }
}
