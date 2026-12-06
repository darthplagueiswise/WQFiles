#import "WQProtobuf.h"
#import "WQPlistEditorSupport.h"

enum { WQProtoDepth = 16, WQProtoFields = 65536, WQProtoBytes = 4 * 1024 * 1024 };

static BOOL readVarint(NSData *data, NSUInteger *pos, uint64_t *out)
{
    const uint8_t *bytes = data.bytes;
    uint64_t value = 0;
    for (unsigned shift = 0; shift < 64 && *pos < data.length; shift += 7) {
        uint8_t byte = bytes[(*pos)++];
        if (shift == 63 && byte > 1) return NO;
        value |= (uint64_t)(byte & 127) << shift;
        if (!(byte & 128)) { *out = value; return YES; }
    }
    return NO;
}

static void appendVarint(NSMutableData *data, uint64_t n)
{
    do {
        uint8_t byte = (n & 127) | (n > 127 ? 128 : 0);
        [data appendBytes:&byte length:1];
        n >>= 7;
    } while (n);
}

@interface WQProtoField ()
@property (nonatomic) uint32_t number;
@property (nonatomic) NSUInteger wire;
@property (nonatomic, copy) NSString *kind, *text, *initialText;
@property (nonatomic, copy) NSArray<WQProtoField *> *children;
@property (nonatomic, strong) NSData *tag, *original, *payload, *lengthPrefix, *endTag, *replacement;
@property (nonatomic, strong) NSDictionary *decoded;
@property (nonatomic, strong) WQJSONDocument *jsonDocument;
@end

@implementation WQProtoField
- (NSString *)title { return [NSString stringWithFormat:@"#%u", self.number]; }
- (BOOL)setEditedText:(NSString *)text
{
    if (self.children || !text || text.length > WQProtoBytes * 2) return NO;
    if ([text isEqualToString:self.initialText]) {
        self.replacement = nil;
        self.text = self.initialText;
        return YES;
    }
    NSData *bytes = nil;
    if (self.wire != 2) {
        uint64_t n = 0, limit = self.wire == 5 ? UINT32_MAX : UINT64_MAX;
        if (!text.length || text.length > 20) return NO;
        for (NSUInteger i = 0; i < text.length; i++) {
            unichar digit = [text characterAtIndex:i];
            if (digit < '0' || digit > '9' || n > (limit - (digit - '0')) / 10) return NO;
            n = n * 10 + digit - '0';
        }
        NSMutableData *encoded = [NSMutableData data];
        if (self.wire == 0) appendVarint(encoded, n);
        else for (NSUInteger i = 0; i < (self.wire == 5 ? 4U : 8U); i++) {
            uint8_t byte = (uint8_t)(n >> (8 * i));
            [encoded appendBytes:&byte length:1];
        }
        bytes = encoded;
    } else if (self.decoded) {
        bytes = WQPEncodePayload(self.decoded, self.payload, self.initialText, text);
    } else if ([self.kind isEqualToString:@"Bytes (Base64)"]) {
        bytes = [[NSData alloc] initWithBase64EncodedString:text options:0];
        if (![[bytes base64EncodedStringWithOptions:0] isEqualToString:text]) return NO;
    } else {
        bytes = [text dataUsingEncoding:NSUTF8StringEncoding];
    }
    if (!bytes || bytes.length > WQProtoBytes) return NO;
    self.replacement = bytes;
    self.text = text;
    return YES;
}
@end

