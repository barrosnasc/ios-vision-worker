// Stateless libjxl bridge. No parallel runner: encoding stays on the worker's
// utility queue, with one encoder owned by each call. No model/cache state.
#include <jxl/encode.h>
#include <jxl/color_encoding.h>
#include <cstdint>

extern "C" float vw_jxl_distance(float quality) {
    return quality >= 0.99f ? 0.0f : JxlEncoderDistanceFromQuality(100.0f * quality);
}

extern "C" void* vw_jxl_encoder_create(const uint8_t* pixels, size_t len,
                                       uint32_t width, uint32_t height,
                                       uint32_t channels, float quality) {
    JxlEncoder* enc = JxlEncoderCreate(nullptr);
    if (!enc) return nullptr;
    const bool lossless = quality >= 0.99f;
    JxlBasicInfo info;
    JxlEncoderInitBasicInfo(&info);
    info.xsize = width;
    info.ysize = height;
    info.bits_per_sample = 8;
    info.num_color_channels = 3;
    info.num_extra_channels = channels == 4 ? 1 : 0;
    info.alpha_bits = channels == 4 ? 8 : 0;
    // Lossy must use XYB; original profile is required for exact lossless.
    info.uses_original_profile = lossless ? JXL_TRUE : JXL_FALSE;
    JxlColorEncoding color;
    JxlColorEncodingSetToSRGB(&color, JXL_FALSE);
    JxlEncoderFrameSettings* frame = JxlEncoderFrameSettingsCreate(enc, nullptr);
    const JxlPixelFormat format = {channels, JXL_TYPE_UINT8, JXL_NATIVE_ENDIAN, 0};
    if (!frame || JxlEncoderSetBasicInfo(enc, &info) != JXL_ENC_SUCCESS ||
        JxlEncoderSetColorEncoding(enc, &color) != JXL_ENC_SUCCESS ||
        JxlEncoderFrameSettingsSetOption(frame, JXL_ENC_FRAME_SETTING_EFFORT, 3) != JXL_ENC_SUCCESS ||
        JxlEncoderSetFrameLossless(frame, lossless ? JXL_TRUE : JXL_FALSE) != JXL_ENC_SUCCESS ||
        JxlEncoderSetFrameDistance(frame, vw_jxl_distance(quality)) != JXL_ENC_SUCCESS ||
        JxlEncoderFrameSettingsSetOption(frame, JXL_ENC_FRAME_SETTING_MODULAR, lossless ? 1 : 0) != JXL_ENC_SUCCESS ||
        JxlEncoderAddImageFrame(frame, &format, pixels, len) != JXL_ENC_SUCCESS) {
        JxlEncoderDestroy(enc);
        return nullptr;
    }
    JxlEncoderCloseInput(enc);
    return enc;
}

extern "C" int32_t vw_jxl_encoder_process(void* enc, uint8_t** next, size_t* available) {
    return static_cast<int32_t>(JxlEncoderProcessOutput(static_cast<JxlEncoder*>(enc), next, available));
}
extern "C" void vw_jxl_encoder_destroy(void* enc) {
    JxlEncoderDestroy(static_cast<JxlEncoder*>(enc));
}
