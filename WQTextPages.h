// Keep UTF-16 surrogate pairs intact across pages. Joining the pages is
// lossless and does not add line breaks or otherwise change the original.
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import "WQTextSupport.h"

static inline NSMutableArray<NSString *> *WQTextPages(NSString *value, NSUInteger pageSize)
{
    NSMutableArray<NSString *> *pages = [NSMutableArray array];
    pageSize = MAX((NSUInteger)2, pageSize);
    for (NSUInteger offset = 0; offset < value.length;) {
        NSUInteger end = offset + MIN(value.length - offset, pageSize);
        if (end < value.length) {
            NSRange tail = NSMakeRange(offset + (end-offset)/2, (end-offset)/2);
            NSRange line = [value rangeOfString:@"\n" options:NSBackwardsSearch range:tail];
            if (line.location != NSNotFound) end = NSMaxRange(line);
            else {
                unichar previous = [value characterAtIndex:end-1], next = [value characterAtIndex:end];
                if ((CFStringIsSurrogateHighCharacter(previous) && CFStringIsSurrogateLowCharacter(next)) ||
                    (previous == '\r' && next == '\n')) end--;
            }
        }
        [pages addObject:[value substringWithRange:NSMakeRange(offset, end-offset)]];
        offset = end;
    }
    if (!pages.count) [pages addObject:@""];
    return pages;
}


// Each window has enough look-ahead to match a literal spanning page breaks.
// A hit is owned by the page containing its first character.
static inline BOOL WQFindInTextPages(NSArray<NSString *> *pages, NSString *query,
    NSUInteger startPage, NSUInteger startIndex, NSUInteger *resultPage, NSRange *result,
    BOOL (^cancelled)(void))
{
    if (!query.length || startPage >= pages.count) return NO;
    startIndex = MIN(startIndex, pages[startPage].length);
    for (NSUInteger step = 0; step <= pages.count; step++) {
        if (cancelled && cancelled()) return NO;
        @autoreleasepool {
            NSUInteger page = (startPage + step) % pages.count;
            NSString *value = pages[page];
            NSUInteger from = step == 0 ? startIndex : 0;
            NSUInteger end = step == pages.count ? startIndex : value.length;
            if (from >= end) continue;
            NSMutableString *window = [[value substringWithRange:NSMakeRange(from, end-from)] mutableCopy];
            NSUInteger remaining = query.length - 1;
            for (NSUInteger p = page, offset = end; p < pages.count && remaining; p++, offset = 0) {
                NSUInteger count = MIN(remaining, pages[p].length - offset);
                [window appendString:[pages[p] substringWithRange:NSMakeRange(offset, count)]];
                remaining -= count;
            }
            NSRange hit = WQEditorMatchRange(window, query, NSMakeRange(0, window.length));
            if (hit.location == NSNotFound || hit.location >= end-from) continue;
            *resultPage = page;
            *result = NSMakeRange(from + hit.location, MIN(hit.length, value.length - from - hit.location));
            return YES;
        }
    }
    return NO;
}

static inline BOOL WQFindTextLine(NSArray<NSString *> *pages, NSUInteger line,
                                 NSUInteger *page, NSUInteger *offset)
{
    if (!line || !pages.count) return NO;
    NSUInteger current = 1;
    BOOL carriageReturn = NO;
    for (NSUInteger p = 0; p < pages.count; p++) {
        NSString *text = pages[p];
        for (NSUInteger i = 0; i < text.length; i++) {
            unichar c = [text characterAtIndex:i];
            if (carriageReturn && c == '\n') { carriageReturn = NO; continue; }
            if (current == line) { *page = p; *offset = i; return YES; }
            if (c == '\r' || c == '\n') current++;
            carriageReturn = c == '\r';
        }
    }
    if (current != line) return NO;
    *page = pages.count - 1;
    *offset = pages.lastObject.length;
    return YES;
}
