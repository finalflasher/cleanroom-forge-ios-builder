// Include OpenCV C++ headers FIRST before Foundation/UIKit to avoid Apple NO macro conflicts.
#ifdef __cplusplus
#undef NO
#import <opencv2/core.hpp>
#import <opencv2/imgproc.hpp>
#import <opencv2/photo.hpp>
#import <opencv2/features2d.hpp>
#import <opencv2/calib3d.hpp>
#import <opencv2/video/tracking.hpp>
#ifdef HAVE_LIBPANO13
// Direct C declarations into statically linked libpano13.a (avoids filter.h min/max macro pollution with Apple simd/Metal/C++ std)
extern "C" {
int radial(double x_dest, double y_dest, double *x_src, double *y_src, void *params);
int lmdif(int m, int n, double x[], double fvec[],
          double ftol, double xtol, double gtol, int maxfev, double epsfcn,
          double diag[], int mode, double factor, int nprint, int *info,
          int *nfev, double fjac[], int ldfjac, int ipvt[], double qtf[],
          double wa1[], double wa2[], double wa3[], double wa4[]);
}
#endif
// v12.5.0: Zero-wobble pipeline (no pixel-bending optical flow; uses Edge-Barrier + Depth Anything V2 GraphCut)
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
#import <atomic>

static std::atomic<bool> g_cancelStitch{false};
#import <cstring>
#import <algorithm>
#import <numeric>
#import <map>
#endif

#import "OpenCVStitchBridge.h"
#import <Vision/Vision.h>
#import <CoreGraphics/CoreGraphics.h>
#import <os/proc.h>

