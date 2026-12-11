// Internal interface shared by the compact index and the JSON scalar codec.
#import "WQFieldDocument.h"

@protocol WQJSONToken <WQEditableField>
- (NSString *)token;
@end
NSString *WQJSONStringFromToken(NSString *token);
id<WQJSONToken> WQJSONScalarFromToken(NSString *token, NSString *name);

@interface WQIndexedJSON : WQJSONDocument
@end
