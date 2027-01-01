#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^StitchProgressBlock)(double progress, NSString *stage);

@interface OpenCVStitchBridge : NSObject

/// Signals any running OpenCV stitch to abort immediately at the next checkpoint (returns statusCode = -99).
+ (void)requestCancel;
+ (void)resetCancel;

/// Runs the Orbis v15.0 Multi-Engine Spherical Pipeline:
///   stitchMode = 0: Classic Vision AI / OpenCV BundleAdjuster + APAP
///   stitchMode = 1: AI Gyro-Lock + Parallax (XFeat CoreML AI + Lie-Algebra SO(3) Gyro-Anchored Global Solver + DIS Optical-Flow Seam Parallax Warp)
///   stitchMode = 2: Hugin Core (libpano13 MINPACK lmdif LM Optimizer + radial distortion + libpano13 equirectangular spherical projection)
/// v15.7.2: rgbaFrames is mutable — the bridge empties each entry after converting it to
/// OpenCV Mats so the ~57MB/frame RGBA16 Data does not stay alive through the whole stitch.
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
                                        progressBlock:(nullable StitchProgressBlock)progressBlock;

/// Computes a robust 3x3 homography (9 x Float32 = 36 bytes) from matched 2D Float32 point pairs using OpenCV USAC_MAGSAC.
+ (nullable NSData *)findHomographyFromPoints0:(NSData *)pts0
                                       points1:(NSData *)pts1
                                    inliersOut:(int *)inliersOut;

@end

NS_ASSUME_NONNULL_END