namespace {

struct GyroBasis {
    cv::Vec3d right;
    cv::Vec3d up;
    cv::Vec3d fwd;
    bool valid = false;
};

struct VisionPairH {
    int srcIdx;
    int dstIdx;
    cv::Mat H; // 3x3 CV_64F in visionWorkWidth x visionWorkHeight coords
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

/// Injects gyro-validated Apple Vision AI pairwise homographies into the SIFT match graph
/// whenever SIFT confidence is weak (< 0.60) on smooth indoor walls, ceilings, or dark doors.
void injectVisionAIHomographies(
    const std::vector<VisionPairH> &visionPairs,
    int visionW,
    int visionH,
    std::vector<cv::detail::ImageFeatures> &features,
    std::vector<cv::detail::MatchesInfo> &pairwiseMatches,
    const std::vector<cv::Mat> &gyroCam2World,
    bool hasValidGyros,
    double expectedWorkFocal
) {
    if (visionPairs.empty() || visionW <= 0 || visionH <= 0 || features.empty()) return;
    const int numImages = (int)features.size();
    const double workW = (double)features[0].img_size.width;
    const double workH = (double)features[0].img_size.height;
    const double sx = workW / (double)visionW;
    const double sy = workH / (double)visionH;

    cv::Mat S = cv::Mat::eye(3, 3, CV_64F);
    S.at<double>(0, 0) = sx;
    S.at<double>(1, 1) = sy;
    cv::Mat Sinv = cv::Mat::eye(3, 3, CV_64F);
    Sinv.at<double>(0, 0) = 1.0 / sx;
    Sinv.at<double>(1, 1) = 1.0 / sy;

    const double maxDiscrepancy3DRad = 12.0 * M_PI / 180.0;

    for (const auto &vp : visionPairs) {
        if (vp.srcIdx < 0 || vp.srcIdx >= numImages || vp.dstIdx < 0 || vp.dstIdx >= numImages) continue;
        if (vp.srcIdx == vp.dstIdx) continue;

        cv::Mat Hwork = S * vp.H * Sinv;
        double h22 = Hwork.at<double>(2, 2);
        if (!std::isfinite(h22) || std::abs(h22) < 1e-7) continue;
        Hwork /= h22;

        // Convert top-left Hwork -> image-centered Hcentered (OpenCV MatchesInfo::H convention: cx=0, cy=0)
        cv::Mat T = cv::Mat::eye(3, 3, CV_64F);
        T.at<double>(0, 2) = workW * 0.5;
        T.at<double>(1, 2) = workH * 0.5;
        cv::Mat Tinv = cv::Mat::eye(3, 3, CV_64F);
        Tinv.at<double>(0, 2) = -workW * 0.5;
        Tinv.at<double>(1, 2) = -workH * 0.5;
        cv::Mat Hcentered = Tinv * Hwork * T;
        double hc22 = Hcentered.at<double>(2, 2);
        if (!std::isfinite(hc22) || std::abs(hc22) < 1e-7) continue;
        Hcentered /= hc22;

        // Strictly validate Vision AI homography against 3D SO(3) hardware gyro (using centered cx=0, cy=0)
        if (hasValidGyros) {
            cv::Mat R_gyro_rel = gyroCam2World[vp.dstIdx].t() * gyroCam2World[vp.srcIdx];
            cv::Mat R_vis;
            if (!homographyToRotation(Hcentered, expectedWorkFocal, 0.0, 0.0, R_vis)) continue;
            if (rotationGeodesicAngleRad(R_vis, R_gyro_rel) > maxDiscrepancy3DRad) continue;
        }

        int fwdIdx = vp.srcIdx * numImages + vp.dstIdx;
        int revIdx = vp.dstIdx * numImages + vp.srcIdx;
        if (fwdIdx < 0 || fwdIdx >= (int)pairwiseMatches.size() || revIdx < 0 || revIdx >= (int)pairwiseMatches.size()) continue;

        // Only reinforce pairs where SIFT had weak or missing matches
        if (pairwiseMatches[fwdIdx].confidence >= 0.65 && pairwiseMatches[revIdx].confidence >= 0.65) continue;

        // Synthesize clean interior grid correspondences mapped via Hwork
        std::vector<cv::Point2f> srcPts, dstPts;
        for (int gy = 1; gy <= 6; gy++) {
            for (int gx = 1; gx <= 6; gx++) {
                double px = workW * (gx / 7.0);
                double py = workH * (gy / 7.0);
                double w = Hwork.at<double>(2, 0) * px + Hwork.at<double>(2, 1) * py + Hwork.at<double>(2, 2);
                if (std::abs(w) < 1e-5) continue;
                double qx = (Hwork.at<double>(0, 0) * px + Hwork.at<double>(0, 1) * py + Hwork.at<double>(0, 2)) / w;
                double qy = (Hwork.at<double>(1, 0) * px + Hwork.at<double>(1, 1) * py + Hwork.at<double>(1, 2)) / w;
                if (qx >= workW * 0.05 && qx <= workW * 0.95 && qy >= workH * 0.05 && qy <= workH * 0.95) {
                    srcPts.emplace_back((float)px, (float)py);
                    dstPts.emplace_back((float)qx, (float)qy);
                }
            }
        }
        if ((int)srcPts.size() < 8) continue;

        int baseSrc = (int)features[vp.srcIdx].keypoints.size();
        int baseDst = (int)features[vp.dstIdx].keypoints.size();
        std::vector<cv::DMatch> fwdMatches, revMatches;
        std::vector<uchar> inliers(srcPts.size(), 1);

        for (size_t k = 0; k < srcPts.size(); k++) {
            features[vp.srcIdx].keypoints.emplace_back(srcPts[k], 8.0f);
            features[vp.dstIdx].keypoints.emplace_back(dstPts[k], 8.0f);
            fwdMatches.emplace_back(baseSrc + (int)k, baseDst + (int)k, 0.0f);
            revMatches.emplace_back(baseDst + (int)k, baseSrc + (int)k, 0.0f);
        }

        cv::Mat HcenteredInv = Hcentered.inv();
        if (!std::isfinite(HcenteredInv.at<double>(2, 2)) || std::abs(HcenteredInv.at<double>(2, 2)) < 1e-7) continue;
        HcenteredInv /= HcenteredInv.at<double>(2, 2);

        auto &mf = pairwiseMatches[fwdIdx];
        mf.src_img_idx = vp.srcIdx;
        mf.dst_img_idx = vp.dstIdx;
        mf.matches = fwdMatches;
        mf.inliers_mask = inliers;
        mf.num_inliers = (int)srcPts.size();
        mf.H = Hcentered.clone();
        mf.confidence = 1.15;

        auto &mr = pairwiseMatches[revIdx];
        mr.src_img_idx = vp.dstIdx;
        mr.dst_img_idx = vp.srcIdx;
        mr.matches = revMatches;
        mr.inliers_mask = inliers;
        mr.num_inliers = (int)srcPts.size();
        mr.H = HcenteredInv.clone();
        mr.confidence = 1.15;
    }
}

struct BundleAttemptResult {
    bool ok = false;
    std::vector<int> indices;
    std::vector<cv::detail::CameraParams> cameras;
    double sharedFocal = 0.0;
    int statusCode = (int)cv::Stitcher::ERR_NEED_MORE_IMGS;
};

/// v14.3.0: Fast (<5ms) Huber-robust 1D Gyro-Anchored Focal Sweep.
/// Finds the exact 4:3 still-photo focal length minimizing 3D ray angle error under hardware gyro rotations,
/// immune to open-chain curl (8-frame missing edge) and 22-frame LM zero-step freeze!
inline double estimateGyroAnchoredFocal(
    const std::vector<cv::detail::ImageFeatures> &features,
    const std::vector<cv::detail::MatchesInfo> &pairwiseMatches,
    const std::vector<cv::Mat> &R_gyro_cv,
    double expectedWorkFocal,
    double &outBestErrDeg
) {
    outBestErrDeg = 99.0;
    if (R_gyro_cv.empty() || expectedWorkFocal < 50.0) return expectedWorkFocal;
    const int n = (int)features.size();
    struct RayPair {
        int i, j;
        double uxI, uyI, uxJ, uyJ;
    };
    std::vector<RayPair> samples;
    samples.reserve(2048);
    for (const auto &m : pairwiseMatches) {
        if (m.src_img_idx < 0 || m.dst_img_idx < 0 || m.src_img_idx >= m.dst_img_idx) continue;
        if (m.src_img_idx >= n || m.dst_img_idx >= n) continue;
        if (m.confidence < 0.45 || m.matches.empty() || m.inliers_mask.size() != m.matches.size()) continue;
        const auto &kpI = features[m.src_img_idx].keypoints;
        const auto &kpJ = features[m.dst_img_idx].keypoints;
        double cxI = 0.5 * features[m.src_img_idx].img_size.width;
        double cyI = 0.5 * features[m.src_img_idx].img_size.height;
        double cxJ = 0.5 * features[m.dst_img_idx].img_size.width;
        double cyJ = 0.5 * features[m.dst_img_idx].img_size.height;
        int added = 0;
        for (size_t k = 0; k < m.matches.size() && added < 60; k++) {
            if (!m.inliers_mask[k]) continue;
            int qi = m.matches[k].queryIdx, ti = m.matches[k].trainIdx;
            if (qi < 0 || qi >= (int)kpI.size() || ti < 0 || ti >= (int)kpJ.size()) continue;
            samples.push_back({
                m.src_img_idx, m.dst_img_idx,
                kpI[qi].pt.x - cxI, kpI[qi].pt.y - cyI,
                kpJ[ti].pt.x - cxJ, kpJ[ti].pt.y - cyJ
            });
            added++;
        }
    }
    if ((int)samples.size() < 24) return expectedWorkFocal;

    // Precompute R_gyro_cv[i]^T * R_gyro_cv[j] for fast ray comparison
    auto evalFocal = [&](double f) -> double {
        double invF = 1.0 / f;
        double sumErr = 0.0;
        const double huberCapDeg = 3.0;
        for (const auto &s : samples) {
            cv::Vec3d vI(s.uxI * invF, s.uyI * invF, 1.0);
            cv::Vec3d vJ(s.uxJ * invF, s.uyJ * invF, 1.0);
            vI /= std::max(1e-9, cv::norm(vI));
            vJ /= std::max(1e-9, cv::norm(vJ));
            const cv::Mat &Ri = R_gyro_cv[s.i];
            const cv::Mat &Rj = R_gyro_cv[s.j];
            // World rays: wI = Ri^T * vI, wJ = Rj^T * vJ (cam2world = R^T)
            cv::Vec3d wI(
                Ri.at<double>(0, 0) * vI[0] + Ri.at<double>(1, 0) * vI[1] + Ri.at<double>(2, 0) * vI[2],
                Ri.at<double>(0, 1) * vI[0] + Ri.at<double>(1, 1) * vI[1] + Ri.at<double>(2, 1) * vI[2],
                Ri.at<double>(0, 2) * vI[0] + Ri.at<double>(1, 2) * vI[1] + Ri.at<double>(2, 2) * vI[2]
            );
            cv::Vec3d wJ(
                Rj.at<double>(0, 0) * vJ[0] + Rj.at<double>(1, 0) * vJ[1] + Rj.at<double>(2, 0) * vJ[2],
                Rj.at<double>(0, 1) * vJ[0] + Rj.at<double>(1, 1) * vJ[1] + Rj.at<double>(2, 1) * vJ[2],
                Rj.at<double>(0, 2) * vJ[0] + Rj.at<double>(1, 2) * vJ[1] + Rj.at<double>(2, 2) * vJ[2]
            );
            double dot = clampDouble(wI.dot(wJ), -1.0, 1.0);
            double deg = std::acos(dot) * (180.0 / M_PI);
            sumErr += std::min(deg, huberCapDeg);
        }
        return sumErr / (double)samples.size();
    };

    double bestF = expectedWorkFocal;
    double bestErr = evalFocal(expectedWorkFocal);
    for (int step = -5; step <= 18; step++) {
        double scale = 1.0 + step * 0.02; // 0.90x .. 1.36x in 2% steps
        double f = expectedWorkFocal * scale;
        double err = evalFocal(f);
        if (err < bestErr) {
            bestErr = err;
            bestF = f;
        }
    }
    outBestErrDeg = bestErr;
    return bestF;
}

/// Runs connected-component filtering + HomographyBasedEstimator + BundleAdjusterRay,
/// then locks ONE shared median focal length across all shots and runs a final rotation-only refinement!
BundleAttemptResult tryBundleAdjustPass(
    std::vector<cv::detail::ImageFeatures> featuresCopy,
    std::vector<cv::detail::MatchesInfo> matchesCopy,
    double confThresh,
    double expectedWorkFocal,
    const std::vector<cv::Mat> *gyroInitR = nullptr,
    bool lockFocalReprojOnly = false
) {
    BundleAttemptResult res;
    res.indices = cv::detail::leaveBiggestComponent(featuresCopy, matchesCopy, (float)confThresh);
    if ((int)res.indices.size() < 2) {
        res.statusCode = (int)cv::Stitcher::ERR_NEED_MORE_IMGS;
        return res;
    }

    if (gyroInitR != nullptr && !gyroInitR->empty()) {
        // True Gyro-First initialization: start BundleAdjusterRay from exact CoreMotion 3D sensor rotations
        // + calibrated hardware focal length so close indoor parallax can never crush or drift adjacent frames!
        res.cameras.resize(res.indices.size());
        for (size_t k = 0; k < res.indices.size(); k++) {
            int origIdx = res.indices[k];
            cv::detail::CameraParams cam;
            cam.focal = expectedWorkFocal;
            cam.aspect = 1.0;
            // OpenCV BundleAdjusterRay centers keypoints internally and expects ppx = 0, ppy = 0
            cam.ppx = 0.0;
            cam.ppy = 0.0;
            cam.t = cv::Mat::zeros(3, 1, CV_32F);
            cv::Mat R32;
            if (origIdx >= 0 && origIdx < (int)gyroInitR->size()) {
                (*gyroInitR)[origIdx].convertTo(R32, CV_32F);
            } else {
                R32 = cv::Mat::eye(3, 3, CV_32F);
            }
            cam.R = R32;
            res.cameras[k] = cam;
        }
    } else {
        cv::Ptr<cv::detail::Estimator> estimator = cv::makePtr<cv::detail::HomographyBasedEstimator>();
        if (!(*estimator)(featuresCopy, matchesCopy, res.cameras)) {
            res.statusCode = (int)cv::Stitcher::ERR_HOMOGRAPHY_EST_FAIL;
            return res;
        }
        for (auto &cam : res.cameras) {
            cv::Mat R32;
            cam.R.convertTo(R32, CV_32F);
            cam.R = R32;
            cam.aspect = 1.0;
        }
    }

    if (lockFocalReprojOnly) {
        // v14.3.0: Rotation-only BundleAdjusterReproj locked at Gyro-Anchored Focal (cannot freeze or curl open chains!)
        res.sharedFocal = expectedWorkFocal;
        for (auto &cam : res.cameras) {
            cam.focal = expectedWorkFocal;
            cam.aspect = 1.0;
        }
        cv::Ptr<cv::detail::BundleAdjusterBase> reprojAdj = cv::makePtr<cv::detail::BundleAdjusterReproj>();
        reprojAdj->setConfThresh(confThresh);
        cv::Mat_<uchar> rotOnlyMask = cv::Mat::zeros(3, 3, CV_8U);
        reprojAdj->setRefinementMask(rotOnlyMask);
        (*reprojAdj)(featuresCopy, matchesCopy, res.cameras);
    } else {
        // Pass A: Estimate fine rotations + tightly sensor-anchored focal length
        cv::Ptr<cv::detail::BundleAdjusterBase> adjuster = cv::makePtr<cv::detail::BundleAdjusterRay>();
        adjuster->setConfThresh(confThresh);
        cv::Mat_<uchar> refineMask = cv::Mat::zeros(3, 3, CV_8U);
        refineMask(0, 0) = 1;
        adjuster->setRefinementMask(refineMask);

        if (!(*adjuster)(featuresCopy, matchesCopy, res.cameras)) {
            res.statusCode = (int)cv::Stitcher::ERR_CAMERA_PARAMS_ADJUST_FAIL;
            return res;
        }

        // v14.2.9: Unlock 4:3 still-photo focal range (0.75x..1.38x of video-FOV estimate) so true UltraWide/Wide focal converges without clamping
        const double minF = expectedWorkFocal * 0.75;
        const double maxF = expectedWorkFocal * 1.38;
        std::vector<double> focals;
        focals.reserve(res.cameras.size());
        for (const auto &cam : res.cameras) {
            double f = cam.focal;
            if (std::isfinite(f) && f >= minF && f <= maxF) {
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
        sharedF = std::max(minF, std::min(maxF, sharedF));
        res.sharedFocal = sharedF;

        for (auto &cam : res.cameras) {
            cam.focal = sharedF;
            cam.aspect = 1.0;
        }

        // Pass B: Rotation-only refinement with locked shared focal length
        cv::Ptr<cv::detail::BundleAdjusterBase> rotOnlyAdjuster = cv::makePtr<cv::detail::BundleAdjusterRay>();
        rotOnlyAdjuster->setConfThresh(confThresh);
        cv::Mat_<uchar> rotOnlyMask = cv::Mat::zeros(3, 3, CV_8U);
        rotOnlyAdjuster->setRefinementMask(rotOnlyMask);
        (*rotOnlyAdjuster)(featuresCopy, matchesCopy, res.cameras);
    }

    res.ok = true;
    res.statusCode = (int)cv::Stitcher::OK;
    return res;
}

/// Runs the v12.2 Apple Vision AI + OpenCV 5.1 Hybrid Spherical Stitcher.

// ============================================================================
// Orbis v15.0 Engines:
//  (1) Lie-Algebra SO(3) Gyro-Anchored Global Rotation Optimizer (zero curl!)
//  (2) Real Hugin libpano13 MINPACK lmdif LM Optimizer + radial() Undistortion
//  (3) DIS Optical-Flow Dense Parallax Seam Alignment
// ============================================================================

static cv::Vec3d so3Log(const cv::Mat &R) {
    cv::Mat rvec;
    cv::Rodrigues(R, rvec);
    return cv::Vec3d(rvec.at<double>(0), rvec.at<double>(1), rvec.at<double>(2));
}

static cv::Mat so3Exp(const cv::Vec3d &w) {
    cv::Mat rvec(3, 1, CV_64F);
    rvec.at<double>(0) = w[0]; rvec.at<double>(1) = w[1]; rvec.at<double>(2) = w[2];
    cv::Mat R;
    cv::Rodrigues(rvec, R);
    return R;
}

/// Globally optimizes all N camera rotations in SO(3) via damped Gauss-Newton on Lie algebra so(3).
/// Minimizes Huber-weighted pairwise visual rotation errors + quadratic CoreMotion gyro anchor.
/// Mathematically guaranteed to never curl/diverge and yields N/N smoothly coupled frames!
static bool solveGyroAnchoredSO3(
    int numImages,
    const std::vector<cv::detail::MatchesInfo> &pairwiseMatches,
    const std::vector<cv::Mat> &R_gyro_cv,
    double lockedFocal,
    std::vector<cv::Mat> &outRotations,
    int &outEdgesUsed,
    double &outAvgDevDeg,
    double &outMaxDevDeg
) {
    outRotations.resize(numImages);
    for (int i = 0; i < numImages; i++) {
        outRotations[i] = R_gyro_cv[i].clone();
    }
    outEdgesUsed = 0;
    outAvgDevDeg = 0.0;
    outMaxDevDeg = 0.0;
    if (numImages < 2 || lockedFocal < 10.0) return false;

    struct VisualEdge {
        int i;
        int j;
        cv::Mat R_ij; // maps cam i -> cam j: R_j ≈ R_i * R_ij^T (i.e. R_rel from homographyToRotation)
        double weight;
    };
    std::vector<VisualEdge> edges;
    edges.reserve(pairwiseMatches.size());

    const double maxEdgeGyroAgreeRad = 12.0 * M_PI / 180.0;
    for (const auto &m : pairwiseMatches) {
        if (m.src_img_idx < 0 || m.dst_img_idx < 0 || m.src_img_idx >= m.dst_img_idx) continue;
        if (m.src_img_idx >= numImages || m.dst_img_idx >= numImages) continue;
        if (m.confidence < 0.36 || m.H.empty()) continue;

        cv::Mat R_rel;
        if (!homographyToRotation(m.H, lockedFocal, 0.0, 0.0, R_rel)) continue;

        // Check consistency against gyro relative rotation: R_j ≈ R_i * R_rel^T => R_rel ≈ R_j^T * R_i
        cv::Mat R_pred_j = R_gyro_cv[m.src_img_idx] * R_rel.t();
        double agree = rotationGeodesicAngleRad(R_pred_j, R_gyro_cv[m.dst_img_idx]);
        if (agree > maxEdgeGyroAgreeRad) continue;

        double w = std::min(3.0, std::max(0.4, m.confidence));
        edges.push_back({m.src_img_idx, m.dst_img_idx, R_rel, w});
    }
    outEdgesUsed = (int)edges.size();
    if (edges.empty()) return false;

    const int dim = 3 * numImages;
    const double huberDelta = 2.5 * M_PI / 180.0;
    const double lambdaGyro = 0.42;
    const double damping = 1e-3;
    const double maxTrustRad = 6.0 * M_PI / 180.0;

    for (int iter = 0; iter < 18; iter++) {
        cv::Mat H = cv::Mat::zeros(dim, dim, CV_64F);
        cv::Mat g = cv::Mat::zeros(dim, 1, CV_64F);

        // 1. Visual pairwise factors: e_ij = log((R_i * R_rel^T)^T * R_j) ≈ w_j - R_rel * w_i
        for (const auto &e : edges) {
            cv::Mat R_pred_j = outRotations[e.i] * e.R_ij.t();
            cv::Mat R_err = R_pred_j.t() * outRotations[e.j];
            cv::Vec3d r = so3Log(R_err);
            double rnorm = cv::norm(r);
            double rw = e.weight;
            if (rnorm > huberDelta) {
                rw *= (huberDelta / rnorm);
            }

            // J_i = -R_ij, J_j = +I
            cv::Mat Ji = -e.R_ij;
            cv::Mat JiT = Ji.t();
            cv::Mat Hii = rw * (JiT * Ji);
            cv::Mat Hjj = rw * cv::Mat::eye(3, 3, CV_64F);
            cv::Mat Hij = rw * JiT; // Ji^T * I
            cv::Mat Hji = rw * Ji;  // I^T * Ji

            cv::Mat rv(3, 1, CV_64F);
            rv.at<double>(0) = r[0]; rv.at<double>(1) = r[1]; rv.at<double>(2) = r[2];
            cv::Mat gi = rw * (JiT * rv);
            cv::Mat gj = rw * rv;

            int bi = 3 * e.i;
            int bj = 3 * e.j;
            H(cv::Rect(bi, bi, 3, 3)) += Hii;
            H(cv::Rect(bj, bj, 3, 3)) += Hjj;
            H(cv::Rect(bj, bi, 3, 3)) += Hij;
            H(cv::Rect(bi, bj, 3, 3)) += Hji;
            g(cv::Rect(0, bi, 1, 3)) += gi;
            g(cv::Rect(0, bj, 1, 3)) += gj;
        }

        // 2. CoreMotion Gyro anchor factors: e_i = log(R_gyro_i^T * R_i) ≈ w_i
        for (int i = 0; i < numImages; i++) {
            cv::Vec3d rg = so3Log(R_gyro_cv[i].t() * outRotations[i]);
            int bi = 3 * i;
            for (int k = 0; k < 3; k++) {
                H.at<double>(bi + k, bi + k) += lambdaGyro + damping;
                g.at<double>(bi + k, 0) += lambdaGyro * rg[k];
            }
        }

        cv::Mat delta;
        if (!cv::solve(H, -g, delta, cv::DECOMP_CHOLESKY)) {
            if (!cv::solve(H, -g, delta, cv::DECOMP_SVD)) break;
        }

        double maxStep = 0.0;
        for (int i = 0; i < numImages; i++) {
            cv::Vec3d w(delta.at<double>(3 * i, 0), delta.at<double>(3 * i + 1, 0), delta.at<double>(3 * i + 2, 0));
            double wn = cv::norm(w);
            if (!std::isfinite(wn)) continue;
            if (wn > 0.15) w *= (0.15 / wn);
            maxStep = std::max(maxStep, wn);

            cv::Mat R_cand = projectToSO3(outRotations[i] * so3Exp(w));
            // Geodesic trust-region clamp to <= 6.0 deg from CoreMotion gyro
            double dev = rotationGeodesicAngleRad(R_cand, R_gyro_cv[i]);
            if (dev > maxTrustRad && dev > 1e-9) {
                cv::Vec3d axis = so3Log(R_gyro_cv[i].t() * R_cand);
                R_cand = projectToSO3(R_gyro_cv[i] * so3Exp(axis * (maxTrustRad / dev)));
            }
            outRotations[i] = R_cand;
        }
        if (maxStep < 1e-5) break;
    }

    double sumDeg = 0.0, maxDeg = 0.0;
    for (int i = 0; i < numImages; i++) {
        double d = rotationGeodesicAngleRad(outRotations[i], R_gyro_cv[i]) * 180.0 / M_PI;
        sumDeg += d;
        maxDeg = std::max(maxDeg, d);
    }
    outAvgDevDeg = sumDeg / std::max(1, numImages);
    outMaxDevDeg = maxDeg;
    return true;
}

#ifdef HAVE_LIBPANO13
// Global context for libpano13 MINPACK lmdif callback (runs strictly on single stitch thread)
struct HuginLMContext {
    int numImages = 0;
    double baseFocal = 400.0;
    double halfW = 411.0;
    double halfH = 547.0;
    double invRadius = 1.0 / 547.0;
    std::vector<cv::Mat> baseR;
    std::vector<cv::Mat> gyroR;
    struct ControlPoint {
        int i;
        int j;
        double xi, yi;
        double xj, yj;
        double w;
    };
    std::vector<ControlPoint> cps;
};

static HuginLMContext *g_huginCtx = nullptr;

static int huginLMResidualFn(int m, int n, double x[], double fvec[], int *iflag) {
    (void)n;
    (void)iflag;
    HuginLMContext *ctx = g_huginCtx;
    if (!ctx) {
        for (int k = 0; k < m; k++) fvec[k] = 0.0;
        return 0;
    }

    int N = ctx->numImages;
    double radialB = std::max(-0.08, std::min(0.08, x[3 * N]));
    double focalScale = std::max(0.92, std::min(1.08, 1.0 + x[3 * N + 1]));
    double f = ctx->baseFocal * focalScale;
    // libpano13 radial() expects 6 doubles: [d, c, b, a, scale, correction_radius]
    double radParams[6] = {1.0 - radialB, 0.0, radialB, 0.0, 1.0, 2.0};

    std::vector<cv::Mat> Rcur(N);
    for (int i = 0; i < N; i++) {
        cv::Vec3d w(x[3 * i], x[3 * i + 1], x[3 * i + 2]);
        Rcur[i] = ctx->baseR[i] * so3Exp(w);
    }

    int row = 0;
    for (const auto &cp : ctx->cps) {
        if (row + 2 >= m) break;
        double ux_i = cp.xi * ctx->invRadius, uy_i = cp.yi * ctx->invRadius;
        double rx_i = ux_i, ry_i = uy_i;
        radial(ux_i, uy_i, &rx_i, &ry_i, radParams);

        double ux_j = cp.xj * ctx->invRadius, uy_j = cp.yj * ctx->invRadius;
        double rx_j = ux_j, ry_j = uy_j;
        radial(ux_j, uy_j, &rx_j, &ry_j, radParams);

        cv::Vec3d ray_i(rx_i / ctx->invRadius, ry_i / ctx->invRadius, f);
        cv::Vec3d ray_j(rx_j / ctx->invRadius, ry_j / ctx->invRadius, f);
        ray_i = normalizeVec(ray_i);
        ray_j = normalizeVec(ray_j);

        cv::Mat riM(3, 1, CV_64F); riM.at<double>(0) = ray_i[0]; riM.at<double>(1) = ray_i[1]; riM.at<double>(2) = ray_i[2];
        cv::Mat rjM(3, 1, CV_64F); rjM.at<double>(0) = ray_j[0]; rjM.at<double>(1) = ray_j[1]; rjM.at<double>(2) = ray_j[2];
        cv::Mat vi = Rcur[cp.i] * riM;
        cv::Mat vj = Rcur[cp.j] * rjM;

        double dx = vi.at<double>(0) - vj.at<double>(0);
        double dy = vi.at<double>(1) - vj.at<double>(1);
        double dz = vi.at<double>(2) - vj.at<double>(2);
        double err = std::sqrt(dx * dx + dy * dy + dz * dz);
        double hw = cp.w * ((err > 0.04) ? (0.04 / err) : 1.0);
        fvec[row++] = hw * dx;
        fvec[row++] = hw * dy;
        fvec[row++] = hw * dz;
    }

    // Gyro anchor residuals (3 per image)
    const double gyroW = 0.65;
    for (int i = 0; i < N && row + 2 < m; i++) {
        cv::Vec3d rg = so3Log(ctx->gyroR[i].t() * Rcur[i]);
        fvec[row++] = gyroW * rg[0];
        fvec[row++] = gyroW * rg[1];
        fvec[row++] = gyroW * rg[2];
    }

    // Regularizers on radialB & focalScale
    if (row < m) fvec[row++] = 2.5 * radialB;
    if (row < m) fvec[row++] = 2.0 * (focalScale - 1.0);
    while (row < m) fvec[row++] = 0.0;
    return 0;
}

extern "C" {
void PrintError(char *fmt, ...) { (void)fmt; }
typedef int (*lmfunc)(int m, int n, double x[], double fvec[], int *iflag);
// libpano13 lmdif.c declares `extern lmfunc fcn;` (a global function pointer variable, NOT a function!)
lmfunc fcn = huginLMResidualFn;
} // extern "C"

/// Runs real Hugin libpano13 MINPACK lmdif optimizer on control points + gyro priors
/// to solve all N rotations, shared focal length, and radial barrel distortion parameter b.
static bool solveHuginLibpanoLM(
    int numImages,
    const std::vector<cv::detail::ImageFeatures> &features,
    const std::vector<cv::detail::MatchesInfo> &pairwiseMatches,
    const std::vector<cv::Mat> &R_gyro_cv,
    double initFocal,
    std::vector<cv::Mat> &inOutRotations,
    double &inOutFocal,
    double &outRadialB,
    int &outCPCount,
    int &outNfev
) {
    outRadialB = 0.0;
    outCPCount = 0;
    outNfev = 0;
    if (numImages < 2 || features.empty()) return false;

    HuginLMContext ctx;
    ctx.numImages = numImages;
    ctx.baseFocal = initFocal;
    ctx.halfW = features[0].img_size.width * 0.5;
    ctx.halfH = features[0].img_size.height * 0.5;
    ctx.invRadius = 1.0 / std::max(1.0, std::min(ctx.halfW, ctx.halfH));
    ctx.baseR = inOutRotations;
    ctx.gyroR = R_gyro_cv;

    // Sample up to 14 evenly distributed inlier control points per verified pair
    for (const auto &m : pairwiseMatches) {
        if (m.src_img_idx < 0 || m.dst_img_idx < 0 || m.src_img_idx >= m.dst_img_idx) continue;
        if (m.confidence < 0.42 || m.matches.empty() || m.inliers_mask.size() != m.matches.size()) continue;
        const auto &kpI = features[m.src_img_idx].keypoints;
        const auto &kpJ = features[m.dst_img_idx].keypoints;
        std::vector<size_t> inlIdx;
        for (size_t k = 0; k < m.matches.size(); k++) {
            if (m.inliers_mask[k]) inlIdx.push_back(k);
        }
        if (inlIdx.size() < 8) continue;
        size_t stride = std::max<size_t>(1, inlIdx.size() / 14);
        double w = std::min(1.5, std::max(0.5, m.confidence));
        for (size_t idx = 0; idx < inlIdx.size() && ctx.cps.size() < 480; idx += stride) {
            const auto &dm = m.matches[inlIdx[idx]];
            if (dm.queryIdx < 0 || dm.queryIdx >= (int)kpI.size()) continue;
            if (dm.trainIdx < 0 || dm.trainIdx >= (int)kpJ.size()) continue;
            HuginLMContext::ControlPoint cp;
            cp.i = m.src_img_idx;
            cp.j = m.dst_img_idx;
            cp.xi = kpI[dm.queryIdx].pt.x - ctx.halfW;
            cp.yi = kpI[dm.queryIdx].pt.y - ctx.halfH;
            cp.xj = kpJ[dm.trainIdx].pt.x - ctx.halfW;
            cp.yj = kpJ[dm.trainIdx].pt.y - ctx.halfH;
            cp.w = w;
            ctx.cps.push_back(cp);
        }
    }
    outCPCount = (int)ctx.cps.size();
    if (outCPCount < 12) return false;

    int n = 3 * numImages + 2;
    int m = 3 * outCPCount + 3 * numImages + 2;
    std::vector<double> x(n, 0.0);
    std::vector<double> fvec(m, 0.0);
    std::vector<double> diagArr(n, 1.0);
    std::vector<double> fjac((size_t)m * (size_t)n, 0.0);
    std::vector<int> ipvt(n, 0);
    std::vector<double> qtf(n, 0.0);
    std::vector<double> wa1(n, 0.0), wa2(n, 0.0), wa3(n, 0.0), wa4(m, 0.0);

    int info = 0, nfev = 0;
    g_huginCtx = &ctx;
    lmdif(
        m, n, x.data(), fvec.data(),
        1e-5, 1e-5, 1e-6,
        120, 1e-4, diagArr.data(), 1, 50.0, 0,
        &info, &nfev, fjac.data(), m, ipvt.data(),
        qtf.data(), wa1.data(), wa2.data(), wa3.data(), wa4.data()
    );
    g_huginCtx = nullptr;
    outNfev = nfev;

    const double maxTrustRad = 6.2 * M_PI / 180.0;
    for (int i = 0; i < numImages; i++) {
        cv::Vec3d w(x[3 * i], x[3 * i + 1], x[3 * i + 2]);
        if (!std::isfinite(w[0]) || !std::isfinite(w[1]) || !std::isfinite(w[2])) continue;
        cv::Mat R_cand = projectToSO3(ctx.baseR[i] * so3Exp(w));
        double dev = rotationGeodesicAngleRad(R_cand, R_gyro_cv[i]);
        if (dev > maxTrustRad && dev > 1e-9) {
            cv::Vec3d axis = so3Log(R_gyro_cv[i].t() * R_cand);
            R_cand = projectToSO3(R_gyro_cv[i] * so3Exp(axis * (maxTrustRad / dev)));
        }
        inOutRotations[i] = R_cand;
    }

    double b = x[3 * numImages];
    double df = x[3 * numImages + 1];
    if (std::isfinite(b)) outRadialB = std::max(-0.06, std::min(0.06, b));
    if (std::isfinite(df)) inOutFocal = initFocal * std::max(0.94, std::min(1.06, 1.0 + df));
    return true;
}

/// Applies real Hugin libpano13 radial() lens distortion correction to an image.
static cv::Mat applyLibpanoRadialUndistort(const cv::Mat &src, double radialB) {
    if (std::abs(radialB) < 1e-4 || src.empty()) return src;
    int W = src.cols, H = src.rows;
    double cx = W * 0.5, cy = H * 0.5;
    double halfMin = std::max(1.0, std::min(cx, cy));
    // libpano13 radial() expects 6 doubles: [d, c, b, a, scale, correction_radius]
    double radParams[6] = {1.0 - radialB, 0.0, radialB, 0.0, 1.0, 2.0};

    cv::Mat mapX(H, W, CV_32F), mapY(H, W, CV_32F);
    for (int y = 0; y < H; y++) {
        float *mx = mapX.ptr<float>(y);
        float *my = mapY.ptr<float>(y);
        double uy = (y - cy) / halfMin;
        for (int x = 0; x < W; x++) {
            double ux = (x - cx) / halfMin;
            double sx = ux, sy = uy;
            radial(ux, uy, &sx, &sy, radParams);
            mx[x] = (float)(sx * halfMin + cx);
            my[x] = (float)(sy * halfMin + cy);
        }
    }
    cv::Mat dst;
    cv::remap(src, dst, mapX, mapY, cv::INTER_LINEAR, cv::BORDER_REPLICATE);
    return dst;
}
#endif

bool runGyroStabilizedDetailStitch(
    std::vector<cv::Mat> &fullImgs,
    std::vector<cv::Mat> &fullImgs16,
    const std::vector<GyroBasis> &gyros,
    const std::vector<double> &hFovs,
    const std::vector<VisionPairH> &visionPairs,
    int visionW,
    int visionH,
    const std::vector<cv::Mat> &depthMapsU8,
    int targetOutputWidth,
    int stitchMode,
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
    auto diag = [&](NSString *msg) {
        if (progressBlock) {
            progressBlock(-1.0, msg);
        }
    };

    // v15.7.1: SIFT stage memory guard. 7+ frames (or low headroom) -> smaller SIFT
    // work image + fewer keypoints; the app was killed during SIFT extraction at 20%.
    const size_t availBeforeSiftMB = os_proc_available_memory() / (1024 * 1024);
    const bool siftLowMem = (numImages >= 7) || (availBeforeSiftMB < 900);
    const double workMegapix = siftLowMem ? 0.60 : 0.90;
    const int siftKeypoints = siftLowMem ? 2200 : 3000;
    const double seamMegapix = (numImages > 24) ? 0.12 : 0.15;
    diag([NSString stringWithFormat:@"MemGuard: avail=%zuMB frames=%d siftWork=%.2fMP kp=%d",
          availBeforeSiftMB, numImages, workMegapix, siftKeypoints]);

    // 1. High-density rotation-invariant SIFT (3000 keypoints, 0.025 contrast) + CLAHE grayscale pre-pass
    report(0.16, @"1/6 Extracting SIFT features…");

    std::vector<cv::detail::ImageFeatures> features(numImages);
    std::vector<cv::Size> fullSizes(numImages);
    std::vector<cv::Mat> seamImgs(numImages);

    const double baseArea = std::max(1.0, (double)fullImgs[0].size().area());
    const double workScale = std::min(1.0, std::sqrt(workMegapix * 1e6 / baseArea));
    const double seamScale = std::min(1.0, std::sqrt(seamMegapix * 1e6 / baseArea));
    double composeScale = 1.0;

    // v14.2.0: Multi-core parallel SIFT + CLAHE extraction across all frames (3-4x faster!)
    const auto *fullImgsPtr = &fullImgs;
    auto *fullSizesPtr = &fullSizes;
    auto *featuresPtr = &features;
    auto *seamImgsPtr = &seamImgs;
    // v15.7.1: cap SIFT concurrency at 3 frames — dispatch_apply ran all frames at once,
    // each with its own Gaussian pyramid + CLAHE temporaries, spiking footprint at 20%.
    dispatch_semaphore_t siftSem = dispatch_semaphore_create(3);
    dispatch_apply((size_t)numImages, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t idx) {
        dispatch_semaphore_wait(siftSem, DISPATCH_TIME_FOREVER);
        @autoreleasepool {
        if (g_cancelStitch.load()) { dispatch_semaphore_signal(siftSem); return; }
        int i = (int)idx;
        const cv::Mat &srcImg = (*fullImgsPtr)[i];
        (*fullSizesPtr)[i] = srcImg.size();

        cv::Mat workImg;
        if (workScale < 0.999) {
            cv::resize(srcImg, workImg, cv::Size(), workScale, workScale, cv::INTER_LINEAR_EXACT);
        } else {
            workImg = srcImg;
        }
        cv::Mat grayWork, claheWork;
        cv::cvtColor(workImg, grayWork, cv::COLOR_BGR2GRAY);
        cv::Ptr<cv::CLAHE> localClahe = cv::createCLAHE(2.5, cv::Size(8, 8));
        localClahe->apply(grayWork, claheWork);

        cv::Ptr<cv::Feature2D> localFinder = cv::SIFT::create(siftKeypoints, 3, 0.025, 12.0, 1.6);
        cv::detail::computeImageFeatures(localFinder, claheWork, (*featuresPtr)[i]);
        (*featuresPtr)[i].img_idx = i;

        cv::resize(srcImg, (*seamImgsPtr)[i], cv::Size(), seamScale, seamScale, cv::INTER_LINEAR_EXACT);
        }
        dispatch_semaphore_signal(siftSem);
    });
    if (g_cancelStitch.load()) { outStatusCode = -99; return false; }
    {
        int minKP = INT_MAX, maxKP = 0;
        long sumKP = 0;
        for (int i = 0; i < numImages; i++) {
            int k = (int)features[i].keypoints.size();
            minKP = std::min(minKP, k);
            maxKP = std::max(maxKP, k);
            sumKP += k;
        }
        int avgKP = (numImages > 0) ? (int)(sumKP / numImages) : 0;
        diag([NSString stringWithFormat:@"SIFT: frames=%d kp(min/avg/max)=%d/%d/%d work=%dx%d seam=%dx%d",
              numImages, minKP, avgKP, maxKP,
              features[0].img_size.width, features[0].img_size.height,
              seamImgs[0].cols, seamImgs[0].rows]);
    }

    // 2. Build Gyro-Guided N×N Neighbor Match Mask
    if (g_cancelStitch.load()) { outStatusCode = -99; return false; }
    report(0.30, visionPairs.empty() ? @"2/6 Gyro-guided neighbor matching…" : @"2/6 Vision AI + SIFT neighbor matching…");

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
    int rawValidPairs = 0, gyroRejectedPairs = 0;
    if (hasValidGyros) {
        for (int i = 0; i < numImages; i++) {
            gyroCam2World[i] = gyroToCam2World(gyros[i]);
        }
        const double maxDiscrepancy3DRad = 12.0 * M_PI / 180.0;
        NSMutableArray<NSString *> *rejDetails = [NSMutableArray array];

        for (auto &m : pairwiseMatches) {
            if (m.src_img_idx < 0 || m.dst_img_idx < 0 || m.src_img_idx == m.dst_img_idx) continue;
            if (m.confidence <= 0.0 || m.H.empty()) continue;
            if (m.src_img_idx < m.dst_img_idx) rawValidPairs++;

            cv::Mat R_gyro_rel = gyroCam2World[m.dst_img_idx].t() * gyroCam2World[m.src_img_idx];
            cv::Mat R_cv;
            if (homographyToRotation(m.H, expectedWorkFocal, 0.0, 0.0, R_cv)) {
                double err3D = rotationGeodesicAngleRad(R_cv, R_gyro_rel);
                if (err3D > maxDiscrepancy3DRad) {
                    if (m.src_img_idx < m.dst_img_idx) {
                        gyroRejectedPairs++;
                        if (rejDetails.count < 10) {
                            [rejDetails addObject:[NSString stringWithFormat:@"#%d-#%d:%.1f°",
                                m.src_img_idx, m.dst_img_idx, err3D * 180.0 / M_PI]];
                        }
                    }
                    m.confidence = 0.0;
                    m.num_inliers = 0;
                    m.matches.clear();
                    m.inliers_mask.clear();
                    m.H = cv::Mat();
                }
            }
        }
        if (rejDetails.count > 0) {
            diag([NSString stringWithFormat:@"GyroRej(>12°): %@", [rejDetails componentsJoinedByString:@" "]]);
        }

        // 2b2. v14.2.7 Gyro-Guided SIFT Rescue:
        // On repetitive indoor walls/curtains, blind BestOf2NearestMatcher can get hijacked by false matches (>20°).
        // For any adjacent pair (<=65° apart) that failed or got rejected, spatially gate SIFT matches around
        // the gyro-predicted homography H_gyro = K * R_rel * K^-1 BEFORE RANSAC so real SIFT inliers survive!
        int rescuedCount = 0;
        NSMutableArray<NSString *> *rescuedList = [NSMutableArray array];
        cv::Mat Kwork = cv::Mat::eye(3, 3, CV_64F);
        Kwork.at<double>(0, 0) = expectedWorkFocal;
        Kwork.at<double>(1, 1) = expectedWorkFocal;
        cv::Mat KworkInv = Kwork.inv();
        cv::BFMatcher bfMatcher(cv::NORM_L2);
        const double spatialGatePx = std::max(55.0, workW * 0.20);
        const double maxRescueRad = 12.0 * M_PI / 180.0;

        for (int i = 0; i < numImages; i++) {
            for (int j = i + 1; j < numImages; j++) {
                if (matchMaskMat.at<uchar>(i, j) == 0) continue;
                int fwdIdx = i * numImages + j;
                int revIdx = j * numImages + i;
                if (fwdIdx >= (int)pairwiseMatches.size() || revIdx >= (int)pairwiseMatches.size()) continue;
                if (pairwiseMatches[fwdIdx].confidence >= 0.60 && pairwiseMatches[revIdx].confidence >= 0.60) continue;

                cv::Mat dI = features[i].descriptors.getMat(cv::ACCESS_READ);
                cv::Mat dJ = features[j].descriptors.getMat(cv::ACCESS_READ);
                if (dI.rows < 16 || dJ.rows < 16) continue;
                if (dI.type() != CV_32F) dI.convertTo(dI, CV_32F);
                if (dJ.type() != CV_32F) dJ.convertTo(dJ, CV_32F);

                cv::Mat R_gyro_rel = gyroCam2World[j].t() * gyroCam2World[i];
                cv::Mat H_gyro = Kwork * R_gyro_rel * KworkInv;
                double cxI = 0.5 * features[i].img_size.width, cyI = 0.5 * features[i].img_size.height;
                double cxJ = 0.5 * features[j].img_size.width, cyJ = 0.5 * features[j].img_size.height;

                std::vector<std::vector<cv::DMatch>> knn;
                bfMatcher.knnMatch(dI, dJ, knn, 2);
                std::vector<cv::DMatch> gated;
                std::vector<cv::Point2f> ptsI, ptsJ;
                gated.reserve(256);
                for (const auto &kv : knn) {
                    if (kv.size() < 2) continue;
                    if (kv[0].distance > 0.85f * kv[1].distance) continue;
                    int qi = kv[0].queryIdx, ti = kv[0].trainIdx;
                    if (qi < 0 || qi >= (int)features[i].keypoints.size() || ti < 0 || ti >= (int)features[j].keypoints.size()) continue;
                    const cv::Point2f &pI = features[i].keypoints[qi].pt;
                    const cv::Point2f &pJ = features[j].keypoints[ti].pt;
                    double ux = pI.x - cxI, uy = pI.y - cyI;
                    double wz = H_gyro.at<double>(2, 0) * ux + H_gyro.at<double>(2, 1) * uy + H_gyro.at<double>(2, 2);
                    if (wz <= 0.15) continue;
                    double predX = (H_gyro.at<double>(0, 0) * ux + H_gyro.at<double>(0, 1) * uy + H_gyro.at<double>(0, 2)) / wz + cxJ;
                    double predY = (H_gyro.at<double>(1, 0) * ux + H_gyro.at<double>(1, 1) * uy + H_gyro.at<double>(1, 2)) / wz + cyJ;
                    if (std::hypot(pJ.x - predX, pJ.y - predY) <= spatialGatePx) {
                        gated.push_back(kv[0]);
                        ptsI.emplace_back((float)ux, (float)uy);
                        ptsJ.emplace_back((float)(pJ.x - cxJ), (float)(pJ.y - cyJ));
                    }
                }
                if ((int)gated.size() < 10) continue;

                std::vector<uchar> inMask;
                cv::Mat H = cv::findHomography(ptsI, ptsJ, cv::RANSAC, 6.5, inMask, 1500);
                if (H.empty() || inMask.size() != gated.size()) continue;
                int nIn = 0;
                for (uchar v : inMask) if (v) nIn++;
                if (nIn < 10) continue;

                cv::Mat R_cv;
                if (!homographyToRotation(H, expectedWorkFocal, 0.0, 0.0, R_cv)) continue;
                double err3D = rotationGeodesicAngleRad(R_cv, R_gyro_rel);
                if (err3D > maxRescueRad) continue;

                cv::Mat Hinv = H.inv();
                if (!std::isfinite(Hinv.at<double>(2, 2)) || std::abs(Hinv.at<double>(2, 2)) < 1e-7) continue;
                Hinv /= Hinv.at<double>(2, 2);

                double conf = std::min(1.8, (double)nIn / (8.0 + 0.3 * (double)gated.size()));
                if (nIn >= 16) conf = std::max(conf, 1.05);

                std::vector<cv::DMatch> revMatches;
                revMatches.reserve(gated.size());
                for (const auto &dm : gated) {
                    revMatches.emplace_back(dm.trainIdx, dm.queryIdx, dm.distance);
                }

                auto &mf = pairwiseMatches[fwdIdx];
                mf.src_img_idx = i; mf.dst_img_idx = j;
                mf.matches = gated; mf.inliers_mask = inMask;
                mf.num_inliers = nIn; mf.H = H.clone(); mf.confidence = conf;

                auto &mr = pairwiseMatches[revIdx];
                mr.src_img_idx = j; mr.dst_img_idx = i;
                mr.matches = revMatches; mr.inliers_mask = inMask;
                mr.num_inliers = nIn; mr.H = Hinv.clone(); mr.confidence = conf;

                rescuedCount++;
                [rescuedList addObject:[NSString stringWithFormat:@"#%d-#%d(%d,%.1f°)", i, j, nIn, err3D * 180.0 / M_PI]];
            }
        }
        if (rescuedCount > 0) {
            diag([NSString stringWithFormat:@"GyroRescue: %d pairs [%@]", rescuedCount, [rescuedList componentsJoinedByString:@" "]]);
        }
    }

    // 2c. Inject gyro-validated Apple Vision AI pairwise homographies to reinforce weak SIFT pairs
    if (!visionPairs.empty()) {
        injectVisionAIHomographies(
            visionPairs, visionW, visionH,
            features, pairwiseMatches,
            gyroCam2World, hasValidGyros, expectedWorkFocal
        );
    }
    {
        int keptPairs = 0;
        int loopInliers = 0;
        double loopConf = 0.0;
        for (const auto &m : pairwiseMatches) {
            if (m.src_img_idx >= 0 && m.src_img_idx < m.dst_img_idx && m.confidence > 0.36) {
                keptPairs++;
            }
            if ((m.src_img_idx == 0 && m.dst_img_idx == numImages - 1) ||
                (m.src_img_idx == numImages - 1 && m.dst_img_idx == 0)) {
                if (m.confidence > loopConf) {
                    loopConf = m.confidence;
                    loopInliers = m.num_inliers;
                }
            }
        }
        diag([NSString stringWithFormat:@"Match: raw=%d gyroRej=%d kept(>0.36)=%d visionIn=%zu loop(0<->%d)=%d(c=%.2f)",
              rawValidPairs, gyroRejectedPairs, keptPairs, visionPairs.size(), numImages - 1, loopInliers, loopConf]);
    }

    // Precompute CoreMotion Gyro -> OpenCV 3D rotations BEFORE bundle adjustment for true Gyro-First solving!
    std::vector<cv::Mat> R_gyro_cv;
    if (hasValidGyros) {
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

        R_gyro_cv.resize(numImages);
        for (int i = 0; i < numImages; i++) {
            R_gyro_cv[i] = R_cm2cv * gyroCam2World[i];
        }
    }
    const std::vector<cv::Mat> *gyroInitPtr = hasValidGyros ? &R_gyro_cv : nullptr;

    // 3. 3-Pass Confidence Cascade (0.78 -> 0.54 -> 0.36) + Gyro-First Locked Shared Focal Length
    if (g_cancelStitch.load()) { outStatusCode = -99; return false; }
    report(0.44, @"3/6 Locking Gyro + focal & 3D poses…");

    double bundleInitFocal = expectedWorkFocal;
    double sweepErrDeg = 99.0;
    if (hasValidGyros) {
        bundleInitFocal = estimateGyroAnchoredFocal(features, pairwiseMatches, R_gyro_cv, expectedWorkFocal, sweepErrDeg);
        diag([NSString stringWithFormat:@"FocalSweep: %.1f->%.1f(x%.2f, err=%.2f°)",
              expectedWorkFocal, bundleInitFocal, bundleInitFocal / std::max(1.0, expectedWorkFocal), sweepErrDeg]);
    }

    double huginRadialB = 0.0;
    bool usedModernSolver = false;
    std::vector<cv::Mat> modernRotations;
    double modernFocal = bundleInitFocal;

    if (hasValidGyros && (stitchMode == 1 || stitchMode == 2)) {
        int so3Edges = 0;
        double so3AvgDeg = 0.0, so3MaxDeg = 0.0;
        bool so3Ok = solveGyroAnchoredSO3(
            numImages, pairwiseMatches, R_gyro_cv, bundleInitFocal,
            modernRotations, so3Edges, so3AvgDeg, so3MaxDeg
        );
        if (so3Ok) {
            usedModernSolver = true;
            diag([NSString stringWithFormat:@"GyroSO3: edges=%d solved=%d/%d avgDev=%.2f° maxDev=%.2f°",
                  so3Edges, numImages, numImages, so3AvgDeg, so3MaxDeg]);
        }
#ifdef HAVE_LIBPANO13
        if (stitchMode == 2 && usedModernSolver) {
            int cpCnt = 0, nfev = 0;
            bool lmOk = solveHuginLibpanoLM(
                numImages, features, pairwiseMatches, R_gyro_cv, bundleInitFocal,
                modernRotations, modernFocal, huginRadialB, cpCnt, nfev
            );
            diag([NSString stringWithFormat:@"Hugin[libpano13]: ok=%d cps=%d nfev=%d radialB=%.5f focal=%.1f->%.1f",
                  lmOk ? 1 : 0, cpCnt, nfev, huginRadialB, bundleInitFocal, modernFocal]);
        }
#endif
    }

    BundleAttemptResult best;
    if (!usedModernSolver) {
    double highConf = (numImages >= 10) ? 0.78 : 0.65;
    best = tryBundleAdjustPass(features, pairwiseMatches, highConf, bundleInitFocal, gyroInitPtr, false);

    if (!best.ok || (int)best.indices.size() < numImages) {
        BundleAttemptResult second = tryBundleAdjustPass(features, pairwiseMatches, 0.54, bundleInitFocal, gyroInitPtr, false);
        if (second.ok && (!best.ok || second.indices.size() > best.indices.size())) {
            best = std::move(second);
        }
    }
    if (!best.ok || (int)best.indices.size() < numImages) {
        BundleAttemptResult third = tryBundleAdjustPass(features, pairwiseMatches, 0.36, bundleInitFocal, gyroInitPtr, false);
        if (third.ok && (!best.ok || third.indices.size() > best.indices.size())) {
            best = std::move(third);
        }
    }

    // v14.3.0: Detect 22-frame LM freeze (<0.05° avg movement) or open-chain curl (>=2 frames >6.5° from gyro)
    // and auto-recover via Rotation-Only BundleAdjusterReproj locked at the Gyro-Anchored Focal!
    if (hasValidGyros && best.ok && best.indices.size() >= 2) {
        cv::Mat Mchk = cv::Mat::zeros(3, 3, CV_64F);
        for (size_t pos = 0; pos < best.indices.size(); pos++) {
            int idx = best.indices[pos];
            cv::Mat R64; best.cameras[pos].R.convertTo(R64, CV_64F);
            Mchk += R_gyro_cv[idx] * R64.t();
        }
        cv::Mat Rchk = projectToSO3(Mchk);
        double chkMaxDeg = 0.0; int chkOutliers = 0;
        for (size_t pos = 0; pos < best.indices.size(); pos++) {
            int idx = best.indices[pos];
            cv::Mat R64; best.cameras[pos].R.convertTo(R64, CV_64F);
            double d = rotationGeodesicAngleRad(Rchk * R64, R_gyro_cv[idx]) * 180.0 / M_PI;
            chkMaxDeg = std::max(chkMaxDeg, d);
            if (d > 6.5) chkOutliers++;
        }
        bool isFrozen = (chkMaxDeg < 0.05);
        bool isCurled = (chkOutliers >= 2);
        if (isFrozen || isCurled) {
            BundleAttemptResult recovered = tryBundleAdjustPass(features, pairwiseMatches, 0.45, bundleInitFocal, gyroInitPtr, true);
            if (recovered.ok && recovered.indices.size() >= 2) {
                diag([NSString stringWithFormat:@"BundleRecover(%s): lockF=%.1f solved=%zu/%d",
                      isFrozen ? "FROZEN" : "CURLED", bundleInitFocal, recovered.indices.size(), numImages]);
                best = std::move(recovered);
            }
        }
    }

    } // end if (!usedModernSolver)

    if (usedModernSolver) {
        best.ok = true;
        best.sharedFocal = modernFocal;
        best.indices.resize(numImages);
        best.cameras.resize(numImages);
        for (int i = 0; i < numImages; i++) {
            best.indices[i] = i;
            best.cameras[i].focal = modernFocal;
            best.cameras[i].aspect = 1.0;
            best.cameras[i].ppx = features[i].img_size.width * 0.5;
            best.cameras[i].ppy = features[i].img_size.height * 0.5;
            best.cameras[i].t = cv::Mat::zeros(3, 1, CV_32F);
            modernRotations[i].convertTo(best.cameras[i].R, CV_32F);
        }
    }

    if ((!best.ok || best.indices.size() < 2) && !hasValidGyros) {
        outStatusCode = best.statusCode;
        return false;
    }

    std::vector<cv::Mat> usedFullImgs;
    std::vector<cv::Mat> usedSeamImgs;
    std::vector<int> usedOrigIdx;
    std::vector<cv::Size> usedFullSizes;
    std::vector<cv::detail::CameraParams> cameras;
    float warpedImageScale = (float)((best.ok && best.sharedFocal > 10.0) ? best.sharedFocal : expectedWorkFocal);

    if (hasValidGyros) {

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
                if (rotationGeodesicAngleRad(R_aligned, R_gyro_cv[idx]) <= 6.0 * M_PI / 180.0) {
                    M_inlier += R_gyro_cv[idx] * R64.t();
                    inlierCount++;
                }
            }
            if (inlierCount >= 2) {
                R_sift2cv = projectToSO3(M_inlier);
            }
        }

        // v14.2.2: 6.5-deg Gyro-Anchored Loop Lock (prevents 9°+ 360° drift without forcing 4.8° frames to raw gyro!)
        const double maxPoseDeviationRad = 6.5 * M_PI / 180.0;
        usedFullImgs.reserve(numImages);
        usedSeamImgs.reserve(numImages);
        usedFullSizes.reserve(numImages);
        cameras.reserve(numImages);

        double maxDevDeg = 0.0, sumDevDeg = 0.0;
        int solvedUsedCount = 0, gyroFallbackCount = 0;
        std::vector<bool> isSolvedFrame(numImages, false);
        NSMutableArray<NSString *> *perFrameDev = [NSMutableArray arrayWithCapacity:numImages];
        for (int i = 0; i < numImages; i++) {
            usedFullImgs.push_back(fullImgs[i]);
            usedSeamImgs.push_back(seamImgs[i]);
            usedOrigIdx.push_back(i);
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
                double devRad = rotationGeodesicAngleRad(R_aligned, R_gyro_cv[i]);
                double devDeg = devRad * 180.0 / M_PI;
                maxDevDeg = std::max(maxDevDeg, devDeg);
                sumDevDeg += devDeg;
                if (devRad <= maxPoseDeviationRad) {
                    finalR64 = R_aligned;
                    solvedUsedCount++;
                    isSolvedFrame[i] = true;
                    [perFrameDev addObject:[NSString stringWithFormat:@"#%d:%.1f°", i, devDeg]];
                } else {
                    gyroFallbackCount++;
                    [perFrameDev addObject:[NSString stringWithFormat:@"#%d:%.1f°(FB)", i, devDeg]];
                }
            } else {
                gyroFallbackCount++;
                [perFrameDev addObject:[NSString stringWithFormat:@"#%d:UNSOLVED", i]];
            }
            finalR64.convertTo(cam.R, CV_32F);
            cameras.push_back(cam);
        }

