#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface OpenCVStitchBridge : NSObject

/// Computes a robust 3x3 homography mapping target patch coordinates -> reference patch coordinates
/// using OpenCV 5.1 C++ AKAZE (with ORB fallback) + Lowe's Ratio Test + USAC_MAGSAC++.
/// Returns 9 Floats (row-major 3x3) wrapped in NSData, or nil if insufficient inliers.
+ (nullable NSData *)computeHomographyFromGray:(NSData *)targetGray
                                      toRefGray:(NSData *)refGray
                                          width:(int)width
                                         height:(int)height
                                    targetMask:(NSData *)targetMask
                                       refMask:(NSData *)refMask
                                  outInlierCount:(int *)outInlierCount;

@end

NS_ASSUME_NONNULL_END
