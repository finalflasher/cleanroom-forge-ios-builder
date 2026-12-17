#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^StitchProgressBlock)(double progress, NSString *stage);

@interface OpenCVStitchBridge : NSObject

/// Signals any running OpenCV stitch to abort immediately at the next checkpoint (returns statusCode = -99).
+ (void)requestCancel;
+ (void)resetCancel;

/// Runs the v12.2 Apple Vision AI + OpenCV 5.1 Hybrid Spherical Pipeline:
/// Optional Apple Vision AI Neural Homographies + SIFT(3000) + CLAHE ->
/// 16-deg 3D SO(3) Gyro Consistency Filter -> 3-pass confidence cascade +
/// Single Locked Shared Focal Length + Rotation-Only Refinement ->
/// Gravity-leveled SphericalWarper -> Global Gain Compensation ->
/// Fast GraphCut seams (0.09 MP) + Valid-Interior Rigid Sub-Pixel Snap ->
/// Crisp 2-band MultiBandBlender + exact spherical angular ROI export.
+ (nullable NSData *)stitchAutoPanoramaWithRGBAFrames:(NSArray<NSData *> *)rgbaFrames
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
