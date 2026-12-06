#import <UIKit/UIKit.h>
#import "WQFieldDocument.h"
#import "WQEditing.h"

@interface WQFieldsController : UITableViewController <WQUnsavedEditing>
// Open an ordinary document or edit a JSON payload owned by a parent editor.
- (instancetype)initWithPath:(NSString *)path protobuf:(BOOL)protobuf readOnly:(BOOL)readOnly;
- (instancetype)initWithDocument:(id<WQFieldDocument>)document readOnly:(BOOL)readOnly
                           apply:(BOOL (^)(NSData *))apply;
@end
