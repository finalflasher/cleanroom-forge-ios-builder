// Include OpenCV C++ headers FIRST before Foundation/UIKit to avoid Apple NO macro conflicts.
#ifdef __cplusplus
#undef NO
#import <opencv2/core.hpp>
#import <opencv2/imgproc.hpp>
#import <opencv2/photo.hpp>
#import <opencv2/features2d.hpp>
#import <opencv2/calib3d.hpp>
#import <opencv2/video/tracking.hpp>
#import <opencv2/stitching.hpp>
#import <opencv2/stitching/detail/matchers.hpp>
#import <opencv2/stitching/detail/motion_estimators.hpp>
#import <opencv2/stitching/detail/exposure_compensate.hpp>
#import <opencv2/stitching/detail/seam_finders.hpp>
#import <opencv2/stitching/detail/blenders.hpp>
#import <opencv2/stitching/detail/warpers.hpp>
#import <opencv2/stitching/detail/camera.hpp>
#import <vector>
#import <cmath>
#import <algorithm>
#import <numeric>
#endif

#import "OpenCVStitchBridge.h"

namespace {

struct GyroBasis {
    cv::Vec3d right;
    cv::Vec3d up;
    cv::Vec3d fwd;
    bool valid = false;
};

inline double clampDouble(double v, double lo, double hi) {
    return std::max(lo, std::min(hi, v));
}

inline cv::Vec3d normalizeVec(const cv::Vec3d &v) {
    double n = cv::norm(v);
    if (n < 1e-9) return cv::Vec3d(0, 0, 0);
    return v / n;
}

/// Exact right-handed SO(3) camera-to-world rotation matrix in CoreMotion frame (cols: right, -up, fwd).
inline cv::Mat gyroToCam2World(const GyroBasis &g) {
    cv::Mat R = cv::Mat::eye(3, 3, CV_64F);
    R.at<double>(0, 0) = g.right[0]; R.at<double>(0, 1) = -g.up[0]; R.at<double>(0, 2) = g.fwd[0];
    R.at<double>(1, 0) = g.right[1]; R.at<double>(1, 1) = -g.up[1]; R.at<double>(1, 2) = g.fwd[1];
    R.at<double>(2, 0) = g.right[2]; R.at<double>(2, 1) = -g.up[2]; R.at<double>(2, 2) = g.fwd[2];
    return R;
}

/// True 3D geodesic rotation angle (radians) between two SO(3) matrices (checks axis, roll, pitch & yaw).
inline double rotationGeodesicAngleRad(const cv::Mat &R1, const cv::Mat &R2) {
    cv::Mat A, B;
    R1.convertTo(A, CV_64F);
    R2.convertTo(B, CV_64F);
    cv::Mat dR = A.t() * B;
    double tr = dR.at<double>(0, 0) + dR.at<double>(1, 1) + dR.at<double>(2, 2);
    double c = clampDouble((tr - 1.0) * 0.5, -1.0, 1.0);
    return std::acos(c);
}

/// Projects any 3x3 matrix onto the nearest proper SO(3) rotation (det = +1) via SVD.
inline cv::Mat projectToSO3(const cv::Mat &M) {
    cv::Mat M64;
    M.convertTo(M64, CV_64F);
    cv::SVD svd(M64, cv::SVD::FULL_UV);
    cv::Mat R = svd.u * svd.vt;
    if (cv::determinant(R) < 0) {
        cv::Mat U = svd.u.clone();
        U.col(2) *= -1.0;
        R = U * svd.vt;
    }
    return R;
}

/// Extracts proper SO(3) relative rotation R_cv from homography H given approximate focal length.
inline bool homographyToRotation(const cv::Mat &H, double focal, double cx, double cy, cv::Mat &outR) {
    if (H.empty() || H.rows != 3 || H.cols != 3 || focal < 10.0) return false;
    cv::Mat H64;
    H.convertTo(H64, CV_64F);
    cv::Mat K = cv::Mat::eye(3, 3, CV_64F);
    K.at<double>(0, 0) = focal;
    K.at<double>(0, 2) = cx;
    K.at<double>(1, 1) = focal;
    K.at<double>(1, 2) = cy;
    cv::Mat Rraw = K.inv() * H64 * K;
    double det = cv::determinant(Rraw);
    if (!std::isfinite(det) || std::abs(det) < 1e-7) return false;
    double scale = std::cbrt(std::abs(det));
    if (det < 0) scale = -scale;
    Rraw /= scale;
    outR = projectToSO3(Rraw);
    return true;
}

struct BundleAttemptResult {
    bool ok = false;
    std::vector<int> indices;
    std::vector<cv::detail::CameraParams> cameras;
    double sharedFocal = 0.0;
    int statusCode = (int)cv::Stitcher::ERR_NEED_MORE_IMGS;
};

/// Runs connected-component filtering + HomographyBasedEstimator + BundleAdjusterRay,
/// then locks ONE shared median focal length across all shots and runs a final rotation-only refinement!
BundleAttemptResult tryBundleAdjustPass(
    std::vector<cv::detail::ImageFeatures> featuresCopy,
    std::vector<cv::detail::MatchesInfo> matchesCopy,
    double confThresh,
    double expectedWorkFocal
) {
    BundleAttemptResult res;
    res.indices = cv::detail::leaveBiggestComponent(featuresCopy, matchesCopy, (float)confThresh);
    if ((int)res.indices.size() < 2) {
        res.statusCode = (int)cv::Stitcher::ERR_NEED_MORE_IMGS;
        return res;
    }

    cv::Ptr<cv::detail::Estimator> estimator = cv::makePtr<cv::detail::HomographyBasedEstimator>();
    if (!(*estimator)(featuresCopy, matchesCopy, res.cameras)) {
        res.statusCode = (int)cv::Stitcher::ERR_HOMOGRAPHY_EST_FAIL;
        return res;
    }

    for (auto &cam : res.cameras) {
        cv::Mat R32;
        cam.R.convertTo(R32, CV_32F);
        cam.R = R32;
        cam.aspect = 1.0; // Lock square iPhone pixels
    }

    // Pass A: Estimate rotations + focal lengths
    cv::Ptr<cv::detail::BundleAdjusterBase> adjuster = cv::makePtr<cv::detail::BundleAdjusterRay>();
    adjuster->setConfThresh(confThresh);
    cv::Mat_<uchar> refineMask = cv::Mat::zeros(3, 3, CV_8U);
    refineMask(0, 0) = 1; // focal only
    adjuster->setRefinementMask(refineMask);

    if (!(*adjuster)(featuresCopy, matchesCopy, res.cameras)) {
        res.statusCode = (int)cv::Stitcher::ERR_CAMERA_PARAMS_ADJUST_FAIL;
        return res;
    }

    // Lock ONE single shared median focal length across all shots (same fixed iPhone lens -> zero scale mismatch on TVs/doors!)
    std::vector<double> focals;
    focals.reserve(res.cameras.size());
    for (const auto &cam : res.cameras) {
        double f = cam.focal;
        if (std::isfinite(f) && f >= expectedWorkFocal * 0.80 && f <= expectedWorkFocal * 1.24) {
            focals.push_back(f);
        }
    }
    double sharedF = expectedWorkFocal;
    if (!focals.empty()) {
        std::sort(focals.begin(), focals.end());
        sharedF = (focals.size() % 2 == 1)
            ? focals[focals.size() / 2]
            : (focals[focals.size() / 2 - 1] + focals[focals.size() / 2]) * 0.5;
    }
    res.sharedFocal = sharedF;

    for (auto &cam : res.cameras) {
        cam.focal = sharedF;
        cam.aspect = 1.0;
    }

    // Pass B: Rotation-only refinement with locked shared focal length (sub-pixel rotation lock!)
    cv::Ptr<cv::detail::BundleAdjusterBase> rotOnlyAdjuster = cv::makePtr<cv::detail::BundleAdjusterRay>();
    rotOnlyAdjuster->setConfThresh(confThresh);
    cv::Mat_<uchar> rotOnlyMask = cv::Mat::zeros(3, 3, CV_8U); // 0 -> refine rotations ONLY, keep focal locked
    rotOnlyAdjuster->setRefinementMask(rotOnlyMask);
    (*rotOnlyAdjuster)(featuresCopy, matchesCopy, res.cameras);

    res.ok = true;
    res.statusCode = (int)cv::Stitcher::OK;
    return res;
}

/// Applies smooth local DISOpticalFlow micro-warp in overlap regions to eliminate handheld indoor parallax
/// (snaps sharp door frames, TV edges, and wall paintings pixel-to-pixel before blending without bending interiors).
void alignFrameOverlapWithDISFlow(
    cv::Mat &imgWarped,
    cv::Mat &maskWarped,
    const cv::Point &corner,
    const cv::Rect &dstRoi,
    cv::Mat &flowCanvasGray,
    cv::Mat &flowCanvasMask,
    float flowScale,
    cv::Ptr<cv::DISOpticalFlow> &disFlow
) {
    try {
        if (imgWarped.empty() || maskWarped.empty() || !disFlow) return;

        int sx0 = (int)std::floor((corner.x - dstRoi.x) * flowScale);
        int sy0 = (int)std::floor((corner.y - dstRoi.y) * flowScale);
        int sw = std::max(8, (int)std::round(imgWarped.cols * flowScale));
        int sh = std::max(8, (int)std::round(imgWarped.rows * flowScale));

        cv::Rect fullRect(0, 0, flowCanvasGray.cols, flowCanvasGray.rows);
        cv::Rect targetRect(sx0, sy0, sw, sh);
        cv::Rect validRect = targetRect & fullRect;
        if (validRect.width < 16 || validRect.height < 16) return;

        cv::Mat curSmallBGR, curSmallGray, curSmallMask;
        cv::resize(imgWarped, curSmallBGR, cv::Size(sw, sh), 0, 0, cv::INTER_AREA);
        cv::cvtColor(curSmallBGR, curSmallGray, cv::COLOR_BGR2GRAY);
        cv::resize(maskWarped, curSmallMask, cv::Size(sw, sh), 0, 0, cv::INTER_NEAREST);

        cv::Rect srcCrop(validRect.x - sx0, validRect.y - sy0, validRect.width, validRect.height);
        cv::Mat refGrayROI = flowCanvasGray(validRect);
        cv::Mat refMaskROI = flowCanvasMask(validRect);
        cv::Mat curGrayROI = curSmallGray(srcCrop);
        cv::Mat curMaskROI = curSmallMask(srcCrop);

        cv::Mat overlapMask;
        cv::bitwise_and(refMaskROI, curMaskROI, overlapMask);
        int overlapPixels = cv::countNonZero(overlapMask);

        if (overlapPixels >= 256) {
            // Compute dense optical flow from current frame -> already-placed reference canvas
            cv::Mat flow;
            disFlow->calc(curGrayROI, refGrayROI, flow); // flow(y,x) = (dx, dy) such that ref(y+dy, x+dx) ≈ cur(y,x)

            std::vector<cv::Mat> flowCh(2);
            cv::split(flow, flowCh);

            // Clamp displacement to ±22px at full compose scale (prevents any tearing while fixing indoor wrist parallax)
            float maxDisp = 22.0f * flowScale;
            cv::threshold(flowCh[0], flowCh[0], maxDisp, maxDisp, cv::THRESH_TRUNC);
            cv::threshold(flowCh[0], flowCh[0], -maxDisp, -maxDisp, cv::THRESH_TOZERO);
            cv::threshold(flowCh[1], flowCh[1], maxDisp, maxDisp, cv::THRESH_TRUNC);
            cv::threshold(flowCh[1], flowCh[1], -maxDisp, -maxDisp, cv::THRESH_TOZERO);

            // Zero out flow outside overlap region, then smoothly diffuse/taper with Gaussian blur
            cv::Mat overlapF;
            overlapMask.convertTo(overlapF, CV_32F, 1.0 / 255.0);

            cv::Mat fullDx = cv::Mat::zeros(sh, sw, CV_32F);
            cv::Mat fullDy = cv::Mat::zeros(sh, sw, CV_32F);
            cv::Mat fullW  = cv::Mat::zeros(sh, sw, CV_32F);

            cv::multiply(flowCh[0], overlapF, fullDx(srcCrop));
            cv::multiply(flowCh[1], overlapF, fullDy(srcCrop));
            overlapF.copyTo(fullW(srcCrop));

            // Normalized Gaussian smoothing makes warp rock-solid & C∞ smooth across the frame boundary
            cv::GaussianBlur(fullDx, fullDx, cv::Size(0, 0), 10.0);
            cv::GaussianBlur(fullDy, fullDy, cv::Size(0, 0), 10.0);
            cv::GaussianBlur(fullW,  fullW,  cv::Size(0, 0), 10.0);

            // Softly taper to 0 far from overlap so straight interiors never bend
            cv::Mat denom = fullW + 0.35f;
            cv::divide(fullDx, denom, fullDx);
            cv::divide(fullDy, denom, fullDy);

            // Upscale displacement field to full compose resolution (remap pulls from source: src = dst - flow)
            cv::Mat dxFull, dyFull;
            cv::resize(fullDx, dxFull, imgWarped.size(), 0, 0, cv::INTER_LINEAR);
            cv::resize(fullDy, dyFull, imgWarped.size(), 0, 0, cv::INTER_LINEAR);
            float invScale = 1.0f / flowScale;
            dxFull *= invScale;
            dyFull *= invScale;

            cv::Mat mapX(imgWarped.rows, imgWarped.cols, CV_32F);
            cv::Mat mapY(imgWarped.rows, imgWarped.cols, CV_32F);
            for (int r = 0; r < imgWarped.rows; r++) {
                float *mx = mapX.ptr<float>(r);
                float *my = mapY.ptr<float>(r);
                const float *dx = dxFull.ptr<float>(r);
                const float *dy = dyFull.ptr<float>(r);
                for (int c = 0; c < imgWarped.cols; c++) {
                    mx[c] = (float)c - dx[c];
                    my[c] = (float)r - dy[c];
                }
            }

            cv::Mat remappedImg, remappedMask;
            cv::remap(imgWarped, remappedImg, mapX, mapY, cv::INTER_LINEAR, cv::BORDER_REFLECT);
            cv::remap(maskWarped, remappedMask, mapX, mapY, cv::INTER_NEAREST, cv::BORDER_CONSTANT, cv::Scalar(0));
            imgWarped = remappedImg;
            maskWarped = remappedMask;

            // Refresh downscaled gray/mask for updating reference canvas
            cv::resize(imgWarped, curSmallBGR, cv::Size(sw, sh), 0, 0, cv::INTER_AREA);
            cv::cvtColor(curSmallBGR, curSmallGray, cv::COLOR_BGR2GRAY);
            cv::resize(maskWarped, curSmallMask, cv::Size(sw, sh), 0, 0, cv::INTER_NEAREST);
        }

        // Paint newly aligned pixels into the running reference canvas where not yet covered
        cv::Mat newPixelsMask;
        cv::bitwise_and(curSmallMask(srcCrop), (refMaskROI == 0), newPixelsMask);
        curSmallGray(srcCrop).copyTo(refGrayROI, newPixelsMask);
        cv::bitwise_or(refMaskROI, curSmallMask(srcCrop), refMaskROI);
    } catch (...) {
        // Safe no-op fallback if optical flow encounters an edge case
    }
}

/// Runs the v12.1 Gyro-Stabilized + Parallax-Compensated OpenCV 5.1 Spherical Stitcher.
bool runGyroStabilizedDetailStitch(
    const std::vector<cv::Mat> &fullImgs,
    const std::vector<GyroBasis> &gyros,
    const std::vector<double> &hFovs,
    cv::Mat &outPanoBGR,
    cv::Mat &outValidMask,
    float &outWarpedScale,
    int &outRoiX,
    int &outRoiY,
    int &outStatusCode,
    StitchProgressBlock progressBlock
) {
    outWarpedScale = 0.0f;
    outRoiX = 0;
    outRoiY = 0;

    const int numImages = (int)fullImgs.size();
    if (numImages < 2) return false;

    auto report = [&](double pct, NSString *stage) {
        if (progressBlock) {
            progressBlock(pct, stage);
        }
    };

    const double workMegapix = 0.90;
    const double seamMegapix = 0.09;

    // 1. High-density rotation-invariant SIFT (3000 keypoints, 0.025 contrast) + CLAHE grayscale pre-pass
    report(0.14, @"1/6 Extracting SIFT features…");

    cv::Ptr<cv::Feature2D> finder = cv::SIFT::create(3000, 3, 0.025, 12.0, 1.6);
    std::vector<cv::detail::ImageFeatures> features(numImages);
    std::vector<cv::Size> fullSizes(numImages);
    std::vector<cv::Mat> seamImgs(numImages);

    double workScale = 1.0;
    double seamScale = 1.0;
    double composeScale = 1.0;
    bool workScaleSet = false;
    bool seamScaleSet = false;

    for (int i = 0; i < numImages; i++) {
        fullSizes[i] = fullImgs[i].size();
        if (!workScaleSet) {
            workScale = std::min(1.0, std::sqrt(workMegapix * 1e6 / fullImgs[i].size().area()));
            workScaleSet = true;
        }
        if (!seamScaleSet) {
            seamScale = std::min(1.0, std::sqrt(seamMegapix * 1e6 / fullImgs[i].size().area()));
            seamScaleSet = true;
        }

        cv::Mat workImg;
        if (workScale < 0.999) {
            cv::resize(fullImgs[i], workImg, cv::Size(), workScale, workScale, cv::INTER_LINEAR_EXACT);
        } else {
            workImg = fullImgs[i];
        }
        cv::Mat grayWork, claheWork;
        cv::cvtColor(workImg, grayWork, cv::COLOR_BGR2GRAY);
        static cv::Ptr<cv::CLAHE> clahe = cv::createCLAHE(2.5, cv::Size(8, 8));
        clahe->apply(grayWork, claheWork);
        cv::detail::computeImageFeatures(finder, claheWork, features[i]);
        features[i].img_idx = i;

        cv::resize(fullImgs[i], seamImgs[i], cv::Size(), seamScale, seamScale, cv::INTER_LINEAR_EXACT);
    }

    // 2. Build Gyro-Guided N×N Neighbor Match Mask
    report(0.28, @"2/6 Gyro-guided neighbor matching…");

    bool hasValidGyros = ((int)gyros.size() == numImages);
    if (hasValidGyros) {
        for (int i = 0; i < numImages; i++) {
            if (!gyros[i].valid) { hasValidGyros = false; break; }
        }
    }

    double avgHFov = 1.05;
    if ((int)hFovs.size() == numImages) {
        double s = 0.0;
        for (double v : hFovs) s += v;
        avgHFov = clampDouble(s / numImages, 0.5, 2.2);
    }
    const double maxPairAngleRad = std::min(2.20, std::max(1.52, avgHFov * 1.48));

    cv::Mat matchMaskMat(numImages, numImages, CV_8U, cv::Scalar(1));
    for (int i = 0; i < numImages; i++) {
        matchMaskMat.at<uchar>(i, i) = 0;
        if (hasValidGyros) {
            for (int j = i + 1; j < numImages; j++) {
                double dotF = clampDouble(gyros[i].fwd.dot(gyros[j].fwd), -1.0, 1.0);
                double ang = std::acos(dotF);
                uchar allowed = (ang <= maxPairAngleRad) ? 1 : 0;
                matchMaskMat.at<uchar>(i, j) = allowed;
                matchMaskMat.at<uchar>(j, i) = allowed;
            }
        }
    }

    cv::UMat matchMaskUMat;
    matchMaskMat.copyTo(matchMaskUMat);

    std::vector<cv::detail::MatchesInfo> pairwiseMatches;
    cv::Ptr<cv::detail::FeaturesMatcher> matcher = cv::makePtr<cv::detail::BestOf2NearestMatcher>(false, 0.30f);
    (*matcher)(features, pairwiseMatches, matchMaskUMat);
    matcher->collectGarbage();

    // 2b. Full 3D SO(3) Rotation-Matrix Gyro Consistency Filter (16 deg threshold)
    double workW = !features.empty() ? (double)features[0].img_size.width : 800.0;
    double workH = !features.empty() ? (double)features[0].img_size.height : 1066.0;
    double expectedWorkFocal = 0.5 * workW / std::tan(avgHFov * 0.5);

    std::vector<cv::Mat> gyroCam2World(numImages);
    if (hasValidGyros) {
        for (int i = 0; i < numImages; i++) {
            gyroCam2World[i] = gyroToCam2World(gyros[i]);
        }
        const double maxDiscrepancy3DRad = 16.0 * M_PI / 180.0;

        for (auto &m : pairwiseMatches) {
            if (m.src_img_idx < 0 || m.dst_img_idx < 0 || m.src_img_idx == m.dst_img_idx) continue;
            if (m.confidence <= 0.0 || m.H.empty()) continue;

            cv::Mat R_gyro_rel = gyroCam2World[m.dst_img_idx].t() * gyroCam2World[m.src_img_idx];
            cv::Mat R_cv;
            if (homographyToRotation(m.H, expectedWorkFocal, workW * 0.5, workH * 0.5, R_cv)) {
                double err3D = rotationGeodesicAngleRad(R_cv, R_gyro_rel);
                if (err3D > maxDiscrepancy3DRad) {
                    m.confidence = 0.0;
                    m.num_inliers = 0;
                    m.matches.clear();
                    m.inliers_mask.clear();
                    m.H = cv::Mat();
                }
            }
        }
    }

    // 3. 3-Pass Confidence Cascade (0.78 -> 0.54 -> 0.36) + Single Locked Shared Focal Length
    report(0.42, @"3/6 Locking shared focal & 3D poses…");

    double highConf = (numImages >= 10) ? 0.78 : 0.65;
    BundleAttemptResult best = tryBundleAdjustPass(features, pairwiseMatches, highConf, expectedWorkFocal);

    if (!best.ok || (int)best.indices.size() < numImages) {
        BundleAttemptResult second = tryBundleAdjustPass(features, pairwiseMatches, 0.54, expectedWorkFocal);
        if (second.ok && (!best.ok || second.indices.size() > best.indices.size())) {
            best = std::move(second);
        }
    }
    if (!best.ok || (int)best.indices.size() < numImages) {
        BundleAttemptResult third = tryBundleAdjustPass(features, pairwiseMatches, 0.36, expectedWorkFocal);
        if (third.ok && (!best.ok || third.indices.size() > best.indices.size())) {
            best = std::move(third);
        }
    }

    if ((!best.ok || best.indices.size() < 2) && !hasValidGyros) {
        outStatusCode = best.statusCode;
        return false;
    }

    std::vector<cv::Mat> usedFullImgs;
    std::vector<cv::Mat> usedSeamImgs;
    std::vector<cv::Size> usedFullSizes;
    std::vector<cv::detail::CameraParams> cameras;
    float warpedImageScale = (float)((best.ok && best.sharedFocal > 10.0) ? best.sharedFocal : expectedWorkFocal);

    if (hasValidGyros) {
        // Gravity-leveled OpenCV world rotations from hardware CoreMotion gyro
        cv::Vec3d sumHorizFwd(0, 0, 0);
        for (int i = 0; i < numImages; i++) {
            sumHorizFwd += cv::Vec3d(gyros[i].fwd[0], gyros[i].fwd[1], 0.0);
        }
        cv::Vec3d zAxis = (cv::norm(sumHorizFwd) > 1e-4) ? normalizeVec(sumHorizFwd) : cv::Vec3d(0, 1, 0);
        cv::Vec3d yAxis(0, 0, -1); // CoreMotion +Z (world up) -> OpenCV -Y
        cv::Vec3d xAxis = normalizeVec(yAxis.cross(zAxis));
        zAxis = normalizeVec(xAxis.cross(yAxis));

        cv::Mat R_cm2cv = cv::Mat::zeros(3, 3, CV_64F);
        R_cm2cv.at<double>(0, 0) = xAxis[0]; R_cm2cv.at<double>(0, 1) = xAxis[1]; R_cm2cv.at<double>(0, 2) = xAxis[2];
        R_cm2cv.at<double>(1, 0) = yAxis[0]; R_cm2cv.at<double>(1, 1) = yAxis[1]; R_cm2cv.at<double>(1, 2) = yAxis[2];
        R_cm2cv.at<double>(2, 0) = zAxis[0]; R_cm2cv.at<double>(2, 1) = zAxis[1]; R_cm2cv.at<double>(2, 2) = zAxis[2];

        std::vector<cv::Mat> R_gyro_cv(numImages);
        for (int i = 0; i < numImages; i++) {
            R_gyro_cv[i] = R_cm2cv * gyroCam2World[i];
        }

        // Map SIFT-solved cameras into the leveled gyro frame via robust 2-pass Kabsch/Procrustes alignment
        std::vector<int> solvedPos(numImages, -1);
        cv::Mat R_sift2cv = cv::Mat::eye(3, 3, CV_64F);
        bool hasSolved = (best.ok && best.indices.size() >= 2);

        if (hasSolved) {
            for (size_t pos = 0; pos < best.indices.size(); pos++) {
                solvedPos[best.indices[pos]] = (int)pos;
            }

            cv::Mat M = cv::Mat::zeros(3, 3, CV_64F);
            for (size_t pos = 0; pos < best.indices.size(); pos++) {
                int idx = best.indices[pos];
                cv::Mat R64;
                best.cameras[pos].R.convertTo(R64, CV_64F);
                M += R_gyro_cv[idx] * R64.t();
            }
            R_sift2cv = projectToSO3(M);

            cv::Mat M_inlier = cv::Mat::zeros(3, 3, CV_64F);
            int inlierCount = 0;
            for (size_t pos = 0; pos < best.indices.size(); pos++) {
                int idx = best.indices[pos];
                cv::Mat R64;
                best.cameras[pos].R.convertTo(R64, CV_64F);
                cv::Mat R_aligned = R_sift2cv * R64;
                if (rotationGeodesicAngleRad(R_aligned, R_gyro_cv[idx]) <= 14.0 * M_PI / 180.0) {
                    M_inlier += R_gyro_cv[idx] * R64.t();
                    inlierCount++;
                }
            }
            if (inlierCount >= 2) {
                R_sift2cv = projectToSO3(M_inlier);
            }
        }

        // Fuse ALL shots using the SINGLE LOCKED shared focal length!
        const double maxPoseDeviationRad = 18.0 * M_PI / 180.0;
        usedFullImgs.reserve(numImages);
        usedSeamImgs.reserve(numImages);
        usedFullSizes.reserve(numImages);
        cameras.reserve(numImages);

        for (int i = 0; i < numImages; i++) {
            usedFullImgs.push_back(fullImgs[i]);
            usedSeamImgs.push_back(seamImgs[i]);
            usedFullSizes.push_back(fullSizes[i]);

            cv::detail::CameraParams cam;
            cam.focal = warpedImageScale; // Single shared locked focal across all shots!
            cam.aspect = 1.0;
            cam.ppx = features[i].img_size.width * 0.5;
            cam.ppy = features[i].img_size.height * 0.5;
            cam.t = cv::Mat::zeros(3, 1, CV_32F);

            cv::Mat finalR64 = R_gyro_cv[i];
            if (hasSolved && solvedPos[i] >= 0) {
                int pos = solvedPos[i];
                cv::Mat R64;
                best.cameras[pos].R.convertTo(R64, CV_64F);
                cv::Mat R_aligned = R_sift2cv * R64;
                if (rotationGeodesicAngleRad(R_aligned, R_gyro_cv[i]) <= maxPoseDeviationRad) {
                    finalR64 = R_aligned;
                }
            }
            finalR64.convertTo(cam.R, CV_32F);
            cameras.push_back(cam);
        }
    } else {
        const std::vector<int> &indices = best.indices;
        cameras = std::move(best.cameras);
        for (size_t i = 0; i < indices.size(); i++) {
            int idx = indices[i];
            usedFullImgs.push_back(fullImgs[idx]);
            usedSeamImgs.push_back(seamImgs[idx]);
            usedFullSizes.push_back(fullSizes[idx]);
            cameras[i].focal = warpedImageScale; // Lock single shared focal!
        }

        std::vector<cv::Mat> rmats;
        for (const auto &cam : cameras) rmats.push_back(cam.R.clone());
        cv::detail::waveCorrect(rmats, cv::detail::WAVE_CORRECT_HORIZ);
        for (size_t i = 0; i < cameras.size(); i++) cameras[i].R = rmats[i];
    }

    const int nUsed = (int)usedFullImgs.size();

    // 4. Warp seam-scale images onto true Spherical projection
    report(0.54, @"4/6 Spherical warping frames…");

    const float seamWorkAspect = (float)(seamScale / workScale);
    cv::Ptr<cv::WarperCreator> warperCreator = cv::makePtr<cv::SphericalWarper>();
    cv::Ptr<cv::detail::RotationWarper> warper = warperCreator->create(warpedImageScale * seamWorkAspect);

    std::vector<cv::Point> corners(nUsed);
    std::vector<cv::UMat> masksWarped(nUsed);
    std::vector<cv::UMat> imagesWarped(nUsed);
    std::vector<cv::UMat> imagesWarpedF(nUsed);
    std::vector<cv::Size> sizes(nUsed);

    for (int i = 0; i < nUsed; i++) {
        cv::Mat_<float> K;
        cameras[i].K().convertTo(K, CV_32F);
        K(0, 0) *= seamWorkAspect; K(0, 2) *= seamWorkAspect;
        K(1, 1) *= seamWorkAspect; K(1, 2) *= seamWorkAspect;

        cv::UMat mask(usedSeamImgs[i].size(), CV_8U, cv::Scalar::all(255));
        corners[i] = warper->warp(usedSeamImgs[i], K, cameras[i].R, cv::INTER_LINEAR, cv::BORDER_REFLECT, imagesWarped[i]);
        sizes[i] = imagesWarped[i].size();
        warper->warp(mask, K, cameras[i].R, cv::INTER_NEAREST, cv::BORDER_CONSTANT, masksWarped[i]);
        imagesWarped[i].convertTo(imagesWarpedF[i], CV_32F);
    }

    // 5. Smooth Global Gain Compensation (zero dark smoky halos!) + Fast GraphCut Seam Finder (0.09 MP)
    report(0.68, @"5/6 Exposure & GraphCut seam routing…");

    cv::Ptr<cv::detail::ExposureCompensator> compensator =
        cv::makePtr<cv::detail::GainCompensator>(1);
    compensator->feed(corners, imagesWarped, masksWarped);

    cv::Ptr<cv::detail::SeamFinder> seamFinder =
        cv::makePtr<cv::detail::GraphCutSeamFinder>(cv::detail::GraphCutSeamFinderBase::COST_COLOR_GRAD);
    seamFinder->find(imagesWarpedF, corners, masksWarped);

    imagesWarped.clear();
    imagesWarpedF.clear();

    // 6. Full-Resolution Spherical Compositing + DISOpticalFlow Parallax Alignment + Crisp 2-Band Blending
    report(0.80, @"6/6 Parallax alignment & crisp blending…");

    composeScale = 1.0;
    double composeWorkAspect = composeScale / workScale;
    double estCanvasCirc = 2.0 * M_PI * (double)warpedImageScale * composeWorkAspect;
    if (estCanvasCirc > 8192.0) {
        double shrink = 8192.0 / estCanvasCirc;
        composeScale *= shrink;
        composeWorkAspect = composeScale / workScale;
    }

    float composeWarpedScale = warpedImageScale * (float)composeWorkAspect;
    warper = warperCreator->create(composeWarpedScale);

    std::vector<cv::Point> composeCorners(nUsed);
    std::vector<cv::Size> composeSizes(nUsed);
    for (int i = 0; i < nUsed; i++) {
        cameras[i].focal *= composeWorkAspect;
        cameras[i].ppx *= composeWorkAspect;
        cameras[i].ppy *= composeWorkAspect;

        cv::Size sz = usedFullSizes[i];
        if (std::abs(composeScale - 1.0) > 1e-3) {
            sz.width = cvRound(usedFullSizes[i].width * composeScale);
            sz.height = cvRound(usedFullSizes[i].height * composeScale);
        }
        cv::Mat K;
        cameras[i].K().convertTo(K, CV_32F);
        cv::Rect roi = warper->warpRoi(sz, K, cameras[i].R);
        composeCorners[i] = roi.tl();
        composeSizes[i] = roi.size();
    }

    cv::Rect dstRoi = cv::detail::resultRoi(composeCorners, composeSizes);
    if (dstRoi.width <= 32 || dstRoi.height <= 32 || dstRoi.width > 12000 || dstRoi.height > 8000) {
        outStatusCode = (int)cv::Stitcher::ERR_CAMERA_PARAMS_ADJUST_FAIL;
        return false;
    }

    // Crisp 2-band MultiBandBlender (eliminates blurry 60px double-ghosting while keeping seams invisible!)
    cv::Ptr<cv::detail::Blender> blender = cv::detail::Blender::createDefault(cv::detail::Blender::MULTI_BAND, false);
    if (auto *mb = dynamic_cast<cv::detail::MultiBandBlender *>(blender.get())) {
        mb->setNumBands(2);
    }
    blender->prepare(composeCorners, composeSizes);

    // Prepare fast 0.25x running reference canvas for DISOpticalFlow overlap parallax snapping
    const float flowScale = 0.25f;
    int flowCanvasW = std::max(16, (int)std::round(dstRoi.width * flowScale));
    int flowCanvasH = std::max(16, (int)std::round(dstRoi.height * flowScale));
    cv::Mat flowCanvasGray = cv::Mat::zeros(flowCanvasH, flowCanvasW, CV_8U);
    cv::Mat flowCanvasMask = cv::Mat::zeros(flowCanvasH, flowCanvasW, CV_8U);
    cv::Ptr<cv::DISOpticalFlow> disFlow = cv::DISOpticalFlow::create(cv::DISOpticalFlow::PRESET_FAST);
    disFlow->setFinestScale(1);
    disFlow->setGradientDescentIterations(16);

    cv::Mat dilateKernel = cv::getStructuringElement(cv::MORPH_ELLIPSE, cv::Size(3, 3));
    cv::Mat unionCoverage = cv::Mat::zeros(dstRoi.size(), CV_8U);
    cv::Mat dilatedMask, seamMask, maskWarped, imgWarped, imgWarpedS;

    for (int i = 0; i < nUsed; i++) {
        cv::Mat img;
        if (std::abs(composeScale - 1.0) > 1e-3) {
            cv::resize(usedFullImgs[i], img, cv::Size(), composeScale, composeScale, cv::INTER_LINEAR_EXACT);
        } else {
            img = usedFullImgs[i];
        }

        cv::Mat K;
        cameras[i].K().convertTo(K, CV_32F);
        warper->warp(img, K, cameras[i].R, cv::INTER_LINEAR, cv::BORDER_REFLECT, imgWarped);

        cv::Mat mask(img.size(), CV_8U, cv::Scalar::all(255));
        warper->warp(mask, K, cameras[i].R, cv::INTER_NEAREST, cv::BORDER_CONSTANT, maskWarped);

        compensator->apply(i, composeCorners[i], imgWarped, maskWarped);

        // Local DISOpticalFlow overlap micro-warp: snaps sharp doors, TVs & frames pixel-for-pixel!
        alignFrameOverlapWithDISFlow(
            imgWarped,
            maskWarped,
            composeCorners[i],
            dstRoi,
            flowCanvasGray,
            flowCanvasMask,
            flowScale,
            disFlow
        );

        cv::Point relTL = composeCorners[i] - dstRoi.tl();
        cv::Rect targetRect(relTL.x, relTL.y, maskWarped.cols, maskWarped.rows);
        cv::Rect validRect = targetRect & cv::Rect(0, 0, unionCoverage.cols, unionCoverage.rows);
        if (validRect.width > 0 && validRect.height > 0) {
            cv::Rect srcRect(validRect.x - relTL.x, validRect.y - relTL.y, validRect.width, validRect.height);
            cv::bitwise_or(unionCoverage(validRect), maskWarped(srcRect), unionCoverage(validRect));
        }

        imgWarped.convertTo(imgWarpedS, CV_16S);
        cv::dilate(masksWarped[i], dilatedMask, dilateKernel);
        cv::resize(dilatedMask, seamMask, maskWarped.size(), 0, 0, cv::INTER_LINEAR);
        cv::threshold(seamMask, seamMask, 1, 255, cv::THRESH_BINARY);
        maskWarped = seamMask & maskWarped;

        blender->feed(imgWarpedS, maskWarped, composeCorners[i]);
    }

    cv::Mat result16S, resultMask;
    blender->blend(result16S, resultMask);
    result16S.convertTo(outPanoBGR, CV_8U);

    // Heal any residual internal seam holes (zero black/navy staircase gaps!)
    if (!outPanoBGR.empty() && !resultMask.empty() && resultMask.size() == unionCoverage.size()) {
        cv::Mat seamHoles;
        cv::bitwise_and(unionCoverage, (resultMask == 0), seamHoles);
        if (cv::countNonZero(seamHoles) > 0) {
            cv::Mat inpainted;
            cv::inpaint(outPanoBGR, seamHoles, inpainted, 5.0, cv::INPAINT_TELEA);
            inpainted.copyTo(outPanoBGR, seamHoles);
        }
        cv::bitwise_or(resultMask, unionCoverage, outValidMask);
    } else if (!resultMask.empty()) {
        outValidMask = resultMask.clone();
    }

    if (outPanoBGR.empty()) {
        outStatusCode = (int)cv::Stitcher::ERR_CAMERA_PARAMS_ADJUST_FAIL;
        return false;
    }

    outWarpedScale = composeWarpedScale;
    outRoiX = dstRoi.x;
    outRoiY = dstRoi.y;
    outStatusCode = (int)cv::Stitcher::OK;
    return true;
}

} // anonymous namespace

