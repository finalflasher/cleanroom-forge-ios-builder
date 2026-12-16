// Include OpenCV C++ headers FIRST before Foundation/UIKit to avoid Apple NO macro conflicts.
#ifdef __cplusplus
#undef NO
#import <opencv2/core.hpp>
#import <opencv2/imgproc.hpp>
#import <opencv2/photo.hpp>
#import <opencv2/features2d.hpp>
#import <opencv2/calib3d.hpp>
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

/// Computes exact 3D rotation angle (radians) between two gyro bases (coordinate-frame invariant).
inline double gyroRelativeAngleRad(const GyroBasis &a, const GyroBasis &b) {
    // R_a columns: [right_a, up_a, fwd_a], R_b columns: [right_b, up_b, fwd_b]
    // trace(R_a^T * R_b) = dot(r_a, r_b) + dot(u_a, u_b) + dot(f_a, f_b)
    double tr = a.right.dot(b.right) + a.up.dot(b.up) + a.fwd.dot(b.fwd);
    double c = clampDouble((tr - 1.0) * 0.5, -1.0, 1.0);
    return std::acos(c);
}

/// Extracts approximate pure rotation angle (radians) from a homography H given approximate focal length.
inline double homographyRotationAngleRad(const cv::Mat &H, double focal, double cx, double cy) {
    if (H.empty() || H.rows != 3 || H.cols != 3 || focal < 10.0) return -1.0;
    cv::Mat H64;
    H.convertTo(H64, CV_64F);
    cv::Mat K = cv::Mat::eye(3, 3, CV_64F);
    K.at<double>(0, 0) = focal;
    K.at<double>(0, 2) = cx;
    K.at<double>(1, 1) = focal;
    K.at<double>(1, 2) = cy;
    cv::Mat Rraw = K.inv() * H64 * K;
    double det = cv::determinant(Rraw);
    if (!std::isfinite(det) || std::abs(det) < 1e-7) return -1.0;
    double scale = std::cbrt(std::abs(det));
    if (det < 0) scale = -scale;
    Rraw /= scale;
    cv::SVD svd(Rraw, cv::SVD::FULL_UV);
    cv::Mat R = svd.u * svd.vt;
    if (cv::determinant(R) < 0) {
        cv::Mat U = svd.u.clone();
        U.col(2) *= -1.0;
        R = U * svd.vt;
    }
    double tr = R.at<double>(0, 0) + R.at<double>(1, 1) + R.at<double>(2, 2);
    double c = clampDouble((tr - 1.0) * 0.5, -1.0, 1.0);
    return std::acos(c);
}

