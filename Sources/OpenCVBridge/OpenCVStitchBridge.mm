// Include OpenCV C++ headers FIRST before Foundation/UIKit to avoid Apple NO macro conflicts.
#ifdef __cplusplus
#undef NO
#import <opencv2/core.hpp>
#import <opencv2/imgproc.hpp>
#import <opencv2/features2d.hpp>
#import <opencv2/calib3d.hpp>
#import <opencv2/stitching.hpp>
#import <vector>
#import <cmath>
#import <algorithm>
#endif

#import "OpenCVStitchBridge.h"

@implementation OpenCVStitchBridge

+ (nullable NSData *)stitchAutoPanoramaWithRGBAFrames:(NSArray<NSData *> *)rgbaFrames
                                               widths:(NSArray<NSNumber *> *)widths
                                              heights:(NSArray<NSNumber *> *)heights
                                             outWidth:(int *)outWidth
                                            outHeight:(int *)outHeight
                                       outStatusCode:(int *)outStatusCode {
    if (outWidth) { *outWidth = 0; }
    if (outHeight) { *outHeight = 0; }
    if (outStatusCode) { *outStatusCode = -1; }

    NSUInteger n = rgbaFrames.count;
    if (n < 2 || widths.count != n || heights.count != n) { return nil; }

    try {
        std::vector<cv::Mat> imgs;
        imgs.reserve(n);

        for (NSUInteger i = 0; i < n; i++) {
            int w = widths[i].intValue;
            int h = heights[i].intValue;
            NSData *d = rgbaFrames[i];
            if (w <= 0 || h <= 0 || d.length < (size_t)w * (size_t)h * 4) continue;
            cv::Mat rgba(h, w, CV_8UC4, (void *)d.bytes);
            cv::Mat bgr;
            cv::cvtColor(rgba, bgr, cv::COLOR_RGBA2BGR);
            imgs.push_back(bgr);
        }

        if (imgs.size() < 2) { return nil; }

        cv::Ptr<cv::Stitcher> stitcher = cv::Stitcher::create(cv::Stitcher::PANORAMA);
        stitcher->setPanoConfidenceThresh(0.65);
        stitcher->setWaveCorrection(true);
        stitcher->setRegistrationResol(0.6);
        stitcher->setSeamEstimationResol(0.15);
        stitcher->setCompositingResol(cv::Stitcher::ORIG_RESOL);

        cv::Mat panoBGR;
        cv::Stitcher::Status status = stitcher->stitch(imgs, panoBGR);
        if (outStatusCode) { *outStatusCode = (int)status; }

        if (status != cv::Stitcher::OK || panoBGR.empty()) {
            // Retry once with slightly lower confidence threshold for tricky indoor shots
            stitcher->setPanoConfidenceThresh(0.45);
            status = stitcher->stitch(imgs, panoBGR);
            if (outStatusCode) { *outStatusCode = (int)status; }
            if (status != cv::Stitcher::OK || panoBGR.empty()) {
                return nil;
            }
        }

        cv::Mat panoRGBA;
        cv::cvtColor(panoBGR, panoRGBA, cv::COLOR_BGR2RGBA);
        if (!panoRGBA.isContinuous()) {
            panoRGBA = panoRGBA.clone();
        }

        if (outWidth) { *outWidth = panoRGBA.cols; }
        if (outHeight) { *outHeight = panoRGBA.rows; }

        size_t byteCount = (size_t)panoRGBA.cols * (size_t)panoRGBA.rows * 4;
        return [NSData dataWithBytes:panoRGBA.data length:byteCount];
    } catch (...) {
        return nil;
    }
}

