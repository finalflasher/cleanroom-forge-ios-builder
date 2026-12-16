// Include OpenCV C++ headers FIRST before Foundation/UIKit to avoid Apple NO macro conflicts.
#ifdef __cplusplus
#undef NO
#import <opencv2/core.hpp>
#import <opencv2/imgproc.hpp>
#import <opencv2/features2d.hpp>
#import <opencv2/calib3d.hpp>
#import <vector>
#import <cmath>
#import <algorithm>
#endif

#import "OpenCVStitchBridge.h"

@implementation OpenCVStitchBridge

+ (nullable NSData *)computeHomographyFromGray:(NSData *)targetGray
                                      toRefGray:(NSData *)refGray
                                          width:(int)width
                                         height:(int)height
                                    targetMask:(NSData *)targetMask
                                       refMask:(NSData *)refMask
                                  outInlierCount:(int *)outInlierCount {
    if (outInlierCount) { *outInlierCount = 0; }
    if (width < 32 || height < 32) { return nil; }
    size_t expected = (size_t)width * (size_t)height;
    if (targetGray.length < expected || refGray.length < expected ||
        targetMask.length < expected || refMask.length < expected) {
        return nil;
    }

    try {
        cv::Mat imgTgt(height, width, CV_8UC1, (void *)targetGray.bytes);
        cv::Mat imgRef(height, width, CV_8UC1, (void *)refGray.bytes);
        cv::Mat maskTgt(height, width, CV_8UC1, (void *)targetMask.bytes);
        cv::Mat maskRef(height, width, CV_8UC1, (void *)refMask.bytes);

        cv::Ptr<cv::CLAHE> clahe = cv::createCLAHE(2.5, cv::Size(8, 8));
        cv::Mat eqTgt, eqRef;
        clahe->apply(imgTgt, eqTgt);
        clahe->apply(imgRef, eqRef);

        cv::Mat kernel = cv::getStructuringElement(cv::MORPH_RECT, cv::Size(5, 5));
        cv::Mat safeTgtMask, safeRefMask;
        cv::erode(maskTgt, safeTgtMask, kernel);
        cv::erode(maskRef, safeRefMask, kernel);

        std::vector<cv::KeyPoint> kpTgt, kpRef;
        cv::Mat descTgt, descRef;

        cv::Ptr<cv::SIFT> sift = cv::SIFT::create(1600, 3, 0.03, 12.0, 1.6);
        sift->detectAndCompute(eqTgt, safeTgtMask, kpTgt, descTgt);
        sift->detectAndCompute(eqRef, safeRefMask, kpRef, descRef);

        int normType = cv::NORM_L2;

        if (kpTgt.size() < 20 || kpRef.size() < 20 || descTgt.empty() || descRef.empty()) {
            kpTgt.clear();
            kpRef.clear();
            cv::Ptr<cv::ORB> orb = cv::ORB::create(2000, 1.2f, 8, 15, 0, 2, cv::ORB::HARRIS_SCORE, 31, 10);
            orb->detectAndCompute(eqTgt, safeTgtMask, kpTgt, descTgt);
            orb->detectAndCompute(eqRef, safeRefMask, kpRef, descRef);
            normType = cv::NORM_HAMMING;
        }

        if (kpTgt.size() < 12 || kpRef.size() < 12 || descTgt.empty() || descRef.empty()) {
            return nil;
        }

        cv::BFMatcher matcher(normType, false);
        std::vector<std::vector<cv::DMatch>> knnMatches;
        matcher.knnMatch(descTgt, descRef, knnMatches, 2);

        std::vector<cv::Point2f> ptsTgt;
        std::vector<cv::Point2f> ptsRef;
        ptsTgt.reserve(knnMatches.size());
        ptsRef.reserve(knnMatches.size());

        float maxDisp = std::max((float)width, (float)height) * 0.18f;

        for (const auto &pair : knnMatches) {
            if (pair.size() < 2) continue;
            if (pair[0].distance < 0.75f * pair[1].distance) {
                const cv::Point2f &ptT = kpTgt[pair[0].queryIdx].pt;
                const cv::Point2f &ptR = kpRef[pair[0].trainIdx].pt;
                float dx = ptT.x - ptR.x;
                float dy = ptT.y - ptR.y;
                if (std::hypot(dx, dy) <= maxDisp) {
                    ptsTgt.push_back(ptT);
                    ptsRef.push_back(ptR);
                }
            }
        }

        if (ptsTgt.size() < 10) {
            return nil;
        }

        cv::Mat inlierMask;
        cv::Mat H = cv::findHomography(ptsTgt, ptsRef, cv::USAC_MAGSAC, 2.8, inlierMask, 2000, 0.995);
        if (H.empty() || H.rows != 3 || H.cols != 3) {
            H = cv::findHomography(ptsTgt, ptsRef, cv::RANSAC, 3.0, inlierMask);
        }
        if (H.empty() || H.rows != 3 || H.cols != 3) {
            return nil;
        }

        int inliers = cv::countNonZero(inlierMask);
        if (outInlierCount) { *outInlierCount = inliers; }
        if (inliers < 10) {
            return nil;
        }

        cv::Mat H64;
        H.convertTo(H64, CV_64F);
        double h22 = H64.at<double>(2, 2);
        if (std::abs(h22) < 1e-6) { return nil; }
        H64 /= h22;

        double det = H64.at<double>(0, 0) * H64.at<double>(1, 1) - H64.at<double>(0, 1) * H64.at<double>(1, 0);
        if (det < 0.65 || det > 1.50) {
            return nil;
        }

        float outFloats[9];
        for (int r = 0; r < 3; r++) {
            for (int c = 0; c < 3; c++) {
                outFloats[r * 3 + c] = (float)H64.at<double>(r, c);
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

        // 1. Compute log-luminance & Sobel gradient magnitude per shot using OpenCV C++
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

        // 2. Initialize Voronoi owners & compact candidate lists per pixel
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

        // 3. 40-Pass Red-Black Checkerboard Graph-Cut Energy Minimization
        // Strongly penalizes cutting through sharp edges (doors, rods, light bulbs) and color mismatches!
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
                            // Mild center-preference unary term (keeps seams inside overlap without forcing bad cuts)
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
                                    // Photometric color diff + Sobel structural edge penalty!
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
