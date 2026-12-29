use super::pgs::apply_pgs_pixel_overrides;
use super::PgsBitmapRect;

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub(super) enum PgsSuperResolutionMode {
    Off,
    Standard,
    Enhanced,
}

impl PgsSuperResolutionMode {
    pub(super) fn from_raw(raw: i32) -> Self {
        match raw {
            1 => Self::Standard,
            2 => Self::Enhanced,
            _ => Self::Off,
        }
    }

    fn params(self) -> UpscaleParams {
        match self {
            Self::Off => UpscaleParams {
                aniso_stretch: 0.0, aniso_squeeze: 0.0, alpha_steep: 0.0, luma_steep: 0.0,
                usm_gain: 0.0, base_scale_floor: 0.0, scale_ramp_denom: 1.0, allow_cascade_2x: false,
            },
            Self::Standard => UpscaleParams {
                aniso_stretch: 0.65, aniso_squeeze: 0.30, alpha_steep: 0.45, luma_steep: 0.45,
                usm_gain: 0.38, base_scale_floor: 0.0, scale_ramp_denom: 1.0, allow_cascade_2x: false,
            },
            Self::Enhanced => UpscaleParams {
                aniso_stretch: 0.85, aniso_squeeze: 0.45, alpha_steep: 0.92, luma_steep: 0.95,
                usm_gain: 0.72, base_scale_floor: 0.28, scale_ramp_denom: 0.85, allow_cascade_2x: true,
            },
        }
    }
}

#[derive(Copy, Clone)]
struct EdgeSample {
    nx: f32,
    ny: f32,
    aniso: f32,
}

struct UpscaleParams {
    aniso_stretch: f32,
    aniso_squeeze: f32,
    alpha_steep: f32,
    luma_steep: f32,
    usm_gain: f32,
    base_scale_floor: f32,
    scale_ramp_denom: f32,
    allow_cascade_2x: bool,
}

/// Tight bounding box of non-transparent pixels in source rect coordinates: (x0, y0, x1, y1) exclusive.
fn find_nonzero_alpha_bounds(rgba: &[u8], w: i32, h: i32) -> Option<(i32, i32, i32, i32)> {
    let (uw, uh) = (w as usize, h as usize);
    if uw == 0 || uh == 0 || rgba.len() < uw * uh * 4 {
        return None;
    }
    let (mut min_x, mut min_y, mut max_x, mut max_y) = (w, h, -1, -1);
    for y in 0..uh {
        let row = &rgba[y * uw * 4..(y + 1) * uw * 4];
        for x in 0..uw {
            if row[x * 4 + 3] != 0 {
                let (ix, iy) = (x as i32, y as i32);
                min_x = min_x.min(ix);
                max_x = max_x.max(ix);
                min_y = min_y.min(iy);
                max_y = max_y.max(iy);
            }
        }
    }
    if max_x < min_x || max_y < min_y { None } else { Some((min_x, min_y, max_x + 1, max_y + 1)) }
}

fn crop_rgba_padded(
    rgba: &[u8], src_w: i32, src_h: i32, x0: i32, y0: i32, x1: i32, y1: i32,
) -> (Vec<u8>, i32, i32) {
    let (cw, ch) = ((x1 - x0).max(0), (y1 - y0).max(0));
    let mut out = vec![0u8; (cw as usize) * (ch as usize) * 4];
    let (src_stride, dst_stride) = ((src_w as usize) * 4, (cw as usize) * 4);
    for row in 0..(ch as usize) {
        let sy = (y0 as usize) + row;
        if sy >= (src_h as usize) {
            break;
        }
        let s_off = sy * src_stride + (x0 as usize) * 4;
        let d_off = row * dst_stride;
        out[d_off..d_off + dst_stride].copy_from_slice(&rgba[s_off..s_off + dst_stride]);
    }
    (out, cw, ch)
}

#[inline]
fn sample_rgba_zero_border(buf: &[u8], w: i32, h: i32, x: i32, y: i32) -> [f32; 4] {
    if x < 0 || y < 0 || x >= w || y >= h {
        return [0.0; 4];
    }
    let i = ((y as usize) * (w as usize) + (x as usize)) * 4;
    [buf[i] as f32, buf[i + 1] as f32, buf[i + 2] as f32, buf[i + 3] as f32]
}