+ (nullable NSData *)estimateRotationFromSrcPoints:(NSData *)srcPtsData
                                         dstPoints:(NSData *)dstPtsData
                                        pointCount:(int)pointCount
                                             width:(int)width
                                            height:(int)height
                                                fx:(float)fx
                                                fy:(float)fy
                                    outInlierCount:(int *)outInlierCount {
    if (outInlierCount) { *outInlierCount = 0; }
    if (pointCount < 8 || width <= 0 || height <= 0 || fx <= 1.0f || fy <= 1.0f) { return nil; }
    size_t expectedBytes = (size_t)pointCount * 2 * sizeof(float);
    if (srcPtsData.length < expectedBytes || dstPtsData.length < expectedBytes) { return nil; }

    try {
        const float *sPtr = (const float *)srcPtsData.bytes;
        const float *dPtr = (const float *)dstPtsData.bytes;

        std::vector<cv::Point2f> ptsSrc(pointCount), ptsDst(pointCount);
        for (int i = 0; i < pointCount; i++) {
            ptsSrc[i] = cv::Point2f(sPtr[i * 2], sPtr[i * 2 + 1]);
            ptsDst[i] = cv::Point2f(dPtr[i * 2], dPtr[i * 2 + 1]);
        }

        cv::Mat inlierMask;
        cv::Mat H = cv::findHomography(ptsSrc, ptsDst, cv::USAC_MAGSAC, 3.0, inlierMask, 2000, 0.995);
        if (H.empty() || H.rows != 3 || H.cols != 3) {
            H = cv::findHomography(ptsSrc, ptsDst, cv::RANSAC, 3.5, inlierMask);
        }
        if (H.empty() || H.rows != 3 || H.cols != 3) { return nil; }

        int inliers = cv::countNonZero(inlierMask);
        if (outInlierCount) { *outInlierCount = inliers; }
        if (inliers < 10) { return nil; }

        // Decompose homography H (which maps src pixel -> dst pixel) into pure 3D camera rotation:
        //   H ~ K * R * K^-1   =>   R_raw = K^-1 * H * K
        double cx = 0.5 * (double)width;
        double cy = 0.5 * (double)height;
        cv::Mat K = cv::Mat::eye(3, 3, CV_64F);
        K.at<double>(0, 0) = (double)fx;
        K.at<double>(0, 2) = cx;
        K.at<double>(1, 1) = (double)fy;
        K.at<double>(1, 2) = cy;
        cv::Mat Kinv = K.inv();
        cv::Mat H64;
        H.convertTo(H64, CV_64F);

        cv::Mat Rraw = Kinv * H64 * K;
        double det = cv::determinant(Rraw);
        if (!std::isfinite(det) || std::abs(det) < 1e-6) { return nil; }
        // Normalize scale so det(Rraw) = +1
        double scale = std::cbrt(std::abs(det));
        if (det < 0) { scale = -scale; }
        Rraw /= scale;

        // Polar SVD projection onto nearest exact SO(3) rotation matrix R = U * Vt
        cv::SVD svd(Rraw, cv::SVD::FULL_UV);
        cv::Mat R = svd.u * svd.vt;
        if (cv::determinant(R) < 0) {
            cv::Mat U = svd.u.clone();
            U.col(2) *= -1.0;
            R = U * svd.vt;
        }

        // Verify singular values weren't wildly sheared (true rotation has s0/s2 close to 1)
        double s0 = svd.w.at<double>(0);
        double s2 = std::max(1e-6, svd.w.at<double>(2));
        if (s0 / s2 > 2.2) { return nil; }

        float outFloats[9];
        for (int r = 0; r < 3; r++) {
            for (int c = 0; c < 3; c++) {
                outFloats[r * 3 + c] = (float)R.at<double>(r, c);
            }
        }
        return [NSData dataWithBytes:outFloats length:sizeof(outFloats)];
    } catch (...) {
        return nil;
    }
}