@implementation OpenCVStitchBridge

+ (nullable NSData *)stitchAutoPanoramaWithRGBAFrames:(NSArray<NSData *> *)rgbaFrames
                                               widths:(NSArray<NSNumber *> *)widths
                                              heights:(NSArray<NSNumber *> *)heights
                                      gyroBasisFloats:(nullable NSData *)gyroBasisFloats
                                          hFovRadians:(nullable NSArray<NSNumber *> *)hFovRadians
                                             outWidth:(int *)outWidth
                                            outHeight:(int *)outHeight
                                       outWarpedScale:(float *)outWarpedScale
                                              outRoiX:(int *)outRoiX
                                              outRoiY:(int *)outRoiY
                                        outStatusCode:(int *)outStatusCode
                                        progressBlock:(nullable StitchProgressBlock)progressBlock {
    if (outWidth) { *outWidth = 0; }
    if (outHeight) { *outHeight = 0; }
    if (outWarpedScale) { *outWarpedScale = 0.0f; }
    if (outRoiX) { *outRoiX = 0; }
    if (outRoiY) { *outRoiY = 0; }
    if (outStatusCode) { *outStatusCode = -1; }

    NSUInteger n = rgbaFrames.count;
    if (n < 2 || widths.count != n || heights.count != n) { return nil; }

    try {
        std::vector<cv::Mat> imgs;
        std::vector<GyroBasis> gyros;
        std::vector<double> fovs;
        imgs.reserve(n);
        gyros.reserve(n);
        fovs.reserve(n);

        const float *gPtr = nullptr;
        if (gyroBasisFloats && gyroBasisFloats.length >= n * 9 * sizeof(float)) {
            gPtr = (const float *)gyroBasisFloats.bytes;
        }

        for (NSUInteger i = 0; i < n; i++) {
            int w = widths[i].intValue;
            int h = heights[i].intValue;
            NSData *d = rgbaFrames[i];
            if (w <= 0 || h <= 0 || d.length < (size_t)w * (size_t)h * 4) continue;
            cv::Mat rgba(h, w, CV_8UC4, (void *)d.bytes);
            cv::Mat bgr;
            cv::cvtColor(rgba, bgr, cv::COLOR_RGBA2BGR);
            imgs.push_back(bgr);

            GyroBasis gb;
            if (gPtr) {
                const float *p = gPtr + i * 9;
                gb.right = normalizeVec(cv::Vec3d(p[0], p[1], p[2]));
                gb.up    = normalizeVec(cv::Vec3d(p[3], p[4], p[5]));
                gb.fwd   = normalizeVec(cv::Vec3d(p[6], p[7], p[8]));
                gb.valid = (cv::norm(gb.fwd) > 0.5 && cv::norm(gb.up) > 0.5);
            }
            gyros.push_back(gb);

            double hf = (hFovRadians && i < hFovRadians.count) ? hFovRadians[i].doubleValue : 1.05;
            fovs.push_back(hf);
        }

        if (imgs.size() < 2) { return nil; }

        cv::Mat panoBGR, panoMask;
        float warpedScale = 0.0f;
        int roiX = 0;
        int roiY = 0;
        int statusCode = -1;

        bool ok = runGyroStabilizedDetailStitch(
            imgs, gyros, fovs, panoBGR, panoMask, warpedScale, roiX, roiY, statusCode, progressBlock
        );

        if (!ok || panoBGR.empty()) {
            if (progressBlock) {
                progressBlock(0.50, @"Fallback: OpenCV AutoStitch…");
            }
            cv::Ptr<cv::Stitcher> stitcher = cv::Stitcher::create(cv::Stitcher::PANORAMA);
            stitcher->setPanoConfidenceThresh(0.55);
            stitcher->setWaveCorrection(imgs.size() <= 6);
            stitcher->setRegistrationResol(0.65);
            stitcher->setSeamEstimationResol(0.09);
            stitcher->setCompositingResol(cv::Stitcher::ORIG_RESOL);

            cv::Stitcher::Status status = stitcher->stitch(imgs, panoBGR);
            statusCode = (int)status;
            if (status != cv::Stitcher::OK || panoBGR.empty()) {
                stitcher->setPanoConfidenceThresh(0.42);
                status = stitcher->stitch(imgs, panoBGR);
                statusCode = (int)status;
                if (status != cv::Stitcher::OK || panoBGR.empty()) {
                    if (outStatusCode) { *outStatusCode = statusCode; }
                    return nil;
                }
            }
            warpedScale = 0.0f;
            roiX = 0;
            roiY = 0;
        }

        if (outStatusCode) { *outStatusCode = statusCode; }

        cv::Mat panoRGBA;
        cv::cvtColor(panoBGR, panoRGBA, cv::COLOR_BGR2RGBA);
        if (!panoMask.empty() && panoMask.size() == panoRGBA.size()) {
            std::vector<cv::Mat> ch;
            cv::split(panoRGBA, ch);
            ch[3] = panoMask;
            cv::merge(ch, panoRGBA);
        }
        if (!panoRGBA.isContinuous()) {
            panoRGBA = panoRGBA.clone();
        }

        if (outWidth) { *outWidth = panoRGBA.cols; }
        if (outHeight) { *outHeight = panoRGBA.rows; }
        if (outWarpedScale) { *outWarpedScale = warpedScale; }
        if (outRoiX) { *outRoiX = roiX; }
        if (outRoiY) { *outRoiY = roiY; }

        size_t byteCount = (size_t)panoRGBA.cols * (size_t)panoRGBA.rows * 4;
        return [NSData dataWithBytes:panoRGBA.data length:byteCount];
    } catch (...) {
        return nil;
    }
}

@end