/// Computes joint Premultiplied-Luma + Alpha structure tensor smoothed by a 3x3 Gaussian
/// so directional interpolation follows both glyph-outline and outline-background edges
/// while naturally falling back to isotropic filtering at sharp corners (`coherence -> 0`).
fn compute_edge_field(buf: &[u8], w: i32, h: i32) -> Vec<EdgeSample> {
    let (uw, uh) = (w as usize, h as usize);
    let n = uw * uh;
    if n == 0 {
        return Vec::new();
    }

    let mut luma = vec![0.0f32; n];
    let mut alpha = vec![0.0f32; n];
    for i in 0..n {
        let p = &buf[i * 4..i * 4 + 4];
        luma[i] = (0.299 * (p[0] as f32) + 0.587 * (p[1] as f32) + 0.114 * (p[2] as f32)) / 255.0;
        alpha[i] = (p[3] as f32) / 255.0;
    }

    let (mut jxx, mut jyy, mut jxy) = (vec![0.0f32; n], vec![0.0f32; n], vec![0.0f32; n]);
    let at = |arr: &[f32], x: i32, y: i32| -> f32 {
        if x < 0 || y < 0 || x >= w || y >= h { 0.0 } else { arr[(y as usize) * uw + (x as usize)] }
    };

    for y in 0..h {
        for x in 0..w {
            let idx = (y as usize) * uw + (x as usize);
            let a_tl = at(&alpha, x - 1, y - 1);
            let a_tc = at(&alpha, x, y - 1);
            let a_tr = at(&alpha, x + 1, y - 1);
            let a_ml = at(&alpha, x - 1, y);
            let a_mr = at(&alpha, x + 1, y);
            let a_bl = at(&alpha, x - 1, y + 1);
            let a_bc = at(&alpha, x, y + 1);
            let a_br = at(&alpha, x + 1, y + 1);
            if alpha[idx] == 0.0
                && (a_tl + a_tc + a_tr + a_ml + a_mr + a_bl + a_bc + a_br) == 0.0
            {
                continue;
            }

            let l_tl = at(&luma, x - 1, y - 1);
            let l_tc = at(&luma, x, y - 1);
            let l_tr = at(&luma, x + 1, y - 1);
            let l_ml = at(&luma, x - 1, y);
            let l_mr = at(&luma, x + 1, y);
            let l_bl = at(&luma, x - 1, y + 1);
            let l_bc = at(&luma, x, y + 1);
            let l_br = at(&luma, x + 1, y + 1);

            // 3x3 rotation-symmetric Scharr gradients
            let gx_l = (3.0 * (l_tr - l_tl) + 10.0 * (l_mr - l_ml) + 3.0 * (l_br - l_bl)) * (1.0 / 32.0);
            let gy_l = (3.0 * (l_bl - l_tl) + 10.0 * (l_bc - l_tc) + 3.0 * (l_br - l_tr)) * (1.0 / 32.0);
            let gx_a = (3.0 * (a_tr - a_tl) + 10.0 * (a_mr - a_ml) + 3.0 * (a_br - a_bl)) * (1.0 / 32.0);
            let gy_a = (3.0 * (a_bl - a_tl) + 10.0 * (a_bc - a_tc) + 3.0 * (a_br - a_tr)) * (1.0 / 32.0);

            jxx[idx] = gx_l * gx_l + gx_a * gx_a;
            jyy[idx] = gy_l * gy_l + gy_a * gy_a;
            jxy[idx] = gx_l * gy_l + gx_a * gy_a;
        }
    }

    let mut field = vec![EdgeSample { nx: 1.0, ny: 0.0, aniso: 0.0 }; n];
    for y in 0..h {
        for x in 0..w {
            let (mut sxx, mut syy, mut sxy) = (0.0f32, 0.0f32, 0.0f32);
            for ky in -1..=1 {
                let yy = y + ky;
                if yy < 0 || yy >= h { continue; }
                let wy = if ky == 0 { 2.0 } else { 1.0 };
                let row_base = (yy as usize) * uw;
                for kx in -1..=1 {
                    let xx = x + kx;
                    if xx < 0 || xx >= w { continue; }
                    let wt = wy * if kx == 0 { 2.0 } else { 1.0 };
                    let ii = row_base + (xx as usize);
                    sxx += wt * jxx[ii];
                    syy += wt * jyy[ii];
                    sxy += wt * jxy[ii];
                }
            }
            sxx *= 1.0 / 16.0;
            syy *= 1.0 / 16.0;
            sxy *= 1.0 / 16.0;

            let trace = sxx + syy;
            if trace <= 1e-6 { continue; }
            let diff = sxx - syy;
            let disc = (diff * diff + 4.0 * sxy * sxy).sqrt();
            let lambda1 = 0.5 * (trace + disc);
            let lambda2 = (0.5 * (trace - disc)).max(0.0);
            let coherence = (lambda1 - lambda2) / (lambda1 + lambda2 + 1e-6);
            let energy = (lambda1.sqrt() / 0.16).clamp(0.0, 1.0);
            let aniso = (coherence * coherence * energy).clamp(0.0, 1.0);

            let (vx, vy) = if diff >= 0.0 { (diff + disc, 2.0 * sxy) } else { (2.0 * sxy, disc - diff) };
            let norm = (vx * vx + vy * vy).sqrt();
            let (nx, ny) = if norm > 1e-6 { (vx / norm, vy / norm) } else { (1.0, 0.0) };
            field[(y as usize) * uw + (x as usize)] = EdgeSample { nx, ny, aniso };
        }
    }
    field
}

