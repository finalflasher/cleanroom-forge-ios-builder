#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface ONNXMatchResult : NSObject
@property (nonatomic, strong) NSData *srcPointsData; // packed [x0,y0,x1,y1,...] Float32 in [0..origW, 0..origH]
@property (nonatomic, strong) NSData *dstPointsData; // packed [x0,y0,x1,y1,...] Float32 in [0..origW, 0..origH]
@property (nonatomic, assign) int matchCount;
@end

@interface ONNXMatcherBridge : NSObject

/// Initializes an ONNX Runtime session for a downloaded LightGlue pipeline model
/// (SuperPoint+LightGlue or DISK+LightGlue). Returns nil if file is missing or invalid.
- (nullable instancetype)initWithModelPath:(NSString *)modelPath
                                  channels:(int)channels;

/// Runs real neural feature extraction + LightGlue Transformer matching on two original rectilinear RGBA8 images.
/// Internally resizes to netW x netH (e.g. 512x384), runs ONNX inference, filters by minScore,
/// and returns matched point coordinates scaled back to (origW, origH).
- (nullable ONNXMatchResult *)matchSrcRGBA:(NSData *)srcRGBA
                                   dstRGBA:(NSData *)dstRGBA
                                     origW:(int)origW
                                     origH:(int)origH
                                      netW:(int)netW
                                      netH:(int)netH
                                  minScore:(float)minScore;

@end

NS_ASSUME_NONNULL_END
