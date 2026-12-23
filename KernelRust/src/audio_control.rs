use crate::abi::DKPlayerState;
use crate::clock::{steady_now_ns, store_f64};
use crate::emit_log;
use crate::ffi::{
    dk_shim_aq_create, dk_shim_aq_get_sample_time, dk_shim_aq_pause, dk_shim_aq_set_rate,
    dk_shim_aq_set_volume, dk_shim_aq_start_only, dk_shim_aq_stop_dispose, dk_shim_aq_stop_reset,
    DKShimAqCallbackFn, DKShimAqRouteChangeFn,
};
use crate::player::DKPlayer;
use std::ffi::c_void;
use std::ptr;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::thread::{self, JoinHandle};

#[derive(Copy, Clone, PartialEq, Eq)]
enum AqOp {
    None,
    Pause,
    Resume,
}

struct AudioControlInner {
    pending_op: AqOp,
    /// Separate from `pending_op` so a Pause/Resume can never overwrite a pending rate change.
    rate_dirty: bool,
    busy: bool,
    shutdown: bool,
}

struct AudioControlHandle {
    mtx: Mutex<AudioControlInner>,
    cv: Condvar,
    thread: Mutex<Option<JoinHandle<()>>>,
}

static AQ_CONTROLS: OnceLock<Mutex<Vec<(usize, Arc<AudioControlHandle>)>>> = OnceLock::new();

fn registry() -> &'static Mutex<Vec<(usize, Arc<AudioControlHandle>)>> {
    AQ_CONTROLS.get_or_init(|| Mutex::new(Vec::new()))
}

fn get_or_spawn(player: &DKPlayer) -> Arc<AudioControlHandle> {
    let key = player as *const DKPlayer as usize;
    let mut reg = registry().lock().unwrap_or_else(|e| e.into_inner());
    if let Some((_, h)) = reg.iter().find(|(k, _)| *k == key) {
        return Arc::clone(h);
    }
    let handle = Arc::new(AudioControlHandle {
        mtx: Mutex::new(AudioControlInner {
            pending_op: AqOp::None,
            rate_dirty: false,
            busy: false,
            shutdown: false,
        }),
        cv: Condvar::new(),
        thread: Mutex::new(None),
    });
    let worker_handle = Arc::clone(&handle);
    let spawned = thread::Builder::new()
        .name("donby-aq-ctrl".to_string())
        .spawn(move || worker_loop(key, worker_handle))
        .ok();
    if let Ok(mut th) = handle.thread.lock() {
        *th = spawned;
    }
    reg.push((key, Arc::clone(&handle)));
    handle
}

fn find_handle(player: &DKPlayer) -> Option<Arc<AudioControlHandle>> {
    let key = player as *const DKPlayer as usize;
    let reg = registry().lock().unwrap_or_else(|e| e.into_inner());
    reg.iter().find(|(k, _)| *k == key).map(|(_, h)| Arc::clone(h))
}

fn worker_loop(p_addr: usize, handle: Arc<AudioControlHandle>) {
    let p = unsafe { &*(p_addr as *const DKPlayer) };
    loop {
        let (op, rate_dirty) = {
            let mut inner = handle.mtx.lock().unwrap_or_else(|e| e.into_inner());
            while matches!(inner.pending_op, AqOp::None) && !inner.rate_dirty && !inner.shutdown {
                inner = handle.cv.wait(inner).unwrap_or_else(|e| e.into_inner());
            }
            if inner.shutdown {
                break;
            }
            let taken = std::mem::replace(&mut inner.pending_op, AqOp::None);
            let dirty = std::mem::replace(&mut inner.rate_dirty, false);
            inner.busy = true;
            (taken, dirty)
        };

        while p.audio_queue_starting.load(Ordering::Acquire) {
            thread::yield_now();
        }
        if !p.abort_requested.load(Ordering::Acquire) && !p.is_closing.load(Ordering::Acquire) {
            if let Ok(slot) = p.audio_queue_lock.read() {
                let aq = slot.aq;
                // Rate applies whenever a queue exists (also before first start / while stopped for a seek).
                if !aq.is_null() && rate_dirty {
                    unsafe { apply_rate(p, aq) };
                }
                if !aq.is_null() && p.audio_queue_started.load(Ordering::Acquire) {
                    match op {
                        AqOp::Pause => {
                            if p.get_state() == DKPlayerState::Paused {
                                unsafe { dk_shim_aq_pause(aq) };
                            }
                        }
                        AqOp::Resume => {
                            if p.get_state() == DKPlayerState::Playing
                                && !p.is_seeking()
                                && !p.audio_route_rebuild_requested.load(Ordering::Acquire)
                            {
                                let status = unsafe { dk_shim_aq_start_only(aq) };
                                if status != 0 {
                                    log_aq_status("Start (resume)", status);
                                    p.request_audio_route_rebuild(3);
                                }
                            }
                        }
                        AqOp::None => {}
                    }
                }
            }
        }

        let mut inner = handle.mtx.lock().unwrap_or_else(|e| e.into_inner());
        inner.busy = false;
        handle.cv.notify_all();
    }
}

