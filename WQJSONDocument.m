// Keep source spans, including duplicate keys and number lexemes. Editing one
// leaf splices its token into each enclosing JSON string/Base64 layer.
#import "WQFieldDocument.h"
#import "WQPlistEditorSupport.h"

static NSString *quoteString(NSString *s)
{
    NSData *d = [NSJSONSerialization dataWithJSONObject:s options:NSJSONWritingFragmentsAllowed error:NULL];
    return d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
}

static id parseToken(NSString *s)
{
    return [NSJSONSerialization JSONObjectWithData:[s dataUsingEncoding:NSUTF8StringEncoding]
        options:NSJSONReadingFragmentsAllowed error:NULL];
}

@interface WQJSONNode : NSObject <WQEditableField>
@property (nonatomic, copy) NSString *title, *kind, *text, *source, *originalText, *replacement;
@property (nonatomic) NSRange span;
@property (nonatomic, copy) NSArray<WQJSONNode *> *children;
@property (nonatomic, strong) WQJSONNode *embedded;
@property (nonatomic, strong) NSDictionary *wrapper;
@property (nonatomic, copy) NSString *storedString;
- (NSString *)token;
@end

@implementation WQJSONNode
- (BOOL)setEditedText:(NSString *)text
{
    if (self.children || text.length > 4 * 1024 * 1024) return NO;
    NSString *token = nil;
    if ([text isEqualToString:self.originalText]) {
        self.replacement = nil;
        self.text = text;
        return YES;
    }
    if (self.storedString) {
        NSString *stored = self.wrapper ? WQPEncodePayload(self.wrapper, self.storedString, self.originalText, text) : text;
        if (stored) token = quoteString(stored);
    } else {
        id v = parseToken(text);
        if ([self.kind isEqualToString:@"Number"] && [v isKindOfClass:NSNumber.class] &&
            CFGetTypeID((__bridge CFTypeRef)v) != CFBooleanGetTypeID()) token = text;
        if ([self.kind isEqualToString:@"Boolean"] && ([text isEqual:@"true"] || [text isEqual:@"false"])) token = text;
        if ([self.kind isEqualToString:@"Null"] && [text isEqual:@"null"]) token = text;
    }
    if (!token) return NO;
    self.replacement = token;
    self.text = text;
    return YES;
}

- (NSString *)token
{
    if (self.replacement) return self.replacement;
    if (self.embedded) {
        NSString *inner = [self.embedded token];
        if (!inner) return nil;
        NSString *doc = [self.embedded.source stringByReplacingCharactersInRange:self.embedded.span withString:inner];
        if (![doc isEqualToString:self.wrapper[@"text"]]) {
            NSString *stored = WQPEncodePayload(self.wrapper, self.storedString, self.wrapper[@"text"], doc);
            return stored ? quoteString(stored) : nil;
        }
    } else if (self.children.count) {
        NSMutableString *s = [NSMutableString string];
        NSUInteger pos = self.span.location;
        for (WQJSONNode *n in self.children) {
            NSString *child = [n token];
            if (!child) return nil;
            [s appendString:[self.source substringWithRange:NSMakeRange(pos, n.span.location - pos)]];
            [s appendString:child];
            if (s.length > 4 * 1024 * 1024) return nil;
            pos = NSMaxRange(n.span);
        }
        [s appendString:[self.source substringWithRange:NSMakeRange(pos, NSMaxRange(self.span) - pos)]];
        return s;
    }
    return [self.source substringWithRange:self.span];
}
@end

@interface WQJSONReader : NSObject
@property (nonatomic, copy) NSString *s;
@property (nonatomic) NSUInteger pos;
@end

