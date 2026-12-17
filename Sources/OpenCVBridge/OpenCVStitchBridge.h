#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^StitchProgressBlock)(double progress, NSString *stage);

@interface OpenCVStitchBridge : NSObject

/// Runs the v12.1 Gyro-Stabilized OpenCV 5.1 C++ AutoStitch Spherical Pipeline:
/// High-density SIFT + CLAHE -> Gyro-masked neighbor matching + 16-deg 3D SO(3) outlier rejection ->
/// 3-pass confidence cascade + Single Shared Locked Focal Length + Rotation-Only Refinement ->
/// Gravity-leveled horizon alignment -> SphericalWarper -> Global Gain Compensation ->
/// Fast GraphCut seams (0.09 MP) + DISOpticalFlow overlap parallax alignment ->
/// Crisp 2-band MultiBandBlender + exact spherical angular ROI export.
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
                                        progressBlock:(nullable StitchProgressBlock)progressBlock;

@end

NS_ASSUME_NONNULL_END