/// Trigonometric-free Lanczos-2 style EWA kernel (AMD FSR EASU polynomial) on squared distance `r2 in [0, 4]`.
#[inline]
fn easu_lanczos2_weight(r2: f32) -> f32 {
    if r2 >= 4.0 { return 0.0; }
    let t1 = 0.4 * r2 - 1.0;
    let a = 1.5625 * t1 * t1 - 0.5625;
    let b = 0.25 * r2 - 1.0;
    a * b * b
}

#[inline]
fn sample_edge_zero(field: &[EdgeSample], w: i32, h: i32, x: i32, y: i32) -> EdgeSample {
    if x < 0 || y < 0 || x >= w || y >= h {
        EdgeSample { nx: 1.0, ny: 0.0, aniso: 0.0 }
    } else {
        field[(y as usize) * (w as usize) + (x as usize)]
    }
}

/// Interpolates local edge orientation over the 2x2 neighborhood with sign alignment
/// so antipodal eigenvectors `(nx, ny)` and `(-nx, -ny)` never cancel out.
#[inline]
fn interpolate_edge(field: &[EdgeSample], w: i32, h: i32, ix: i32, iy: i32, wx: f32, wy: f32) -> EdgeSample {
    let e00 = sample_edge_zero(field, w, h, ix, iy);
    let e10 = sample_edge_zero(field, w, h, ix + 1, iy);
    let e01 = sample_edge_zero(field, w, h, ix, iy + 1);
    let e11 = sample_edge_zero(field, w, h, ix + 1, iy + 1);
    let (w00, w10, w01, w11) = ((1.0 - wx) * (1.0 - wy), wx * (1.0 - wy), (1.0 - wx) * wy, wx * wy);
    let aniso = e00.aniso * w00 + e10.aniso * w10 + e01.aniso * w01 + e11.aniso * w11;
    if aniso <= 0.02 {
        return EdgeSample { nx: 1.0, ny: 0.0, aniso: 0.0 };
    }

    let mut ref_e = e00;
    if e10.aniso > ref_e.aniso { ref_e = e10; }
    if e01.aniso > ref_e.aniso { ref_e = e01; }
    if e11.aniso > ref_e.aniso { ref_e = e11; }

    let (mut nx, mut ny) = (0.0f32, 0.0f32);
    for (e, wt) in [(e00, w00), (e10, w10), (e01, w01), (e11, w11)] {
        let strength = wt * e.aniso;
        if strength <= 0.0 { continue; }
        let sign = if e.nx * ref_e.nx + e.ny * ref_e.ny < 0.0 { -1.0 } else { 1.0 };
        nx += sign * strength * e.nx;
        ny += sign * strength * e.ny;
    }
    let norm = (nx * nx + ny * ny).sqrt();
    if norm > 1e-6 {
        EdgeSample { nx: nx / norm, ny: ny / norm, aniso }
    } else {
        EdgeSample { nx: ref_e.nx, ny: ref_e.ny, aniso }
    }
}

