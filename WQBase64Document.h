#import "WQFieldDocument.h"
@interface WQBase64Document : NSObject <WQFieldDocument>
@property (nonatomic, readonly) NSArray *fields;
@property (nonatomic, readonly) BOOL multipleRecords;
@property (nonatomic, readonly) BOOL structuredPayload;
@property (nonatomic, readonly) NSString *payloadKind;
@property (nonatomic, readonly) NSArray *embeddedFields;
+ (instancetype)documentWithData:(NSData *)data;
// Auto-detection accepts structured content or an explicitly marked binary payload.
+ (instancetype)binaryDocumentWithString:(NSString *)value;
@end

// Binary carriers encountered inside plist and Base64. Returns nil unless a
// supported format accounts for the complete byte range.
id<WQFieldDocument> WQDecodeBinaryPayload(NSData *bytes, NSString **kind);