pub(crate) fn enqueue_pause(player: &DKPlayer) {
    let handle = get_or_spawn(player);
    let mut inner = handle.mtx.lock().unwrap_or_else(|e| e.into_inner());
    if !inner.shutdown {
        inner.pending_op = AqOp::Pause;
        handle.cv.notify_one();
    }
}

pub(crate) fn enqueue_resume(player: &DKPlayer) {
    let handle = get_or_spawn(player);
    let mut inner = handle.mtx.lock().unwrap_or_else(|e| e.into_inner());
    if !inner.shutdown {
        inner.pending_op = AqOp::Resume;
        handle.cv.notify_one();
    }
}

pub(crate) fn enqueue_rate(player: &DKPlayer) {
    let handle = get_or_spawn(player);
    let mut inner = handle.mtx.lock().unwrap_or_else(|e| e.into_inner());
    if !inner.shutdown {
        inner.rate_dirty = true;
        handle.cv.notify_one();
    }
}

pub(crate) fn log_aq_status(what: &str, status: i32) {
    if status != 0 {
        emit_log(2, &format!("DKEngine Error: AudioQueue {what} returned OSStatus {status}"));
    }
}

/// Re-applies `rate_bits` right before Prime/Start so seek/rebuffer/track switch never lose the rate.
pub(crate) unsafe fn reapply_rate(player: &DKPlayer, aq: *mut c_void) {
    log_aq_status("PlayRate (start)", dk_shim_aq_set_rate(aq, player.rate()));
}

/// Runs on donby-aq-ctrl only: serialized with pause/resume and with `stop_dispose_audio_queue`
/// (which swaps the queue pointer out and joins this thread before disposing).
unsafe fn apply_rate(p: &DKPlayer, aq: *mut c_void) {
    let started = p.audio_queue_started.load(Ordering::Acquire);
    let cur = if started { Some(p.get_audio_clock()) } else { None };
    log_aq_status("PlayRate", dk_shim_aq_set_rate(aq, p.rate()));
    let Some(cur) = cur else { return };
    // Rebase the HW clock at the switch point. Keep `calibrated` set on a fresh sample-time read;
    // clearing it would recalibrate at a later sample and step the clock backwards.
    let mut hw = 0i64;
    if p.clock.audio_clock_calibrated.load(Ordering::Acquire) && dk_shim_aq_get_sample_time(aq, &mut hw) {
        p.clock.audio_clock_base_sample_time.store(hw, Ordering::Release);
        p.clock.audio_underrun_samples.store(0, Ordering::Release);
        store_f64(&p.clock.audio_clock_base_pts_bits, cur);
    } else {
        store_f64(&p.clock.audio_clock_base_pts_bits, cur);
        p.clock.audio_underrun_samples.store(0, Ordering::Release);
        p.clock.audio_clock_calibrated.store(false, Ordering::Release);
    }
    store_f64(&p.clock.fallback_audio_clock_bits, cur);
    p.clock.fallback_clock_ns.store(steady_now_ns(), Ordering::Relaxed);
}

