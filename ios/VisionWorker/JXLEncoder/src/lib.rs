//! Stateless, single-threaded libjxl VarDCT/lossless sRGB encoder for Swift.
use std::{ffi::c_void, panic::catch_unwind, ptr, slice};

extern "C" {
    fn vw_jxl_encoder_create(
        pixels: *const u8,
        len: usize,
        width: u32,
        height: u32,
        channels: u32,
        quality: f32,
    ) -> *mut c_void;
    fn vw_jxl_encoder_process(enc: *mut c_void, next: *mut *mut u8, available: *mut usize) -> i32;
    fn vw_jxl_encoder_destroy(enc: *mut c_void);
    #[cfg(test)]
    fn vw_jxl_distance(quality: f32) -> f32;
}
struct Encoder(*mut c_void);
impl Drop for Encoder {
    fn drop(&mut self) {
        unsafe { vw_jxl_encoder_destroy(self.0) };
    }
}

#[repr(C)]
pub struct VWJXLBuffer {
    pub data: *mut u8,
    pub len: usize,
}
impl Default for VWJXLBuffer {
    fn default() -> Self {
        Self {
            data: ptr::null_mut(),
            len: 0,
        }
    }
}

fn expected_len(width: u32, height: u32, channels: u32, quality: f32) -> Option<usize> {
    if !(1..=4096).contains(&width)
        || !(1..=4096).contains(&height)
        || ![3, 4].contains(&channels)
        || !quality.is_finite()
        || !(0.0..=1.0).contains(&quality)
    {
        return None;
    }
    (width as usize)
        .checked_mul(height as usize)?
        .checked_mul(channels as usize)
}

fn encode(
    pixels: &[u8],
    width: u32,
    height: u32,
    channels: u32,
    quality: f32,
) -> Result<Vec<u8>, i32> {
    if expected_len(width, height, channels, quality) != Some(pixels.len()) {
        return Err(1);
    }
    // Create/configure/copy input through libjxl's public C API. RAII destroys
    // the encoder on every error/panic; Rust owns the growing output allocation.
    let encoder = Encoder(unsafe {
        vw_jxl_encoder_create(
            pixels.as_ptr(),
            pixels.len(),
            width,
            height,
            channels,
            quality,
        )
    });
    if encoder.0.is_null() {
        return Err(2);
    }
    let mut output = vec![0u8; 4096];
    let mut written = 0;
    loop {
        let mut next = unsafe { output.as_mut_ptr().add(written) };
        let mut available = output.len() - written;
        let status = unsafe { vw_jxl_encoder_process(encoder.0, &mut next, &mut available) };
        written = output.len() - available;
        match status {
            0 => {
                output.truncate(written);
                break;
            }
            // Bound output allocation even if a codec regression never finishes.
            2 if output.len() < pixels.len() * 2 + 65536 => {
                output.resize((output.len() * 2).min(pixels.len() * 2 + 65536), 0);
            }
            _ => return Err(2),
        }
    }
    if !output.starts_with(&[0xff, 0x0a]) {
        return Err(2);
    }
    Ok(output)
}

/// # Safety
/// pixels must reference pixel_len readable bytes; out must be a valid, empty
/// writable handle. Neither allocation may be mutated concurrently.
#[no_mangle]
pub unsafe extern "C" fn vw_jxl_encode(
    pixels: *const u8,
    pixel_len: usize,
    width: u32,
    height: u32,
    channels: u32,
    quality: f32,
    out: *mut VWJXLBuffer,
) -> i32 {
    if out.is_null() {
        return 1;
    }
    unsafe {
        out.write(VWJXLBuffer::default());
    }
    if pixels.is_null() || expected_len(width, height, channels, quality) != Some(pixel_len) {
        return 1;
    }
    let input = unsafe { slice::from_raw_parts(pixels, pixel_len) };
    match catch_unwind(|| encode(input, width, height, channels, quality)) {
        Ok(Ok(bytes)) => {
            let bytes = bytes.into_boxed_slice();
            let len = bytes.len();
            let data = Box::into_raw(bytes) as *mut u8;
            unsafe {
                out.write(VWJXLBuffer { data, len });
            }
            0
        }
        Ok(Err(status)) => status,
        Err(_) => 3,
    }
}

