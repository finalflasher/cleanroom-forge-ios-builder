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

struct BundleAttemptResult {
    bool ok = false;
    std::vector<int> indices;
    std::vector<cv::detail::CameraParams> cameras;
    int statusCode = (int)cv::Stitcher::ERR_NEED_MORE_IMGS;
};

/// Runs connected-component filtering + HomographyBasedEstimator + BundleAdjusterRay at a given confidence threshold.
BundleAttemptResult tryBundleAdjustPass(
    std::vector<cv::detail::ImageFeatures> featuresCopy,
    std::vector<cv::detail::MatchesInfo> matchesCopy,
    double confThresh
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
        cam.aspect = 1.0; // Lock square iPhone pixels to prevent tilted stretch distortion
    }

    cv::Ptr<cv::detail::BundleAdjusterBase> adjuster = cv::makePtr<cv::detail::BundleAdjusterRay>();
    adjuster->setConfThresh(confThresh);
    cv::Mat_<uchar> refineMask = cv::Mat::zeros(3, 3, CV_8U);
    refineMask(0, 0) = 1; // focal only (aspect=1, skew=0, principal point fixed -> zero tilted shear/stretch!)
    adjuster->setRefinementMask(refineMask);

    if (!(*adjuster)(featuresCopy, matchesCopy, res.cameras)) {
        res.statusCode = (int)cv::Stitcher::ERR_CAMERA_PARAMS_ADJUST_FAIL;
        return res;
    }

    res.ok = true;
    res.statusCode = (int)cv::Stitcher::OK;
    return res;
}

/// Runs the v10.0 Arbitrary-Tilt Gyro-Stabilized OpenCV 5.1 Spherical Stitcher.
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

    const double workMegapix = 0.72;
    const double seamMegapix = 0.14;

    // 1. High-density rotation-invariant SIFT (2200 keypoints, 0.03 contrast) for tilted & low-contrast walls/ceilings
    report(0.14, @"1/6 Extracting SIFT features…");

    cv::Ptr<cv::Feature2D> finder = cv::SIFT::create(2200, 3, 0.03, 12.0, 1.6);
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

    // 2b. 3D Gyro Relative-Rotation Consistency Filter (rejects false matches > 34 deg off from hardware gyro!)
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

    // 3. Two-Pass Confidence Cascade (0.78 -> 0.55) to maximize tilted-shot inclusion without sacrificing rigidity!
    report(0.42, @"3/6 3D Bundle Adjustment & Leveling…");

    double highConf = (numImages >= 10) ? 0.78 : 0.65;
    BundleAttemptResult best = tryBundleAdjustPass(features, pairwiseMatches, highConf);

    if (!best.ok || (int)best.indices.size() < (int)std::ceil(numImages * 0.80)) {
        BundleAttemptResult second = tryBundleAdjustPass(features, pairwiseMatches, 0.52);
        if (second.ok && (!best.ok || second.indices.size() > best.indices.size())) {
            best = std::move(second);
        }
    }

    if (!best.ok || best.indices.size() < 2) {
        outStatusCode = best.statusCode;
        return false;
    }

    const std::vector<int> &indices = best.indices;
    std::vector<cv::detail::CameraParams> cameras = std::move(best.cameras);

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

    // Tight Focal-Length Regularization (same physical iPhone lens -> prevents tilted stretch/warping!)
    double expectedWorkFocal = 0.5 * (double)features[0].img_size.width / std::tan(avgHFov * 0.5);
    std::vector<double> focals;
    focals.reserve(nUsed);
    for (auto &cam : cameras) {
        if (!std::isfinite(cam.focal) || cam.focal < expectedWorkFocal * 0.72 || cam.focal > expectedWorkFocal * 1.38) {
            cam.focal = expectedWorkFocal;
        }
        focals.push_back(cam.focal);
    }
    std::sort(focals.begin(), focals.end());
    float warpedImageScale = (nUsed % 2 == 1)
        ? (float)focals[nUsed / 2]
        : (float)((focals[nUsed / 2 - 1] + focals[nUsed / 2]) * 0.5);

    // 3b. Gravity-Aligned Horizon Leveling (zero wave-twist on arbitrary-tilt spheres!)
    if (hasValidGyros && (int)usedGyros.size() == nUsed) {
        cv::Vec3d sumWorldUp(0, 0, 0);
        cv::Vec3d sumWorldFwd(0, 0, 0);

        for (int i = 0; i < nUsed; i++) {
            cv::Mat R64;
            cameras[i].R.convertTo(R64, CV_64F);
            cv::Vec3d gCam(usedGyros[i].right[2], -usedGyros[i].up[2], usedGyros[i].fwd[2]);
            cv::Vec3d gWorld(
                R64.at<double>(0, 0) * gCam[0] + R64.at<double>(0, 1) * gCam[1] + R64.at<double>(0, 2) * gCam[2],
                R64.at<double>(1, 0) * gCam[0] + R64.at<double>(1, 1) * gCam[1] + R64.at<double>(1, 2) * gCam[2],
                R64.at<double>(2, 0) * gCam[0] + R64.at<double>(2, 1) * gCam[1] + R64.at<double>(2, 2) * gCam[2]
            );
            sumWorldUp += normalizeVec(gWorld);

            cv::Vec3d fWorld(R64.at<double>(0, 2), R64.at<double>(1, 2), R64.at<double>(2, 2));
            sumWorldFwd += normalizeVec(fWorld);
        }

        cv::Vec3d uWorld = normalizeVec(sumWorldUp);
        if (cv::norm(uWorld) > 0.5) {
            cv::Vec3d yAxis = -uWorld;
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

    // 5. Smooth Global Exposure Compensation (zero bulb halos) + Fast Deterministic DP Seam Finder
    // (Prevents exponential Max-Flow GraphCut hangs on dense 22-shot spheres while keeping ghost-free seams!)
    report(0.70, @"5/6 Exposure & smart seam finding…");

    cv::Ptr<cv::detail::ExposureCompensator> compensator =
        cv::detail::ExposureCompensator::createDefault(cv::detail::ExposureCompensator::GAIN);
    compensator->feed(corners, imagesWarped, masksWarped);

    cv::Ptr<cv::detail::SeamFinder> seamFinder =
        cv::makePtr<cv::detail::DpSeamFinder>(cv::detail::DpSeamFinder::COLOR_GRAD);
    seamFinder->find(imagesWarpedF, corners, masksWarped);

    imagesWarped.clear();
    imagesWarpedF.clear();

    // 6. Full-Resolution Spherical Compositing + Multi-Band Blending + Seam-Hole Inpainting
    report(0.84, @"6/6 Multi-band seamless blending…");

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

    // Heal any residual internal seam holes (zero black/navy staircase gaps!)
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

        bool ok = runGyroStabilizedDetailStitch(imgs, gyros, fovs, panoBGR, statusCode, progressBlock);

        if (!ok || panoBGR.empty()) {
            if (progressBlock) {
                progressBlock(0.50, @"Fallback: OpenCV AutoStitch…");
            }
            cv::Ptr<cv::Stitcher> stitcher = cv::Stitcher::create(cv::Stitcher::PANORAMA);
            stitcher->setPanoConfidenceThresh(0.55);
            stitcher->setWaveCorrection(imgs.size() <= 6);
            stitcher->setRegistrationResol(0.65);
            stitcher->setSeamEstimationResol(0.25);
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

@end