pub(crate) fn barrier(player: &DKPlayer) {
    let Some(handle) = find_handle(player) else { return };
    let mut inner = handle.mtx.lock().unwrap_or_else(|e| e.into_inner());
    inner.pending_op = AqOp::None;
    while inner.busy {
        inner = handle.cv.wait(inner).unwrap_or_else(|e| e.into_inner());
    }
}

pub(crate) fn shutdown(player: &DKPlayer) {
    let key = player as *const DKPlayer as usize;
    let handle = {
        let mut reg = registry().lock().unwrap_or_else(|e| e.into_inner());
        reg.iter()
            .position(|(k, _)| *k == key)
            .map(|idx| reg.swap_remove(idx).1)
    };
    let Some(handle) = handle else { return };
    {
        let mut inner = handle.mtx.lock().unwrap_or_else(|e| e.into_inner());
        inner.pending_op = AqOp::None;
        inner.shutdown = true;
        handle.cv.notify_all();
        while inner.busy {
            inner = handle.cv.wait(inner).unwrap_or_else(|e| e.into_inner());
        }
    }
    if let Ok(mut th) = handle.thread.lock() {
        if let Some(j) = th.take() {
            let _ = j.join();
        }
    };
}

pub(crate) fn init_audio_queue_slot(
    p: &DKPlayer,
    cb: DKShimAqCallbackFn,
    on_route_change: Option<DKShimAqRouteChangeFn>,
) -> bool {
    let mut aq: *mut c_void = ptr::null_mut();
    let mut tr: *mut c_void = ptr::null_mut();
    let mut bufs = [ptr::null_mut(); 4];
    let mut pitch_status = 0i32;
    let ok = unsafe {
        dk_shim_aq_create(
            cb,
            on_route_change,
            p as *const DKPlayer as *mut c_void,
            p.rate(),
            p.effective_volume(),
            &mut aq,
            &mut tr,
            bufs.as_mut_ptr(),
            &mut pitch_status,
        )
    };
    if !ok || aq.is_null() {
        return false;
    }
    log_aq_status("time-pitch setup", pitch_status);
    let mut redundant_aq: *mut c_void = ptr::null_mut();
    let mut redundant_tr: *mut c_void = ptr::null_mut();
    if let Ok(mut slot) = p.audio_queue_lock.write() {
        if slot.aq.is_null() {
            slot.aq = aq;
            slot.trampoline = tr;
            slot.bufs = bufs;
            p.audio_queue_ready.store(true, Ordering::Release);
            // Re-apply latest volume in case set_volume raced with creation.
            unsafe { dk_shim_aq_set_volume(slot.aq, p.effective_volume()) };
        } else {
            redundant_aq = aq;
            redundant_tr = tr;
        }
    } else {
        redundant_aq = aq;
        redundant_tr = tr;
    }
    if !redundant_aq.is_null() || !redundant_tr.is_null() {
        unsafe { dk_shim_aq_stop_dispose(&mut redundant_aq, &mut redundant_tr) };
    }
    true
}

pub(crate) unsafe fn dispose_audio_queue_slot(p: &DKPlayer, shutdown_worker: bool) {
    p.audio_queue_started.store(false, Ordering::Release);
    if shutdown_worker {
        shutdown(p);
    } else {
        barrier(p);
    }
    while p.audio_queue_starting.load(Ordering::Acquire) {
        thread::yield_now();
    }
    if let Ok(mut slot) = p.audio_queue_lock.write() {
        p.audio_queue_ready.store(false, Ordering::Release);
        let mut aq = std::mem::replace(&mut slot.aq, ptr::null_mut());
        let mut tr = std::mem::replace(&mut slot.trampoline, ptr::null_mut());
        slot.bufs = [ptr::null_mut(); 4];
        if !aq.is_null() || !tr.is_null() {
            dk_shim_aq_stop_dispose(&mut aq, &mut tr);
        }
    }
}

