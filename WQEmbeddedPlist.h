// Inspect property lists as Foundation values. Never instantiate archived classes.
#import "WQFieldDocument.h"
@interface WQEmbeddedPlist : NSObject <WQFieldDocument>
@property (nonatomic, readonly) NSArray *fields;
+ (instancetype)documentWithData:(NSData *)data;
@end
