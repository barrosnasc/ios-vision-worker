# zune-jpegxl 0.5.2 local patch

Source: https://crates.io/crates/zune-jpegxl/0.5.2
Upstream archive SHA-256: `cba11ecd07cc23351500e840ae03841b7e4997923ec8e4832ee3ae199ea0b6b4`.

`vendor/zune-jpegxl` preserves the upstream sources and licenses. Changes:

- Permit a side of one pixel in `encode` and the size header assertion. Zero
  dimensions remain invalid. This preserves `thumb_max_size=1` and narrow images
  without padding/upscaling. Independent jxl-oxide roundtrips cover 1x1, 1x17,
  17x1, regular RGB/RGBA and every supported quality endpoint.
- Update the zero-dimension error text and suppress a conditional `unused_mut`
  warning with threads disabled. Trim trailing whitespace in upstream doc comments.

No source fetch or patch application is required on the CI runner.
