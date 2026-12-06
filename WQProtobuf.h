// Schema-independent Protocol Buffers wire editor.
#import "WQFieldDocument.h"

@interface WQProtoField : NSObject <WQEditableField>
@property (nonatomic, readonly) uint32_t number;
@property (nonatomic, copy, readonly) NSString *kind;
@property (nonatomic, copy, readonly) NSString *text;
@property (nonatomic, copy, readonly) NSArray<WQProtoField *> *children;
- (BOOL)setEditedText:(NSString *)text;
@end

@interface WQProtobuf : NSObject <WQFieldDocument>
@property (nonatomic, readonly) NSArray<WQProtoField *> *fields;
+ (instancetype)documentWithData:(NSData *)data;
- (NSData *)encodedData;
@end
