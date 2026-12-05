use crate::abi::CGImageRef;
use crate::ffi::{
    dk_shim_thumbnailer_close, dk_shim_thumbnailer_extract, dk_shim_thumbnailer_open_custom_io,
    dk_shim_thumbnailer_open_path,
};
use crate::net::disk_store::DKChunkStore;
use crate::normalize_path_or_url;
use std::ffi::{c_char, c_void, CStr, CString};
use std::ptr;
use std::sync::Arc;

const AVSEEK_SIZE_NORM: i32 = 65536;
const SEEK_SET_C: i32 = 0;
const SEEK_CUR_C: i32 = 1;
const SEEK_END_C: i32 = 2;

struct StoreReadCtx {
    store: Arc<DKChunkStore>,
    cursor: i64,
    had_miss: bool,
}

impl StoreReadCtx {
    fn new(store: Arc<DKChunkStore>) -> Self {
        store.retain_reader();
        Self {
            store,
            cursor: 0,
            had_miss: false,
        }
    }

    fn read_into(&mut self, dst: &mut [u8]) -> i32 {
        if dst.is_empty() {
            return 0;
        }
        let total_size = self.store.total_size();
        if total_size <= 0 || self.cursor < 0 || self.cursor >= total_size {
            return -1;
        }
        let chunk_size = self.store.chunk_size() as i64;
        if chunk_size <= 0 {
            return -1;
        }

        let max_avail = (total_size - self.cursor).min(dst.len() as i64) as usize;
        let mut total_read = 0usize;

        while total_read < max_avail {
            let pos = self.cursor + total_read as i64;
            let chunk_idx = (pos / chunk_size) as i32;
            let offset_in_chunk = (pos % chunk_size) as usize;
            let chunk_rem = (chunk_size as usize).saturating_sub(offset_in_chunk);
            let want = (max_avail - total_read).min(chunk_rem);

            let n = self.store.read_bytes(
                chunk_idx,
                offset_in_chunk,
                &mut dst[total_read..total_read + want],
            );
            if n <= 0 {
                self.had_miss = true;
                break;
            }
            total_read += n as usize;
            if (n as usize) < want {
                break;
            }
        }

        if total_read == 0 {
            return -1;
        }
        self.cursor += total_read as i64;
        total_read as i32
    }

    fn seek_to(&mut self, offset: i64, whence: i32) -> i64 {
        let total_size = self.store.total_size();
        if whence == AVSEEK_SIZE_NORM {
            return if total_size > 0 { total_size } else { -1 };
        }
        let target = match whence {
            SEEK_SET_C => offset,
            SEEK_CUR_C => self.cursor.saturating_add(offset),
            SEEK_END_C => {
                if total_size <= 0 {
                    return -1;
                }
                total_size.saturating_add(offset)
            }
            _ => return -1,
        };
        if target < 0 {
            return -1;
        }
        let clamped = if total_size > 0 {
            target.min(total_size)
        } else {
            target
        };
        self.cursor = clamped;
        clamped
    }
}

impl Drop for StoreReadCtx {
    fn drop(&mut self) {
        self.store.release_reader();
    }
}

unsafe extern "C" fn store_avio_read(
    opaque: *mut c_void,
    buf: *mut u8,
    buf_size: i32,
) -> i32 {
    if opaque.is_null() || buf.is_null() || buf_size <= 0 {
        return -1;
    }
    let ctx = &mut *(opaque as *mut StoreReadCtx);
    let slice = std::slice::from_raw_parts_mut(buf, buf_size as usize);
    ctx.read_into(slice)
}

unsafe extern "C" fn store_avio_seek(
    opaque: *mut c_void,
    offset: i64,
    whence: i32,
) -> i64 {
    if opaque.is_null() {
        return -1;
    }
    let ctx = &mut *(opaque as *mut StoreReadCtx);
    ctx.seek_to(offset, whence)
}

pub struct DKThumbnailer {
    shim: *mut c_void,
    store_io: *mut StoreReadCtx,
}

