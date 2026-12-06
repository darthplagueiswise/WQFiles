#import <Foundation/Foundation.h>

@protocol WQEditableField <NSObject>
@property (nonatomic, copy, readonly) NSString *title;
@property (nonatomic, copy, readonly) NSString *kind;
@property (nonatomic, copy, readonly) NSString *text;
@property (nonatomic, copy, readonly) NSArray *children;
- (BOOL)setEditedText:(NSString *)text;
@end

@protocol WQFieldDocument <NSObject>
@property (nonatomic, readonly) NSArray *fields;
- (NSData *)encodedData;
@end

@interface WQJSONDocument : NSObject <WQFieldDocument>
@property (nonatomic, readonly) BOOL containsWrappedValues;
+ (instancetype)documentWithData:(NSData *)data;
@end
