#import "WQFieldDocument.h"
@interface WQBase64Document : NSObject <WQFieldDocument>
@property (nonatomic, readonly) NSArray *fields;
@property (nonatomic, readonly) BOOL multipleRecords;
@property (nonatomic, readonly) BOOL structuredPayload;
+ (instancetype)documentWithData:(NSData *)data;
// Conservative auto-detection for strings with explicit Base64 alphabet/padding evidence.
+ (instancetype)binaryDocumentWithString:(NSString *)value;
@end
