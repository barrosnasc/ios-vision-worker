//! Stateless, single-threaded, lossless sRGB JPEG XL encoder for Swift.
use std::{panic::catch_unwind, ptr, slice};
use zune_core::{bit_depth::BitDepth, colorspace::ColorSpace, options::EncoderOptions};
use zune_jpegxl::JxlSimpleEncoder;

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
        || !(0.1..=1.0).contains(&quality)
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
    let color = if channels == 3 {
        ColorSpace::RGB
    } else {
        ColorSpace::RGBA
    };
    // zune-jpegxl is lossless. quality is validated for HTTP compatibility; it
    // never changes samples. Compression effort is fixed and bounded, not a
    // substitute for a perceptual quality/distance scale.
    let options = EncoderOptions::new(width as usize, height as usize, color, BitDepth::Eight)
        .set_num_threads(1)
        .set_effort(32);
    let mut output = Vec::new();
    JxlSimpleEncoder::new(pixels, options)
        .encode(&mut output)
        .map_err(|_| 2)?;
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
    fn rgb_rgba_quality_endpoints_roundtrip_losslessly_with_dimensions() {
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
                for quality in [0.1, 0.82, 1.0] {
                    let bytes = encode(&pixels, width, height, channels, quality).unwrap();
                    assert!(bytes.starts_with(&[0xff, 0x0a]));
                    let image = JxlImage::builder().read(bytes.as_slice()).unwrap();
                    assert_eq!((image.width(), image.height()), (width, height));
                    let render = image.render_frame(0).unwrap();
                    let mut actual = vec![0u8; pixels.len()];
                    let count = render.stream().write_to_buffer(&mut actual);
                    assert_eq!(count, pixels.len());
                    assert_eq!(actual, pixels, "lossless at quality {quality}");
                }
            }
        }
    }

    #[test]
    fn invalid_sizes_lengths_channels_and_quality_are_rejected_before_reading() {
        for (w, h, c, q) in [
            (0, 1, 3, 0.82),
            (1, 0, 3, 0.82),
            (4097, 1, 3, 0.82),
            (u32::MAX, u32::MAX, 4, 0.82),
            (1, 1, 2, 0.82),
            (1, 1, 3, 0.09),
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
