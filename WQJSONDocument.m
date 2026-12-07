// Keep source spans, including duplicate keys and number lexemes. Editing one
// leaf splices its token into each enclosing JSON string/Base64 layer.
#import "WQIndexedJSON.h"
#import "WQPlistEditorSupport.h"
#import "WQBase64Document.h"

static NSString *quoteString(NSString *s)
{
    NSData *d = [NSJSONSerialization dataWithJSONObject:s options:NSJSONWritingFragmentsAllowed | NSJSONWritingWithoutEscapingSlashes error:NULL];
    return d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
}

static id parseToken(NSString *s)
{
    return [NSJSONSerialization JSONObjectWithData:[s dataUsingEncoding:NSUTF8StringEncoding]
        options:NSJSONReadingFragmentsAllowed error:NULL];
}

@class WQJSONNode;
static WQJSONNode *WQDeferredEmbedded(NSString *source, NSString *name);

@interface WQJSONNode : NSObject <WQJSONToken>
@property (nonatomic, copy) NSString *title, *kind, *text, *source, *originalText, *replacement;
@property (nonatomic) NSRange span;
@property (nonatomic, copy) NSArray<WQJSONNode *> *children;
@property (nonatomic, strong) WQJSONNode *embedded;
@property (nonatomic, strong) WQBase64Document *base64Document;
@property (nonatomic, strong) NSDictionary *wrapper;
@property (nonatomic, copy) NSString *storedString;
@property (nonatomic) BOOL deferredString, resolvedString;
- (void)resolveString;
- (NSString *)token;
@end

@implementation WQJSONNode
@synthesize children = _children, text = _text, kind = _kind;
- (void)resolveString
{
    @synchronized (self) {
        if (!self.deferredString || self.resolvedString) return;
        self.resolvedString = YES;
        self.storedString = parseToken([self.source substringWithRange:self.span]);
        self.wrapper = WQPDecodedPayload(self.storedString);
        _text = self.wrapper[@"text"] ?: self.storedString;
        _kind = self.wrapper ? WQPPayloadKind(self.wrapper) : @"String";
        self.originalText = _text;
        if ([self.wrapper[@"json"] boolValue]) {
            WQJSONNode *embedded = WQDeferredEmbedded(_text, self.title);
            if (embedded && embedded.children) { self.embedded = embedded; _children = embedded.children; }
        } else if (!self.wrapper) {
            self.base64Document = [WQBase64Document binaryDocumentWithString:self.storedString];
            if (self.base64Document) { _kind = @"Base64 binary (candidate)"; _children = (id)self.base64Document.fields; }
        }
    }
}
- (NSString *)unopenedPreview
{
    @synchronized (self) {
        if (!self.deferredString || self.resolvedString || self.span.length <= 8192) return nil;
        return [NSString stringWithFormat:@"String · %lu characters in source", (unsigned long)(self.span.length - 2)];
    }
}
- (NSString *)text { [self resolveString]; return _text; }
- (NSString *)kind { [self resolveString]; return _kind; }
- (NSArray<WQJSONNode *> *)children { [self resolveString]; return _children; }
- (BOOL)setEditedText:(NSString *)text
{
    [self resolveString];
    if (self.children || text.length > WQJSONMaxBytes) return NO;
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
    @synchronized (self) {
    if (self.replacement) return self.replacement;
    if (self.base64Document) {
        NSData *data = self.base64Document.encodedData;
        NSString *value = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        if (!value) return nil;
        if (![value isEqual:self.storedString]) return quoteString(value);
    } else if (self.embedded) {
        NSString *inner = [self.embedded token];
        if (!inner) return nil;
        NSString *doc = [self.embedded.source stringByReplacingCharactersInRange:self.embedded.span withString:inner];
        if (![doc isEqualToString:self.wrapper[@"text"]]) {
            NSString *stored = WQPEncodePayload(self.wrapper, self.storedString, self.wrapper[@"text"], doc);
            return stored ? quoteString(stored) : nil;
        }
    } else if (_children.count) {
        NSMutableString *s = [NSMutableString string];
        NSUInteger pos = self.span.location;
        for (WQJSONNode *n in _children) {
            NSString *child = [n token];
            if (!child) return nil;
            [s appendString:[self.source substringWithRange:NSMakeRange(pos, n.span.location - pos)]];
            [s appendString:child];
            if (s.length > WQJSONMaxBytes) return nil;
            pos = NSMaxRange(n.span);
        }
        [s appendString:[self.source substringWithRange:NSMakeRange(pos, NSMaxRange(self.span) - pos)]];
        return s;
    }
    return [self.source substringWithRange:self.span];
    }
}
@end