#[no_mangle]
pub unsafe extern "C" fn dk_thumbnailer_create_from_path(
    file_path_or_url: *const c_char,
) -> *mut DKThumbnailer {
    if file_path_or_url.is_null() {
        return ptr::null_mut();
    }
    let Ok(raw) = CStr::from_ptr(file_path_or_url).to_str() else {
        return ptr::null_mut();
    };
    let path = normalize_path_or_url(raw);
    let Ok(cpath) = CString::new(path) else {
        return ptr::null_mut();
    };
    let shim = dk_shim_thumbnailer_open_path(cpath.as_ptr());
    if shim.is_null() {
        return ptr::null_mut();
    }
    Box::into_raw(Box::new(DKThumbnailer {
        shim,
        store_io: ptr::null_mut(),
    }))
}

#[no_mangle]
pub unsafe extern "C" fn dk_thumbnailer_create_from_store(
    store: *mut DKChunkStore,
) -> *mut DKThumbnailer {
    if store.is_null() {
        return ptr::null_mut();
    }
    Arc::increment_strong_count(store);
    let arc_store = Arc::from_raw(store);
    if arc_store.total_size() <= 0 || !arc_store.has_chunk(0) {
        return ptr::null_mut();
    }

    let io_ptr = Box::into_raw(Box::new(StoreReadCtx::new(arc_store)));
    let shim = dk_shim_thumbnailer_open_custom_io(
        io_ptr as *mut c_void,
        store_avio_read,
        store_avio_seek,
    );
    if shim.is_null() {
        drop(Box::from_raw(io_ptr));
        return ptr::null_mut();
    }

    Box::into_raw(Box::new(DKThumbnailer {
        shim,
        store_io: io_ptr,
    }))
}

#[no_mangle]
pub unsafe extern "C" fn dk_thumbnailer_extract(
    thumb: *mut DKThumbnailer,
    target_sec: f64,
    max_width: i32,
    max_pts_delta_sec: f64,
) -> CGImageRef {
    if thumb.is_null() {
        return ptr::null_mut();
    }
    let th = &mut *thumb;
    if th.shim.is_null() {
        return ptr::null_mut();
    }
    let miss_ptr = if !th.store_io.is_null() {
        let io = &mut *th.store_io;
        io.had_miss = false;
        &io.had_miss as *const bool
    } else {
        ptr::null()
    };
    dk_shim_thumbnailer_extract(th.shim, target_sec, max_width, max_pts_delta_sec, miss_ptr)
}

#[no_mangle]
pub unsafe extern "C" fn dk_thumbnailer_destroy(thumb: *mut DKThumbnailer) {
    if thumb.is_null() {
        return;
    }
    let th = Box::from_raw(thumb);
    if !th.shim.is_null() {
        dk_shim_thumbnailer_close(th.shim);
    }
    if !th.store_io.is_null() {
        drop(Box::from_raw(th.store_io));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn store_read_ctx_reads_cached_and_marks_miss_on_hole() {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("donby_thumb_ctx_test_{}", nonce));
        let chunk_size = 65_536usize;
        let total_size = (chunk_size * 3) as i64;
        let store = DKChunkStore::open(&dir, total_size, chunk_size, false, false, &[]);

        let chunk0 = vec![0xABu8; chunk_size];
        store.write_slice(0, &chunk0, true);

        let mut ctx = StoreReadCtx::new(Arc::clone(&store));
        assert_eq!(store.active_readers(), 1);
        assert_eq!(ctx.seek_to(0, AVSEEK_SIZE_NORM), total_size);

        let mut buf = [0u8; 16];
        let n = ctx.read_into(&mut buf);
        assert_eq!(n, 16);
        assert!(buf.iter().all(|&b| b == 0xAB));
        assert!(!ctx.had_miss);

        // Seek into uncached chunk 1 -> must fail immediately and set had_miss
        assert_eq!(ctx.seek_to(chunk_size as i64, SEEK_SET_C), chunk_size as i64);
        let n2 = ctx.read_into(&mut buf);
        assert_eq!(n2, -1);
        assert!(ctx.had_miss);

        drop(ctx);
        assert_eq!(store.active_readers(), 0);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