/// Samples one premultiplied RGBA8 pixel using directional anisotropic EWA-Lanczos2
/// with strict 2x2 anti-ringing clamping and `rgb <= a` premultiplied invariant.
#[inline]
#[allow(clippy::too_many_arguments)]
fn sample_directional_rgba(
    src: &[u8], field: &[EdgeSample], src_w: i32, src_h: i32,
    fx: f32, fy: f32, aniso_scale_gate: f32, aniso_stretch: f32, aniso_squeeze: f32,
) -> [u8; 4] {
    let (ix, iy) = (fx.floor() as i32, fy.floor() as i32);
    let p00 = sample_rgba_zero_border(src, src_w, src_h, ix, iy);
    let p10 = sample_rgba_zero_border(src, src_w, src_h, ix + 1, iy);
    let p01 = sample_rgba_zero_border(src, src_w, src_h, ix, iy + 1);
    let p11 = sample_rgba_zero_border(src, src_w, src_h, ix + 1, iy + 1);

    // Exact empty-region fast skip: 2x2 anti-ringing clamp guarantees alpha == 0 here.
    let max_a = p00[3].max(p10[3]).max(p01[3]).max(p11[3]);
    if max_a == 0.0 {
        return [0, 0, 0, 0];
    }

    let min_r = p00[0].min(p10[0]).min(p01[0]).min(p11[0]);
    let max_r = p00[0].max(p10[0]).max(p01[0]).max(p11[0]);
    let min_g = p00[1].min(p10[1]).min(p01[1]).min(p11[1]);
    let max_g = p00[1].max(p10[1]).max(p01[1]).max(p11[1]);
    let min_b = p00[2].min(p10[2]).min(p01[2]).min(p11[2]);
    let max_b = p00[2].max(p10[2]).max(p01[2]).max(p11[2]);
    let min_a = p00[3].min(p10[3]).min(p01[3]).min(p11[3]);

    // Straight-color bounds over opaque/semi-opaque 2x2 neighbors prevent negative lobes
    // on dark outlines (`a=255, rgb~0`) from artificially inflating `rgb / a` on outer edges.
    let (mut min_sr, mut max_sr) = (1.0f32, 0.0f32);
    let (mut min_sg, mut max_sg) = (1.0f32, 0.0f32);
    let (mut min_sb, mut max_sb) = (1.0f32, 0.0f32);
    for p in [p00, p10, p01, p11] {
        if p[3] > 0.0 {
            let inv = 1.0 / p[3];
            let (sr, sg, sb) = ((p[0] * inv).min(1.0), (p[1] * inv).min(1.0), (p[2] * inv).min(1.0));
            min_sr = min_sr.min(sr); max_sr = max_sr.max(sr);
            min_sg = min_sg.min(sg); max_sg = max_sg.max(sg);
            min_sb = min_sb.min(sb); max_sb = max_sb.max(sb);
        }
    }

    if min_r == max_r && min_g == max_g && min_b == max_b && min_a == max_a {
        let a = max_a.round().clamp(0.0, 255.0) as u8;
        return [
            (max_r.round().clamp(0.0, 255.0) as u8).min(a),
            (max_g.round().clamp(0.0, 255.0) as u8).min(a),
            (max_b.round().clamp(0.0, 255.0) as u8).min(a),
            a,
        ];
    }

    let wx = (fx - (ix as f32)).clamp(0.0, 1.0);
    let wy = (fy - (iy as f32)).clamp(0.0, 1.0);
    let edge = if aniso_scale_gate > 0.01 {
        let mut e = interpolate_edge(field, src_w, src_h, ix, iy, wx, wy);
        e.aniso *= aniso_scale_gate;
        e
    } else {
        EdgeSample { nx: 1.0, ny: 0.0, aniso: 0.0 }
    };

    let inv_stretch = 1.0 / (1.0 + aniso_stretch * edge.aniso);
    let squeeze = 1.0 + aniso_squeeze * edge.aniso;
    let (nx, ny, tx, ty) = (edge.nx, edge.ny, -edge.ny, edge.nx);

    let (mut acc_r, mut acc_g, mut acc_b, mut acc_a, mut w_sum) = (0.0f32, 0.0f32, 0.0f32, 0.0f32, 0.0f32);
    for ky in -1..=2 {
        let sy = iy + ky;
        let dy = (sy as f32) - fy;
        for kx in -1..=2 {
            let sx = ix + kx;
            let dx = (sx as f32) - fx;
            let r2 = if edge.aniso > 0.01 {
                let u = (dx * tx + dy * ty) * inv_stretch;
                let v = (dx * nx + dy * ny) * squeeze;
                u * u + v * v
            } else {
                dx * dx + dy * dy
            };
            if r2 >= 4.0 { continue; }
            let wt = easu_lanczos2_weight(r2);
            if wt == 0.0 { continue; }
            let p = sample_rgba_zero_border(src, src_w, src_h, sx, sy);
            acc_r += wt * p[0];
            acc_g += wt * p[1];
            acc_b += wt * p[2];
            acc_a += wt * p[3];
            w_sum += wt;
        }
    }

    let (mut fr, mut fg, mut fb, mut fa) = if w_sum > 1e-4 {
        let inv = 1.0 / w_sum;
        (acc_r * inv, acc_g * inv, acc_b * inv, acc_a * inv)
    } else {
        let (w00, w10, w01, w11) = ((1.0 - wx) * (1.0 - wy), wx * (1.0 - wy), (1.0 - wx) * wy, wx * wy);
        (
            p00[0] * w00 + p10[0] * w10 + p01[0] * w01 + p11[0] * w11,
            p00[1] * w00 + p10[1] * w10 + p01[1] * w01 + p11[1] * w11,
            p00[2] * w00 + p10[2] * w10 + p01[2] * w01 + p11[2] * w11,
            p00[3] * w00 + p10[3] * w10 + p01[3] * w01 + p11[3] * w11,
        )
    };

    fa = fa.clamp(min_a, max_a).clamp(0.0, 255.0);
    if fa <= 1e-4 {
        return [0, 0, 0, 0];
    }
    let inv_fa = 1.0 / fa;
    let sr = (fr * inv_fa).clamp(min_sr, max_sr);
    let sg = (fg * inv_fa).clamp(min_sg, max_sg);
    let sb = (fb * inv_fa).clamp(min_sb, max_sb);
    fr = (sr * fa).clamp(min_r, max_r).clamp(0.0, fa);
    fg = (sg * fa).clamp(min_g, max_g).clamp(0.0, fa);
    fb = (sb * fa).clamp(min_b, max_b).clamp(0.0, fa);

    let ua = fa.round() as u8;
    [(fr.round() as u8).min(ua), (fg.round() as u8).min(ua), (fb.round() as u8).min(ua), ua]
}

