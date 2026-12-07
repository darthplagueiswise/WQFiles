#import "WQFieldDocument.h"

enum { WQInspectorMaxBytes = 64 * 1024 * 1024 };

// Read-only structural inspection. No speculative serialization of
// proprietary FlatBuffers, databases, models or executable bytecode.
BOOL WQWebKitCachePrefix(NSData *data);
BOOL WQBinaryInspectorHeader(NSData *data);
BOOL WQLevelDBTableFooter(NSData *data);

@interface WQBinaryInspector : NSObject <WQFieldDocument>
@property(nonatomic,readonly) NSArray *fields;
@property(nonatomic,readonly) BOOL webKitCacheRecord;
+ (instancetype)documentWithData:(NSData *)data;
@end