pub(crate) fn handle_pending_audio_route_rebuild(
    p: &DKPlayer,
    cb: DKShimAqCallbackFn,
    on_route_change: Option<DKShimAqRouteChangeFn>,
) -> bool {
    if !p.audio_route_rebuild_requested.swap(false, Ordering::AcqRel) {
        return false;
    }
    if p.abort_requested.load(Ordering::Acquire)
        || p.is_closing.load(Ordering::Acquire)
        || p.audio_stream_idx.load(Ordering::Acquire) < 0
    {
        return false;
    }

    let reason = p.audio_route_rebuild_reason.load(Ordering::Relaxed);
    let cur_pts = p.get_master_clock().max(0.0);
    let now_ns = steady_now_ns();

    p.audio_rebuffer_requested.store(false, Ordering::Release);
    while p.audio_queue_starting.load(Ordering::Acquire) {
        thread::yield_now();
    }
    barrier(p);

    // Anchor clock state before disposing the old AudioQueue so video & UI position never jump or freeze.
    store_f64(&p.clock.fallback_audio_clock_bits, cur_pts);
    p.clock.fallback_clock_ns.store(now_ns, Ordering::Relaxed);
    store_f64(&p.clock.audio_clock_base_pts_bits, cur_pts);
    p.clock.audio_clock_calibrated.store(false, Ordering::Release);
    p.clock.audio_clock_base_sample_time.store(0, Ordering::Release);
    p.clock.audio_underrun_samples.store(0, Ordering::Release);
    p.clock.audio_consecutive_underrun_samples.store(0, Ordering::Release);
    store_f64(&p.clock.ext_clock_base_pts_bits, cur_pts);
    p.clock.ext_clock_start_ns.store(now_ns, Ordering::Relaxed);

    p.audio_hal_disabled.store(false, Ordering::Release);
    p.audio_start_fail_count.store(0, Ordering::Relaxed);
    p.audio_rebuffer_count.store(0, Ordering::Relaxed);

    let is_paused = p.get_state() == DKPlayerState::Paused;
    let mut created_new = false;
    if let Ok(mut slot) = p.audio_queue_lock.write() {
        p.audio_queue_started.store(false, Ordering::Release);
        p.audio_queue_ready.store(false, Ordering::Release);
        let mut old_aq = std::mem::replace(&mut slot.aq, ptr::null_mut());
        let mut old_tr = std::mem::replace(&mut slot.trampoline, ptr::null_mut());
        slot.bufs = [ptr::null_mut(); 4];
        if !old_aq.is_null() || !old_tr.is_null() {
            unsafe { dk_shim_aq_stop_dispose(&mut old_aq, &mut old_tr) };
        }
        if !is_paused && !p.abort_requested.load(Ordering::Acquire) && !p.is_closing.load(Ordering::Acquire) {
            let mut new_aq: *mut c_void = ptr::null_mut();
            let mut new_tr: *mut c_void = ptr::null_mut();
            let mut new_bufs = [ptr::null_mut(); 4];
            let mut pitch_status = 0i32;
            let ok = unsafe {
                dk_shim_aq_create(
                    cb,
                    on_route_change,
                    p as *const DKPlayer as *mut c_void,
                    p.rate(),
                    p.effective_volume(),
                    &mut new_aq,
                    &mut new_tr,
                    new_bufs.as_mut_ptr(),
                    &mut pitch_status,
                )
            };
            if ok && !new_aq.is_null() {
                log_aq_status("time-pitch setup (rebuild)", pitch_status);
                slot.aq = new_aq;
                slot.trampoline = new_tr;
                slot.bufs = new_bufs;
                p.audio_queue_ready.store(true, Ordering::Release);
                unsafe { dk_shim_aq_set_volume(slot.aq, p.effective_volume()) };
                created_new = true;
            }
        }
    }

    if is_paused {
        emit_log(
            0,
            &format!(
                "DKEngine: Released paused AudioQueue after audio route change (PTS: {:.3}s, reason={})",
                cur_pts, reason
            ),
        );
    } else if created_new {
        emit_log(
            0,
            &format!(
                "DKEngine: Rebuilt AudioQueue for audio output route change (PTS: {:.3}s, reason={})",
                cur_pts, reason
            ),
        );
    } else {
        emit_log(
            1,
            &format!(
                "DKEngine: AudioQueue rebuild deferred until output device is ready (PTS: {:.3}s, reason={})",
                cur_pts, reason
            ),
        );
    }
    true
}