        // v14.3.0: Multi-Pass Iterative Outlier Rotation Snap (up to 4 hops, <2ms)
        if (gyroFallbackCount > 0 && solvedUsedCount >= 1) {
            NSMutableArray<NSString *> *snappedStrs = [NSMutableArray array];
            for (int pass = 0; pass < 4 && gyroFallbackCount > 0; pass++) {
                bool anySnapped = false;
                for (int i = 0; i < numImages; i++) {
                    if (isSolvedFrame[i]) continue;
                    cv::Mat M_snap = cv::Mat::zeros(3, 3, CV_64F);
                    int snapNbrs = 0;
                    for (int j = 0; j < numImages; j++) {
                        if (!isSolvedFrame[j] || j == i) continue;
                        int idxJI = j * numImages + i;
                        if (idxJI < 0 || idxJI >= (int)pairwiseMatches.size()) continue;
                        const auto &m = pairwiseMatches[idxJI];
                        if (m.confidence < 0.45 || m.H.empty()) continue;
                        cv::Mat R_rel;
                        if (!homographyToRotation(m.H, (double)warpedImageScale, 0.0, 0.0, R_rel)) continue;
                        cv::Mat R_j64;
                        cameras[j].R.convertTo(R_j64, CV_64F);
                        cv::Mat R_cand = R_j64 * R_rel.t();
                        double candDev = rotationGeodesicAngleRad(R_cand, R_gyro_cv[i]);
                        if (candDev <= maxPoseDeviationRad) {
                            M_snap += std::max(0.5, m.confidence) * R_cand;
                            snapNbrs++;
                        }
                    }
                    if (snapNbrs > 0) {
                        cv::Mat R_snapped = projectToSO3(M_snap);
                        double snapDevDeg = rotationGeodesicAngleRad(R_snapped, R_gyro_cv[i]) * 180.0 / M_PI;
                        R_snapped.convertTo(cameras[i].R, CV_32F);
                        isSolvedFrame[i] = true;
                        solvedUsedCount++;
                        gyroFallbackCount--;
                        anySnapped = true;
                        [snappedStrs addObject:[NSString stringWithFormat:@"#%d->%.1f°(%dnbr)", i, snapDevDeg, snapNbrs]];
                    }
                }
                if (!anySnapped) break;
            }
            if (snappedStrs.count > 0) {
                diag([NSString stringWithFormat:@"PoseSnap: %@", [snappedStrs componentsJoinedByString:@" "]]);
            }
        }
        diag([NSString stringWithFormat:@"PosePerFrame: %@", [perFrameDev componentsJoinedByString:@" "]]);

