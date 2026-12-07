#import "WQRowCursor.h"
#import "WQPlistEditorSupport.h"

@implementation WQWalkFrame
@end

@implementation WQRowCursor
- (void)readPage:(NSMutableArray *)rows levels:(NSMutableArray *)levels operation:(NSOperation *)op {
    NSUInteger limit = self.pageSize ?: 300;
    while (self.stack.count && rows.count < limit && !op.cancelled) {
        @autoreleasepool {
            WQWalkFrame *frame = self.stack.lastObject;
            if (frame.next == frame.items.count) { [self.stack removeLastObject]; continue; }
            id<WQEditableField> field = frame.items[frame.next++];
            NSUInteger level = self.stack.count - 1;
            BOOL searching = self.query.length > 0;
            BOOL matched = !searching || WQPTextMatches(field.title, self.query) || WQPTextMatches(field.text, self.query);
            if (searching && !matched && [field respondsToSelector:@selector(searchContext)])
                matched = WQPTextMatches([field searchContext], self.query);
            if (matched) {
                // Include each ancestor once, even across page boundaries.
                for (NSUInteger i = 1; i <= level; i++) {
                    WQWalkFrame *ancestor = self.stack[i];
                    if (ancestor.parentShown) continue;
                    [rows addObject:ancestor.parent];
                    [levels addObject:@(i-1)];
                    ancestor.parentShown = YES;
                }
                [rows addObject:field]; [levels addObject:@(level)];
            }
            if (searching || [self.expanded containsObject:field]) {
                NSArray *children = field.children;
                if (children.count) {
                    WQWalkFrame *child = [WQWalkFrame new];
                    child.items = children; child.parent = field; child.parentShown = matched;
                    [self.stack addObject:child];
                }
            }
        }
    }
    while (self.stack.count && self.stack.lastObject.next == self.stack.lastObject.items.count)
        [self.stack removeLastObject];
}
@end
