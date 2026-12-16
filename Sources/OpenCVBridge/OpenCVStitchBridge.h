#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface OpenCVStitchBridge : NSObject

/// Computes a robust 3x3 homography mapping target patch coordinates -> reference patch coordinates
/// using OpenCV 5.1 C++ SIFT (with ORB fallback) + CLAHE + Lowe's Ratio Test + USAC_MAGSAC++.
/// Returns 9 Floats (row-major 3x3) wrapped in NSData, or nil if insufficient inliers.
+ (nullable NSData *)computeHomographyFromGray:(NSData *)targetGray
                                      toRefGray:(NSData *)refGray
                                          width:(int)width
                                         height:(int)height
                                    targetMask:(NSData *)targetMask
                                       refMask:(NSData *)refMask
                                  outInlierCount:(int *)outInlierCount;

/// Native C++ OpenCV Sobel-Edge-Aware 40-Pass Red-Black Graph-Cut Seam Optimizer.
/// Routes seams globally around sharp structural edges (doorframes, curtain rods, bulbs)
/// into smooth flat regions (walls/ceilings) while minimizing photometric + gradient mismatch.
/// Returns `seamW * seamH` Int16 owner IDs wrapped in NSData.
+ (nullable NSData *)optimizeSeamsWithRGB:(NSData *)rgbData
                                  weights:(NSData *)weightData
                                   nShots:(int)nShots
                                    width:(int)seamW
                                   height:(int)seamH
                               iterations:(int)iterations;

@end

NS_ASSUME_NONNULL_END
