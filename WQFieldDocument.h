#import <Foundation/Foundation.h>

@class WQProtobuf;

@protocol WQEditableField <NSObject>
@property (nonatomic, copy, readonly) NSString *title;
@property (nonatomic, copy, readonly) NSString *kind;
@property (nonatomic, copy, readonly) NSString *text;
@property (nonatomic, copy, readonly) NSArray *children;
- (BOOL)setEditedText:(NSString *)text;
@optional
- (WQProtobuf *)protobufPayload;
- (NSString *)unopenedPreview;
- (NSString *)searchContext;
- (NSString *)rowContext;
@end

@protocol WQFieldDocument <NSObject>
@property (nonatomic, readonly) NSArray *fields;
- (NSData *)encodedData;
@end

enum { WQJSONMaxBytes = 64 * 1024 * 1024, WQJSONMaxNodes = 500000 };

@interface WQJSONDocument : NSObject <WQFieldDocument>
@property (nonatomic, readonly) BOOL containsWrappedValues;
+ (instancetype)documentWithData:(NSData *)data;
@end
