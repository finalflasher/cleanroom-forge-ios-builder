#ifdef __cplusplus
#undef NO
#import <onnxruntime_cxx_api.h>
#import <vector>
#import <string>
#import <memory>
#import <cmath>
#import <algorithm>
#endif

#import "ONNXMatcherBridge.h"

@implementation ONNXMatchResult
@end

@implementation ONNXMatcherBridge {
    std::unique_ptr<Ort::Env> _env;
    std::unique_ptr<Ort::Session> _session;
    int _channels;
    std::string _inputName;
    std::vector<std::string> _outputNames;
}

- (nullable instancetype)initWithModelPath:(NSString *)modelPath
                                  channels:(int)channels {
    self = [super init];
    if (!self) { return nil; }
    if (![[NSFileManager defaultManager] fileExistsAtPath:modelPath]) { return nil; }

    try {
        _channels = (channels == 3) ? 3 : 1;
        _env = std::make_unique<Ort::Env>(ORT_LOGGING_LEVEL_WARNING, "SphereHDR_ONNX");

        Ort::SessionOptions opts;
        opts.SetIntraOpNumThreads(4);
        opts.SetGraphOptimizationLevel(GraphOptimizationLevel::ORT_ENABLE_ALL);

        _session = std::make_unique<Ort::Session>(*_env, modelPath.UTF8String, opts);

        Ort::AllocatorWithDefaultOptions alloc;
        if (_session->GetInputCount() < 1 || _session->GetOutputCount() < 3) {
            return nil;
        }
        auto inNamePtr = _session->GetInputNameAllocated(0, alloc);
        _inputName = std::string(inNamePtr.get());

        size_t outCount = _session->GetOutputCount();
        _outputNames.reserve(outCount);
        for (size_t i = 0; i < outCount; i++) {
            auto oNamePtr = _session->GetOutputNameAllocated(i, alloc);
            _outputNames.emplace_back(oNamePtr.get());
        }
        return self;
    } catch (...) {
        return nil;
    }
}

