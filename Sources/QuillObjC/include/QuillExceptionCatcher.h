#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// AVAudioEngine reports misuse and route races by raising NSException, which
/// Swift cannot catch. Run such calls through here to get an NSError instead.
@interface QuillExceptionCatcher : NSObject
+ (BOOL)perform:(NS_NOESCAPE void (^)(void))block error:(NSError **)error;
@end

NS_ASSUME_NONNULL_END