/// # Safety
/// buffer must be null or point to a live handle returned by vw_jxl_encode.
#[no_mangle]
pub unsafe extern "C" fn vw_jxl_free(buffer: *mut VWJXLBuffer) {
    if buffer.is_null() {
        return;
    }
    let owned = unsafe { ptr::replace(buffer, VWJXLBuffer::default()) };
    if !owned.data.is_null() {
        unsafe {
            drop(Box::from_raw(ptr::slice_from_raw_parts_mut(
                owned.data, owned.len,
            )));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use jxl_oxide::JxlImage;

    #[test]
    fn rgb_rgba_quality_endpoints_roundtrip_with_dimensions() {
        for (width, height) in [
            (1, 1),
            (1, 17),
            (17, 1),
            (1, 4096),
            (4096, 1),
            (17, 9),
            (512, 384),
        ] {
            for channels in [3, 4] {
                let pixels: Vec<u8> = (0..width * height * channels)
                    .map(|i| (i * 37 % 256) as u8)
                    .collect();
                for quality in [0.0, 0.8, 0.99, 1.0] {
                    let bytes = encode(&pixels, width, height, channels, quality).unwrap();
                    assert!(bytes.starts_with(&[0xff, 0x0a]));
                    let image = JxlImage::builder().read(bytes.as_slice()).unwrap();
                    assert_eq!((image.width(), image.height()), (width, height));
                    let render = image.render_frame(0).unwrap();
                    let mut actual = vec![0u8; pixels.len()];
                    let count = render.stream().write_to_buffer(&mut actual);
                    assert_eq!(count, pixels.len());
                    if quality >= 0.99 {
                        assert_eq!(actual, pixels, "explicit lossless at quality {quality}");
                    } else {
                        assert_eq!(
                            format!("{:?}", image.frame_header(0).unwrap().encoding),
                            "VarDct"
                        );
                    }
                }
            }
        }
    }

    #[test]
    fn quality_maps_to_vips_distance_and_lossless_requires_explicit_request() {
        for (quality, expected) in [
            (0.0, 25.0),
            (0.3, 6.4),
            (0.8, 1.9),
            (0.82, 1.72),
            (0.98, 0.28),
            (0.99, 0.0),
            (1.0, 0.0),
        ] {
            let actual = unsafe { vw_jxl_distance(quality) };
            assert!(
                (actual - expected).abs() < 0.0001,
                "quality {quality}: {actual}"
            );
        }
    }

    #[test]
    fn q80_textured_360_thumbnail_is_compact_vardct_and_decodes() {
        // Deterministic gradients/edges and grain, shared with the Swift test.
        // A size regression test, not a claim about arbitrary photographs.
        let mut seed = 42u32;
        let mut pixels = Vec::with_capacity(360 * 360 * 3);
        for y in 0..360u32 {
            for x in 0..360u32 {
                for c in 0..3u32 {
                    seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                    let grain = ((seed >> 24) % 31) as i32 - 15;
                    let base = 50 + ((x * (c + 1) + y * (3 - c)) / 4 % 156) as i32;
                    pixels.push((base + grain).clamp(0, 255) as u8);
                }
            }
        }
        let start = std::time::Instant::now();
        let bytes = encode(&pixels, 360, 360, 3, 0.8).unwrap();
        let elapsed = start.elapsed();
        let lossless = encode(&pixels, 360, 360, 3, 1.0).unwrap();
        let image = JxlImage::builder().read(bytes.as_slice()).unwrap();
        assert_eq!((image.width(), image.height()), (360, 360));
        assert_eq!(
            format!("{:?}", image.frame_header(0).unwrap().encoding),
            "VarDct"
        );
        let render = image.render_frame(0).unwrap();
        let mut actual = vec![0u8; pixels.len()];
        assert_eq!(render.stream().write_to_buffer(&mut actual), pixels.len());
        let mse = actual
            .iter()
            .zip(&pixels)
            .map(|(&a, &b)| (a as f64 - b as f64).powi(2))
            .sum::<f64>()
            / pixels.len() as f64;
        let psnr = 10.0 * (255.0f64.powi(2) / mse).log10();
        eprintln!(
            "360x360 Q80: {} bytes, lossless {} bytes, {:.2} dB PSNR, {:?} host encoding",
            bytes.len(),
            lossless.len(),
            psnr,
            elapsed
        );
        assert!(
            bytes.len() < 35_000,
            "Q80 unexpectedly large: {}",
            bytes.len()
        );
        assert!(
            bytes.len() * 3 < lossless.len(),
            "Q80 regressed to lossless-sized output"
        );
        assert!(psnr > 25.0, "Severe pixel degradation: {psnr} dB");
        assert_ne!(actual, pixels, "Q80 must actually be lossy");
        let image = JxlImage::builder().read(lossless.as_slice()).unwrap();
        let render = image.render_frame(0).unwrap();
        render.stream().write_to_buffer(&mut actual);
        assert_eq!(actual, pixels, "Explicit lossless must remain exact");
    }

    #[test]
    fn invalid_sizes_lengths_channels_and_quality_are_rejected_before_reading() {
        for (w, h, c, q) in [
            (0, 1, 3, 0.82),
            (1, 0, 3, 0.82),
            (4097, 1, 3, 0.82),
            (u32::MAX, u32::MAX, 4, 0.82),
            (1, 1, 2, 0.82),
            (1, 1, 3, -0.01),
            (1, 1, 3, 1.01),
            (1, 1, 3, f32::NAN),
            (1, 1, 3, f32::INFINITY),
        ] {
            assert!(expected_len(w, h, c, q).is_none());
        }
        assert_eq!(encode(&[0, 0], 1, 1, 3, 0.82), Err(1));
    }

    #[test]
    fn ffi_owns_output_and_free_clears_handle() {
        let pixels = [128u8; 8 * 8 * 3];
        let mut out = VWJXLBuffer::default();
        unsafe {
            assert_eq!(
                vw_jxl_encode(pixels.as_ptr(), pixels.len(), 8, 8, 3, 0.82, &mut out),
                0
            );
            assert!(slice::from_raw_parts(out.data, out.len).starts_with(&[0xff, 0x0a]));
            vw_jxl_free(&mut out);
            assert!(out.data.is_null());
            assert_eq!(out.len, 0);
            vw_jxl_free(&mut out);
            vw_jxl_free(ptr::null_mut());
            assert_eq!(vw_jxl_encode(ptr::null(), 192, 8, 8, 3, 0.82, &mut out), 1);
            assert_eq!(
                vw_jxl_encode(
                    pixels.as_ptr(),
                    pixels.len(),
                    8,
                    8,
                    3,
                    0.82,
                    ptr::null_mut()
                ),
                1
            );
            assert_eq!(
                vw_jxl_encode(pixels.as_ptr(), 1, 8, 8, 3, 0.82, &mut out),
                1
            );
            assert!(out.data.is_null());
            assert_eq!(out.len, 0);
        }
    }
}
