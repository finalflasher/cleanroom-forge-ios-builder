// Include OpenCV C++ headers FIRST before Foundation/UIKit to avoid Apple NO macro conflicts.
#ifdef __cplusplus
#undef NO
#import <opencv2/core.hpp>
#import <opencv2/imgproc.hpp>
#import <opencv2/features2d.hpp>
#import <opencv2/calib3d.hpp>
#import <vector>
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

        // Apply CLAHE for strong local contrast even in dim indoor rooms / flat walls
        cv::Ptr<cv::CLAHE> clahe = cv::createCLAHE(2.5, cv::Size(8, 8));
        cv::Mat eqTgt, eqRef;
        clahe->apply(imgTgt, eqTgt);
        clahe->apply(imgRef, eqRef);

        // Erode masks slightly so keypoints never sit on boundary edges
        cv::Mat kernel = cv::getStructuringElement(cv::MORPH_RECT, cv::Size(5, 5));
        cv::Mat safeTgtMask, safeRefMask;
        cv::erode(maskTgt, safeTgtMask, kernel);
        cv::erode(maskRef, safeRefMask, kernel);

        // Primary: AKAZE (nonlinear scale-space, rock-solid on walls, ceilings, indoor texture)
        std::vector<cv::KeyPoint> kpTgt, kpRef;
        cv::Mat descTgt, descRef;

        cv::Ptr<cv::AKAZE> akaze = cv::AKAZE::create(
            cv::AKAZE::DESCRIPTOR_MLDB, 0, 3, 0.0006f, 4, 4
        );
        akaze->detectAndCompute(eqTgt, safeTgtMask, kpTgt, descTgt);
        akaze->detectAndCompute(eqRef, safeRefMask, kpRef, descRef);

        int normType = cv::NORM_HAMMING;

        // Fallback to ORB if AKAZE finds too few keypoints on very smooth surfaces
        if (kpTgt.size() < 24 || kpRef.size() < 24 || descTgt.empty() || descRef.empty()) {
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

        // kNN matching + Lowe's Ratio Test (0.76)
        cv::BFMatcher matcher(normType, false);
        std::vector<std::vector<cv::DMatch>> knnMatches;
        matcher.knnMatch(descTgt, descRef, knnMatches, 2);

        std::vector<cv::Point2f> ptsTgt;
        std::vector<cv::Point2f> ptsRef;
        ptsTgt.reserve(knnMatches.size());
        ptsRef.reserve(knnMatches.size());

        // Reject absurdly huge jumps (> 18% of patch dimension) since gyro already pre-aligned
        float maxDisp = std::max((float)width, (float)height) * 0.18f;

        for (const auto &pair : knnMatches) {
            if (pair.size() < 2) continue;
            if (pair[0].distance < 0.76f * pair[1].distance) {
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

        // Robust 8-DoF Homography using OpenCV USAC_MAGSAC++ (falls back to RANSAC if needed)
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

        // Convert to double/float row-major 3x3 normalized by H(2,2)
        cv::Mat H64;
        H.convertTo(H64, CV_64F);
        double h22 = H64.at<double>(2, 2);
        if (std::abs(h22) < 1e-6) { return nil; }
        H64 /= h22;

        // Sanity check: determinant must be close to 1 (no degenerate fold/flip)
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

@end
