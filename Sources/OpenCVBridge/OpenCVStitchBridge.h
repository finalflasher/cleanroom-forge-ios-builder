#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^StitchProgressBlock)(double progress, NSString *stage);

@interface OpenCVStitchBridge : NSObject

/// Runs a Gyro-Stabilized OpenCV 5.1 C++ AutoStitch spherical pipeline:
/// SIFT features -> Gyro-masked neighbor matching + 3D relative-angle outlier rejection ->
/// HomographyBasedEstimator + BundleAdjusterRay -> Gravity-leveled horizon alignment ->
/// SphericalWarper -> BlocksGainCompensator -> GraphCutSeamFinder -> MultiBandBlender.
///
/// `gyroBasisFloats` is an optional packed Float32 buffer of N * 9 floats:
/// for each frame i: [right.x, right.y, right.z, up.x, up.y, up.z, fwd.x, fwd.y, fwd.z].
/// `hFovRadians` is an optional NSArray<NSNumber *> of per-frame horizontal FOV in radians.
+ (nullable NSData *)stitchAutoPanoramaWithRGBAFrames:(NSArray<NSData *> *)rgbaFrames
                                               widths:(NSArray<NSNumber *> *)widths
                                              heights:(NSArray<NSNumber *> *)heights
                                      gyroBasisFloats:(nullable NSData *)gyroBasisFloats
                                          hFovRadians:(nullable NSArray<NSNumber *> *)hFovRadians
                                             outWidth:(int *)outWidth
                                            outHeight:(int *)outHeight
                                       outStatusCode:(int *)outStatusCode
                                        progressBlock:(nullable StitchProgressBlock)progressBlock;

/// Given matched 2D pixel coordinates (ptsSrc -> ptsDst, packed as [x0,y0,x1,y1,...] Float32)
/// on two rectilinear photos of size (width, height) with focal lengths (fx, fy),
/// computes robust USAC_MAGSAC++ homography H and extracts the exact pure 3x3 camera rotation R
/// via polar SVD decomposition of K^-1 * H * K.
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
