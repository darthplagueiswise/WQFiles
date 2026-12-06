// Keep UTF-16 surrogate pairs intact across pages. Joining the pages is
// lossless and does not add line breaks or otherwise change the original.
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>

static inline NSMutableArray<NSString *> *WQTextPages(NSString *value, NSUInteger pageSize)
{
    NSMutableArray<NSString *> *pages = [NSMutableArray array];
    pageSize = MAX((NSUInteger)2, pageSize);
    for (NSUInteger offset = 0; offset < value.length;) {
        NSUInteger end = offset + MIN(value.length - offset, pageSize);
        if (end < value.length && CFStringIsSurrogateHighCharacter([value characterAtIndex:end-1]) &&
            CFStringIsSurrogateLowCharacter([value characterAtIndex:end])) end--;
        [pages addObject:[value substringWithRange:NSMakeRange(offset, end-offset)]];
        offset = end;
    }
    if (!pages.count) [pages addObject:@""];
    return pages;
}