/// Runs the Gyro-Stabilized OpenCV 5.1 detail pipeline. Returns true on success.
bool runGyroStabilizedDetailStitch(
    const std::vector<cv::Mat> &fullImgs,
    const std::vector<GyroBasis> &gyros,
    const std::vector<double> &hFovs,
    cv::Mat &outPanoBGR,
    int &outStatusCode,
    StitchProgressBlock progressBlock
) {
    const int numImages = (int)fullImgs.size();
    if (numImages < 2) return false;

    auto report = [&](double pct, NSString *stage) {
        if (progressBlock) {
            progressBlock(pct, stage);
        }
    };

    const double workMegapix = 0.65;
    const double seamMegapix = 0.30;
    const double composeMegapix = -1.0; // full resolution

    // 1. Scale working images & detect SIFT features (rotation-invariant for tilted shots)
    report(0.14, @"1/6 Extracting SIFT features…");

    cv::Ptr<cv::Feature2D> finder = cv::SIFT::create(1600);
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
        cv::detail::computeImageFeatures(finder, workImg, features[i]);
        features[i].img_idx = i;

        cv::resize(fullImgs[i], seamImgs[i], cv::Size(), seamScale, seamScale, cv::INTER_LINEAR_EXACT);
    }

    // 2. Build Gyro-Guided N×N Neighbor Match Mask (blocks false matches between non-overlapping/opposite shots!)
    report(0.28, @"2/6 Gyro-guided neighbor matching…");

    bool hasValidGyros = ((int)gyros.size() == numImages);
    if (hasValidGyros) {
        for (int i = 0; i < numImages; i++) {
            if (!gyros[i].valid) { hasValidGyros = false; break; }
        }
    }

    double avgHFov = 1.05; // ~60 deg default
    if ((int)hFovs.size() == numImages) {
        double s = 0.0;
        for (double v : hFovs) s += v;
        avgHFov = clampDouble(s / numImages, 0.5, 2.2);
    }
    // Allow pairs whose viewing directions are within 1.35 * max(FOV, 65 deg) so adjacent rows & diagonals always match,
    // while opposite walls / ceiling-to-floor false pairs are completely blocked!
    const double maxPairAngleRad = std::min(2.15, std::max(1.48, avgHFov * 1.45));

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

    // 2b. Gyro Relative-Rotation Consistency Filter:
    // Reject any homography match whose implied 3D rotation disagrees with the iPhone gyro by > 34 deg!
    // This eliminates repeating-texture (tiles, railings, ceiling) "hoch-poch" false matches!
    if (hasValidGyros && !features.empty()) {
        double workW = (double)features[0].img_size.width;
        double workH = (double)features[0].img_size.height;
        double expectedWorkFocal = 0.5 * workW / std::tan(avgHFov * 0.5);
        const double maxDiscrepancyRad = 34.0 * M_PI / 180.0;

        for (auto &m : pairwiseMatches) {
            if (m.src_img_idx < 0 || m.dst_img_idx < 0 || m.src_img_idx == m.dst_img_idx) continue;
            if (m.confidence <= 0.0 || m.H.empty()) continue;

            double gyroAng = gyroRelativeAngleRad(gyros[m.src_img_idx], gyros[m.dst_img_idx]);
            double cvAng = homographyRotationAngleRad(m.H, expectedWorkFocal, workW * 0.5, workH * 0.5);
            if (cvAng >= 0.0 && std::abs(cvAng - gyroAng) > maxDiscrepancyRad) {
                m.confidence = 0.0;
                m.num_inliers = 0;
                m.matches.clear();
                m.inliers_mask.clear();
                m.H = cv::Mat();
            }
        }
    }

    // 3. Keep largest consistent component & estimate 3D camera rotations
    report(0.42, @"3/6 3D Bundle Adjustment & Leveling…");

    const double confThresh = (numImages >= 10) ? 0.80 : 0.65;
    std::vector<int> indices = cv::detail::leaveBiggestComponent(features, pairwiseMatches, (float)confThresh);
    if ((int)indices.size() < 2) {
        outStatusCode = (int)cv::Stitcher::ERR_NEED_MORE_IMGS;
        return false;
    }

    std::vector<cv::Mat> usedFullImgs;
    std::vector<cv::Mat> usedSeamImgs;
    std::vector<cv::Size> usedFullSizes;
    std::vector<GyroBasis> usedGyros;
    usedFullImgs.reserve(indices.size());
    usedSeamImgs.reserve(indices.size());
    usedFullSizes.reserve(indices.size());
    usedGyros.reserve(indices.size());

    for (int idx : indices) {
        usedFullImgs.push_back(fullImgs[idx]);
        usedSeamImgs.push_back(seamImgs[idx]);
        usedFullSizes.push_back(fullSizes[idx]);
        if (hasValidGyros) usedGyros.push_back(gyros[idx]);
    }
    const int nUsed = (int)usedFullImgs.size();

    cv::Ptr<cv::detail::Estimator> estimator = cv::makePtr<cv::detail::HomographyBasedEstimator>();
    std::vector<cv::detail::CameraParams> cameras;
    if (!(*estimator)(features, pairwiseMatches, cameras)) {
        outStatusCode = (int)cv::Stitcher::ERR_HOMOGRAPHY_EST_FAIL;
        return false;
    }

    for (auto &cam : cameras) {
        cv::Mat R32;
        cam.R.convertTo(R32, CV_32F);
        cam.R = R32;
    }

    // Global 3D Bundle Adjustment (Ray) with strong confidence threshold
    cv::Ptr<cv::detail::BundleAdjusterBase> adjuster = cv::makePtr<cv::detail::BundleAdjusterRay>();
    adjuster->setConfThresh(confThresh);
    cv::Mat_<uchar> refineMask = cv::Mat::zeros(3, 3, CV_8U);
    refineMask(0, 0) = 1; // focal
    refineMask(0, 1) = 0; // skew off
    refineMask(0, 2) = 0; // ppx fixed
    refineMask(1, 1) = 1; // aspect
    refineMask(1, 2) = 0; // ppy fixed
    adjuster->setRefinementMask(refineMask);

    if (!(*adjuster)(features, pairwiseMatches, cameras)) {
        outStatusCode = (int)cv::Stitcher::ERR_CAMERA_PARAMS_ADJUST_FAIL;
        return false;
    }

    // Clamp focal lengths against wild outliers & compute median warped scale
    double expectedWorkFocal = 0.5 * (double)features[0].img_size.width / std::tan(avgHFov * 0.5);
    std::vector<double> focals;
    focals.reserve(nUsed);
    for (auto &cam : cameras) {
        if (!std::isfinite(cam.focal) || cam.focal < expectedWorkFocal * 0.45 || cam.focal > expectedWorkFocal * 2.1) {
            cam.focal = expectedWorkFocal;
        }
        focals.push_back(cam.focal);
    }
    std::sort(focals.begin(), focals.end());
    float warpedImageScale = (nUsed % 2 == 1)
        ? (float)focals[nUsed / 2]
        : (float)((focals[nUsed / 2 - 1] + focals[nUsed / 2]) * 0.5);

    // 3b. Gravity-Aligned Horizon Leveling (replaces fragile waveCorrect on multi-row tilted spheres!)
    if (hasValidGyros && (int)usedGyros.size() == nUsed) {
        cv::Vec3d sumWorldUp(0, 0, 0);
        cv::Vec3d sumWorldFwd(0, 0, 0);

        for (int i = 0; i < nUsed; i++) {
            cv::Mat R64;
            cameras[i].R.convertTo(R64, CV_64F);
            // World-up (0,0,1) expressed in OpenCV camera frame (+X right, +Y down, +Z forward):
            cv::Vec3d gCam(usedGyros[i].right[2], -usedGyros[i].up[2], usedGyros[i].fwd[2]);
            cv::Vec3d gWorld(
                R64.at<double>(0, 0) * gCam[0] + R64.at<double>(0, 1) * gCam[1] + R64.at<double>(0, 2) * gCam[2],
                R64.at<double>(1, 0) * gCam[0] + R64.at<double>(1, 1) * gCam[1] + R64.at<double>(1, 2) * gCam[2],
                R64.at<double>(2, 0) * gCam[0] + R64.at<double>(2, 1) * gCam[1] + R64.at<double>(2, 2) * gCam[2]
            );
            sumWorldUp += normalizeVec(gWorld);

            // Camera forward (0,0,1) in OpenCV world frame = 3rd column of R:
            cv::Vec3d fWorld(R64.at<double>(0, 2), R64.at<double>(1, 2), R64.at<double>(2, 2));
            sumWorldFwd += normalizeVec(fWorld);
        }

        cv::Vec3d uWorld = normalizeVec(sumWorldUp);
        if (cv::norm(uWorld) > 0.5) {
            cv::Vec3d yAxis = -uWorld; // OpenCV +Y points DOWN
            cv::Vec3d fHoriz = sumWorldFwd - sumWorldFwd.dot(uWorld) * uWorld;
            if (cv::norm(fHoriz) < 1e-4) {
                cv::Mat R0;
                cameras[0].R.convertTo(R0, CV_64F);
                cv::Vec3d f0(R0.at<double>(0, 2), R0.at<double>(1, 2), R0.at<double>(2, 2));
                fHoriz = f0 - f0.dot(uWorld) * uWorld;
                if (cv::norm(fHoriz) < 1e-4) fHoriz = cv::Vec3d(0, 0, 1);
            }
            cv::Vec3d zAxis = normalizeVec(fHoriz);
            cv::Vec3d xAxis = normalizeVec(yAxis.cross(zAxis));
            zAxis = normalizeVec(xAxis.cross(yAxis));

            cv::Mat Rlevel = cv::Mat::zeros(3, 3, CV_64F);
            Rlevel.at<double>(0, 0) = xAxis[0]; Rlevel.at<double>(0, 1) = xAxis[1]; Rlevel.at<double>(0, 2) = xAxis[2];
            Rlevel.at<double>(1, 0) = yAxis[0]; Rlevel.at<double>(1, 1) = yAxis[1]; Rlevel.at<double>(1, 2) = yAxis[2];
            Rlevel.at<double>(2, 0) = zAxis[0]; Rlevel.at<double>(2, 1) = zAxis[1]; Rlevel.at<double>(2, 2) = zAxis[2];
            cv::Mat Rlevel32;
            Rlevel.convertTo(Rlevel32, CV_32F);
            for (int i = 0; i < nUsed; i++) {
                cameras[i].R = Rlevel32 * cameras[i].R;
            }
        }
    } else {
        std::vector<cv::Mat> rmats;
        for (const auto &cam : cameras) rmats.push_back(cam.R.clone());
        cv::detail::waveCorrect(rmats, cv::detail::WAVE_CORRECT_HORIZ);
        for (int i = 0; i < nUsed; i++) cameras[i].R = rmats[i];
    }

    // 4. Warp seam-scale images onto true Spherical projection
    report(0.56, @"4/6 Spherical warping frames…");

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

    // 5. Exposure Compensation + GraphCut Seam Optimization
    report(0.70, @"5/6 Exposure & GraphCut seams…");

    cv::Ptr<cv::detail::ExposureCompensator> compensator =
        cv::detail::ExposureCompensator::createDefault(cv::detail::ExposureCompensator::GAIN);
    compensator->feed(corners, imagesWarped, masksWarped);

    cv::Ptr<cv::detail::SeamFinder> seamFinder =
        cv::makePtr<cv::detail::GraphCutSeamFinder>(cv::detail::GraphCutSeamFinderBase::COST_COLOR_GRAD);
    seamFinder->find(imagesWarpedF, corners, masksWarped);

    imagesWarped.clear();
    imagesWarpedF.clear();

    // 6. Full-Resolution Spherical Compositing + Multi-Band Blending
    report(0.84, @"6/6 Multi-band seamless blending…");

    if (composeMegapix > 0) {
        composeScale = std::min(1.0, std::sqrt(composeMegapix * 1e6 / usedFullSizes[0].area()));
    } else {
        composeScale = 1.0;
    }

    // Guard against huge output canvas on iOS memory budget (cap total canvas width <= 8192 px)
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

    cv::Ptr<cv::detail::Blender> blender = cv::detail::Blender::createDefault(cv::detail::Blender::MULTI_BAND, false);
    if (auto *mb = dynamic_cast<cv::detail::MultiBandBlender *>(blender.get())) {
        float blendWidth = std::sqrt((float)dstRoi.size().area()) * 5.0f / 100.0f;
        int bands = std::max(1, std::min(5, (int)(std::ceil(std::log(std::max(2.0f, blendWidth)) / std::log(2.0)) - 1.0)));
        mb->setNumBands(bands);
    }
    blender->prepare(composeCorners, composeSizes);

    cv::Mat dilateKernel = cv::getStructuringElement(cv::MORPH_ELLIPSE, cv::Size(7, 7));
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

        // Track full union of all warped input coverage so we can detect & heal any internal seam gaps!
        cv::Point relTL = composeCorners[i] - dstRoi.tl();
        cv::Rect targetRect(relTL.x, relTL.y, maskWarped.cols, maskWarped.rows);
        cv::Rect validRect = targetRect & cv::Rect(0, 0, unionCoverage.cols, unionCoverage.rows);
        if (validRect.width > 0 && validRect.height > 0) {
            cv::Rect srcRect(validRect.x - relTL.x, validRect.y - relTL.y, validRect.width, validRect.height);
            cv::bitwise_or(unionCoverage(validRect), maskWarped(srcRect), unionCoverage(validRect));
        }

        compensator->apply(i, composeCorners[i], imgWarped, maskWarped);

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

    // Heal any residual internal seam gaps (pixels covered by unionCoverage where blend mask dropped to 0)
    if (!outPanoBGR.empty() && !resultMask.empty() && resultMask.size() == unionCoverage.size()) {
        cv::Mat seamHoles;
        cv::bitwise_and(unionCoverage, (resultMask == 0), seamHoles);
        if (cv::countNonZero(seamHoles) > 0) {
            cv::Mat inpainted;
            cv::inpaint(outPanoBGR, seamHoles, inpainted, 5.0, cv::INPAINT_TELEA);
            inpainted.copyTo(outPanoBGR, seamHoles);
        }
    }

    if (outPanoBGR.empty()) {
        outStatusCode = (int)cv::Stitcher::ERR_CAMERA_PARAMS_ADJUST_FAIL;
        return false;
    }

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
                                       outStatusCode:(int *)outStatusCode
                                        progressBlock:(nullable StitchProgressBlock)progressBlock {
    if (outWidth) { *outWidth = 0; }
    if (outHeight) { *outHeight = 0; }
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

        cv::Mat panoBGR;
        int statusCode = -1;

        // Primary: Gyro-Stabilized SIFT + Neighbor-Masked + Gravity-Leveled Spherical Pipeline
        bool ok = runGyroStabilizedDetailStitch(imgs, gyros, fovs, panoBGR, statusCode, progressBlock);

        // Fallback: Standard cv::Stitcher::PANORAMA (wave correction OFF for multi-row stability)
        if (!ok || panoBGR.empty()) {
            if (progressBlock) {
                progressBlock(0.50, @"Fallback: OpenCV AutoStitch…");
            }
            cv::Ptr<cv::Stitcher> stitcher = cv::Stitcher::create(cv::Stitcher::PANORAMA);
            stitcher->setPanoConfidenceThresh(0.60);
            stitcher->setWaveCorrection(imgs.size() <= 6);
            stitcher->setRegistrationResol(0.6);
            stitcher->setSeamEstimationResol(0.15);
            stitcher->setCompositingResol(cv::Stitcher::ORIG_RESOL);

            cv::Stitcher::Status status = stitcher->stitch(imgs, panoBGR);
            statusCode = (int)status;
            if (status != cv::Stitcher::OK || panoBGR.empty()) {
                stitcher->setPanoConfidenceThresh(0.45);
                status = stitcher->stitch(imgs, panoBGR);
                statusCode = (int)status;
                if (status != cv::Stitcher::OK || panoBGR.empty()) {
                    if (outStatusCode) { *outStatusCode = statusCode; }
                    return nil;
                }
            }
        }

        if (outStatusCode) { *outStatusCode = statusCode; }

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
        double scale = std::cbrt(std::abs(det));
        if (det < 0) { scale = -scale; }
        Rraw /= scale;

        cv::SVD svd(Rraw, cv::SVD::FULL_UV);
        cv::Mat R = svd.u * svd.vt;
        if (cv::determinant(R) < 0) {
            cv::Mat U = svd.u.clone();
            U.col(2) *= -1.0;
            R = U * svd.vt;
        }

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