/// Exact 2x half-pixel-centered directional upscale for cascade stage on very large scale factors.
fn upscale_2x_directional(src: &[u8], src_w: i32, src_h: i32, params: &UpscaleParams) -> (Vec<u8>, i32, i32) {
    let field = compute_edge_field(src, src_w, src_h);
    let (dst_w, dst_h) = (src_w * 2, src_h * 2);
    let mut out = vec![0u8; (dst_w as usize) * (dst_h as usize) * 4];
    for y in 0..dst_h {
        let fy = ((y as f32) + 0.5) * 0.5 - 0.5;
        let row_off = (y as usize) * (dst_w as usize) * 4;
        for x in 0..dst_w {
            let fx = ((x as f32) + 0.5) * 0.5 - 0.5;
            let px = sample_directional_rgba(
                src, &field, src_w, src_h, fx, fy, 1.0, params.aniso_stretch, params.aniso_squeeze,
            );
            let di = row_off + (x as usize) * 4;
            out[di..di + 4].copy_from_slice(&px);
        }
    }
    (out, dst_w, dst_h)
}

/// Symmetric midpoint-preserving S-curve (`f(0)=0, f(0.5)=0.5, f(1)=1`) for zero stroke-width drift.
#[inline]
fn steepen_s_curve(t: f32, power: f32) -> f32 {
    let x = t.clamp(0.0, 1.0);
    if power <= 1.001 { return x; }
    if x < 0.5 { 0.5 * (2.0 * x).powf(power) } else { 1.0 - 0.5 * (2.0 * (1.0 - x)).powf(power) }
}

#[inline]
fn straight_rgb_and_luma(px: [u8; 4]) -> ([f32; 3], f32) {
    if px[3] == 0 { return ([0.0; 3], 0.0); }
    let inv_a = 1.0 / (px[3] as f32);
    let r = ((px[0] as f32) * inv_a).clamp(0.0, 1.0);
    let g = ((px[1] as f32) * inv_a).clamp(0.0, 1.0);
    let b = ((px[2] as f32) * inv_a).clamp(0.0, 1.0);
    ([r, g, b], 0.2126 * r + 0.7152 * g + 0.0722 * b)
}