@interface WQJSONReader : NSObject
@property (nonatomic, copy) NSString *s;
@property (nonatomic) NSUInteger pos;
@property (nonatomic) BOOL deferStrings;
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
        if (self.deferStrings) {
            n.deferredString = YES;
            n.kind = @"String";
            n.span = NSMakeRange(start, self.pos - start);
            return n;
        }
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
        } else if (!n.wrapper) {
            n.base64Document = [WQBase64Document binaryDocumentWithString:value];
            if (n.base64Document) { n.kind = @"Base64 binary (candidate)"; n.children = (id)n.base64Document.fields; }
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

static WQJSONNode *WQDeferredEmbedded(NSString *source, NSString *name)
{
    if (!source.length || source.length > WQPMaxDecodedPayloadBytes) return nil;
    WQJSONReader *reader = [WQJSONReader new];
    reader.s = source;
    // Embedded trees retain the existing depth and node budget; do not create
    // another unbounded lazy recursion across wrapper layers.
    NSUInteger budget = 65536;
    WQJSONNode *root = [reader node:name depth:1 budget:&budget];
    [reader skip];
    return reader.pos == reader.s.length ? root : nil;
}

NSString *WQJSONStringFromToken(NSString *token) { return parseToken(token); }

id<WQJSONToken> WQJSONScalarFromToken(NSString *token, NSString *name)
{
    // The index validated the token. Preserve number lexemes of any precision.
    WQJSONNode *field = [WQJSONNode new];
    field.title = name;
    field.source = token;
    field.span = NSMakeRange(0, token.length);
    field.deferredString = [token hasPrefix:@"\""];
    if (!field.deferredString) {
        field.text = token;
        field.originalText = token;
        field.kind = [token isEqual:@"null"] ? @"Null" :
                     ([token isEqual:@"true"] || [token isEqual:@"false"]) ? @"Boolean" : @"Number";
    }
    return field;
}

@implementation WQJSONDocument {
    WQJSONNode *_root;
    BOOL _bom;
}
+ (instancetype)documentWithData:(NSData *)data
{
    if (!data || data.length > WQJSONMaxBytes) return nil;
    if (data.length >= 256 * 1024) {
        const uint8_t *bytes = data.bytes;
        NSUInteger i = !memcmp(bytes, "\xef\xbb\xbf", 3) ? 3 : 0;
        while (i < data.length && (bytes[i] == ' ' || bytes[i] == '\t' || bytes[i] == '\n' || bytes[i] == '\r')) i++;
        if (i < data.length && (bytes[i] == '{' || bytes[i] == '[')) return (id)[WQIndexedJSON documentWithData:data];
    }
    BOOL bom = data.length >= 3 && !memcmp(data.bytes, "\xef\xbb\xbf", 3);
    if (bom) data = [data subdataWithRange:NSMakeRange(3, data.length - 3)];
    WQJSONReader *reader = [WQJSONReader new];
    reader.s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!reader.s) return nil;
    reader.deferStrings = data.length >= 256 * 1024;
    NSUInteger budget = WQJSONMaxNodes;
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
    [n resolveString];
    if (n.wrapper || n.base64Document) return YES;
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
    return d.length <= WQJSONMaxBytes ? d : nil;
}
@end
