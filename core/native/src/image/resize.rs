//! Resizing into a canvas. The filter is the antialiased bilinear (triangle)
//! convolution Pillow uses, on premultiplied alpha (an image that is opaque
//! skips the premultiply), so the engine and the Pillow references the tests
//! compare with agree. The destination is a rectangle at the top left of the
//! canvas slice (the shared-memory mapping or a Vec), written in place.

use fast_image_resize::images::{CroppedImageMut, Image};
use fast_image_resize::{FilterType, PixelType, ResizeAlg, ResizeOptions, Resizer};

use super::decode::Rgba;
use super::wire::err;
use crate::runtime::jobs::JobErr;

pub struct Scaler {
    rz: Resizer,
}

impl Default for Scaler {
    fn default() -> Self {
        Self::new()
    }
}

fn aligned(b: &[u8]) -> bool {
    b.as_ptr().cast::<u32>().is_aligned()
}

/// `data` as a mutable slice whose address suits RGBA8 pixels, copying into
/// `spare` when it does not.
fn four_aligned<'a>(data: &'a mut [u8], spare: &'a mut Vec<u32>) -> &'a mut [u8] {
    if aligned(data) {
        return data;
    }
    *spare = vec![0u32; data.len().div_ceil(4)];
    // SAFETY: a Vec<u32> of at least data.len() bytes, viewed as bytes.
    let b = unsafe { std::slice::from_raw_parts_mut(spare.as_mut_ptr() as *mut u8, spare.len() * 4) };
    b[..data.len()].copy_from_slice(data);
    &mut b[..data.len()]
}

impl Scaler {
    pub fn new() -> Self {
        Scaler { rz: Resizer::new() }
    }

    fn options(has_alpha: bool) -> ResizeOptions {
        ResizeOptions::new()
            .resize_alg(ResizeAlg::Convolution(FilterType::Bilinear))
            .use_alpha(has_alpha)
    }

    /// Draw `src` scaled to `dw` x `dh` at the top left of `canvas`, which is
    /// `cw` x `ch` RGBA pixels (zero where nothing is drawn). Sizes that
    /// already agree are copied row by row.
    pub fn draw(&mut self, src: &mut Rgba, canvas: &mut [u8], cw: u32, ch: u32, dw: u32, dh: u32) -> Result<(), JobErr> {
        if dw > cw || dh > ch || canvas.len() < cw as usize * ch as usize * 4 {
            return err("the picture does not fit the canvas");
        }
        if src.w == dw && src.h == dh {
            let row = dw as usize * 4;
            let stride = cw as usize * 4;
            if dw == cw {
                canvas[..row * dh as usize].copy_from_slice(&src.data[..row * dh as usize]);
            } else {
                for y in 0..dh as usize {
                    canvas[y * stride..y * stride + row].copy_from_slice(&src.data[y * row..(y + 1) * row]);
                }
            }
            return Ok(());
        }
        let mut spare_s = Vec::new();
        let sdata = four_aligned(&mut src.data, &mut spare_s);
        let mut spare_d = Vec::new();
        let dlen = cw as usize * ch as usize * 4;
        let ddata = four_aligned(&mut canvas[..dlen], &mut spare_d);
        let simg = Image::from_slice_u8(src.w, src.h, sdata, PixelType::U8x4).map_err(|e| JobErr::Err(format!("resize source: {e}")))?;
        let mut dimg = Image::from_slice_u8(cw, ch, ddata, PixelType::U8x4).map_err(|e| JobErr::Err(format!("resize canvas: {e}")))?;
        {
            let mut crop = CroppedImageMut::new(&mut dimg, 0, 0, dw, dh).map_err(|e| JobErr::Err(format!("resize crop: {e}")))?;
            self.rz
                .resize(&simg, &mut crop, &Self::options(src.has_alpha))
                .map_err(|e| JobErr::Err(format!("resize: {e}")))?;
        }
        drop(dimg);
        // a canvas that had to be copied is copied back
        if !spare_d.is_empty() {
            // SAFETY: spare_d holds at least dlen bytes.
            let b = unsafe { std::slice::from_raw_parts(spare_d.as_ptr() as *const u8, dlen) };
            canvas[..dlen].copy_from_slice(b);
        }
        Ok(())
    }

    /// `src` scaled to `dw` x `dh` into a new RGBA buffer.
    pub fn scaled(&mut self, src: &mut Rgba, dw: u32, dh: u32) -> Result<Vec<u8>, JobErr> {
        if src.w == dw && src.h == dh {
            return Ok(src.data.clone());
        }
        let mut out = vec![0u32; dw as usize * dh as usize];
        // SAFETY: a Vec<u32> viewed as its bytes.
        let bytes = unsafe { std::slice::from_raw_parts_mut(out.as_mut_ptr() as *mut u8, out.len() * 4) };
        self.draw(src, bytes, dw, dh, dw, dh)?;
        Ok(bytes.to_vec())
    }
}
