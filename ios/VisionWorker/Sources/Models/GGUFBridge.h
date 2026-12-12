#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct VWGGUF VWGGUF;
typedef struct VWGGUFCancellation VWGGUFCancellation;
VWGGUFCancellation * vw_gguf_cancellation_create(void);
void vw_gguf_cancellation_cancel(VWGGUFCancellation * token);
void vw_gguf_cancellation_free(VWGGUFCancellation * token);
// Owned by the host's serial inference queue. No server, subprocess or JIT.
typedef struct {
    uint32_t dimension, context_tokens, batch_tokens, threads;
    uint32_t minimum_image_tokens, maximum_image_tokens, patch_multiple;
    int32_t pooling; // 0=last, 1=mean, 2=cls
    bool metal, add_special, parse_special;
} VWGGUFOptions;
VWGGUF * vw_gguf_open(const char * language, const char * projector, VWGGUFOptions options,
                     VWGGUFCancellation * token, char * error, size_t capacity);
void vw_gguf_free(VWGGUF * runtime);
// RGB is already resized with the release Pillow recipe. Output is unnormalized.
// Returns 0 on success, 1 on error, 2 on cooperative cancellation.
int vw_gguf_image(VWGGUF * runtime, const uint8_t * rgb, uint32_t width, uint32_t height,
                  const char * prompt, float * output, size_t count, VWGGUFCancellation * token,
                  char * error, size_t capacity);
#ifdef __cplusplus
}
#endif
