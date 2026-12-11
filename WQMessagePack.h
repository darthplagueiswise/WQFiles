#import "WQFieldDocument.h"

// Schema-independent MessagePack. Maps retain ordered key/value pairs,
// including duplicate and non-string keys. Unchanged tokens retain original bytes.
@interface WQMessagePack : NSObject <WQFieldDocument>
@property (nonatomic, readonly) NSArray *fields;
@property (nonatomic, readonly) BOOL singleContainer;
+ (instancetype)documentWithData:(NSData *)data;
@end