        // v14.1.0: Gravity-Locked Auto-Horizon (locks global panorama equator strictly to Earth gravity
        // without altering any relative inter-frame SIFT/Vision rotations: R_i^T * R_j is invariant!)
        double horizonLevelDeg = 0.0;
        cv::Vec3d sumWorldUp(0.0, 0.0, 0.0);
        for (int i = 0; i < numImages; i++) {
            cv::Mat camR64;
            cameras[i].R.convertTo(camR64, CV_64F);
            cv::Mat dR = camR64 * R_gyro_cv[i].t();
            // Map true gravity-UP (0, -1, 0) through residual drift dR
            cv::Vec3d uWorld(
                -dR.at<double>(0, 1),
                -dR.at<double>(1, 1),
                -dR.at<double>(2, 1)
            );
            sumWorldUp += uWorld;
        }
        if (cv::norm(sumWorldUp) > 1e-4) {
            cv::Vec3d uAvg = normalizeVec(sumWorldUp);
            const cv::Vec3d targetUp(0.0, -1.0, 0.0);
            cv::Vec3d axis = uAvg.cross(targetUp);
            double sinA = cv::norm(axis);
            double cosA = clampDouble(uAvg.dot(targetUp), -1.0, 1.0);
            double angle = std::atan2(sinA, cosA);
            if (sinA > 1e-6 && angle <= 20.0 * M_PI / 180.0) {
                horizonLevelDeg = angle * 180.0 / M_PI;
                cv::Vec3d rotVec = (axis / sinA) * angle;
                cv::Mat R_level64;
                cv::Rodrigues(rotVec, R_level64);
                cv::Mat R_level32;
                R_level64.convertTo(R_level32, CV_32F);
                for (int i = 0; i < numImages; i++) {
                    cameras[i].R = R_level32 * cameras[i].R;
                }
            }
        }
        double avgDevDeg = (solvedUsedCount + gyroFallbackCount > 0) ? (sumDevDeg / std::max(1, (int)best.indices.size())) : 0.0;
        diag([NSString stringWithFormat:@"Pose: solved=%d/%d gyroFallback=%d focal=%.1f->%.1f(x%.2f) gyroDev(avg/max)=%.2f/%.2f° horizon=%.2f°",
              solvedUsedCount, numImages, gyroFallbackCount, expectedWorkFocal, warpedImageScale,
              warpedImageScale / std::max(1.0, expectedWorkFocal), avgDevDeg, maxDevDeg, horizonLevelDeg]);
    } else {
        const std::vector<int> &indices = best.indices;
        cameras = std::move(best.cameras);
        for (size_t i = 0; i < indices.size(); i++) {
            int idx = indices[i];
            usedFullImgs.push_back(fullImgs[idx]);
            usedSeamImgs.push_back(seamImgs[idx]);
            usedOrigIdx.push_back(idx);
            usedFullSizes.push_back(fullSizes[idx]);
            cameras[i].focal = warpedImageScale;
        }

        std::vector<cv::Mat> rmats;
        for (const auto &cam : cameras) rmats.push_back(cam.R.clone());
        cv::detail::waveCorrect(rmats, cv::detail::WAVE_CORRECT_HORIZ);
        for (size_t i = 0; i < cameras.size(); i++) cameras[i].R = rmats[i];
    }

    const int nUsed = (int)usedFullImgs.size();

