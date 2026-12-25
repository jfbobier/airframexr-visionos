// Offline proxy only. Encode one unwarped left eye with the PC's HEVC QP offsets.
#include <x265.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <vector>

int main(int argc, char **argv) {
    constexpr int w = 2560, h = 1120;
    if (argc != 3) return 1;
    std::vector<float> offsets((w / 16) * (h / 16));
    auto *file = fopen(argv[1], "rb");
    if (!file || fread(offsets.data(), sizeof(float), offsets.size(), file) != offsets.size()) return 2;
    fclose(file);
    std::vector<uint16_t> pixels(w * h * 3 / 2);
    if (fread(pixels.data(), sizeof(uint16_t), pixels.size(), stdin) != pixels.size()) return 3;
    auto *api = x265_api_get(10);
    if (!api || api->sizeof_param != sizeof(x265_param) || api->sizeof_picture != sizeof(x265_picture)) return 4;
    auto *p = api->param_alloc();
    if (api->param_default_preset(p, "fast", "zerolatency")) return 5;
    p->internalBitDepth = 10;
    p->sourceWidth = w;
    p->sourceHeight = h;
    p->fpsNum = 90;
    p->fpsDenom = 1;
    p->bRepeatHeaders = 1;
    p->logLevel = X265_LOG_ERROR;
    p->rc.rateControlMode = X265_RC_CRF;
    p->rc.rfConstant = std::atoi(argv[2]);
    p->rc.aqMode = X265_AQ_VARIANCE;
    p->rc.aqStrength = 1;
    p->rc.qgSize = 16;
    api->param_parse(p, "pools", "4");
    auto *encoder = api->encoder_open(p);
    if (!encoder) return 6;
    x265_picture pic;
    api->picture_init(p, &pic);
    pic.bitDepth = 10;
    pic.planes[0] = pixels.data();
    pic.planes[1] = pixels.data() + w * h;
    pic.planes[2] = pixels.data() + w * h * 5 / 4;
    pic.stride[0] = w * 2;
    pic.stride[1] = pic.stride[2] = w;
    pic.quantOffsets = offsets.data();
    x265_nal *nal = nullptr;
    uint32_t count = 0;
    int frames = api->encoder_encode(encoder, &nal, &count, &pic, nullptr);
    if (!frames) frames = api->encoder_encode(encoder, &nal, &count, nullptr, nullptr);
    if (frames != 1 || !count) return 7;
    for (unsigned i = 0; i < count; ++i)
        if (fwrite(nal[i].payload, 1, nal[i].sizeBytes, stdout) != nal[i].sizeBytes) return 8;
    api->encoder_close(encoder);
    api->param_free(p);
}