/// Stage 2 edge refinement + zero-ringing clamped RCAS + pixel overrides + premultiplied alpha-over blit.
#[allow(clippy::too_many_arguments)]
fn refine_and_blit_rect(
    upscaled: &[u8], out_w: i32, out_h: i32, layer_base_x: i32, layer_base_y: i32,
    dst_w: i32, dst_h: i32, scale_gain: f32, params: &UpscaleParams,
    is_secondary: bool, enhance_yellow: bool, border_width: f32,
    layer_buf: &mut [u8], new_y0: &mut i32, new_y1: &mut i32,
) {
    let uw = out_w as usize;
    let load_px = |x: i32, y: i32| -> [u8; 4] {
        if x < 0 || y < 0 || x >= out_w || y >= out_h {
            [0, 0, 0, 0]
        } else {
            let i = ((y as usize) * uw + (x as usize)) * 4;
            [upscaled[i], upscaled[i + 1], upscaled[i + 2], upscaled[i + 3]]
        }
    };

    let do_refine = scale_gain > 0.01;
    let alpha_str = params.alpha_steep * scale_gain;
    let luma_steep_str = params.luma_steep * scale_gain;
    let usm_str = params.usm_gain * scale_gain;

    for y in 0..out_h {
        let dy = layer_base_y + y;
        if dy < 0 || dy >= dst_h { continue; }
        for x in 0..out_w {
            let dx = layer_base_x + x;
            if dx < 0 || dx >= dst_w { continue; }
            let c = load_px(x, y);
            if c[3] == 0 { continue; }

            let (mut sr, mut sg, mut sb, mut sa) = if !do_refine {
                (c[0], c[1], c[2], c[3])
            } else {
                let (n, s, w, e) = (load_px(x, y - 1), load_px(x, y + 1), load_px(x - 1, y), load_px(x + 1, y));

                // 1) Alpha contour steepening (preserves soft drop-shadows & fade-ins via high-alpha gate).
                let a_c = (c[3] as f32) * (1.0 / 255.0);
                let a_n = (n[3] as f32) * (1.0 / 255.0);
                let a_s = (s[3] as f32) * (1.0 / 255.0);
                let a_w = (w[3] as f32) * (1.0 / 255.0);
                let a_e = (e[3] as f32) * (1.0 / 255.0);
                let a_min = a_c.min(a_n).min(a_s).min(a_w).min(a_e);
                let a_max = a_c.max(a_n).max(a_s).max(a_w).max(a_e);
                let a_span = a_max - a_min;

                let mut a_new = a_c;
                if c[3] < 255 && a_span > 0.28 && a_max > 0.65 && alpha_str > 0.01 {
                    let gate_a = ((a_span - 0.28) / 0.40).clamp(0.0, 1.0)
                        * ((a_max - 0.65) / 0.25).clamp(0.0, 1.0);
                    a_new = steepen_s_curve(a_c, 1.0 + alpha_str * gate_a).clamp(a_min, a_max);
                }

                // 2) Straight-luminance interior edge reconstruction (zero-ringing `[y_min, y_max]` clamped).
                let ([mut r_s, mut g_s, mut b_s], y_c) = straight_rgb_and_luma(c);
                if c[3] >= 32 {
                    let (mut y_min, mut y_max, mut y_sum, mut y_cnt) = (y_c, y_c, 0.0f32, 0.0f32);
                    for nbr in [n, s, w, e] {
                        if nbr[3] >= 96 {
                            let (_, yn) = straight_rgb_and_luma(nbr);
                            y_min = y_min.min(yn);
                            y_max = y_max.max(yn);
                            y_sum += yn;
                            y_cnt += 1.0;
                        }
                    }
                    let y_span = y_max - y_min;
                    if y_cnt >= 1.0 && y_span > 0.08 {
                        let u = ((y_c - y_min) / y_span).clamp(0.0, 1.0);
                        let y_steep = y_min + steepen_s_curve(u, 1.0 + luma_steep_str) * y_span;
                        let y_usm = (y_c + usm_str * (y_c - y_sum / y_cnt)).clamp(y_min, y_max);
                        let y_new = (0.55 * y_steep + 0.45 * y_usm).clamp(y_min, y_max);
                        let delta_y = y_new - y_c;

                        if y_c > 0.04 {
                            let ratio = (y_new / y_c).clamp(0.0, 2.5);
                            if r_s.max(g_s).max(b_s) * ratio <= 1.0 {
                                r_s = (r_s * ratio).clamp(0.0, 1.0);
                                g_s = (g_s * ratio).clamp(0.0, 1.0);
                                b_s = (b_s * ratio).clamp(0.0, 1.0);
                            } else {
                                r_s = (r_s + delta_y).clamp(0.0, 1.0);
                                g_s = (g_s + delta_y).clamp(0.0, 1.0);
                                b_s = (b_s + delta_y).clamp(0.0, 1.0);
                            }
                        } else {
                            r_s = (r_s + delta_y).clamp(0.0, 1.0);
                            g_s = (g_s + delta_y).clamp(0.0, 1.0);
                            b_s = (b_s + delta_y).clamp(0.0, 1.0);
                        }
                    }
                }

                let ua = (a_new * 255.0).round().clamp(0.0, 255.0) as u8;
                let af = (ua as f32) * (1.0 / 255.0);
                (
                    ((r_s * af * 255.0).round().clamp(0.0, 255.0) as u8).min(ua),
                    ((g_s * af * 255.0).round().clamp(0.0, 255.0) as u8).min(ua),
                    ((b_s * af * 255.0).round().clamp(0.0, 255.0) as u8).min(ua),
                    ua,
                )
            };

            if sa == 0 { continue; }
            apply_pgs_pixel_overrides(&mut sr, &mut sg, &mut sb, &mut sa, is_secondary, enhance_yellow, border_width);
            *new_y0 = (*new_y0).min(dy);
            *new_y1 = (*new_y1).max(dy + 1);

            let dp = &mut layer_buf[((dy * dst_w + dx) as usize) * 4..][..4];
            let inv_a = 255 - (sa as u32);
            dp[0] = ((sr as u32) + (dp[0] as u32 * inv_a + 127) / 255).min(255) as u8;
            dp[1] = ((sg as u32) + (dp[1] as u32 * inv_a + 127) / 255).min(255) as u8;
            dp[2] = ((sb as u32) + (dp[2] as u32 * inv_a + 127) / 255).min(255) as u8;
            dp[3] = ((sa as u32) + (dp[3] as u32 * inv_a + 127) / 255).min(255) as u8;
        }
    }
}