    // 4. Warp seam-scale images onto true Spherical projection
    if (g_cancelStitch.load()) { outStatusCode = -99; return false; }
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
        cv::Mat seamSrc = usedSeamImgs[i];
#ifdef HAVE_LIBPANO13
        if (stitchMode == 2 && std::abs(huginRadialB) > 1e-4) {
            seamSrc = applyLibpanoRadialUndistort(seamSrc, huginRadialB);
        }
#endif
        corners[i] = warper->warp(seamSrc, K, cameras[i].R, cv::INTER_LINEAR, cv::BORDER_REFLECT, imagesWarped[i]);
        sizes[i] = imagesWarped[i].size();
        warper->warp(mask, K, cameras[i].R, cv::INTER_NEAREST, cv::BORDER_CONSTANT, masksWarped[i]);
        imagesWarped[i].convertTo(imagesWarpedF[i], CV_32F);
    }

    // 4b. Stiff Micro-APAP 4x4 Mesh (scale-invariant normalized displacement, max ±10px at compose res)
    // Computed and applied BEFORE SeamFinder so GraphCut/DpSeamFinder routes seams on ALREADY-ALIGNED frames
    // with 100% watertight masks (zero seam holes, zero blurry inpaint patches, zero bent ceiling lines!).
    const int kGridN = 5; // 4x4 cells = 5x5 control vertices
    std::vector<cv::Mat> meshDxNorm(nUsed), meshDyNorm(nUsed);
    std::vector<bool> meshActive(nUsed, false);
    try {
        std::vector<int> origToUsed(numImages, -1);
        for (int u = 0; u < nUsed; u++) {
            if (usedOrigIdx[u] >= 0 && usedOrigIdx[u] < numImages) origToUsed[usedOrigIdx[u]] = u;
        }
        std::vector<cv::Mat> accDx(nUsed), accDy(nUsed), accW(nUsed);
        for (int u = 0; u < nUsed; u++) {
            accDx[u] = cv::Mat::zeros(kGridN, kGridN, CV_32F);
            accDy[u] = cv::Mat::zeros(kGridN, kGridN, CV_32F);
            accW[u]  = cv::Mat::zeros(kGridN, kGridN, CV_32F);
        }
        std::vector<cv::Mat> Kseam(nUsed);
        for (int u = 0; u < nUsed; u++) {
            cv::Mat_<float> K;
            cameras[u].K().convertTo(K, CV_32F);
            K(0, 0) *= seamWorkAspect; K(0, 2) *= seamWorkAspect;
            K(1, 1) *= seamWorkAspect; K(1, 2) *= seamWorkAspect;
            Kseam[u] = K;
        }

        auto splatVertex = [&](int u, float relX, float relY, float dx, float dy, float w) {
            float fw = (float)std::max(1, sizes[u].width - 1);
            float fh = (float)std::max(1, sizes[u].height - 1);
            float gx = std::max(0.0f, std::min((float)(kGridN - 1), (relX / fw) * (kGridN - 1)));
            float gy = std::max(0.0f, std::min((float)(kGridN - 1), (relY / fh) * (kGridN - 1)));
            int x0 = (int)std::floor(gx), y0 = (int)std::floor(gy);
            int x1 = std::min(kGridN - 1, x0 + 1), y1 = std::min(kGridN - 1, y0 + 1);
            float tx = gx - x0, ty = gy - y0;
            float w00 = (1 - tx) * (1 - ty) * w, w10 = tx * (1 - ty) * w;
            float w01 = (1 - tx) * ty * w,       w11 = tx * ty * w;
            accDx[u].at<float>(y0, x0) += dx * w00; accDy[u].at<float>(y0, x0) += dy * w00; accW[u].at<float>(y0, x0) += w00;
            accDx[u].at<float>(y0, x1) += dx * w10; accDy[u].at<float>(y0, x1) += dy * w10; accW[u].at<float>(y0, x1) += w10;
            accDx[u].at<float>(y1, x0) += dx * w01; accDy[u].at<float>(y1, x0) += dy * w01; accW[u].at<float>(y1, x0) += w01;
            accDx[u].at<float>(y1, x1) += dx * w11; accDy[u].at<float>(y1, x1) += dy * w11; accW[u].at<float>(y1, x1) += w11;
        };

        // v14.2.6: Rigid 4x4 APAP with unlocked seam-scale range (~16.8px gate, ~7.8px clamp at 335px seam res)
        // Outdoor low-parallax stays ~0.5px rigid; tight indoor 4-10px door/tile steps now close cleanly without bending lines!
        float refW = (float)std::max(100, sizes[0].width);
        const float maxParallaxSeam = 60.0f * (refW / 1200.0f);
        const float maxClampSeam    = 28.0f * (refW / 1200.0f);

        double reprojSum = 0.0, reprojMax = 0.0;
        long long reprojCnt = 0;

        for (const auto &m : pairwiseMatches) {
            if (m.src_img_idx < 0 || m.dst_img_idx < 0 || m.src_img_idx >= m.dst_img_idx) continue;
            if (m.confidence < 0.45 || m.matches.empty() || m.inliers_mask.size() != m.matches.size()) continue;
            int uI = origToUsed[m.src_img_idx];
            int uJ = origToUsed[m.dst_img_idx];
            if (uI < 0 || uJ < 0) continue;

            const auto &kpI = features[m.src_img_idx].keypoints;
            const auto &kpJ = features[m.dst_img_idx].keypoints;
            for (size_t k = 0; k < m.matches.size(); k++) {
                if (!m.inliers_mask[k]) continue;
                int qi = m.matches[k].queryIdx, ti = m.matches[k].trainIdx;
                if (qi < 0 || qi >= (int)kpI.size() || ti < 0 || ti >= (int)kpJ.size()) continue;

                cv::Point2f pI_img(kpI[qi].pt.x * seamWorkAspect, kpI[qi].pt.y * seamWorkAspect);
                cv::Point2f pJ_img(kpJ[ti].pt.x * seamWorkAspect, kpJ[ti].pt.y * seamWorkAspect);
                cv::Point2f pI_sph = warper->warpPoint(pI_img, Kseam[uI], cameras[uI].R);
                cv::Point2f pJ_sph = warper->warpPoint(pJ_img, Kseam[uJ], cameras[uJ].R);

                float dx = pJ_sph.x - pI_sph.x;
                float dy = pJ_sph.y - pI_sph.y;
                if (std::abs(dx) > maxParallaxSeam || std::abs(dy) > maxParallaxSeam) continue;

                double errPx = std::hypot(dx, dy);
                reprojSum += errPx;
                reprojMax = std::max(reprojMax, errPx);
                reprojCnt++;

                splatVertex(uI, pI_sph.x - corners[uI].x, pI_sph.y - corners[uI].y,  0.5f * dx,  0.5f * dy, 1.0f);
                splatVertex(uJ, pJ_sph.x - corners[uJ].x, pJ_sph.y - corners[uJ].y, -0.5f * dx, -0.5f * dy, 1.0f);
            }
        }
        if (reprojCnt > 0) {
            diag([NSString stringWithFormat:@"Reproj(seam): inliers=%lld avg=%.2fpx max=%.2fpx",
                  reprojCnt, reprojSum / (double)reprojCnt, reprojMax]);
        }

        for (int u = 0; u < nUsed; u++) {
            cv::Mat dxM = cv::Mat::zeros(kGridN, kGridN, CV_32F);
            cv::Mat dyM = cv::Mat::zeros(kGridN, kGridN, CV_32F);
            cv::Mat filled = cv::Mat::zeros(kGridN, kGridN, CV_8U);
            bool anyData = false;
            for (int y = 0; y < kGridN; y++) {
                for (int x = 0; x < kGridN; x++) {
                    float w = accW[u].at<float>(y, x);
                    if (w > 0.5f) {
                        // Responsive Tikhonov damping (w + 0.8) closes 4-10px indoor parallax while 4x4 grid keeps lines straight
                        dxM.at<float>(y, x) = accDx[u].at<float>(y, x) / (w + 0.8f);
                        dyM.at<float>(y, x) = accDy[u].at<float>(y, x) / (w + 0.8f);
                        filled.at<uchar>(y, x) = 1;
                        anyData = true;
                    }
                }
            }
            if (!anyData) continue;

            // v14.2.9: Propagate valid wall/horizon shifts into blank ceiling/sky cells before Laplacian smooth
            // so blank top/bottom cells never snap back to 0 or dilute adjacent wall alignment.
            for (int hop = 0; hop < kGridN; hop++) {
                cv::Mat nx = dxM.clone(), ny = dyM.clone(), nf = filled.clone();
                bool changed = false;
                const int ox[4] = {-1, 1, 0, 0}, oy[4] = {0, 0, -1, 1};
                for (int y = 0; y < kGridN; y++) {
                    for (int x = 0; x < kGridN; x++) {
                        if (filled.at<uchar>(y, x)) continue;
                        float sx = 0, sy = 0; int cnt = 0;
                        for (int d = 0; d < 4; d++) {
                            int xx = x + ox[d], yy = y + oy[d];
                            if (xx >= 0 && xx < kGridN && yy >= 0 && yy < kGridN && filled.at<uchar>(yy, xx)) {
                                sx += dxM.at<float>(yy, xx);
                                sy += dyM.at<float>(yy, xx);
                                cnt++;
                            }
                        }
                        if (cnt > 0) {
                            nx.at<float>(y, x) = 0.85f * (sx / cnt);
                            ny.at<float>(y, x) = 0.85f * (sy / cnt);
                            nf.at<uchar>(y, x) = 1;
                            changed = true;
                        }
                    }
                }
                dxM = nx; dyM = ny; filled = nf;
                if (!changed) break;
            }

            // 2 passes of C1 Laplacian smoothing keeps horizons & architectural lines straight without squashing shifts
            for (int iter = 0; iter < 2; iter++) {
                cv::Mat nx = dxM.clone(), ny = dyM.clone();
                for (int y = 0; y < kGridN; y++) {
                    for (int x = 0; x < kGridN; x++) {
                        float sx = 0, sy = 0; int cnt = 0;
                        const int ox[4] = {-1, 1, 0, 0}, oy[4] = {0, 0, -1, 1};
                        for (int d = 0; d < 4; d++) {
                            int xx = x + ox[d], yy = y + oy[d];
                            if (xx >= 0 && xx < kGridN && yy >= 0 && yy < kGridN) {
                                sx += dxM.at<float>(yy, xx);
                                sy += dyM.at<float>(yy, xx);
                                cnt++;
                            }
                        }
                        if (cnt > 0) {
                            float selfW = (accW[u].at<float>(y, x) > 0.5f) ? 0.65f : 0.25f;
                            nx.at<float>(y, x) = selfW * dxM.at<float>(y, x) + (1.0f - selfW) * (sx / cnt);
                            ny.at<float>(y, x) = selfW * dyM.at<float>(y, x) + (1.0f - selfW) * (sy / cnt);
                        }
                    }
                }
                dxM = nx; dyM = ny;
            }

            float maxMag = 0.0f;
            float invW = 1.0f / (float)std::max(1, sizes[u].width);
            float invH = 1.0f / (float)std::max(1, sizes[u].height);
            cv::Mat dxN(kGridN, kGridN, CV_32F), dyN(kGridN, kGridN, CV_32F);
            for (int y = 0; y < kGridN; y++) {
                for (int x = 0; x < kGridN; x++) {
                    float cx = std::max(-maxClampSeam, std::min(maxClampSeam, dxM.at<float>(y, x)));
                    float cy = std::max(-maxClampSeam, std::min(maxClampSeam, dyM.at<float>(y, x)));
                    maxMag = std::max(maxMag, std::hypot(cx, cy));
                    dxN.at<float>(y, x) = cx * invW;
                    dyN.at<float>(y, x) = cy * invH;
                }
            }
            if (maxMag >= 0.25f) {
                meshDxNorm[u] = dxN;
                meshDyNorm[u] = dyN;
                meshActive[u] = true;

                // Apply the exact same APAP warp to seam-scale images & masks BEFORE SeamFinder!
                cv::Mat sImg = imagesWarped[u].getMat(cv::ACCESS_READ);
                cv::Mat sMask = masksWarped[u].getMat(cv::ACCESS_READ);
                if (!sImg.empty() && sImg.cols > 8 && sImg.rows > 8) {
                    cv::Mat sDx, sDy;
                    cv::resize(dxN, sDx, sImg.size(), 0, 0, cv::INTER_LINEAR);
                    cv::resize(dyN, sDy, sImg.size(), 0, 0, cv::INTER_LINEAR);
                    cv::Mat sMapX(sImg.size(), CV_32F), sMapY(sImg.size(), CV_32F);
                    float wF = (float)sImg.cols, hF = (float)sImg.rows;
                    for (int y = 0; y < sImg.rows; y++) {
                        float *mx = sMapX.ptr<float>(y), *my = sMapY.ptr<float>(y);
                        const float *dxp = sDx.ptr<float>(y), *dyp = sDy.ptr<float>(y);
                        for (int x = 0; x < sImg.cols; x++) {
                            mx[x] = (float)x - dxp[x] * wF;
                            my[x] = (float)y - dyp[x] * hF;
                        }
                    }
                    cv::Mat warpedImg, warpedMask;
                    cv::remap(sImg, warpedImg, sMapX, sMapY, cv::INTER_LINEAR, cv::BORDER_REPLICATE);
                    cv::remap(sMask, warpedMask, sMapX, sMapY, cv::INTER_NEAREST, cv::BORDER_CONSTANT, cv::Scalar(0));
                    warpedImg.copyTo(imagesWarped[u]);
                    warpedMask.copyTo(masksWarped[u]);
                    imagesWarped[u].convertTo(imagesWarpedF[u], CV_32F);
                }
            }
        }
    } catch (...) {
        // Safely fall back to pure rigid spherical warp if APAP encounters any edge case
    }

    {
        int apapActive = 0;
        float apapMaxPx = 0.0f;
        NSMutableArray<NSString *> *perFrame = [NSMutableArray array];
        for (int u = 0; u < nUsed; u++) {
            float fp = 0.0f;
            if (meshActive[u]) {
                apapActive++;
                double mxX = 0, mxY = 0;
                cv::minMaxLoc(cv::abs(meshDxNorm[u]), nullptr, &mxX);
                cv::minMaxLoc(cv::abs(meshDyNorm[u]), nullptr, &mxY);
                fp = (float)std::hypot(mxX * sizes[u].width, mxY * sizes[u].height);
                apapMaxPx = std::max(apapMaxPx, fp);
            }
            if (nUsed <= 16) {
                [perFrame addObject:[NSString stringWithFormat:@"#%d:%.2fpx", usedOrigIdx[u], fp]];
            }
        }
        diag([NSString stringWithFormat:@"APAP: active=%d/%d maxSeamDisp=%.2fpx%@",
              apapActive, nUsed, apapMaxPx,
              perFrame.count > 0 ? [NSString stringWithFormat:@" [%@]", [perFrame componentsJoinedByString:@" "]] : @""]);
    }

    // 4c. v15.1 Mode 1 & 2: DIS Optical-Flow Dense Parallax Seam Alignment (CV_8U safe, eliminates indoor double-cuts!)
    if ((stitchMode == 1 || stitchMode == 2) && nUsed >= 2) {
        try {
            cv::Ptr<cv::DISOpticalFlow> dis = cv::DISOpticalFlow::create(cv::DISOpticalFlow::PRESET_FAST);
            dis->setFinestScale(2);
            dis->setPatchSize(8);
            dis->setPatchStride(4);

            const int kFlowGrid = 12;
            std::vector<cv::Mat> fAccDx(nUsed), fAccDy(nUsed), fAccW(nUsed);
            for (int u = 0; u < nUsed; u++) {
                fAccDx[u] = cv::Mat::zeros(kFlowGrid, kFlowGrid, CV_32F);
                fAccDy[u] = cv::Mat::zeros(kFlowGrid, kFlowGrid, CV_32F);
                fAccW[u]  = cv::Mat::zeros(kFlowGrid, kFlowGrid, CV_32F);
            }

            std::vector<cv::Mat> graySeam(nUsed), maskSeamMat(nUsed);
            for (int u = 0; u < nUsed; u++) {
                cv::Mat bgr = imagesWarped[u].getMat(cv::ACCESS_READ);
                cv::Mat bgr8;
                if (bgr.depth() != CV_8U) {
                    bgr.convertTo(bgr8, CV_8U);
                } else {
                    bgr8 = bgr;
                }
                cv::cvtColor(bgr8, graySeam[u], cv::COLOR_BGR2GRAY);
                maskSeamMat[u] = masksWarped[u].getMat(cv::ACCESS_READ).clone();
            }

            float refW = (float)std::max(100, sizes[0].width);
            // Gentle cap on Hugin Core (Mode 2) to preserve straight architecture while snapping close-range parallax
            const float flowBase = (stitchMode == 2) ? 24.0f : 34.0f;
            const float maxFlowPx = flowBase * (refW / 1200.0f);
            int flowPairs = 0;

            for (int u = 0; u < nUsed; u++) {
                cv::Rect rU(corners[u], sizes[u]);
                for (int v = u + 1; v < nUsed; v++) {
                    cv::Rect rV(corners[v], sizes[v]);
                    cv::Rect ov = rU & rV;
                    if (ov.width < 48 || ov.height < 48) continue;

                    cv::Rect locU(ov.x - rU.x, ov.y - rU.y, ov.width, ov.height);
                    cv::Rect locV(ov.x - rV.x, ov.y - rV.y, ov.width, ov.height);
                    cv::Mat mBoth = maskSeamMat[u](locU) & maskSeamMat[v](locV);
                    int validPx = cv::countNonZero(mBoth);
                    if (validPx < 400) continue;

                    cv::Mat gU = graySeam[u](locU).clone();
                    cv::Mat gV = graySeam[v](locV).clone();
                    cv::Mat flowUV;
                    try {
                        dis->calc(gU, gV, flowUV);
                    } catch (...) {
                        continue;
                    }
                    if (flowUV.empty() || flowUV.size() != gU.size()) continue;
                    flowPairs++;

                    int step = std::max(2, std::min(ov.width, ov.height) / 28);
                    float fwU = (float)std::max(1, sizes[u].width - 1);
                    float fhU = (float)std::max(1, sizes[u].height - 1);
                    float fwV = (float)std::max(1, sizes[v].width - 1);
                    float fhV = (float)std::max(1, sizes[v].height - 1);

                    for (int y = 2; y < ov.height - 2; y += step) {
                        const uchar *mp = mBoth.ptr<uchar>(y);
                        const cv::Point2f *fp = flowUV.ptr<cv::Point2f>(y);
                        for (int x = 2; x < ov.width - 2; x += step) {
                            if (mp[x] == 0) continue;
                            float fx = fp[x].x, fy = fp[x].y;
                            if (!std::isfinite(fx) || !std::isfinite(fy)) continue;
                            float mag = std::hypot(fx, fy);
                            if (mag < 0.4f || mag > maxFlowPx) continue;

                            // Split displacement symmetrically: U moves +0.5*flow, V moves -0.5*flow
                            float halfX = 0.45f * fx, halfY = 0.45f * fy;
                            float w = 1.0f / (1.0f + 0.15f * mag);

                            int guX = std::min(kFlowGrid - 1, std::max(0, (int)((locU.x + x) / fwU * (kFlowGrid - 1) + 0.5f)));
                            int guY = std::min(kFlowGrid - 1, std::max(0, (int)((locU.y + y) / fhU * (kFlowGrid - 1) + 0.5f)));
                            fAccDx[u].at<float>(guY, guX) += halfX * w;
                            fAccDy[u].at<float>(guY, guX) += halfY * w;
                            fAccW[u].at<float>(guY, guX)  += w;

                            int gvX = std::min(kFlowGrid - 1, std::max(0, (int)((locV.x + x) / fwV * (kFlowGrid - 1) + 0.5f)));
                            int gvY = std::min(kFlowGrid - 1, std::max(0, (int)((locV.y + y) / fhV * (kFlowGrid - 1) + 0.5f)));
                            fAccDx[v].at<float>(gvY, gvX) -= halfX * w;
                            fAccDy[v].at<float>(gvY, gvX) -= halfY * w;
                            fAccW[v].at<float>(gvY, gvX)  += w;
                        }
                    }
                }
            }

            int disActive = 0;
            float disMaxPx = 0.0f;
            for (int u = 0; u < nUsed; u++) {
                cv::Mat dxG = cv::Mat::zeros(kFlowGrid, kFlowGrid, CV_32F);
                cv::Mat dyG = cv::Mat::zeros(kFlowGrid, kFlowGrid, CV_32F);
                float maxMag = 0.0f;
                for (int r = 0; r < kFlowGrid; r++) {
                    for (int c = 0; c < kFlowGrid; c++) {
                        float w = fAccW[u].at<float>(r, c);
                        if (w > 0.5f) {
                            float dx = fAccDx[u].at<float>(r, c) / (w + 1.5f);
                            float dy = fAccDy[u].at<float>(r, c) / (w + 1.5f);
                            float mag = std::hypot(dx, dy);
                            float cap = maxFlowPx * 0.55f;
                            if (mag > cap) { dx *= (cap / mag); dy *= (cap / mag); mag = cap; }
                            dxG.at<float>(r, c) = dx;
                            dyG.at<float>(r, c) = dy;
                            maxMag = std::max(maxMag, mag);
                        }
                    }
                }
                if (maxMag < 0.35f) continue;

                cv::GaussianBlur(dxG, dxG, cv::Size(3, 3), 0.9);
                cv::GaussianBlur(dyG, dyG, cv::Size(3, 3), 0.9);
                disActive++;
                disMaxPx = std::max(disMaxPx, maxMag);

                cv::Mat dxNorm = dxG / (float)std::max(1, sizes[u].width);
                cv::Mat dyNorm = dyG / (float)std::max(1, sizes[u].height);

                // Apply DIS residual warp to seam-scale images & masks immediately
                cv::Mat sImg = imagesWarped[u].getMat(cv::ACCESS_READ);
                cv::Mat sMask = masksWarped[u].getMat(cv::ACCESS_READ);
                cv::Mat sDx, sDy;
                cv::resize(dxNorm, sDx, sImg.size(), 0, 0, cv::INTER_LINEAR);
                cv::resize(dyNorm, sDy, sImg.size(), 0, 0, cv::INTER_LINEAR);
                cv::Mat sMapX(sImg.size(), CV_32F), sMapY(sImg.size(), CV_32F);
                float wF = (float)sImg.cols, hF = (float)sImg.rows;
                for (int y = 0; y < sImg.rows; y++) {
                    float *mx = sMapX.ptr<float>(y), *my = sMapY.ptr<float>(y);
                    const float *dxp = sDx.ptr<float>(y), *dyp = sDy.ptr<float>(y);
                    for (int x = 0; x < sImg.cols; x++) {
                        mx[x] = (float)x - dxp[x] * wF;
                        my[x] = (float)y - dyp[x] * hF;
                    }
                }
                cv::Mat wImg, wMask;
                cv::remap(sImg, wImg, sMapX, sMapY, cv::INTER_LINEAR, cv::BORDER_REPLICATE);
                cv::remap(sMask, wMask, sMapX, sMapY, cv::INTER_NEAREST, cv::BORDER_CONSTANT, cv::Scalar(0));
                wImg.copyTo(imagesWarped[u]);
                wMask.copyTo(masksWarped[u]);
                imagesWarped[u].convertTo(imagesWarpedF[u], CV_32F);

                // Compose with existing APAP mesh so full-res composition applies both seamlessly!
                if (meshActive[u] && !meshDxNorm[u].empty()) {
                    cv::Mat baseDx, baseDy;
                    cv::resize(meshDxNorm[u], baseDx, dxNorm.size(), 0, 0, cv::INTER_LINEAR);
                    cv::resize(meshDyNorm[u], baseDy, dyNorm.size(), 0, 0, cv::INTER_LINEAR);
                    meshDxNorm[u] = baseDx + dxNorm;
                    meshDyNorm[u] = baseDy + dyNorm;
                } else {
                    meshDxNorm[u] = dxNorm;
                    meshDyNorm[u] = dyNorm;
                    meshActive[u] = true;
                }
            }
            diag([NSString stringWithFormat:@"DISParallax: pairs=%d active=%d/%d maxSeamFlow=%.2fpx",
                  flowPairs, disActive, nUsed, disMaxPx]);
        } catch (const cv::Exception &e) {
            diag([NSString stringWithFormat:@"DISParallax: skipped (%s)", e.what()]);
        } catch (...) {
            diag(@"DISParallax: skipped (unknown)");
        }
    }

    // 5. Smooth Global Gain Compensation + High-Res Center-Biased GraphCut Seam Finder (0.22 MP)
    report(0.70, @"5/6 Exposure & GraphCut seam routing…");

    // 2-pass global luminance GainCompensator + damped per-channel WB matching (±8% clamp)
    cv::Ptr<cv::detail::GainCompensator> gainComp =
        cv::makePtr<cv::detail::GainCompensator>(2);
    cv::Ptr<cv::detail::ExposureCompensator> compensator = gainComp;
    compensator->feed(corners, imagesWarped, masksWarped);
    std::vector<double> expGains = gainComp->gains();
    {
        if (!expGains.empty()) {
            double gMin = expGains[0], gMax = expGains[0];
            for (double gv : expGains) { gMin = std::min(gMin, gv); gMax = std::max(gMax, gv); }
            diag([NSString stringWithFormat:@"GainComp: range=[%.2f..%.2f]", gMin, gMax]);
        }
    }

    // Apply exposure compensation to seam images FIRST so GraphCut sees true color/parallax differences
    // (not artificial exposure steps!) AND compute damped per-channel WB gains for balcony-vs-room tint matching.
    std::vector<cv::Vec3f> wbGains(nUsed, cv::Vec3f(1.0f, 1.0f, 1.0f));
    for (int i = 0; i < nUsed; i++) {
        cv::Mat imgC = imagesWarped[i].getMat(cv::ACCESS_READ).clone();
        cv::Mat mC   = masksWarped[i].getMat(cv::ACCESS_READ);
        compensator->apply(i, corners[i], imgC, mC);
        imgC.copyTo(imagesWarped[i]);
    }
    try {
        // Compute gentle per-channel WB correction (±8% max relative to luminance) on well-exposed overlap pixels
        std::vector<cv::Vec3d> sumSelf(nUsed, cv::Vec3d(0, 0, 0));
        std::vector<cv::Vec3d> sumRef(nUsed, cv::Vec3d(0, 0, 0));
        std::vector<double> sumCnt(nUsed, 0.0);
        for (int i = 0; i < nUsed; i++) {
            cv::Rect ri(corners[i], sizes[i]);
            cv::Mat imI = imagesWarped[i].getMat(cv::ACCESS_READ);
            cv::Mat mI  = masksWarped[i].getMat(cv::ACCESS_READ);
            for (int j = i + 1; j < nUsed; j++) {
                cv::Rect rj(corners[j], sizes[j]);
                cv::Rect ov = ri & rj;
                if (ov.width < 12 || ov.height < 12) continue;
                cv::Mat imJ = imagesWarped[j].getMat(cv::ACCESS_READ);
                cv::Mat mJ  = masksWarped[j].getMat(cv::ACCESS_READ);
                for (int y = 0; y < ov.height; y += 2) {
                    const uchar *pMI = mI.ptr<uchar>(ov.y - ri.y + y) + (ov.x - ri.x);
                    const uchar *pMJ = mJ.ptr<uchar>(ov.y - rj.y + y) + (ov.x - rj.x);
                    const cv::Vec3b *pI = imI.ptr<cv::Vec3b>(ov.y - ri.y + y) + (ov.x - ri.x);
                    const cv::Vec3b *pJ = imJ.ptr<cv::Vec3b>(ov.y - rj.y + y) + (ov.x - rj.x);
                    for (int x = 0; x < ov.width; x += 2) {
                        if (!pMI[x] || !pMJ[x]) continue;
                        int li = (pI[x][0] + pI[x][1] + pI[x][2]) / 3;
                        int lj = (pJ[x][0] + pJ[x][1] + pJ[x][2]) / 3;
                        if (li < 24 || li > 235 || lj < 24 || lj > 235) continue;
                        // Reject parallax-mismatched pixels so WB only fits matching surfaces
                        if (std::abs(li - lj) > 35) continue;
                        cv::Vec3d vI(pI[x][0], pI[x][1], pI[x][2]);
                        cv::Vec3d vJ(pJ[x][0], pJ[x][1], pJ[x][2]);
                        cv::Vec3d mid = 0.5 * (vI + vJ);
                        sumSelf[i] += vI; sumRef[i] += mid; sumCnt[i] += 1.0;
                        sumSelf[j] += vJ; sumRef[j] += mid; sumCnt[j] += 1.0;
                    }
                }
            }
        }
        for (int i = 0; i < nUsed; i++) {
            if (sumCnt[i] >= 80.0 && sumSelf[i][0] > 10.0 && sumSelf[i][1] > 10.0 && sumSelf[i][2] > 10.0) {
                float rB = (float)(sumRef[i][0] / sumSelf[i][0]);
                float rG = (float)(sumRef[i][1] / sumSelf[i][1]);
                float rR = (float)(sumRef[i][2] / sumSelf[i][2]);
                float meanR = std::max(0.5f, (rB + rG + rR) / 3.0f);
                // Pure chroma/WB balance normalized to luminance, clamped to [0.86, 1.14] for mixed warm/cool room lighting
                wbGains[i] = cv::Vec3f(
                    std::max(0.86f, std::min(1.14f, rB / meanR)),
                    std::max(0.86f, std::min(1.14f, rG / meanR)),
                    std::max(0.86f, std::min(1.14f, rR / meanR))
                );
            }
        }
    } catch (...) {}
    for (int i = 0; i < nUsed; i++) {
        cv::Mat imgF;
        imagesWarped[i].convertTo(imgF, CV_32FC3);
        cv::multiply(imgF, cv::Scalar(wbGains[i][0], wbGains[i][1], wbGains[i][2]), imgF);
        cv::min(cv::max(imgF, 0.0f), 255.0f, imgF);
        imgF.copyTo(imagesWarpedF[i]);
    }

    // Center-weighted seam bias: gently erode the outermost distorted 0.5x rim ONLY where another frame covers it
    try {
        cv::Rect seamRoi = cv::detail::resultRoi(corners, sizes);
        if (seamRoi.width > 16 && seamRoi.height > 16 && seamRoi.width <= 8000 && seamRoi.height <= 4500) {
            cv::Mat covCount = cv::Mat::zeros(seamRoi.size(), CV_16U);
            std::vector<cv::Mat> origMasks(nUsed);
            for (int i = 0; i < nUsed; i++) {
                origMasks[i] = masksWarped[i].getMat(cv::ACCESS_READ).clone();
                cv::Point rel = corners[i] - seamRoi.tl();
                cv::Rect r = cv::Rect(rel.x, rel.y, origMasks[i].cols, origMasks[i].rows) & cv::Rect(0, 0, covCount.cols, covCount.rows);
                if (r.width > 0 && r.height > 0) {
                    cv::Mat sub = origMasks[i](cv::Rect(r.x - rel.x, r.y - rel.y, r.width, r.height));
                    cv::Mat one;
                    cv::compare(sub, 0, one, cv::CMP_GT);
                    cv::Mat one16;
                    one.convertTo(one16, CV_16U, 1.0 / 255.0);
                    covCount(r) += one16;
                }
            }
            // 4c. Apple Vision Human Protection: detect edge-clipped people so GraphCut never slices a person in half
            std::vector<cv::Mat> edgeHumanWarped(nUsed);
            @autoreleasepool {
                for (int i = 0; i < nUsed; i++) {
                    if (g_cancelStitch.load()) break;
                    const cv::Mat &srcBgr = usedSeamImgs[i];
                    if (srcBgr.empty() || srcBgr.cols < 32 || srcBgr.rows < 32) continue;
                    cv::Mat srcRgba;
                    cv::cvtColor(srcBgr, srcRgba, cv::COLOR_BGR2RGBA);
                    if (!srcRgba.isContinuous()) srcRgba = srcRgba.clone();
                    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                    CGContextRef ctx = CGBitmapContextCreate(
                        srcRgba.data, (size_t)srcRgba.cols, (size_t)srcRgba.rows, 8, (size_t)srcRgba.step,
                        cs, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
                    );
                    CGImageRef cgImg = ctx ? CGBitmapContextCreateImage(ctx) : nullptr;
                    if (ctx) CGContextRelease(ctx);
                    if (cs) CGColorSpaceRelease(cs);
                    if (!cgImg) continue;

                    VNDetectHumanRectanglesRequest *req = [[VNDetectHumanRectanglesRequest alloc] init];
                    req.upperBodyOnly = NO;
                    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:cgImg options:@{}];
                    NSError *vnErr = nil;
                    [handler performRequests:@[req] error:&vnErr];
                    CGImageRelease(cgImg);

                    if (!vnErr && req.results.count > 0) {
                        cv::Mat hMask = cv::Mat::zeros(srcBgr.size(), CV_8U);
                        bool hasEdgeHuman = false;
                        for (VNHumanObservation *obs in req.results) {
                            if (obs.confidence < 0.55f) continue;
                            CGRect bb = obs.boundingBox;
                            bool nearEdge = (bb.origin.x < 0.16 || (bb.origin.x + bb.size.width) > 0.84 ||
                                             bb.origin.y < 0.08 || (bb.origin.y + bb.size.height) > 0.92);
                            if (!nearEdge) continue;
                            float padX = 0.04f, padY = 0.04f;
                            int x0 = std::max(0, (int)std::floor((bb.origin.x - padX) * srcBgr.cols));
                            int x1 = std::min(srcBgr.cols, (int)std::ceil((bb.origin.x + bb.size.width + padX) * srcBgr.cols));
                            int y0 = std::max(0, (int)std::floor((1.0 - (bb.origin.y + bb.size.height) - padY) * srcBgr.rows));
                            int y1 = std::min(srcBgr.rows, (int)std::ceil((1.0 - bb.origin.y + padY) * srcBgr.rows));
                            if (x1 > x0 && y1 > y0) {
                                cv::rectangle(hMask, cv::Rect(x0, y0, x1 - x0, y1 - y0), cv::Scalar(255), cv::FILLED);
                                hasEdgeHuman = true;
                            }
                        }
                        if (hasEdgeHuman) {
                            cv::Mat_<float> K;
                            cameras[i].K().convertTo(K, CV_32F);
                            K(0, 0) *= seamWorkAspect; K(0, 2) *= seamWorkAspect;
                            K(1, 1) *= seamWorkAspect; K(1, 2) *= seamWorkAspect;
                            cv::Mat hWarped;
                            warper->warp(hMask, K, cameras[i].R, cv::INTER_NEAREST, cv::BORDER_CONSTANT, hWarped);
                            if (meshActive[i] && !hWarped.empty() && hWarped.size() == origMasks[i].size()) {
                                cv::Mat sDx, sDy;
                                cv::resize(meshDxNorm[i], sDx, hWarped.size(), 0, 0, cv::INTER_LINEAR);
                                cv::resize(meshDyNorm[i], sDy, hWarped.size(), 0, 0, cv::INTER_LINEAR);
                                cv::Mat sMapX(hWarped.size(), CV_32F), sMapY(hWarped.size(), CV_32F);
                                float wF = (float)hWarped.cols, hF = (float)hWarped.rows;
                                for (int y = 0; y < hWarped.rows; y++) {
                                    float *mx = sMapX.ptr<float>(y), *my = sMapY.ptr<float>(y);
                                    const float *dxp = sDx.ptr<float>(y), *dyp = sDy.ptr<float>(y);
                                    for (int x = 0; x < hWarped.cols; x++) {
                                        mx[x] = (float)x - dxp[x] * wF;
                                        my[x] = (float)y - dyp[x] * hF;
                                    }
                                }
                                cv::Mat hRemap;
                                cv::remap(hWarped, hRemap, sMapX, sMapY, cv::INTER_NEAREST, cv::BORDER_CONSTANT, cv::Scalar(0));
                                hWarped = hRemap;
                            }
                            if (!hWarped.empty() && hWarped.size() == origMasks[i].size()) {
                                edgeHumanWarped[i] = hWarped;
                            }
                        }
                    }
                }
            }

            // 4d. Universal Parallax-Aware Center-Priority Trim (v14.1.2):
            // Yields outer-rim (<=28%) parallax-mismatched foreground objects (tables, railings, rocks, laptops, signs)
            // to the frame where the object is centered, while leaving distant zero-parallax scenery 100% untouched.
            std::vector<cv::Mat> distNorms(nUsed);
            std::vector<cv::Mat> blurImgs(nUsed);
            cv::Mat bestCenterDist(seamRoi.size(), CV_32FC1, cv::Scalar(-1.0f));
            cv::Mat bestCenterBGR(seamRoi.size(), CV_32FC3, cv::Scalar(0.0f, 0.0f, 0.0f));

            for (int i = 0; i < nUsed; i++) {
                cv::Mat dt;
                cv::distanceTransform(origMasks[i], dt, cv::DIST_L2, 3);
                double maxD = 1.0;
                cv::minMaxLoc(dt, nullptr, &maxD);
                if (maxD < 1.0) maxD = 1.0;
                dt.convertTo(distNorms[i], CV_32FC1, 1.0 / maxD);

                cv::Mat imgM = imagesWarpedF[i].getMat(cv::ACCESS_READ);
                cv::GaussianBlur(imgM, blurImgs[i], cv::Size(7, 7), 1.5);

                cv::Point rel = corners[i] - seamRoi.tl();
                cv::Rect r = cv::Rect(rel.x, rel.y, origMasks[i].cols, origMasks[i].rows) & cv::Rect(0, 0, seamRoi.width, seamRoi.height);
                if (r.width <= 0 || r.height <= 0) continue;
                int sx0 = r.x - rel.x, sy0 = r.y - rel.y;
                for (int y = 0; y < r.height; y++) {
                    const uchar *mp = origMasks[i].ptr<uchar>(sy0 + y) + sx0;
                    const float *dp = distNorms[i].ptr<float>(sy0 + y) + sx0;
                    const cv::Vec3f *bp = blurImgs[i].ptr<cv::Vec3f>(sy0 + y) + sx0;
                    float *bdp = bestCenterDist.ptr<float>(r.y + y) + r.x;
                    cv::Vec3f *bbp = bestCenterBGR.ptr<cv::Vec3f>(r.y + y) + r.x;
                    for (int x = 0; x < r.width; x++) {
                        if (mp[x] > 0 && dp[x] > bdp[x]) {
                            bdp[x] = dp[x];
                            bbp[x] = bp[x];
                        }
                    }
                }
            }

            // v14.3.0: Safer Edge-Safe ParallaxTrim — 9x9 MORPH_OPEN + 15x15 dilate + L1>95 + outer<=20% + per-frame 18% cap
            // Prevents 40% aggressive mask carving on 22-frame spheres (fan blades, TVs, doors stay intact)!
            std::vector<cv::Mat> parallaxRimWarped(nUsed);
            cv::Mat parallaxOpenK   = cv::getStructuringElement(cv::MORPH_ELLIPSE, cv::Size(9, 9));
            cv::Mat parallaxDilateK = cv::getStructuringElement(cv::MORPH_ELLIPSE, cv::Size(15, 15));
            int parallaxFramesCount = 0;
            long long parallaxTrimmedPx = 0, totalOrigMaskPx = 0;
            for (int i = 0; i < nUsed; i++) {
                totalOrigMaskPx += cv::countNonZero(origMasks[i]);
                // v15.2.0: Let GraphCutSeamFinder(COST_COLOR_GRAD) handle parallax seams directly (no manual carving!)
                continue;
                cv::Mat pMask = cv::Mat::zeros(origMasks[i].size(), CV_8U);
                cv::Mat outerAllowed = cv::Mat::zeros(origMasks[i].size(), CV_8U);
                cv::Point rel = corners[i] - seamRoi.tl();
                cv::Rect r = cv::Rect(rel.x, rel.y, origMasks[i].cols, origMasks[i].rows) & cv::Rect(0, 0, seamRoi.width, seamRoi.height);
                if (r.width <= 0 || r.height <= 0) continue;
                int sx0 = r.x - rel.x, sy0 = r.y - rel.y;
                bool anyParallax = false;
                for (int y = 0; y < r.height; y++) {
                    const uchar *mp = origMasks[i].ptr<uchar>(sy0 + y) + sx0;
                    const float *dp = distNorms[i].ptr<float>(sy0 + y) + sx0;
                    const cv::Vec3f *bp = blurImgs[i].ptr<cv::Vec3f>(sy0 + y) + sx0;
                    const float *bdp = bestCenterDist.ptr<float>(r.y + y) + r.x;
                    const cv::Vec3f *bbp = bestCenterBGR.ptr<cv::Vec3f>(r.y + y) + r.x;
                    uchar *pmp = pMask.ptr<uchar>(sy0 + y) + sx0;
                    uchar *oap = outerAllowed.ptr<uchar>(sy0 + y) + sx0;
                    for (int x = 0; x < r.width; x++) {
                        if (mp[x] == 0) continue;
                        float d = dp[x];
                        float bd = bdp[x];
                        if (d < 0.20f && bd > d + 0.10f) {
                            oap[x] = 255;
                            if (d < 0.16f && bd > d + 0.16f) {
                                float diff = std::abs(bp[x][0] - bbp[x][0])
                                           + std::abs(bp[x][1] - bbp[x][1])
                                           + std::abs(bp[x][2] - bbp[x][2]);
                                if (diff > 95.0f) {
                                    pmp[x] = 255;
                                    anyParallax = true;
                                }
                            }
                        }
                    }
                }
                if (anyParallax) {
                    cv::Mat openedP, dilatedP;
                    cv::morphologyEx(pMask, openedP, cv::MORPH_OPEN, parallaxOpenK);
                    if (cv::countNonZero(openedP) == 0) continue;
                    cv::dilate(openedP, dilatedP, parallaxDilateK);
                    cv::Mat candTrim = dilatedP & outerAllowed;
                    int origCnt = std::max(1, cv::countNonZero(origMasks[i]));
                    int cnt = cv::countNonZero(candTrim);
                    if (cnt > 0 && (double)cnt / (double)origCnt <= 0.12) {
                        parallaxRimWarped[i] = candTrim;
                        parallaxFramesCount++;
                        parallaxTrimmedPx += cnt;
                    }
                }
            }
            double pTrimPct = (totalOrigMaskPx > 0) ? (100.0 * (double)parallaxTrimmedPx / (double)totalOrigMaskPx) : 0.0;
            diag([NSString stringWithFormat:@"ParallaxTrim: frames=%d/%d trimmed=%.2f%%", parallaxFramesCount, nUsed, pTrimPct]);

            // v15.1 Eye-Level Middle-Ring Priority: on multi-ring spheres (e.g. 22-dot), keep eye-level objects
            // (AC, TV, doors, curtains) intact inside the horizontal 0° ring instead of letting tilted ±46° frames slice them!
            cv::Mat midRingCore = cv::Mat::zeros(seamRoi.size(), CV_8U);
            bool hasMidRingCore = false;
            if (hasValidGyros && nUsed >= 4) {
                for (int i = 0; i < nUsed; i++) {
                    if (i < (int)usedOrigIdx.size() && usedOrigIdx[i] < (int)gyros.size() &&
                        std::abs(gyros[usedOrigIdx[i]].fwd[2]) < 0.34) {
                        cv::Point rel = corners[i] - seamRoi.tl();
                        cv::Rect r = cv::Rect(rel.x, rel.y, origMasks[i].cols, origMasks[i].rows) & cv::Rect(0, 0, seamRoi.width, seamRoi.height);
                        if (r.width > 0 && r.height > 0) {
                            cv::Mat sub = origMasks[i](cv::Rect(r.x - rel.x, r.y - rel.y, r.width, r.height));
                            cv::bitwise_or(midRingCore(r), sub, midRingCore(r));
                        }
                    }
                }
                // Erode midRingCore by 16px so tilted ±46° frames keep a clean 16px overlap band for seamless DP routing
                cv::Mat midErodeK = cv::getStructuringElement(cv::MORPH_ELLIPSE, cv::Size(33, 33));
                cv::erode(midRingCore, midRingCore, midErodeK);
                hasMidRingCore = (cv::countNonZero(midRingCore) > 0);
            }

            // Gentle 3% overlap-safe rim trim (max 12px) avoids distorted 0.5x border edges without chopping close objects
            int trimPx = std::max(2, std::min(12, (int)std::round(std::min(seamImgs[0].cols, seamImgs[0].rows) * 0.03)));
            cv::Mat trimKernel = cv::getStructuringElement(cv::MORPH_ELLIPSE, cv::Size(trimPx * 2 + 1, trimPx * 2 + 1));
            for (int i = 0; i < nUsed; i++) {
                cv::Mat eroded;
                cv::erode(origMasks[i], eroded, trimKernel);
                // Yield eye-level middle-ring interior from tilted upper/lower ring frames (|pitch| > 30°)
                if (hasValidGyros && hasMidRingCore && i < (int)usedOrigIdx.size() && usedOrigIdx[i] < (int)gyros.size() &&
                    std::abs(gyros[usedOrigIdx[i]].fwd[2]) > 0.50) {
                    cv::Point rel = corners[i] - seamRoi.tl();
                    cv::Rect r = cv::Rect(rel.x, rel.y, eroded.cols, eroded.rows) & cv::Rect(0, 0, seamRoi.width, seamRoi.height);
                    if (r.width > 0 && r.height > 0) {
                        cv::Mat erSub = eroded(cv::Rect(r.x - rel.x, r.y - rel.y, r.width, r.height));
                        erSub.setTo(0, midRingCore(r) > 0);
                    }
                }
                if (!edgeHumanWarped[i].empty() && edgeHumanWarped[i].size() == eroded.size()) {
                    eroded.setTo(0, edgeHumanWarped[i] > 0);
                }
                if (!parallaxRimWarped[i].empty() && parallaxRimWarped[i].size() == eroded.size()) {
                    eroded.setTo(0, parallaxRimWarped[i] > 0);
                }
                cv::Point rel = corners[i] - seamRoi.tl();
                cv::Rect r = cv::Rect(rel.x, rel.y, origMasks[i].cols, origMasks[i].rows) & cv::Rect(0, 0, covCount.cols, covCount.rows);
                if (r.width > 0 && r.height > 0) {
                    cv::Mat covSub = covCount(r);
                    cv::Mat srcRectMask = origMasks[i](cv::Rect(r.x - rel.x, r.y - rel.y, r.width, r.height));
                    cv::Mat erSub = eroded(cv::Rect(r.x - rel.x, r.y - rel.y, r.width, r.height));
                    cv::Mat soleCov = (covSub <= 1);
                    cv::Mat safeTrimmed;
                    cv::bitwise_or(erSub, srcRectMask & soleCov, safeTrimmed);
                    safeTrimmed.copyTo(eroded(cv::Rect(r.x - rel.x, r.y - rel.y, r.width, r.height)));
                    // Decrement covCount where we actually trimmed so later frames don't also trim the same pixel
                    cv::Mat removed = (srcRectMask > 0) & (safeTrimmed == 0);
                    cv::Mat rem16;
                    removed.convertTo(rem16, CV_16U, 1.0 / 255.0);
                    covCount(r) -= rem16;
                }
                eroded.copyTo(masksWarped[i]);
            }
        }
    } catch (...) {
        // Fallback safely to unmodified masksWarped if center-bias encounters an edge case
    }

    if (g_cancelStitch.load()) { outStatusCode = -99; return false; }
    // Clean Parallax-Aware Seam Cutting on true exposure+WB-matched APAP-aligned frames (zero synthetic halo corruption!):
    // GraphCut(COST_COLOR_GRAD) routes naturally AROUND parallax-mismatched fan blades & cove edges!
    {
        float wbMin = 1.0f, wbMax = 1.0f;
        for (int i = 0; i < nUsed; i++) {
            for (int c = 0; c < 3; c++) {
                wbMin = std::min(wbMin, wbGains[i][c]);
                wbMax = std::max(wbMax, wbGains[i][c]);
            }
        }
        cv::Rect sr = cv::detail::resultRoi(corners, sizes);
        diag([NSString stringWithFormat:@"Exposure/WB: wbRange=[%.2f..%.2f] seamRoi=%dx%d finder=GraphCut",
              wbMin, wbMax, sr.width, sr.height]);
    }
    double seamT0 = (double)cv::getTickCount();
    // v15.2.0: True GraphCutSeamFinder(COST_COLOR_GRAD) at lean ~0.55x seam scale (~1-3s, zero ring hang!)
    // Cuts clean minimum-energy seams around fan blades, furniture, and doorways without manual mask carving.
    bool graphCutOk = false;
    try {
        cv::Rect gcRoi = cv::detail::resultRoi(corners, sizes);
        const double maxGcWidth = 640.0;
        const double gcScale = (gcRoi.width > maxGcWidth) ? (maxGcWidth / (double)gcRoi.width) : 1.0;

        if (gcScale < 0.99) {
            std::vector<cv::UMat> gcImgs(nUsed), gcMasks(nUsed);
            std::vector<cv::Point> gcCorners(nUsed);
            for (int i = 0; i < nUsed; i++) {
                cv::Mat srcF = imagesWarpedF[i].getMat(cv::ACCESS_READ);
                cv::Mat srcM = masksWarped[i].getMat(cv::ACCESS_READ);
                int nw = std::max(8, (int)std::round(srcF.cols * gcScale));
                int nh = std::max(8, (int)std::round(srcF.rows * gcScale));
                cv::Mat dF, dM;
                cv::resize(srcF, dF, cv::Size(nw, nh), 0, 0, cv::INTER_AREA);
                cv::resize(srcM, dM, cv::Size(nw, nh), 0, 0, cv::INTER_NEAREST);
                gcImgs[i] = dF.getUMat(cv::ACCESS_READ);
                gcMasks[i] = dM.getUMat(cv::ACCESS_RW);
                gcCorners[i] = cv::Point((int)std::round(corners[i].x * gcScale),
                                         (int)std::round(corners[i].y * gcScale));
            }
            cv::Ptr<cv::detail::SeamFinder> gcFinder =
                cv::makePtr<cv::detail::GraphCutSeamFinder>(cv::detail::GraphCutSeamFinderBase::COST_COLOR_GRAD);
            gcFinder->find(gcImgs, gcCorners, gcMasks);
            for (int i = 0; i < nUsed; i++) {
                cv::Mat upM;
                cv::Mat srcM = masksWarped[i].getMat(cv::ACCESS_READ);
                cv::resize(gcMasks[i].getMat(cv::ACCESS_READ), upM, srcM.size(), 0, 0, cv::INTER_NEAREST);
                // Strictly stay inside valid pre-GraphCut mask so zero black pixels leak in
                upM &= srcM;
                upM.copyTo(masksWarped[i]);
            }
        } else {
            cv::Ptr<cv::detail::SeamFinder> gcFinder =
                cv::makePtr<cv::detail::GraphCutSeamFinder>(cv::detail::GraphCutSeamFinderBase::COST_COLOR_GRAD);
            gcFinder->find(imagesWarpedF, corners, masksWarped);
        }
        graphCutOk = true;
    } catch (const cv::Exception &e) {
        diag([NSString stringWithFormat:@"GraphCut fallback->DP (%s)", e.what()]);
    } catch (...) {
        diag(@"GraphCut fallback->DP (unknown)");
    }
    if (!graphCutOk) {
        cv::Ptr<cv::detail::SeamFinder> seamFinder =
            cv::makePtr<cv::detail::DpSeamFinder>(cv::detail::DpSeamFinder::COLOR_GRAD);
        seamFinder->find(imagesWarpedF, corners, masksWarped);
    }
    double seamMs = ((double)cv::getTickCount() - seamT0) * 1000.0 / cv::getTickFrequency();
    diag([NSString stringWithFormat:@"SeamDone: %.0fms", seamMs]);
    if (g_cancelStitch.load()) { outStatusCode = -99; return false; }

    // v14.2.5: SeamHealth diagnostic — measure actual color jump (L1) along every final GraphCut seam boundary
    try {
        cv::Rect shRoi = cv::detail::resultRoi(corners, sizes);
        if (shRoi.width > 0 && shRoi.height > 0 && shRoi.width <= 4096 && shRoi.height <= 4096) {
            cv::Mat ownerMap(shRoi.size(), CV_16S, cv::Scalar(-1));
            std::vector<cv::Mat> seamImgs8(nUsed);
            for (int i = 0; i < nUsed; i++) {
                seamImgs8[i] = imagesWarped[i].getMat(cv::ACCESS_READ);
                cv::Mat m = masksWarped[i].getMat(cv::ACCESS_READ);
                cv::Point rel = corners[i] - shRoi.tl();
                cv::Rect r = cv::Rect(rel.x, rel.y, m.cols, m.rows) & cv::Rect(0, 0, shRoi.width, shRoi.height);
                if (r.width <= 0 || r.height <= 0) continue;
                int sx0 = r.x - rel.x, sy0 = r.y - rel.y;
                for (int y = 0; y < r.height; y++) {
                    const uchar *mp = m.ptr<uchar>(sy0 + y) + sx0;
                    int16_t *op = ownerMap.ptr<int16_t>(r.y + y) + r.x;
                    for (int x = 0; x < r.width; x++) {
                        if (mp[x] > 0) op[x] = (int16_t)i;
                    }
                }
            }
            struct SeamStat { std::vector<float> l1s; };
            std::map<int, SeamStat> pairStats;
            auto recordEdge = [&](int a, int b, int gx, int gy) {
                if (a < 0 || b < 0 || a == b) return;
                int lo = std::min(a, b), hi = std::max(a, b);
                int ax = gx + shRoi.x - corners[lo].x, ay = gy + shRoi.y - corners[lo].y;
                int bx = gx + shRoi.x - corners[hi].x, by = gy + shRoi.y - corners[hi].y;
                if (ax < 0 || ay < 0 || ax >= seamImgs8[lo].cols || ay >= seamImgs8[lo].rows) return;
                if (bx < 0 || by < 0 || bx >= seamImgs8[hi].cols || by >= seamImgs8[hi].rows) return;
                cv::Vec3b ca = seamImgs8[lo].at<cv::Vec3b>(ay, ax);
                cv::Vec3b cb = seamImgs8[hi].at<cv::Vec3b>(by, bx);
                float l1 = (float)(std::abs((int)ca[0] - (int)cb[0]) + std::abs((int)ca[1] - (int)cb[1]) + std::abs((int)ca[2] - (int)cb[2])) / 3.0f;
                pairStats[(lo << 16) | hi].l1s.push_back(l1);
            };
            for (int y = 0; y < shRoi.height - 1; y++) {
                const int16_t *r0 = ownerMap.ptr<int16_t>(y);
                const int16_t *r1 = ownerMap.ptr<int16_t>(y + 1);
                for (int x = 0; x < shRoi.width - 1; x++) {
                    int c = r0[x];
                    if (c < 0) continue;
                    if (r0[x + 1] != c && r0[x + 1] >= 0) recordEdge(c, r0[x + 1], x, y);
                    if (r1[x] != c && r1[x] >= 0) recordEdge(c, r1[x], x, y);
                }
            }
            struct PairSummary { int lo, hi, px; float avg, p95; };
            std::vector<PairSummary> sums;
            double totalSum = 0.0;
            long long totalPx = 0;
            for (auto &kv : pairStats) {
                auto &v = kv.second.l1s;
                if (v.size() < 5) continue;
                std::sort(v.begin(), v.end());
                double s = 0.0;
                for (float f : v) s += f;
                totalSum += s;
                totalPx += (long long)v.size();
                float avg = (float)(s / (double)v.size());
                float p95 = v[(size_t)std::min((int)v.size() - 1, (int)(v.size() * 0.95))];
                sums.push_back({ kv.first >> 16, kv.first & 0xFFFF, (int)v.size(), avg, p95 });
            }
            std::sort(sums.begin(), sums.end(), [](const PairSummary &a, const PairSummary &b) {
                return a.p95 > b.p95;
            });
            NSMutableArray<NSString *> *topStrs = [NSMutableArray array];
            for (size_t k = 0; k < std::min((size_t)4, sums.size()); k++) {
                const auto &ps = sums[k];
                [topStrs addObject:[NSString stringWithFormat:@"#%d-#%d(avg=%.1f,p95=%.1f,px=%d)",
                    usedOrigIdx[ps.lo], usedOrigIdx[ps.hi], ps.avg, ps.p95, ps.px]];
            }
            if (totalPx > 0) {
                diag([NSString stringWithFormat:@"SeamHealth: avgL1=%.1f worst=[%@]",
                      totalSum / (double)totalPx, [topStrs componentsJoinedByString:@" "]]);
            }
        }
    } catch (...) {}

    imagesWarped.clear();
    imagesWarpedF.clear();
    // v15.6.2: seam/feature buffers are dead after GraphCut; freeing them (and
    // shrinking the vector storage) returns their pages before the Float32
    // pyramid allocates ~21 bytes/canvas-pixel. Holding them through blending
    // was part of the 8K jetsam kill at 71%.
    seamImgs.clear(); seamImgs.shrink_to_fit();
    usedSeamImgs.clear(); usedSeamImgs.shrink_to_fit();
    features.clear(); features.shrink_to_fit();

    // 6. Full-Resolution Spherical Compositing + Crisp 2-Band MultiBand Blending (zero border-bleed!)
    report(0.84, @"6/6 Multi-band seamless blending…");
    double hdrInMaxByte = 0.0;
    for (int i = 0; i < nUsed; i++) {
        double mn = 0, mx = 0;
        cv::minMaxLoc(usedFullImgs[i].reshape(1), &mn, &mx);
        hdrInMaxByte = std::max(hdrInMaxByte, mx);
    }

    composeScale = 1.0;
    double composeWorkAspect = composeScale / workScale;
    double maxCanvasCirc = std::max(4096.0, std::min((double)targetOutputWidth, 14336.0));
    double estCanvasCirc = 2.0 * M_PI * (double)warpedImageScale * composeWorkAspect;
    if (estCanvasCirc > maxCanvasCirc) {
        double shrink = maxCanvasCirc / estCanvasCirc;
        composeScale *= shrink;
        composeWorkAspect = composeScale / workScale;
    }

    // v15.6.2: memory-pressure guard. Peak blending footprint is ~36 B per
    // canvas pixel (Float32 pyramid + weights + recon transient) on top of
    // the frames still held. If the process headroom cannot cover the
    // requested canvas, shrink composeScale to fit instead of being
    // jetsam-killed mid-blend (video: exit at 71%, 8192x4096, 7 frames).
    {
        size_t avail = os_proc_available_memory();
        double estPx = estCanvasCirc * estCanvasCirc * 0.5;
        double budgetPx = (avail > 0) ? ((double)avail * 0.62 / 36.0) : 0.0;
        if (budgetPx > 4.0e6 && estPx > budgetPx) {
            double shrink = std::sqrt(budgetPx / estPx);
            composeScale *= shrink;
            composeWorkAspect = composeScale / workScale;
            estCanvasCirc *= shrink;
            diag([NSString stringWithFormat:@"MemGuard: avail=%zuMB canvas shrunk x%.2f to ~%.0fpx wide",
                  avail / (1024 * 1024), shrink, estCanvasCirc]);
        }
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
    if (dstRoi.width <= 32 || dstRoi.height <= 32 || dstRoi.width > 18000 || dstRoi.height > 10000) {
        outStatusCode = (int)cv::Stitcher::ERR_CAMERA_PARAMS_ADJUST_FAIL;
        return false;
    }

    // Custom Float32 5-Level Burt-Adelson Laplacian Pyramid Blender (CV_32FC3):
    // - Pure IEEE-754 Float32 (zero CV_16S integer underflow/blotches on black TVs!)
    // - 64px smooth low-frequency exposure/WB transition (zero vertical brightness seam lines!)
    // - 2px crisp high-frequency detail switch along the GraphCut seam (zero double-ghosting!)
    // - Valid-pixel border extrapolation before pyrDown (zero dark edge halo bleed!)
    const int kLevels = 7;
    const int kAlign = 1 << (kLevels - 1); // 64
    const int padW = ((dstRoi.width + kAlign - 1) / kAlign) * kAlign;
    const int padH = ((dstRoi.height + kAlign - 1) / kAlign) * kAlign;

    std::vector<cv::Mat> accPyr(kLevels);
    std::vector<cv::Mat> accW(kLevels);
    for (int l = 0; l < kLevels; l++) {
        accPyr[l] = cv::Mat::zeros(padH >> l, padW >> l, CV_32FC3);
        accW[l]   = cv::Mat::zeros(padH >> l, padW >> l, CV_32FC1);
    }

    cv::Mat tinyFullResKernel = cv::getStructuringElement(cv::MORPH_CROSS, cv::Size(3, 3));
    cv::Mat unionCoverage = cv::Mat::zeros(dstRoi.size(), CV_8U);
    cv::Mat dilatedMask, seamMask, maskWarped, imgWarped;

    for (int i = 0; i < nUsed; i++) {
      @autoreleasepool {
        if (g_cancelStitch.load()) { outStatusCode = -99; return false; }
        // v15.4.0: True 16-bit -> Float32 full-precision warping & multi-band compositing (ZERO 8-bit sun banding!)
        cv::Mat srcFloat;
        int origI = (i < (int)usedOrigIdx.size()) ? usedOrigIdx[i] : i;
        if (!fullImgs16.empty() && origI >= 0 && origI < (int)fullImgs16.size() && !fullImgs16[origI].empty()) {
            fullImgs16[origI].convertTo(srcFloat, CV_32FC3, 1.0 / 257.0);
        } else {
            usedFullImgs[i].convertTo(srcFloat, CV_32FC3);
        }
        // v15.6.2: this frame's full-res 8/16-bit copies are dead once
        // srcFloat exists. Releasing per frame frees ~110MB/frame
        // progressively instead of holding all frames through blending.
        if (origI >= 0 && origI < (int)fullImgs.size()) fullImgs[origI].release();
        if (origI >= 0 && origI < (int)fullImgs16.size()) fullImgs16[origI].release();
        usedFullImgs[i].release();

        cv::Mat img;
        if (std::abs(composeScale - 1.0) > 1e-3) {
            cv::resize(srcFloat, img, cv::Size(), composeScale, composeScale, cv::INTER_LINEAR_EXACT);
        } else {
            img = srcFloat;
        }

#ifdef HAVE_LIBPANO13
        if (stitchMode == 2 && std::abs(huginRadialB) > 1e-4) {
            img = applyLibpanoRadialUndistort(img, huginRadialB);
        }
#endif
        cv::Mat K;
        cameras[i].K().convertTo(K, CV_32F);
        warper->warp(img, K, cameras[i].R, cv::INTER_LINEAR, cv::BORDER_REFLECT, imgWarped);

        cv::Size imgSize = img.size();
        srcFloat.release();
        img.release();
        cv::Mat mask(imgSize, CV_8U, cv::Scalar::all(255));
        warper->warp(mask, K, cameras[i].R, cv::INTER_NEAREST, cv::BORDER_CONSTANT, maskWarped);

        if (meshActive[i] && !imgWarped.empty() && imgWarped.cols > 8 && imgWarped.rows > 8) {
            cv::Mat fullDx, fullDy;
            cv::resize(meshDxNorm[i], fullDx, imgWarped.size(), 0, 0, cv::INTER_LINEAR);
            cv::resize(meshDyNorm[i], fullDy, imgWarped.size(), 0, 0, cv::INTER_LINEAR);
            cv::Mat mapX(imgWarped.size(), CV_32F), mapY(imgWarped.size(), CV_32F);
            float wF = (float)imgWarped.cols, hF = (float)imgWarped.rows;
            for (int y = 0; y < imgWarped.rows; y++) {
                float *mx = mapX.ptr<float>(y);
                float *my = mapY.ptr<float>(y);
                const float *dxp = fullDx.ptr<float>(y);
                const float *dyp = fullDy.ptr<float>(y);
                for (int x = 0; x < imgWarped.cols; x++) {
                    mx[x] = (float)x - dxp[x] * wF;
                    my[x] = (float)y - dyp[x] * hF;
                }
            }
            cv::Mat alignedImg, alignedMask;
            cv::remap(imgWarped, alignedImg, mapX, mapY, cv::INTER_LINEAR, cv::BORDER_REPLICATE);
            cv::remap(maskWarped, alignedMask, mapX, mapY, cv::INTER_NEAREST, cv::BORDER_CONSTANT, cv::Scalar(0));
            imgWarped = alignedImg;
            maskWarped = alignedMask;
        }

        cv::Point relTL = composeCorners[i] - dstRoi.tl();
        cv::Rect targetRect(relTL.x, relTL.y, maskWarped.cols, maskWarped.rows);
        cv::Rect validRect = targetRect & cv::Rect(0, 0, unionCoverage.cols, unionCoverage.rows);
        if (validRect.width <= 0 || validRect.height <= 0) continue;
        cv::Rect srcRect(validRect.x - relTL.x, validRect.y - relTL.y, validRect.width, validRect.height);
        cv::bitwise_or(unionCoverage(validRect), maskWarped(srcRect), unionCoverage(validRect));

        // masksWarped[i] was computed AFTER APAP on already-aligned frames -> 100% watertight, zero gaps!
        cv::resize(masksWarped[i], seamMask, maskWarped.size(), 0, 0, cv::INTER_LINEAR);
        cv::GaussianBlur(seamMask, seamMask, cv::Size(5, 5), 1.2);
        cv::threshold(seamMask, seamMask, 128, 255, cv::THRESH_BINARY);
        cv::dilate(seamMask, dilatedMask, tinyFullResKernel);
        cv::Mat activeSeam = dilatedMask & maskWarped;

        // Compact 16-aligned local tile with 64px border margin
        const int kMargin = 64;
        int tileX0 = std::max(0, ((validRect.x - kMargin) / kAlign) * kAlign);
        int tileY0 = std::max(0, ((validRect.y - kMargin) / kAlign) * kAlign);
        int tileX1 = std::min(padW, ((validRect.x + validRect.width + kMargin + kAlign - 1) / kAlign) * kAlign);
        int tileY1 = std::min(padH, ((validRect.y + validRect.height + kMargin + kAlign - 1) / kAlign) * kAlign);
        int tileW = tileX1 - tileX0, tileH = tileY1 - tileY0;
        if (tileW < kAlign || tileH < kAlign) continue;

        cv::Mat tileImg = cv::Mat::zeros(tileH, tileW, CV_32FC3);
        cv::Mat tileValid = cv::Mat::zeros(tileH, tileW, CV_32FC1);
        cv::Mat tileSeamW = cv::Mat::zeros(tileH, tileW, CV_32FC1);

        cv::Mat imgF = imgWarped(srcRect).clone();
        // v15.4.0: Apply GainComp + WB in pure Float32 ONLY in SDR band [0..178], smoothly fading to 1.0 in Log-EDR band (>184)
        // so >1.0 linear highlights & sun cores are NEVER crushed or quantized!
        const float eGain = (i < (int)expGains.size()) ? std::max(0.75f, std::min(1.35f, (float)expGains[i])) : 1.0f;
        const cv::Vec3f wbg = wbGains[i];
        for (int y = 0; y < imgF.rows; y++) {
            cv::Vec3f *fp = imgF.ptr<cv::Vec3f>(y);
            for (int x = 0; x < imgF.cols; x++) {
                for (int c = 0; c < 3; c++) {
                    float v = fp[x][c];
                    float g = eGain * wbg[c];
                    if (v > 176.0f) {
                        float t = std::min(1.0f, (v - 176.0f) / 14.0f);
                        g = g * (1.0f - t) + 1.0f * t;
                    }
                    fp[x][c] = std::min(255.0f, std::max(0.0f, v * g));
                }
            }
        }

        cv::Rect dstInTile(validRect.x - tileX0, validRect.y - tileY0, validRect.width, validRect.height);
        imgF.copyTo(tileImg(dstInTile));
        maskWarped(srcRect).convertTo(tileValid(dstInTile), CV_32FC1, 1.0 / 255.0);
        activeSeam(srcRect).convertTo(tileSeamW(dstInTile), CV_32FC1, 1.0 / 255.0);

        // Zero out invalid pixels before border extrapolation
        for (int y = 0; y < tileH; y++) {
            cv::Vec3f *ip = tileImg.ptr<cv::Vec3f>(y);
            const float *vp = tileValid.ptr<float>(y);
            for (int x = 0; x < tileW; x++) {
                if (vp[x] < 0.5f) ip[x] = cv::Vec3f(0, 0, 0);
            }
        }
        // Smooth valid-pixel extrapolation into the 32px margin so pyrDown NEVER bleeds black (0,0,0) into the pyramid!
        cv::Mat curValid = tileValid.clone();
        for (int pass = 0; pass < 4; pass++) {
            cv::Mat blurImg, blurW;
            cv::GaussianBlur(tileImg, blurImg, cv::Size(19, 19), 0);
            cv::GaussianBlur(curValid, blurW, cv::Size(19, 19), 0);
            for (int y = 0; y < tileH; y++) {
                cv::Vec3f *ip = tileImg.ptr<cv::Vec3f>(y);
                const cv::Vec3f *bp = blurImg.ptr<cv::Vec3f>(y);
                float *vp = curValid.ptr<float>(y);
                const float *bwp = blurW.ptr<float>(y);
                for (int x = 0; x < tileW; x++) {
                    if (vp[x] < 0.5f && bwp[x] > 1e-4f) {
                        float inv = 1.0f / bwp[x];
                        // v15.1: Cap margin-extrapolated pixels at 188 so clipped ceiling LED lights never bleed white halos
                        ip[x] = cv::Vec3f(
                            std::min(188.0f, bp[x][0] * inv),
                            std::min(188.0f, bp[x][1] * inv),
                            std::min(188.0f, bp[x][2] * inv)
                        );
                        vp[x] = 1.0f;
                    }
                }
            }
        }

        // Build kLevels Gaussian pyramids for image and seam weight
        std::vector<cv::Mat> gImg(kLevels), gW(kLevels);
        gImg[0] = tileImg;
        gW[0]   = tileSeamW;
        for (int l = 1; l < kLevels; l++) {
            cv::pyrDown(gImg[l - 1], gImg[l]);
            cv::pyrDown(gW[l - 1], gW[l]);
        }

        // Accumulate Float32 Laplacian bands weighted by Gaussian seam mask into global pyramid
        for (int l = 0; l < kLevels; l++) {
            cv::Mat band;
            if (l < kLevels - 1) {
                cv::Mat up;
                cv::pyrUp(gImg[l + 1], up, gImg[l].size());
                band = gImg[l] - up;
            } else {
                band = gImg[l];
            }
            cv::Rect rL(tileX0 >> l, tileY0 >> l, band.cols, band.rows);
            cv::Mat dstP = accPyr[l](rL);
            cv::Mat dstW = accW[l](rL);
            for (int y = 0; y < band.rows; y++) {
                cv::Vec3f *dp = dstP.ptr<cv::Vec3f>(y);
                float *dwp = dstW.ptr<float>(y);
                const cv::Vec3f *bp = band.ptr<cv::Vec3f>(y);
                const float *wp = gW[l].ptr<float>(y);
                for (int x = 0; x < band.cols; x++) {
                    float w = wp[x];
                    // v14.1.1 Graduated Frequency-Split Mask:
                    // - l=0..1 (fine edges): sharp cut (0.42-0.58) kills double-edges
                    // - l=2 (mid shading): smooth transition (0.25-0.75) kills vertical brightness lines on walls/sky/roads
                    // - l=3 (mid-low): gentle taper (0.15-0.85) prevents dark ghost halos next to thin objects (branches/poles/fans)
                    // - l=4..6: full ~160px Burt-Adelson lighting blend
                    if (l <= 1) {
                        float t = std::max(0.0f, std::min(1.0f, (w - 0.42f) / 0.16f));
                        w = t * t * (3.0f - 2.0f * t);
                    } else if (l == 2) {
                        float t = std::max(0.0f, std::min(1.0f, (w - 0.25f) / 0.50f));
                        w = t * t * (3.0f - 2.0f * t);
                    } else if (l == 3) {
                        float t = std::max(0.0f, std::min(1.0f, (w - 0.15f) / 0.70f));
                        w = t * t * (3.0f - 2.0f * t);
                    }
                    // v15.1: Prevent clipped ceiling LED spotlights (>205) from bleeding low-frequency white oval halos
                    if (l >= 3) {
                        const cv::Vec3f &gv = gImg[l].at<cv::Vec3f>(y, x);
                        float maxC = std::max(gv[0], std::max(gv[1], gv[2]));
                        if (maxC > 205.0f) {
                            float t = std::max(0.0f, std::min(1.0f, (w - 0.42f) / 0.16f));
                            w = t * t * (3.0f - 2.0f * t);
                        }
                    }
                    if (w > 1e-6f) {
                        dp[x][0] += bp[x][0] * w;
                        dp[x][1] += bp[x][1] * w;
                        dp[x][2] += bp[x][2] * w;
                        dwp[x]   += w;
                    }
                }
            }
        }
      } // @autoreleasepool
    }
    usedFullImgs.clear();
    masksWarped.clear();
    fullImgs.clear(); fullImgs.shrink_to_fit();
    fullImgs16.clear(); fullImgs16.shrink_to_fit();

    // Normalize each pyramid level and reconstruct top-down in pure Float32!
    for (int l = 0; l < kLevels; l++) {
        for (int y = 0; y < accPyr[l].rows; y++) {
            cv::Vec3f *dp = accPyr[l].ptr<cv::Vec3f>(y);
            const float *dwp = accW[l].ptr<float>(y);
            for (int x = 0; x < accPyr[l].cols; x++) {
                if (dwp[x] > 1e-5f) {
                    float inv = 1.0f / dwp[x];
                    dp[x][0] *= inv;
                    dp[x][1] *= inv;
                    dp[x][2] *= inv;
                } else {
                    dp[x] = cv::Vec3f(0, 0, 0);
                }
            }
        }
    }

    // v15.6.2: only accW[0] is needed later (wrap heal + result mask);
    // free the rest and each pyramid level as reconstruction consumes it,
    // and view the crop instead of cloning another full-canvas Float32.
    for (int l = 1; l < kLevels; l++) accW[l].release();
    cv::Mat recon = accPyr[kLevels - 1];
    accPyr[kLevels - 1].release();
    for (int l = kLevels - 2; l >= 0; l--) {
        cv::Mat up;
        cv::pyrUp(recon, up, accPyr[l].size());
        recon.release();
        recon = up + accPyr[l];
        accPyr[l].release();
        up.release();
    }
    cv::Rect cropRoi(0, 0, dstRoi.width, dstRoi.height);
    cv::Mat finalF = recon(cropRoi);
    cv::min(cv::max(finalF, 0.0f), 255.0f, finalF);

    // v15.1.2: True 360° Circular Wrap-Around Seam Heal (±180° x=0 <-> x=W-1 boundary)
    // Eliminates the hard vertical brightness step and residual vertical parallax jump at ±180°!
    {
        const float fullCirclePx = (float)(2.0 * M_PI * composeWarpedScale);
        const int W = finalF.cols;
        const int H = finalF.rows;
        if (W >= 512 && H >= 128 && (float)W >= fullCirclePx * 0.97f) {
            try {
                const int kBand = std::min(256, W / 6);
                cv::Mat w0Ref = accW[0](cropRoi);

                // Step A: Estimate smooth vertical shift dy(y) across the ±180° seam via 1D strip NCC
                const int kStripW = 16;
                const int kMaxDy = 28;
                const int kWinH = 64;
                cv::Mat grayL(H, kStripW, CV_32F), grayR(H, kStripW, CV_32F);
                for (int y = 0; y < H; y++) {
                    const cv::Vec3f *row = finalF.ptr<cv::Vec3f>(y);
                    float *gL = grayL.ptr<float>(y);
                    float *gR = grayR.ptr<float>(y);
                    for (int k = 0; k < kStripW; k++) {
                        const cv::Vec3f &cL = row[W - kStripW + k];
                        const cv::Vec3f &cR = row[k];
                        gL[k] = 0.114f * cL[0] + 0.587f * cL[1] + 0.299f * cL[2];
                        gR[k] = 0.114f * cR[0] + 0.587f * cR[1] + 0.299f * cR[2];
                    }
                }
                cv::Mat dyProf = cv::Mat::zeros(H, 1, CV_32F);
                cv::Mat dyW = cv::Mat::zeros(H, 1, CV_32F);
                for (int cy = kWinH / 2 + kMaxDy; cy < H - kWinH / 2 - kMaxDy; cy += 16) {
                    if (w0Ref.at<float>(cy, 4) < 1e-4f || w0Ref.at<float>(cy, W - 5) < 1e-4f) continue;
                    // Check vertical edge energy so we only lock on textured rows (doorways, curtains, walls)
                    float varL = 0.0f, meanL = 0.0f;
                    for (int y = cy - kWinH / 2; y < cy + kWinH / 2; y++) meanL += grayL.at<float>(y, kStripW - 1);
                    meanL /= (float)kWinH;
                    for (int y = cy - kWinH / 2; y < cy + kWinH / 2; y++) {
                        float d = grayL.at<float>(y, kStripW - 1) - meanL;
                        varL += d * d;
                    }
                    if (varL / (float)kWinH < 25.0f) continue;

                    int bestDy = 0;
                    float bestErr = 1e30f;
                    for (int dy = -kMaxDy; dy <= kMaxDy; dy++) {
                        float err = 0.0f;
                        for (int y = cy - kWinH / 2; y < cy + kWinH / 2; y += 2) {
                            float vL = 0.5f * (grayL.at<float>(y, kStripW - 1) + grayL.at<float>(y, kStripW - 3));
                            float vR = 0.5f * (grayR.at<float>(y + dy, 0) + grayR.at<float>(y + dy, 2));
                            err += std::abs(vL - vR);
                        }
                        if (err < bestErr) { bestErr = err; bestDy = dy; }
                    }
                    for (int y = std::max(0, cy - 8); y < std::min(H, cy + 8); y++) {
                        dyProf.at<float>(y, 0) = (float)bestDy;
                        dyW.at<float>(y, 0) = 1.0f;
                    }
                }
                cv::GaussianBlur(dyProf, dyProf, cv::Size(1, 151), 0, 40.0);
                cv::GaussianBlur(dyW, dyW, cv::Size(1, 151), 0, 40.0);
                float maxWrapDy = 0.0f;
                for (int y = 0; y < H; y++) {
                    float w = dyW.at<float>(y, 0);
                    float d = (w > 0.15f) ? (dyProf.at<float>(y, 0) / w) : 0.0f;
                    d = std::max(-(float)kMaxDy, std::min((float)kMaxDy, d));
                    dyProf.at<float>(y, 0) = d;
                    maxWrapDy = std::max(maxWrapDy, std::abs(d));
                }
                if (maxWrapDy >= 0.75f) {
                    const int kWarpBand = std::min(220, kBand);
                    cv::Mat leftSrc = finalF(cv::Rect(0, 0, kWarpBand, H)).clone();
                    cv::Mat rightSrc = finalF(cv::Rect(W - kWarpBand, 0, kWarpBand, H)).clone();
                    for (int y = 0; y < H; y++) {
                        float dy = dyProf.at<float>(y, 0);
                        if (std::abs(dy) < 0.05f) continue;
                        cv::Vec3f *dstRow = finalF.ptr<cv::Vec3f>(y);
                        for (int x = 0; x < kWarpBand; x++) {
                            float t = 1.0f - (float)x / (float)kWarpBand;
                            float ramp = t * t * (3.0f - 2.0f * t);
                            // Right edge (W - 1 - x) shifts by -0.5*dy, left edge (x) shifts by +0.5*dy
                            float syL = std::max(0.0f, std::min((float)(H - 1), (float)y + 0.5f * dy * ramp));
                            int y0L = (int)syL, y1L = std::min(H - 1, y0L + 1);
                            float fL = syL - (float)y0L;
                            dstRow[x] = leftSrc.at<cv::Vec3f>(y0L, x) * (1.0f - fL) + leftSrc.at<cv::Vec3f>(y1L, x) * fL;

                            int rx = kWarpBand - 1 - x;
                            float syR = std::max(0.0f, std::min((float)(H - 1), (float)y - 0.5f * dy * ramp));
                            int y0R = (int)syR, y1R = std::min(H - 1, y0R + 1);
                            float fR = syR - (float)y0R;
                            dstRow[W - kWarpBand + rx] = rightSrc.at<cv::Vec3f>(y0R, rx) * (1.0f - fR) + rightSrc.at<cv::Vec3f>(y1R, rx) * fR;
                        }
                    }
                }

                // Step B: Smooth 256px Circular Exposure & Color Equalizer across ±180° (kills vertical brightness line!)
                cv::Mat deltaRGB = cv::Mat::zeros(H, 1, CV_32FC3);
                cv::Mat deltaW = cv::Mat::zeros(H, 1, CV_32F);
                const int kSample = 12;
                for (int y = 0; y < H; y++) {
                    const cv::Vec3f *row = finalF.ptr<cv::Vec3f>(y);
                    const float *wRow = w0Ref.ptr<float>(y);
                    cv::Vec3f sumL(0, 0, 0), sumR(0, 0, 0);
                    int cntL = 0, cntR = 0;
                    for (int k = 0; k < kSample; k++) {
                        if (wRow[W - 1 - k] > 1e-4f) { sumL += row[W - 1 - k]; cntL++; }
                        if (wRow[k] > 1e-4f) { sumR += row[k]; cntR++; }
                    }
                    if (cntL >= 4 && cntR >= 4) {
                        cv::Vec3f avgL = sumL * (1.0f / (float)cntL);
                        cv::Vec3f avgR = sumR * (1.0f / (float)cntR);
                        // Clamp per-row delta to ±45 (protects against genuine edge objects while erasing exposure steps)
                        cv::Vec3f diff = avgR - avgL;
                        for (int c = 0; c < 3; c++) diff[c] = std::max(-60.0f, std::min(60.0f, diff[c]));
                        deltaRGB.at<cv::Vec3f>(y, 0) = diff;
                        deltaW.at<float>(y, 0) = 1.0f;
                    }
                }
                cv::GaussianBlur(deltaRGB, deltaRGB, cv::Size(1, 101), 0, 24.0);
                cv::GaussianBlur(deltaW, deltaW, cv::Size(1, 101), 0, 24.0);
                float maxDeltaL1 = 0.0f;
                for (int y = 0; y < H; y++) {
                    float w = deltaW.at<float>(y, 0);
                    if (w < 0.1f) continue;
                    cv::Vec3f d = deltaRGB.at<cv::Vec3f>(y, 0) * (1.0f / w);
                    maxDeltaL1 = std::max(maxDeltaL1, (std::abs(d[0]) + std::abs(d[1]) + std::abs(d[2])) / 3.0f);
                    cv::Vec3f *row = finalF.ptr<cv::Vec3f>(y);
                    for (int x = 0; x < kBand; x++) {
                        float t = 1.0f - (float)x / (float)kBand;
                        float s = 0.5f * t * t * (3.0f - 2.0f * t);
                        for (int c = 0; c < 3; c++) {
                            // v15.3.0: Smooth highlight protection (225..248) so bright white ceilings equalize seamlessly while clipped LEDs stay intact
                            float vR = row[x][c];
                            float pR = (vR >= 248.0f) ? 0.0f : (vR > 225.0f ? (248.0f - vR) / 23.0f : 1.0f);
                            row[x][c] = std::max(0.0f, std::min(255.0f, vR - d[c] * s * pR));
                            float vL = row[W - 1 - x][c];
                            float pL = (vL >= 248.0f) ? 0.0f : (vL > 225.0f ? (248.0f - vL) / 23.0f : 1.0f);
                            row[W - 1 - x][c] = std::max(0.0f, std::min(255.0f, vL + d[c] * s * pL));
                        }
                    }
                }

                // Step C: Micro 6px circular cross-feather right on the ±180° pixel seam
                const int kFeather = 14;
                for (int y = 0; y < H; y++) {
                    cv::Vec3f *row = finalF.ptr<cv::Vec3f>(y);
                    cv::Vec3f seamMid = 0.5f * (row[0] + row[W - 1]);
                    for (int x = 0; x < kFeather; x++) {
                        float alpha = 0.5f * (1.0f - (float)x / (float)kFeather);
                        row[x] = row[x] * (1.0f - alpha) + seamMid * alpha;
                        row[W - 1 - x] = row[W - 1 - x] * (1.0f - alpha) + seamMid * alpha;
                    }
                }
                diag([NSString stringWithFormat:@"WrapHeal360: band=%dpx maxDy=%.1fpx maxColorJump=%.1f",
                      kBand, maxWrapDy, maxDeltaL1]);
            } catch (...) {}
        }
    }

    finalF.convertTo(outPanoBGR, CV_16U, 257.0);
    finalF.release();
    recon.release();

    cv::Mat resultMask(dstRoi.size(), CV_8U);
    cv::Mat w0Crop = accW[0](cropRoi);
    for (int y = 0; y < dstRoi.height; y++) {
        uchar *mp = resultMask.ptr<uchar>(y);
        const float *wp = w0Crop.ptr<float>(y);
        for (int x = 0; x < dstRoi.width; x++) {
            mp[x] = (wp[x] > 1e-4f) ? 255 : 0;
        }
    }

    if (!outPanoBGR.empty() && !resultMask.empty() && resultMask.size() == unionCoverage.size()) {
        cv::Mat seamHoles;
        cv::bitwise_and(unionCoverage, (resultMask == 0), seamHoles);
        int holePixels = cv::countNonZero(seamHoles);
        if (holePixels > 0 && holePixels < 150000 && !g_cancelStitch.load()) {
            cv::Mat u8Proxy, inpainted8, inpainted16;
            outPanoBGR.convertTo(u8Proxy, CV_8U, 1.0 / 257.0);
            cv::inpaint(u8Proxy, seamHoles, inpainted8, 5.0, cv::INPAINT_TELEA);
            inpainted8.convertTo(inpainted16, CV_16U, 257.0);
            inpainted16.copyTo(outPanoBGR, seamHoles);
        }
        cv::bitwise_or(resultMask, unionCoverage, outValidMask);
    } else if (!resultMask.empty()) {
        outValidMask = resultMask.clone();
    }

    if (outPanoBGR.empty()) {
        outStatusCode = (int)cv::Stitcher::ERR_CAMERA_PARAMS_ADJUST_FAIL;
        return false;
    }

    {
        double mnOut = 0, mxOut = 0;
        cv::minMaxLoc(outPanoBGR.reshape(1), &mnOut, &mxOut);
        diag([NSString stringWithFormat:@"HDR16: inMax=%.0f/255 outMax=%.0f/65535 (16-bit) composeScale=%.3f", hdrInMaxByte, mxOut, composeScale]);
    }
    outWarpedScale = composeWarpedScale;
    outRoiX = dstRoi.x;
    outRoiY = dstRoi.y;
    outStatusCode = (int)cv::Stitcher::OK;
    return true;
}

} // anonymous namespace

