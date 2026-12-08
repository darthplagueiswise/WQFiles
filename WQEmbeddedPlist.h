// Inspect property lists as Foundation values. Never instantiate archived classes.
#import "WQFieldDocument.h"
@interface WQEmbeddedPlist : NSObject <WQFieldDocument>
@property (nonatomic, readonly) NSArray *fields;
+ (instancetype)documentWithData:(NSData *)data;
@end

@interface WQPlistPayloadField : NSObject <WQEditableField>
@property (nonatomic, strong) id<WQEditableField> field;
@property (nonatomic, copy) BOOL (^commit)(void);
+ (NSArray *)wrap:(NSArray *)fields commit:(BOOL (^)(void))commit;
@end

id<WQFieldDocument> WQPlistCarrierDocument(id value, NSDictionary *payload, NSString **kind,
                                           id (^*reencode)(NSData *));
NSArray *WQPlistCarrierFields(id<WQFieldDocument> document);
