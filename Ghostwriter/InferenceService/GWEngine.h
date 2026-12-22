#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, GWEngineResult) {
    GWEngineResultDone = 0,
    GWEngineResultCancelled = 1,
    GWEngineResultUnavailable = 2,
    GWEngineResultInvalid = 3,
    GWEngineResultRuntimeFailure = 4
};

typedef void (^GWEngineFrameBlock)(NSInteger sequence, NSString *suffix, double confidence, BOOL isFinal);

@interface GWEngine : NSObject

@property (nonatomic, readonly) BOOL isLoaded;
@property (nonatomic, readonly, copy, nullable) NSString *loadedModelPath;

/// Text placed before every prefix, such as notes about the writer. Its evaluated state
/// survives resetContext, so it costs time once and not on every field change.
@property (nonatomic, copy) NSString *background;

- (BOOL)loadModelAtPath:(NSString *)path error:(NSError * _Nullable * _Nullable)error;
- (GWEngineResult)generateForPrefix:(NSString *)prefix
                          requestID:(int64_t)requestID
                          maxTokens:(NSInteger)maxTokens
                           maxWords:(NSInteger)maxWords
                          timeoutMs:(NSInteger)timeoutMs
                            onFrame:(GWEngineFrameBlock)onFrame;
- (void)cancelRequestID:(int64_t)requestID;
- (void)resetContext;
- (void)unloadModel;

@end

NS_ASSUME_NONNULL_END