- (nullable ONNXMatchResult *)matchSrcRGBA:(NSData *)srcRGBA
                                   dstRGBA:(NSData *)dstRGBA
                                     origW:(int)origW
                                     origH:(int)origH
                                      netW:(int)netW
                                      netH:(int)netH
                                  minScore:(float)minScore {
    if (!_session || origW <= 0 || origH <= 0 || netW < 64 || netH < 64) { return nil; }
    size_t expectedRGBA = (size_t)origW * (size_t)origH * 4;
    if (srcRGBA.length < expectedRGBA || dstRGBA.length < expectedRGBA) { return nil; }

    try {
        const int C = _channels;
        const size_t plane = (size_t)netW * (size_t)netH;
        const size_t imgElems = (size_t)C * plane;
        std::vector<float> inputTensor(2 * imgElems, 0.0f);

        const uint8_t *ptrs[2] = {
            (const uint8_t *)srcRGBA.bytes,
            (const uint8_t *)dstRGBA.bytes
        };

        float sx = (float)origW / (float)netW;
        float sy = (float)origH / (float)netH;

        for (int b = 0; b < 2; b++) {
            const uint8_t *rgba = ptrs[b];
            float *dstBase = inputTensor.data() + (size_t)b * imgElems;

            for (int y = 0; y < netH; y++) {
                int oy = std::min(origH - 1, (int)((y + 0.5f) * sy));
                for (int x = 0; x < netW; x++) {
                    int ox = std::min(origW - 1, (int)((x + 0.5f) * sx));
                    size_t si = ((size_t)oy * (size_t)origW + (size_t)ox) * 4;
                    float r = rgba[si]     * (1.0f / 255.0f);
                    float g = rgba[si + 1] * (1.0f / 255.0f);
                    float bl = rgba[si + 2] * (1.0f / 255.0f);
                    size_t di = (size_t)y * (size_t)netW + (size_t)x;
                    if (C == 1) {
                        dstBase[di] = 0.299f * r + 0.587f * g + 0.114f * bl;
                    } else {
                        dstBase[di]             = r;
                        dstBase[plane + di]     = g;
                        dstBase[2 * plane + di] = bl;
                    }
                }
            }
        }

        std::vector<int64_t> inputShape = { 2, C, netH, netW };
        Ort::MemoryInfo memInfo = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);
        Ort::Value inVal = Ort::Value::CreateTensor<float>(
            memInfo, inputTensor.data(), inputTensor.size(), inputShape.data(), inputShape.size()
        );

        const char *inNames[1] = { _inputName.c_str() };
        std::vector<const char *> outNames;
        outNames.reserve(_outputNames.size());
        for (const auto &s : _outputNames) { outNames.push_back(s.c_str()); }

        auto outputs = _session->Run(
            Ort::RunOptions{nullptr},
            inNames, &inVal, 1,
            outNames.data(), outNames.size()
        );
        if (outputs.size() < 3) { return nil; }

        // Output 0: keypoints [2, K, 2] (int64 or float32)
        auto kpInfo = outputs[0].GetTensorTypeAndShapeInfo();
        auto kpShape = kpInfo.GetShape();
        if (kpShape.size() != 3 || kpShape[0] < 2 || kpShape[2] < 2) { return nil; }
        int64_t K = kpShape[1];
        ONNXTensorElementDataType kpType = kpInfo.GetElementType();

        auto getKP = [&](int batch, int64_t idx, float &ox, float &oy) -> bool {
            if (idx < 0 || idx >= K) return false;
            size_t offset = ((size_t)batch * (size_t)K + (size_t)idx) * 2;
            if (kpType == ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64) {
                const int64_t *p = outputs[0].GetTensorData<int64_t>();
                ox = (float)p[offset] * sx;
                oy = (float)p[offset + 1] * sy;
                return true;
            } else if (kpType == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT) {
                const float *p = outputs[0].GetTensorData<float>();
                ox = p[offset] * sx;
                oy = p[offset + 1] * sy;
                return true;
            }
            return false;
        };

        // Output 1: matches [M, 3] ([batch_idx, kp0_idx, kp1_idx]) or [M, 2]
        auto mInfo = outputs[1].GetTensorTypeAndShapeInfo();
        auto mShape = mInfo.GetShape();
        if (mShape.size() != 2 || mShape[0] <= 0 || (mShape[1] != 3 && mShape[1] != 2)) { return nil; }
        int64_t M = mShape[0];
        int64_t mCols = mShape[1];
        const int64_t *mPtr = outputs[1].GetTensorData<int64_t>();

        // Output 2: mscores [M]
        auto sInfo = outputs[2].GetTensorTypeAndShapeInfo();
        const float *sPtr = outputs[2].GetTensorData<float>();
        size_t sCount = sInfo.GetElementCount();

        std::vector<float> srcPts;
        std::vector<float> dstPts;
        srcPts.reserve((size_t)M * 2);
        dstPts.reserve((size_t)M * 2);

        for (int64_t i = 0; i < M; i++) {
            float score = ((size_t)i < sCount) ? sPtr[i] : 1.0f;
            if (score < minScore) continue;

            int64_t idx0 = (mCols == 3) ? mPtr[i * 3 + 1] : mPtr[i * 2];
            int64_t idx1 = (mCols == 3) ? mPtr[i * 3 + 2] : mPtr[i * 2 + 1];

            float x0 = 0, y0 = 0, x1 = 0, y1 = 0;
            if (getKP(0, idx0, x0, y0) && getKP(1, idx1, x1, y1)) {
                srcPts.push_back(x0); srcPts.push_back(y0);
                dstPts.push_back(x1); dstPts.push_back(y1);
            }
        }

        int count = (int)(srcPts.size() / 2);
        if (count < 8) { return nil; }

        ONNXMatchResult *res = [[ONNXMatchResult alloc] init];
        res.srcPointsData = [NSData dataWithBytes:srcPts.data() length:srcPts.size() * sizeof(float)];
        res.dstPointsData = [NSData dataWithBytes:dstPts.data() length:dstPts.size() * sizeof(float)];
        res.matchCount = count;
        return res;
    } catch (...) {
        return nil;
    }
}

@end