pub(crate) const AQ_ERR_INVALID_DEVICE: i32 = -66680;
pub(crate) const AQ_ERR_QUEUE_INVALIDATED: i32 = -66671;
pub(crate) const AQ_START_RETRY_BACKOFF_NS: i64 = 120_000_000;
pub(crate) const AQ_START_MAX_CONSECUTIVE_FAILS: u32 = 18;

#[inline]
pub(crate) fn should_rebuild_on_start_error(status: i32, fails: u32) -> bool {
    status == AQ_ERR_INVALID_DEVICE
        || status == AQ_ERR_QUEUE_INVALIDATED
        || fails == 3
        || fails == 8
        || fails == 13
}

#[inline]
pub(crate) fn should_treat_is_running_drop_as_unexpected(
    state: DKPlayerState,
    queue_started: bool,
    queue_starting: bool,
    is_seeking: bool,
) -> bool {
    state == DKPlayerState::Playing && queue_started && !queue_starting && !is_seeking
}

pub(crate) unsafe extern "C" fn aq_route_change_trampoline(rust_ctx: *mut c_void, reason: i32) {
    if rust_ctx.is_null() {
        return;
    }
    let p = &*(rust_ctx as *const DKPlayer);
    if p.abort_requested.load(Ordering::Acquire) || p.is_closing.load(Ordering::Acquire) {
        return;
    }
    if reason == 2
        && !should_treat_is_running_drop_as_unexpected(
            p.get_state(),
            p.audio_queue_started.load(Ordering::Acquire),
            p.audio_queue_starting.load(Ordering::Acquire),
            p.is_seeking(),
        )
    {
        return;
    }
    p.request_audio_route_rebuild(reason);
}

impl DKPlayer {
    #[inline]
    pub(crate) fn has_audio_queue(&self) -> bool {
        self.audio_queue_ready.load(Ordering::Acquire)
    }

    pub(crate) fn request_audio_route_rebuild(&self, reason: i32) {
        if self.abort_requested.load(Ordering::Acquire) || self.is_closing.load(Ordering::Acquire) {
            return;
        }
        self.audio_route_rebuild_reason.store(reason, Ordering::Relaxed);
        self.audio_route_rebuild_requested.store(true, Ordering::Release);
        self.audio_decode_cv.notify_all();
    }

    pub(crate) fn notify_audio_route_change(&self) {
        self.audio_hal_disabled.store(false, Ordering::Release);
        self.audio_start_fail_count.store(0, Ordering::Relaxed);
        self.request_audio_route_rebuild(0);
    }

    pub(crate) unsafe fn stop_reset_audio_queue(&self) {
        self.audio_rebuffer_requested.store(false, Ordering::Release);
        while self.audio_queue_starting.load(Ordering::Acquire) {
            thread::yield_now();
        }
        barrier(self);
        if self.audio_queue_started.swap(false, Ordering::AcqRel) {
            if let Ok(slot) = self.audio_queue_lock.read() {
                if !slot.aq.is_null() {
                    dk_shim_aq_stop_reset(slot.aq);
                }
            }
        }
    }

    pub(crate) unsafe fn stop_dispose_audio_queue(&self) {
        dispose_audio_queue_slot(self, true);
    }

    pub(crate) unsafe fn play(&self) {
        let st = self.get_state();
        if matches!(st, DKPlayerState::Paused | DKPlayerState::Ended) {
            self.audio_hal_disabled.store(false, Ordering::Release);
            self.audio_start_fail_count.store(0, Ordering::Relaxed);
            self.state.store(DKPlayerState::Playing as i32, Ordering::Release);
            let now_ns = steady_now_ns();
            self.clock.ext_clock_start_ns.store(now_ns, Ordering::Relaxed);
            self.clock.fallback_clock_ns.store(now_ns, Ordering::Relaxed);
            if self.has_audio_queue()
                && self.audio_queue_started.load(Ordering::Acquire)
                && !self.audio_route_rebuild_requested.load(Ordering::Acquire)
            {
                enqueue_resume(self);
            }
            self.video_decode_cv.notify_all();
            self.audio_decode_cv.notify_all();
        }
    }

