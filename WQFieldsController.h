#import <UIKit/UIKit.h>
#import "WQFieldDocument.h"
#import "WQEditing.h"

typedef NS_ENUM(NSInteger, WQStructuredFormat) { WQStructuredJSON, WQStructuredProtobuf, WQStructuredMessagePack, WQStructuredBase64, WQStructuredInspector };

@interface WQFieldsController : UITableViewController <WQUnsavedEditing>
@property (nonatomic, copy) void (^openAsText)(void);
@property (nonatomic, copy) void (^openAsHex)(void);
- (void)useDetectedDocument:(id<WQFieldDocument>)document version:(NSDictionary *)version;
// Open an ordinary document or edit a JSON payload owned by a parent editor.
- (instancetype)initWithPath:(NSString *)path protobuf:(BOOL)protobuf readOnly:(BOOL)readOnly;
- (instancetype)initWithPath:(NSString *)path format:(WQStructuredFormat)format readOnly:(BOOL)readOnly;
- (instancetype)initWithDocument:(id<WQFieldDocument>)document readOnly:(BOOL)readOnly
                           apply:(BOOL (^)(NSData *))apply;
@end