@implementation OpenCVStitchBridge

+ (void)requestCancel {
    g_cancelStitch.store(true);
}

+ (void)resetCancel {
    g_cancelStitch.store(false);
}

+ (nullable NSData *)stitchAutoPanoramaWithRGBAFrames:(NSMutableArray<NSData *> *)rgbaFrames
                                               widths:(NSArray<NSNumber *> *)widths
                                              heights:(NSArray<NSNumber *> *)heights
                                      gyroBasisFloats:(nullable NSData *)gyroBasisFloats
                                          hFovRadians:(nullable NSArray<NSNumber *> *)hFovRadians
                               visionHomographiesData:(nullable NSData *)visionHomographiesData
                                      visionWorkWidth:(int)visionWorkWidth
                                     visionWorkHeight:(int)visionWorkHeight
                                            depthMaps:(nullable NSArray<NSData *> *)depthMaps
                                           depthWidth:(int)depthWidth
                                          depthHeight:(int)depthHeight
                                    targetOutputWidth:(int)targetOutputWidth
                                           stitchMode:(int)stitchMode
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
        std::vector<cv::Mat> imgs16;
        std::vector<GyroBasis> gyros;
        std::vector<double> fovs;
        imgs.reserve(n);
        imgs16.reserve(n);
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
            rgbaFrames[i] = [NSData data]; // v15.7.2: release RGBA16 Data after conversion
            if (w <= 0 || h <= 0) continue;
            if (d.length >= (size_t)w * (size_t)h * 8) {
                cv::Mat rgba16(h, w, CV_16UC4, (void *)d.bytes);
                cv::Mat bgr16, bgr8;
                cv::cvtColor(rgba16, bgr16, cv::COLOR_RGBA2BGR);
                bgr16.convertTo(bgr8, CV_8U, 1.0 / 257.0);
                imgs16.push_back(bgr16);
                imgs.push_back(bgr8);
            } else if (d.length >= (size_t)w * (size_t)h * 4) {
                cv::Mat rgba(h, w, CV_8UC4, (void *)d.bytes);
                cv::Mat bgr;
                cv::cvtColor(rgba, bgr, cv::COLOR_RGBA2BGR);
                imgs16.push_back(cv::Mat());
                imgs.push_back(bgr);
            } else {
                continue;
            }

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

        // Parse optional Vision AI pairwise homographies (44 bytes per record: 2 x int32 + 9 x float32)
        std::vector<VisionPairH> visionPairs;
        if (visionHomographiesData && visionHomographiesData.length >= 44 && visionWorkWidth > 0 && visionWorkHeight > 0) {
            const uint8_t *raw = (const uint8_t *)visionHomographiesData.bytes;
            size_t count = visionHomographiesData.length / 44;
            visionPairs.reserve(count);
            for (size_t k = 0; k < count; k++) {
                int32_t sIdx = 0, dIdx = 0;
                float hVals[9];
                std::memcpy(&sIdx, raw + k * 44, 4);
                std::memcpy(&dIdx, raw + k * 44 + 4, 4);
                std::memcpy(hVals, raw + k * 44 + 8, 36);
                cv::Mat H(3, 3, CV_64F);
                for (int r = 0; r < 3; r++) {
                    for (int c = 0; c < 3; c++) {
                        H.at<double>(r, c) = (double)hVals[r * 3 + c];
                    }
                }
                visionPairs.push_back({(int)sIdx, (int)dIdx, H});
            }
        }

        std::vector<cv::Mat> depthMapsU8;
        if (depthMaps && depthMaps.count == imgs.size() && depthWidth > 8 && depthHeight > 8) {
            depthMapsU8.reserve(imgs.size());
            size_t expectedLen = (size_t)depthWidth * (size_t)depthHeight;
            for (NSUInteger i = 0; i < depthMaps.count; i++) {
                NSData *dm = depthMaps[i];
                if (dm.length >= expectedLen) {
                    cv::Mat m(depthHeight, depthWidth, CV_8U, (void *)dm.bytes);
                    depthMapsU8.push_back(m.clone());
                } else {
                    depthMapsU8.push_back(cv::Mat());
                }
            }
        }

        cv::Mat panoBGR, panoMask;
        float warpedScale = 0.0f;
        int roiX = 0;
        int roiY = 0;
        int statusCode = -1;

        bool ok = runGyroStabilizedDetailStitch(
            imgs, imgs16, gyros, fovs, visionPairs, visionWorkWidth, visionWorkHeight, depthMapsU8, targetOutputWidth, stitchMode,
            panoBGR, panoMask, warpedScale, roiX, roiY, statusCode, progressBlock
        );

        if (g_cancelStitch.load() || statusCode == -99) {
            if (outStatusCode) { *outStatusCode = -99; }
            return nil;
        }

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
        const bool is16 = (panoRGBA.depth() == CV_16U);
        if (!panoMask.empty() && panoMask.size() == panoRGBA.size()) {
            std::vector<cv::Mat> ch;
            cv::split(panoRGBA, ch);
            if (is16) {
                cv::Mat mask16;
                panoMask.convertTo(mask16, CV_16U, 257.0);
                ch[3] = mask16;
            } else {
                ch[3] = panoMask;
            }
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

        size_t bytesPerPixel = is16 ? 8 : 4;
        size_t byteCount = (size_t)panoRGBA.cols * (size_t)panoRGBA.rows * bytesPerPixel;
        return [NSData dataWithBytes:panoRGBA.data length:byteCount];
    } catch (...) {
        return nil;
    }
}