    pub(crate) unsafe fn pause(&self) {
        if self.get_state() == DKPlayerState::Playing {
            let cur = self.get_master_clock();
            self.state.store(DKPlayerState::Paused as i32, Ordering::Release);
            store_f64(&self.clock.ext_clock_base_pts_bits, cur);
            store_f64(&self.clock.fallback_audio_clock_bits, cur);
            if self.has_audio_queue() && self.audio_queue_started.load(Ordering::Acquire) {
                enqueue_pause(self);
            }
        }
    }

    pub(crate) unsafe fn set_rate(&self, rate: f32) {
        if !rate.is_finite() {
            return;
        }
        let cur = self.get_master_clock();
        // PlayRate range 0.5..=2.0. Anchors first, rate_bits last (Release): no old_elapsed * new_rate.
        let clamped = rate.clamp(0.5, 2.0);
        let now_ns = steady_now_ns();
        store_f64(&self.clock.ext_clock_base_pts_bits, cur);
        self.clock.ext_clock_start_ns.store(now_ns, Ordering::Relaxed);
        store_f64(&self.clock.fallback_audio_clock_bits, cur);
        self.clock.fallback_clock_ns.store(now_ns, Ordering::Relaxed);
        self.rate_bits.store(clamped.to_bits(), Ordering::Release);
        if self.has_audio_queue() {
            enqueue_rate(self);
        }
    }

    pub(crate) unsafe fn set_volume(&self, volume: f32, muted: bool) {
        self.volume_bits.store(volume.clamp(0.0, 2.0).to_bits(), Ordering::Release);
        self.is_muted.store(muted, Ordering::Release);
        if let Ok(slot) = self.audio_queue_lock.try_read() {
            if !slot.aq.is_null() {
                dk_shim_aq_set_volume(slot.aq, self.effective_volume());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{
        should_rebuild_on_start_error, should_treat_is_running_drop_as_unexpected,
        AQ_ERR_INVALID_DEVICE, AQ_ERR_QUEUE_INVALIDATED, AQ_START_MAX_CONSECUTIVE_FAILS,
    };
    use crate::abi::DKPlayerState;

    #[test]
    fn start_error_triggers_rebuild_for_device_invalidation_and_periodic_retries() {
        assert!(should_rebuild_on_start_error(AQ_ERR_INVALID_DEVICE, 1));
        assert!(should_rebuild_on_start_error(AQ_ERR_QUEUE_INVALIDATED, 1));
        assert!(!should_rebuild_on_start_error(-66665, 1));
        assert!(should_rebuild_on_start_error(-66665, 3));
        assert!(should_rebuild_on_start_error(-66665, 8));
        assert!(should_rebuild_on_start_error(-66665, 13));
        assert!(AQ_START_MAX_CONSECUTIVE_FAILS >= 16);
    }

    #[test]
    fn is_running_drop_only_flags_unexpected_stop_when_playing() {
        assert!(should_treat_is_running_drop_as_unexpected(
            DKPlayerState::Playing,
            true,
            false,
            false
        ));
        assert!(!should_treat_is_running_drop_as_unexpected(
            DKPlayerState::Paused,
            true,
            false,
            false
        ));
        assert!(!should_treat_is_running_drop_as_unexpected(
            DKPlayerState::Playing,
            false,
            false,
            false
        ));
        assert!(!should_treat_is_running_drop_as_unexpected(
            DKPlayerState::Playing,
            true,
            true,
            false
        ));
        assert!(!should_treat_is_running_drop_as_unexpected(
            DKPlayerState::Playing,
            true,
            false,
            true
        ));
    }
}