@implementation WQJSONReader
- (unichar)peek { return self.pos < self.s.length ? [self.s characterAtIndex:self.pos] : 0; }
- (void)skip
{
    unichar c;
    while ((c = self.peek) == ' ' || c == '\n' || c == '\r' || c == '\t') self.pos++;
}
- (NSString *)string
{
    if (self.peek != '"') return nil;
    NSUInteger start = self.pos++;
    while (self.pos < self.s.length) {
        unichar c = [self.s characterAtIndex:self.pos++];
        if (c == '"') return parseToken([self.s substringWithRange:NSMakeRange(start, self.pos - start)]);
        if (c == '\\' && self.pos < self.s.length) self.pos++;
    }
    return nil;
}
- (WQJSONNode *)node:(NSString *)name depth:(NSUInteger)depth budget:(NSUInteger *)budget
{
    if (depth > 64 || !*budget) return nil;
    --*budget;
    [self skip];
    NSUInteger start = self.pos;
    unichar c = self.peek;
    WQJSONNode *n = [WQJSONNode new];
    n.source = self.s;
    n.title = name;
    if (c == '[' || c == '{') {
        BOOL dict = c == '{';
        unichar close = dict ? '}' : ']';
        n.kind = dict ? @"Object" : @"Array";
        self.pos++;
        [self skip];
        NSMutableArray *children = [NSMutableArray array];
        if (self.peek != close) for (;;) {
            NSString *key = dict ? [self string] : [NSString stringWithFormat:@"[%lu]", (unsigned long)children.count];
            [self skip];
            if (!key || (dict && self.peek != ':')) return nil;
            if (dict) self.pos++;
            WQJSONNode *child = [self node:key depth:depth + 1 budget:budget];
            if (!child) return nil;
            [children addObject:child];
            [self skip];
            if (self.peek != ',') break;
            self.pos++;
            [self skip];
        }
        if (self.peek != close) return nil;
        self.pos++;
        n.children = children;
    } else if (c == '"') {
        NSString *value = [self string];
        if (!value) return nil;
        n.storedString = value;
        n.wrapper = WQPDecodedPayload(value);
        n.text = n.wrapper[@"text"] ?: value;
        n.kind = n.wrapper ? WQPPayloadKind(n.wrapper) : @"String";
        if ([n.wrapper[@"json"] boolValue] && depth < 64) {
            WQJSONReader *reader = [WQJSONReader new];
            reader.s = n.text;
            WQJSONNode *embedded = [reader node:name depth:depth + 1 budget:budget];
            [reader skip];
            if (embedded && reader.pos == reader.s.length && embedded.children) {
                n.embedded = embedded;
                n.children = embedded.children;
            }
        }
    } else {
        while (self.pos < self.s.length && !strchr(",]} \t\n\r", (int)self.peek) && self.peek < 128) self.pos++;
        if (self.pos == start) return nil;
        n.text = [self.s substringWithRange:NSMakeRange(start, self.pos - start)];
        id v = parseToken(n.text);
        if (!v) return nil;
        if ([v isKindOfClass:NSNumber.class])
            n.kind = CFGetTypeID((__bridge CFTypeRef)v) == CFBooleanGetTypeID() ? @"Boolean" : @"Number";
        else if (v == NSNull.null) n.kind = @"Null";
        else return nil;
    }
    n.span = NSMakeRange(start, self.pos - start);
    n.originalText = n.text;
    return n;
}
@end

@implementation WQJSONDocument {
    WQJSONNode *_root;
    BOOL _bom;
}
+ (instancetype)documentWithData:(NSData *)data
{
    if (!data || data.length > 4 * 1024 * 1024) return nil;
    BOOL bom = data.length >= 3 && !memcmp(data.bytes, "\xef\xbb\xbf", 3);
    if (bom) data = [data subdataWithRange:NSMakeRange(3, data.length - 3)];
    WQJSONReader *reader = [WQJSONReader new];
    reader.s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!reader.s) return nil;
    NSUInteger budget = 65536;
    WQJSONNode *root = [reader node:@"JSON" depth:0 budget:&budget];
    [reader skip];
    if (!root || reader.pos != reader.s.length) return nil;
    WQJSONDocument *doc = [self new];
    doc->_root = root;
    doc->_bom = bom;
    return doc;
}
static BOOL hasWrapper(WQJSONNode *n)
{
    if (n.wrapper) return YES;
    for (WQJSONNode *child in n.children) if (hasWrapper(child)) return YES;
    return NO;
}
- (BOOL)containsWrappedValues { return hasWrapper(_root); }
- (NSArray *)fields { return _root.children ?: @[_root]; }
- (NSData *)encodedData
{
    NSString *token = [_root token];
    if (!token) return nil;
    NSString *s = [_root.source stringByReplacingCharactersInRange:_root.span withString:token];
    NSMutableData *d = [NSMutableData data];
    if (_bom) [d appendBytes:"\xef\xbb\xbf" length:3];
    [d appendData:[s dataUsingEncoding:NSUTF8StringEncoding]];
    return d.length <= 4 * 1024 * 1024 ? d : nil;
}
@end
