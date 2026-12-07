#import "WQFieldDocument.h"

// The cursor belongs to one query/expansion snapshot. Each frame holds the
// next child position so requesting another page never revisits previous rows.
@interface WQWalkFrame : NSObject
@property (nonatomic, strong) NSArray *items;
@property (nonatomic, strong) id<WQEditableField> parent;
@property (nonatomic) NSUInteger next;
@property (nonatomic) BOOL parentShown;
@end
@interface WQRowCursor : NSObject
@property (nonatomic, strong) NSMutableArray<WQWalkFrame *> *stack;
@property (nonatomic, copy) NSString *query;
@property (nonatomic, copy) NSSet *expanded;
@property (nonatomic) NSUInteger pageSize;
- (void)readPage:(NSMutableArray *)rows levels:(NSMutableArray *)levels operation:(NSOperation *)op;
@end
