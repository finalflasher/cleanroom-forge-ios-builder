#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^StitchProgressBlock)(double progress, NSString *stage);

@interface OpenCVStitchBridge : NSObject

/// Runs the v10.0 Gyro-Stabilized OpenCV 5.1 C++ AutoStitch Spherical Pipeline:
/// High-density SIFT -> Gyro-masked neighbor matching + 3D relative-angle outlier rejection ->
/// Two-pass confidence cascade (0.78 -> 0.55) + Tight focal-length regularization ->
/// Gravity-leveled horizon alignment -> SphericalWarper -> Global Gain Compensation ->
/// High-res GraphCut seams + 7x7 dilated overlap -> MultiBandBlender + seam-hole inpainting.
+ (nullable NSData *)stitchAutoPanoramaWithRGBAFrames:(NSArray<NSData *> *)rgbaFrames
                                               widths:(NSArray<NSNumber *> *)widths
                                              heights:(NSArray<NSNumber *> *)heights
                                      gyroBasisFloats:(nullable NSData *)gyroBasisFloats
                                          hFovRadians:(nullable NSArray<NSNumber *> *)hFovRadians
                                             outWidth:(int *)outWidth
                                            outHeight:(int *)outHeight
                                       outStatusCode:(int *)outStatusCode
                                        progressBlock:(nullable StitchProgressBlock)progressBlock;

@end

NS_ASSUME_NONNULL_END
