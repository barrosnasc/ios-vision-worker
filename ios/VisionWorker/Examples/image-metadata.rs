#![cfg_attr(target_arch = "wasm32", no_std)]
//! Deterministic metadata analysis. No image bytes, pixel decoding, WASI or imports.
extern crate alloc;
use alloc::{format, string::String, vec::Vec};
#[path = "json-support.rs"]
mod support;
use support::{quote, Json};

#[cfg(target_arch = "wasm32")]
#[no_mangle]
pub extern "C" fn analyze_metadata(ptr: i32, len: i32) -> i64 {
    support::memory::invoke(ptr, len, analyze)
}

fn analyze(input: &str) -> String {
    let json = Json(input);
    let unsigned = |key: &str| json.field(key).0.parse::<u32>().ok();
    let (Some(width), Some(height), Some(frames)) = (
        unsigned("width"),
        unsigned("height"),
        unsigned("frame_count"),
    ) else {
        return String::from(r#"{"error":"invalid_metadata"}"#);
    };
    if width == 0 || height == 0 || frames == 0 {
        return String::from(r#"{"error":"invalid_metadata"}"#);
    }
    let orientation = unsigned("orientation").unwrap_or(1);
    if !(1..=8).contains(&orientation) {
        return String::from(r#"{"error":"invalid_orientation"}"#);
    }
    let (display_width, display_height) = if orientation >= 5 {
        (height, width)
    } else {
        (width, height)
    };
    let pixels = u64::from(width) * u64::from(height);
    let mut a = display_width;
    let mut b = display_height;
    while b != 0 {
        (a, b) = (b, a % b);
    }
    let ratio = format!("{}:{}", display_width / a, display_height / a);
    let mut flags: Vec<&str> = Vec::new();
    if pixels < 307_200 {
        flags.push("small_resolution");
    }
    if pixels > 40_000_000 {
        flags.push("large_resolution");
    }
    if frames > 1 {
        flags.push("multi_frame");
    }
    if orientation != 1 {
        flags.push("oriented");
    }
    if [2, 4, 5, 7].contains(&orientation) {
        flags.push("mirrored");
    }
    if json.field("has_alpha").0 == "true" {
        flags.push("alpha");
    }
    if display_width as u64 > display_height as u64 * 3
        || display_height as u64 > display_width as u64 * 3
    {
        flags.push("extreme_aspect");
    }
    let flags: Vec<_> = flags.iter().map(|flag| quote(flag)).collect();
    format!(
        r#"{{"schema_version":1,"kind":"metadata","display_width":{display_width},"display_height":{display_height},"aspect_ratio":{},"pixel_count":{pixels},"megapixels":{:.6},"flags":[{}],"pixels_sampled":false}}"#,
        quote(&ratio),
        pixels as f64 / 1_000_000.0,
        flags.join(",")
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn orientation_swaps_display_axes_and_reduces_aspect() {
        let result = analyze(r#"{"width":4000,"height":3000,"frame_count":1,"orientation":6}"#);
        assert_eq!(Json(&result).field("aspect_ratio").text(), "3:4");
        assert_eq!(Json(&result).field("pixel_count").0, "12000000");
        assert_eq!(Json(&result).field("display_width").0, "3000");
        assert!(result.contains("oriented"));
        assert_eq!(Json(&result).field("pixels_sampled").0, "false");
    }
    #[test]
    fn mirrored_animation_alpha_and_triage_are_deterministic() {
        let input = r#"{"width":1,"height":8,"frame_count":3,"orientation":2,"has_alpha":true}"#;
        let result = analyze(input);
        assert_eq!(result, analyze(input));
        for flag in [
            "small_resolution",
            "multi_frame",
            "oriented",
            "mirrored",
            "alpha",
            "extreme_aspect",
        ] {
            assert!(result.contains(flag));
        }
    }
    #[test]
    fn rejects_missing_zero_overflow_and_bad_orientation() {
        for input in [
            "{}",
            r#"{"width":0,"height":1,"frame_count":1}"#,
            r#"{"width":4294967296,"height":1,"frame_count":1}"#,
            r#"{"width":1,"height":1,"frame_count":1,"orientation":9}"#,
        ] {
            assert!(analyze(input).contains("error"));
        }
    }
    #[test]
    fn maximum_dimensions_do_not_overflow_and_have_large_flag() {
        let result = analyze(r#"{"width":4294967295,"height":4294967295,"frame_count":1}"#);
        assert_eq!(Json(&result).field("pixel_count").0, "18446744065119617025");
        assert!(result.contains("large_resolution"));
    }
}
