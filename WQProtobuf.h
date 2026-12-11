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
// Flat rows for recognized configuration and settings records.
@property (nonatomic, readonly) NSArray<id<WQEditableField>> *configurationFields;
+ (instancetype)documentWithData:(NSData *)data;
@property (nonatomic, readonly) BOOL recoveredPreview;
// Automatic detection requires more than one isolated scalar wire field.
- (BOOL)hasWireEvidenceForNamedFile:(BOOL)named;
+ (instancetype)productMapPreviewWithData:(NSData *)data;
// Apply a Blackbox Protobuf typedef or a decoder output JSON containing "typedef".
- (BOOL)applyTypeDefinitionsFromJSON:(NSData *)json;
- (NSData *)encodedData;
@end