+ (nullable NSData *)optimizeSeamsWithRGB:(NSData *)rgbData
                                  weights:(NSData *)weightData
                                   nShots:(int)nShots
                                    width:(int)seamW
                                   height:(int)seamH
                               iterations:(int)iterations {
    if (nShots <= 0 || seamW < 16 || seamH < 16) { return nil; }
    size_t count = (size_t)seamW * (size_t)seamH;
    size_t expectedRGB = (size_t)nShots * count * 3 * sizeof(float);
    size_t expectedW = (size_t)nShots * count * sizeof(float);
    if (rgbData.length < expectedRGB || weightData.length < expectedW) {
        return nil;
    }

    try {
        const float *rgb = (const float *)rgbData.bytes;
        const float *wBuf = (const float *)weightData.bytes;

        std::vector<float> gradMag((size_t)nShots * count, 0.0f);
        for (int s = 0; s < nShots; s++) {
            cv::Mat lum(seamH, seamW, CV_32FC1);
            const float *sRGB = rgb + (size_t)s * count * 3;
            const float *sW = wBuf + (size_t)s * count;
            float *lPtr = lum.ptr<float>(0);
            for (size_t p = 0; p < count; p++) {
                if (sW[p] > 0.0f) {
                    float y = 0.2126f * sRGB[p * 3] + 0.7152f * sRGB[p * 3 + 1] + 0.0722f * sRGB[p * 3 + 2];
                    lPtr[p] = std::log1pf(std::max(0.0f, y) * 3.0f);
                } else {
                    lPtr[p] = 0.0f;
                }
            }
            cv::Mat gx, gy;
            cv::Sobel(lum, gx, CV_32F, 1, 0, 3);
            cv::Sobel(lum, gy, CV_32F, 0, 1, 3);
            float *gOut = gradMag.data() + (size_t)s * count;
            const float *gxPtr = gx.ptr<float>(0);
            const float *gyPtr = gy.ptr<float>(0);
            for (size_t p = 0; p < count; p++) {
                gOut[p] = std::hypot(gxPtr[p], gyPtr[p]);
            }
        }

        std::vector<int16_t> owners(count, -1);
        std::vector<std::vector<int16_t>> cands(count);
        for (size_t p = 0; p < count; p++) {
            int16_t best = -1;
            float bestW = 0.0f;
            for (int s = 0; s < nShots; s++) {
                float w = wBuf[(size_t)s * count + p];
                if (w > 0.0f) {
                    cands[p].push_back((int16_t)s);
                    if (w > bestW) {
                        bestW = w;
                        best = (int16_t)s;
                    }
                }
            }
            owners[p] = best;
        }

        const int dx4[4] = { -1, 1, 0, 0 };
        const int dy4[4] = { 0, 0, -1, 1 };
        int iters = std::max(8, std::min(60, iterations));

        for (int iter = 0; iter < iters; iter++) {
            for (int parity = 0; parity < 2; parity++) {
                for (int y = 0; y < seamH; y++) {
                    size_t row = (size_t)y * (size_t)seamW;
                    int xStart = (y + parity) & 1;
                    for (int x = xStart; x < seamW; x += 2) {
                        size_t p = row + (size_t)x;
                        const auto &cList = cands[p];
                        if (cList.size() < 2) continue;

                        int16_t bestOwner = owners[p];
                        float bestEnergy = 1e30f;

                        for (int16_t cand : cList) {
                            size_t cIdx = (size_t)cand;
                            size_t cp = cIdx * count + p;
                            float unary = (1.0f - std::min(1.0f, wBuf[cp])) * 0.09f;

                            float seamCost = 0.0f;
                            for (int d = 0; d < 4; d++) {
                                int nx = (x + dx4[d] + seamW) % seamW;
                                int ny = y + dy4[d];
                                if (ny < 0 || ny >= seamH) continue;
                                size_t np = (size_t)ny * (size_t)seamW + (size_t)nx;
                                int16_t nOwner = owners[np];
                                if (nOwner < 0 || nOwner == cand) continue;

                                size_t nIdx = (size_t)nOwner;
                                size_t aP = cIdx * count + p;
                                size_t bP = nIdx * count + p;
                                size_t aN = cIdx * count + np;
                                size_t bN = nIdx * count + np;

                                float diff = 0.0f;
                                if (wBuf[bP] > 0.0f) {
                                    float dr = std::abs(rgb[aP * 3]     - rgb[bP * 3]);
                                    float dg = std::abs(rgb[aP * 3 + 1] - rgb[bP * 3 + 1]);
                                    float db = std::abs(rgb[aP * 3 + 2] - rgb[bP * 3 + 2]);
                                    float edgePenalty = (gradMag[aP] + gradMag[bP]) * 0.65f;
                                    diff += (dr + dg + db) * 1.4f + edgePenalty;
                                } else {
                                    diff += 1.2f;
                                }

                                if (wBuf[aN] > 0.0f) {
                                    float dr = std::abs(rgb[aN * 3]     - rgb[bN * 3]);
                                    float dg = std::abs(rgb[aN * 3 + 1] - rgb[bN * 3 + 1]);
                                    float db = std::abs(rgb[aN * 3 + 2] - rgb[bN * 3 + 2]);
                                    float edgePenalty = (gradMag[aN] + gradMag[bN]) * 0.65f;
                                    diff += (dr + dg + db) * 1.4f + edgePenalty;
                                } else {
                                    diff += 1.2f;
                                }

                                seamCost += diff + 0.03f;
                            }

                            float total = unary + seamCost;
                            if (total < bestEnergy) {
                                bestEnergy = total;
                                bestOwner = cand;
                            }
                        }
                        owners[p] = bestOwner;
                    }
                }
            }
        }

        return [NSData dataWithBytes:owners.data() length:count * sizeof(int16_t)];
    } catch (...) {
        return nil;
    }
}

@end
