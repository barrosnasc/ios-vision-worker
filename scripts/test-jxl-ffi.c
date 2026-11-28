/* Compile against the same header Swift imports; verify ABI ownership on host. */
#include "VisionWorkerJXL.h"
#include <assert.h>
#include <stdio.h>

int main(void) {
    const uint8_t rgb[3] = {17, 129, 253};
    VWJXLBuffer out = {NULL, 0};
    assert(vw_jxl_encode(rgb, sizeof(rgb), 1, 1, 3, 0.82f, &out) == 0);
    assert(out.data != NULL && out.len >= 2);
    assert(out.data[0] == 0xff && out.data[1] == 0x0a);
    vw_jxl_free(&out);
    assert(out.data == NULL && out.len == 0);
    vw_jxl_free(&out);
    assert(vw_jxl_encode(rgb, sizeof(rgb), 1, 1, 3, -0.01f, &out) == 1);
    assert(out.data == NULL && out.len == 0);
    puts("JXL C ABI: encode/signature/free/invalid quality OK");
    return 0;
}