+ (nullable NSData *)findHomographyFromPoints0:(NSData *)pts0
                                       points1:(NSData *)pts1
                                    inliersOut:(int *)inliersOut {
    if (inliersOut) { *inliersOut = 0; }
    size_t n0 = pts0.length / (2 * sizeof(float));
    size_t n1 = pts1.length / (2 * sizeof(float));
    size_t n = std::min(n0, n1);
    if (n < 8) { return nil; }

    try {
        const float *p0Raw = (const float *)pts0.bytes;
        const float *p1Raw = (const float *)pts1.bytes;
        std::vector<cv::Point2f> p0(n), p1(n);
        for (size_t i = 0; i < n; i++) {
            p0[i] = cv::Point2f(p0Raw[i * 2], p0Raw[i * 2 + 1]);
            p1[i] = cv::Point2f(p1Raw[i * 2], p1Raw[i * 2 + 1]);
        }
        cv::Mat inlierMask;
        cv::Mat H = cv::findHomography(p0, p1, cv::USAC_MAGSAC, 3.0, inlierMask, 2000, 0.995);
        if (H.empty() || H.rows != 3 || H.cols != 3) { return nil; }

        int inliers = inlierMask.empty() ? 0 : cv::countNonZero(inlierMask);
        if (inliersOut) { *inliersOut = inliers; }
        if (inliers < 8) { return nil; }

        cv::Mat Hf;
        H.convertTo(Hf, CV_32F);
        float vals[9];
        for (int r = 0; r < 3; r++) {
            for (int c = 0; c < 3; c++) {
                float v = Hf.at<float>(r, c);
                if (!std::isfinite(v)) { return nil; }
                vals[r * 3 + c] = v;
            }
        }
        return [NSData dataWithBytes:vals length:sizeof(vals)];
    } catch (...) {
        return nil;
    }
}

@end