static NSArray *parseFields(NSData *data, NSUInteger *pos, uint32_t group, NSData **endTag,
                            NSUInteger depth, NSUInteger *budget)
{
    if (depth > WQProtoDepth) return nil;
    NSMutableArray *fields = [NSMutableArray array];
    while (*pos < data.length) {
        NSUInteger start = *pos;
        uint64_t key;
        if (!readVarint(data, pos, &key) || !(key >> 3) || (key >> 3) > 0x1fffffff) return nil;
        uint32_t number = (uint32_t)(key >> 3);
        NSUInteger wire = key & 7, afterTag = *pos;
        NSData *tag = [data subdataWithRange:NSMakeRange(start, afterTag - start)];
        if (wire == 4) {
            if (!group || number != group) return nil;
            *endTag = tag;
            return fields;
        }
        if (!*budget) return nil;
        --*budget;
        WQProtoField *f = [WQProtoField new];
        f.number = number;
        f.wire = wire;
        f.tag = tag;
        if (wire == 0 || wire == 1 || wire == 5) {
            uint64_t n = 0;
            if (wire == 0) {
                if (!readVarint(data, pos, &n)) return nil;
                f.kind = @"Varint";
            } else {
                NSUInteger width = wire == 1 ? 8 : 4;
                if (width > data.length - *pos) return nil;
                const uint8_t *bytes = data.bytes;
                for (NSUInteger i = 0; i < width; i++) n |= (uint64_t)bytes[(*pos)++] << (8 * i);
                f.kind = wire == 1 ? @"Fixed64" : @"Fixed32";
            }
            f.text = [NSString stringWithFormat:@"%llu", (unsigned long long)n];
        } else if (wire == 2) {
            uint64_t length;
            if (!readVarint(data, pos, &length) || length > data.length - *pos) return nil;
            f.lengthPrefix = [data subdataWithRange:NSMakeRange(afterTag, *pos - afterTag)];
            f.payload = [data subdataWithRange:NSMakeRange(*pos, (NSUInteger)length)];
            *pos += (NSUInteger)length;
            f.decoded = WQPDecodedPayload(f.payload);
            NSString *text = f.decoded[@"text"];
            if (length && (!text || [text characterAtIndex:0] < 32) && depth < WQProtoDepth) {
                NSUInteger childPos = 0;
                NSUInteger trialBudget = *budget;
                f.children = parseFields(f.payload, &childPos, 0, NULL, depth + 1, &trialBudget);
                if (f.children && childPos == f.payload.length) *budget = trialBudget;
                else f.children = nil;
            }
            if (!f.children && [f.decoded[@"json"] boolValue] &&
                ([text containsString:@"{"] || [text containsString:@"["])) {
                f.jsonDocument = [WQJSONDocument documentWithData:[text dataUsingEncoding:NSUTF8StringEncoding]];
                f.children = f.jsonDocument.fields;
            }
            if (f.jsonDocument) f.kind = WQPPayloadKind(f.decoded);
            else if (f.children) f.kind = @"Message";
            else if (f.decoded) {
                f.kind = WQPPayloadKind(f.decoded);
                f.text = WQPDisplayPayload(f.decoded);
            } else {
                NSString *largeText = [[NSString alloc] initWithData:f.payload encoding:NSUTF8StringEncoding];
                if (largeText && [largeText rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound) {
                    f.kind = @"UTF-8";
                    f.text = largeText;
                } else {
                    f.kind = @"Bytes (Base64)";
                    f.text = [f.payload base64EncodedStringWithOptions:0];
                }
            }
        } else if (wire == 3) {
            NSData *closing = nil;
            f.children = parseFields(data, pos, number, &closing, depth + 1, budget);
            if (!f.children) return nil;
            f.endTag = closing;
            f.kind = @"Group";
        } else return nil;
        f.initialText = f.text;
        f.original = [data subdataWithRange:NSMakeRange(start, *pos - start)];
        [fields addObject:f];
    }
    return group ? nil : fields;
}

static NSData *encodeFields(NSArray<WQProtoField *> *fields)
{
    NSMutableData *data = [NSMutableData data];
    for (WQProtoField *f in fields) {
        NSData *payload = f.replacement;
        if (f.jsonDocument) {
            NSData *json = f.jsonDocument.encodedData;
            NSString *text = json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : nil;
            if (!text) return nil;
            payload = WQPEncodePayload(f.decoded, f.payload, f.decoded[@"text"], text);
            if (!payload) return nil;
        } else if (f.children) {
            payload = encodeFields(f.children);
            if (!payload) return nil;
        }
        if (!payload || (f.wire == 2 && [payload isEqualToData:f.payload])) {
            [data appendData:f.original];
        } else {
            [data appendData:f.tag];
            if (f.wire == 2) {
                if (payload.length == f.payload.length) [data appendData:f.lengthPrefix];
                else appendVarint(data, payload.length);
            }
            [data appendData:payload];
            if (f.endTag) [data appendData:f.endTag];
        }
        if (data.length > WQProtoBytes) return nil;
    }
    return data;
}

@implementation WQProtobuf {
    NSUInteger _framedCapacity;
}
+ (instancetype)documentWithData:(NSData *)data
{
    if (!data || data.length > WQProtoBytes) return nil;
    NSUInteger pos = 0, budget = WQProtoFields;
    NSArray *fields = parseFields(data, &pos, 0, NULL, 0, &budget);
    NSUInteger capacity = 0;
    if (!fields && data.length > 4) {
        const uint8_t *b = data.bytes;
        uint32_t n = (uint32_t)b[0] | (uint32_t)b[1] << 8 | (uint32_t)b[2] << 16 | (uint32_t)b[3] << 24;
        // Require a nonempty, complete wire message and a zero-filled tail.
        // A length prefix alone is not sufficient evidence of a framed file.
        if (n && n <= data.length - 4) {
            BOOL zero = YES;
            for (NSUInteger i = 4 + (NSUInteger)n; i < data.length; i++) if (b[i]) { zero = NO; break; }
            if (zero) {
                NSData *payload = [data subdataWithRange:NSMakeRange(4, n)];
                pos = 0; budget = WQProtoFields;
                fields = parseFields(payload, &pos, 0, NULL, 0, &budget);
                if (fields.count && pos == n) capacity = data.length;
                else fields = nil;
            }
        }
    }
    if (!fields) return nil;
    WQProtobuf *doc = [self new];
    doc->_fields = fields;
    doc->_framedCapacity = capacity;
    return doc;
}
- (NSData *)encodedData
{
    NSData *payload = encodeFields(self.fields);
    if (!_framedCapacity || !payload) return payload;
    if (payload.length > _framedCapacity - 4) return nil;
    uint32_t n = (uint32_t)payload.length;
    uint8_t prefix[4] = { (uint8_t)n, (uint8_t)(n >> 8), (uint8_t)(n >> 16), (uint8_t)(n >> 24) };
    NSMutableData *result = [NSMutableData dataWithBytes:prefix length:4];
    [result appendData:payload];
    [result setLength:_framedCapacity];
    return result;
}
@end