/// Renders one `PgsBitmapRect` with edge-directed super-resolution into `layer_buf`.
#[allow(clippy::too_many_arguments)]
pub(super) fn upscale_pgs_rect_to_layer(
    mode: PgsSuperResolutionMode, rect: &PgsBitmapRect, total_scale: f32,
    sw: i32, sh: i32, base_x: i32, base_y: i32, dst_w: i32, dst_h: i32,
    is_secondary: bool, enhance_yellow: bool, border_width: f32,
    layer_buf: &mut [u8], new_y0: &mut i32, new_y1: &mut i32,
) {
    if rect.w <= 0 || rect.h <= 0 || sw <= 0 || sh <= 0 || total_scale <= 0.0 { return; }
    let Some((ax0, ay0, ax1, ay1)) = find_nonzero_alpha_bounds(&rect.rgba, rect.w, rect.h) else { return };

    // Tight crop with 2px source halo so full-1080p sparse PGS frames stay fast & low-memory.
    let (cx0, cy0, cx1, cy1) = ((ax0 - 2).max(0), (ay0 - 2).max(0), (ax1 + 2).min(rect.w), (ay1 + 2).min(rect.h));
    let (cropped, cw, ch) = crop_rgba_padded(&rect.rgba, rect.w, rect.h, cx0, cy0, cx1, cy1);
    if cw <= 0 || ch <= 0 { return; }

    let (vis_x0, vis_x1) = ((-base_x).clamp(0, sw), (dst_w - base_x).clamp(0, sw));
    let (vis_y0, vis_y1) = ((-base_y).clamp(0, sh), (dst_h - base_y).clamp(0, sh));
    let dst_x0 = ((((ax0 as f32) - 1.5) * total_scale - 0.5).floor() as i32).clamp(vis_x0, vis_x1);
    let dst_x1 = ((((ax1 as f32) + 1.5) * total_scale + 0.5).ceil() as i32).clamp(vis_x0, vis_x1);
    let dst_y0 = ((((ay0 as f32) - 1.5) * total_scale - 0.5).floor() as i32).clamp(vis_y0, vis_y1);
    let dst_y1 = ((((ay1 as f32) + 1.5) * total_scale + 0.5).ceil() as i32).clamp(vis_y0, vis_y1);
    let (out_w, out_h) = (dst_x1 - dst_x0, dst_y1 - dst_y0);
    if out_w <= 0 || out_h <= 0 { return; }

    let params = mode.params();
    let aniso_scale_gate = if total_scale > 1.02 {
        ((total_scale - 1.0) / 0.35).clamp(0.25, 1.0)
    } else if mode == PgsSuperResolutionMode::Enhanced && total_scale >= 0.95 {
        0.25
    } else {
        0.0
    };

    let use_cascade = params.allow_cascade_2x && total_scale > 2.25 && (cw as usize) * (ch as usize) <= 1_200_000;
    let (sample_src, sample_w, sample_h, cascaded) = if use_cascade {
        let (up2, w2, h2) = upscale_2x_directional(&cropped, cw, ch, &params);
        (up2, w2, h2, true)
    } else {
        (cropped, cw, ch, false)
    };

    let field = compute_edge_field(&sample_src, sample_w, sample_h);
    let mut upscaled = vec![0u8; (out_w as usize) * (out_h as usize) * 4];
    for oy in 0..out_h {
        let fy_crop = (((dst_y0 + oy) as f32) + 0.5) / total_scale - 0.5 - (cy0 as f32);
        let fy = if cascaded { fy_crop * 2.0 + 0.5 } else { fy_crop };
        let row_off = (oy as usize) * (out_w as usize) * 4;
        for ox in 0..out_w {
            let fx_crop = (((dst_x0 + ox) as f32) + 0.5) / total_scale - 0.5 - (cx0 as f32);
            let fx = if cascaded { fx_crop * 2.0 + 0.5 } else { fx_crop };
            let px = sample_directional_rgba(
                &sample_src, &field, sample_w, sample_h, fx, fy,
                aniso_scale_gate, params.aniso_stretch, params.aniso_squeeze,
            );
            let di = row_off + (ox as usize) * 4;
            upscaled[di..di + 4].copy_from_slice(&px);
        }
    }

    let scale_ramp = ((total_scale - 1.0) / params.scale_ramp_denom).clamp(0.0, 1.0);
    let scale_gain = if total_scale >= 0.95 {
        (params.base_scale_floor + (1.0 - params.base_scale_floor) * scale_ramp).clamp(0.0, 1.0)
    } else {
        0.0
    };

    refine_and_blit_rect(
        &upscaled, out_w, out_h, base_x + dst_x0, base_y + dst_y0, dst_w, dst_h,
        scale_gain, &params, is_secondary, enhance_yellow, border_width, layer_buf, new_y0, new_y1,
    );
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::abi::DKSubtitleStyleConfig;
    use crate::subtitle::pgs::render_pgs_cue_to_layer;
    use crate::subtitle::PgsCue;

    fn make_outlined_vertical_edge_rect(w: i32, h: i32) -> PgsBitmapRect {
        let mut rgba = vec![0u8; (w as usize) * (h as usize) * 4];
        for y in 4..(h - 4) {
            for x in 4..(w - 4) {
                let i = ((y * w + x) as usize) * 4;
                if x >= w / 2 - 2 && x < w / 2 {
                    rgba[i..i + 4].copy_from_slice(&[12, 12, 12, 255]);
                } else if x >= w / 2 {
                    rgba[i..i + 4].copy_from_slice(&[240, 240, 240, 255]);
                }
            }
        }
        PgsBitmapRect { x: 20, y: 20, w, h, rgba }
    }

    fn make_diagonal_stroke_rect(w: i32, h: i32) -> PgsBitmapRect {
        let mut rgba = vec![0u8; (w as usize) * (h as usize) * 4];
        for y in 0..h {
            for x in 0..w {
                let d = ((x - y) as f32).abs() * std::f32::consts::FRAC_1_SQRT_2;
                let i = ((y * w + x) as usize) * 4;
                if d <= 1.2 {
                    rgba[i..i + 4].copy_from_slice(&[245, 245, 245, 255]);
                } else if d <= 2.4 {
                    rgba[i..i + 4].copy_from_slice(&[16, 16, 16, 255]);
                } else if d <= 3.1 {
                    let a = ((3.1 - d) / 0.7 * 255.0).round().clamp(0.0, 255.0) as u8;
                    let c = ((16.0 * (a as f32) / 255.0).round() as u8).min(a);
                    rgba[i..i + 4].copy_from_slice(&[c, c, c, a]);
                }
            }
        }
        PgsBitmapRect { x: 10, y: 10, w, h, rgba }
    }

    fn render_cue(rect: PgsBitmapRect, canvas_w: i32, canvas_h: i32, dst_w: i32, dst_h: i32, mode: i32) -> Vec<u8> {
        let mut style = DKSubtitleStyleConfig::default();
        style.pgs_super_resolution = mode;
        style.enhance_secondary_yellow = false;
        style.border_width = 2.0;
        let cue = PgsCue { id: 1, start_sec: 0.0, end_sec: 5.0, canvas_w, canvas_h, rects: vec![rect] };
        let mut buf = Vec::new();
        let layer = render_pgs_cue_to_layer(&style, 0, 0, &cue, false, dst_w, dst_h, &mut buf);
        assert!(layer.active);
        buf
    }

    #[test]
    fn pgs_sr_sharpens_edge_without_ringing_or_premultiplied_overflow() {
        let rect = make_outlined_vertical_edge_rect(64, 32);
        let off = render_cue(rect.clone(), 128, 64, 384, 192, 0);
        let std = render_cue(rect.clone(), 128, 64, 384, 192, 1);
        let enh = render_cue(rect, 128, 64, 384, 192, 2);

        for buf in [&std, &enh] {
            for px in buf.chunks_exact(4) {
                assert!(px[0] <= px[3] && px[1] <= px[3] && px[2] <= px[3]);
                assert!(px[0] <= 240 && px[1] <= 240 && px[2] <= 240, "ringing overshoot: {:?}", px);
            }
        }

        let max_grad = |buf: &[u8]| -> i32 {
            let mut best = 0i32;
            for y in 0..192usize {
                for x in 1..384usize {
                    let i0 = (y * 384 + x - 1) * 4;
                    let i1 = (y * 384 + x) * 4;
                    if buf[i0 + 3] == 255 && buf[i1 + 3] == 255 {
                        best = best.max((buf[i1] as i32 - buf[i0] as i32).abs());
                    }
                }
            }
            best
        };
        let (g_off, g_std, g_enh) = (max_grad(&off), max_grad(&std), max_grad(&enh));
        assert!(g_std > g_off, "standard SR should steepen edge: std={} vs off={}", g_std, g_off);
        assert!(g_enh >= g_std, "enhanced SR should be at least as sharp: enh={} vs std={}", g_enh, g_std);
    }

    #[test]
    fn pgs_sr_unoutlined_white_glyph_has_zero_dark_halo() {
        let mut rgba = vec![0u8; 24 * 24 * 4];
        for y in 6..18 {
            for x in 6..18 {
                let i = (y * 24 + x) * 4;
                rgba[i..i + 4].copy_from_slice(&[255, 255, 255, 255]);
            }
        }
        let rect = PgsBitmapRect { x: 0, y: 0, w: 24, h: 24, rgba };
        for mode in [1, 2] {
            let out = render_cue(rect.clone(), 48, 48, 144, 144, mode);
            for px in out.chunks_exact(4) {
                if px[3] > 0 {
                    assert!((px[0] as i32 - px[3] as i32).abs() <= 1);
                    assert!((px[1] as i32 - px[3] as i32).abs() <= 1);
                    assert!((px[2] as i32 - px[3] as i32).abs() <= 1);
                }
            }
        }
    }

    #[test]
    fn pgs_sr_diagonal_stroke_conserves_area_and_handles_degenerate_rects() {
        let diag = make_diagonal_stroke_rect(36, 36);
        let std = render_cue(diag.clone(), 120, 120, 360, 360, 1);
        let enh = render_cue(diag, 120, 120, 360, 360, 2);
        let non_empty_std = std.chunks_exact(4).filter(|p| p[3] > 0).count();
        let non_empty_enh = enh.chunks_exact(4).filter(|p| p[3] > 0).count();
        assert!(non_empty_std > 200 && non_empty_enh > 200);
        let ratio = (non_empty_enh as f32) / (non_empty_std as f32);
        assert!((0.85..=1.15).contains(&ratio), "stroke area drifted: ratio={}", ratio);

        let empty = PgsBitmapRect { x: 0, y: 0, w: 16, h: 16, rgba: vec![0u8; 16 * 16 * 4] };
        let mut buf = vec![0u8; 64 * 64 * 4];
        let (mut y0, mut y1) = (64, 0);
        upscale_pgs_rect_to_layer(
            PgsSuperResolutionMode::Enhanced, &empty, 3.0, 48, 48, 8, 8, 64, 64,
            false, false, 2.2, &mut buf, &mut y0, &mut y1,
        );
        assert_eq!(y1, 0);

        let one_px = PgsBitmapRect { x: 0, y: 0, w: 1, h: 1, rgba: vec![200, 200, 200, 255] };
        upscale_pgs_rect_to_layer(
            PgsSuperResolutionMode::Enhanced, &one_px, 3.0, 3, 3, 10, 10, 64, 64,
            false, false, 2.2, &mut buf, &mut y0, &mut y1,
        );
        assert!(y1 > y0);
    }
}
