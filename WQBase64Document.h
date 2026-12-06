#import "WQFieldDocument.h"
@interface WQBase64Document : NSObject <WQFieldDocument>
@property (nonatomic, readonly) NSArray *fields;
@property (nonatomic, readonly) BOOL multipleRecords;
+ (instancetype)documentWithData:(NSData *)data;
@end
