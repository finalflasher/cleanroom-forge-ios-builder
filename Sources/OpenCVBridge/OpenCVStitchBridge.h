#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface OpenCVStitchBridge : NSObject

/// Runs OpenCV 5.1's FULL C++ AutoStitch panorama pipeline (`cv::Stitcher::create(PANORAMA)`)
/// directly on original rectilinear RGBA8 images (SIFT/ORB + Global BundleAdjustment + WaveCorrect
/// + SphericalWarper + BlocksGainCompensator + Max-Flow GraphCut Seam + MultiBandBlender).
/// Returns stitched RGBA8 bytes, setting outWidth and outHeight, or nil on failure.
+ (nullable NSData *)stitchAutoPanoramaWithRGBAFrames:(NSArray<NSData *> *)rgbaFrames
                                               widths:(NSArray<NSNumber *> *)widths
                                              heights:(NSArray<NSNumber *> *)heights
                                             outWidth:(int *)outWidth
                                            outHeight:(int *)outHeight
                                       outStatusCode:(int *)outStatusCode;

/// Given matched 2D pixel coordinates (ptsSrc -> ptsDst, packed as [x0,y0,x1,y1,...] Float32)
/// on two rectilinear photos of size (width, height) with focal lengths (fx, fy),
/// computes robust USAC_MAGSAC++ homography H and extracts the exact pure 3x3 camera rotation R
/// via polar SVD decomposition of K^-1 * H * K.
/// Returns 9 Floats (row-major 3x3 rotation matrix R) + inlier count, or nil if insufficient inliers.
+ (nullable NSData *)estimateRotationFromSrcPoints:(NSData *)srcPtsData
                                         dstPoints:(NSData *)dstPtsData
                                        pointCount:(int)pointCount
                                             width:(int)width
                                            height:(int)height
                                                fx:(float)fx
                                                fy:(float)fy
                                    outInlierCount:(int *)outInlierCount;

/// Native C++ OpenCV Sobel-Edge-Aware 40-Pass Red-Black Graph-Cut Seam Optimizer.
+ (nullable NSData *)optimizeSeamsWithRGB:(NSData *)rgbData
                                  weights:(NSData *)weightData
                                   nShots:(int)nShots
                                    width:(int)seamW
                                   height:(int)seamH
                               iterations:(int)iterations;

@end

NS_ASSUME_NONNULL_END
