#ifndef VISION_WORKER_JXL_H
#define VISION_WORKER_JXL_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint8_t *data;
    size_t len;
} VWJXLBuffer;

/* Tightly packed RGB8/RGBA8 sRGB, 1..4096 per side. quality: finite 0.0..1.0.
 * libjxl: effort=3, VarDCT, distance=JxlEncoderDistanceFromQuality(quality*100).
 * quality >= 0.99 explicitly requests exact lossless Modular (distance=0).
 * out must point to an empty buffer. Returns 0 on success, 1 invalid input,
 * 2 codec error, 3 contained panic. Input is borrowed only during the call.
 * Output belongs to Rust; Swift must call vw_jxl_free exactly once, including
 * on a later validation error. The function initializes out to {NULL,0}.
 */
int32_t vw_jxl_encode(const uint8_t *pixels, size_t pixel_len,
                      uint32_t width, uint32_t height, uint32_t channels,
                      float quality, VWJXLBuffer *out);
/* Only accepts an output from vw_jxl_encode. Clears the handle; NULL is safe. */
void vw_jxl_free(VWJXLBuffer *buffer);
#ifdef __cplusplus
}
#endif
#endif
