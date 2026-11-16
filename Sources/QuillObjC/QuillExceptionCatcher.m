#import "QuillExceptionCatcher.h"

@implementation QuillExceptionCatcher
+ (BOOL)perform:(NS_NOESCAPE void (^)(void))block error:(NSError **)error {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        if (error) {
            *error = [NSError errorWithDomain:@"com.ohld.quill.exception" code:1 userInfo:@{
                NSLocalizedDescriptionKey:
                    [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason ?: @""]
            }];
        }
        return NO;
    }
}
@end
