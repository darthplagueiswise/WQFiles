#import "WQProtobuf.h"
#import "WQProtobufTypes.h"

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

static BOOL readNumber(NSData *data, NSUInteger *pos, NSUInteger wire, uint64_t *out)
{
    if (wire == 0) return readVarint(data, pos, out);
    NSUInteger width = wire == 5 ? 4 : 8;
    if (width > data.length - *pos) return NO;
    const uint8_t *bytes = data.bytes;
    uint64_t number = 0;
    for (NSUInteger i = 0; i < width; i++) number |= (uint64_t)bytes[(*pos)++] << (8 * i);
    *out = number;
    return YES;
}

static void appendNumber(NSMutableData *data, NSUInteger wire, uint64_t number)
{
    if (wire == 0) { appendVarint(data, number); return; }
    NSUInteger width = wire == 5 ? 4 : 8;
    uint8_t bytes[8];
    for (NSUInteger i = 0; i < width; i++) bytes[i] = (uint8_t)(number >> (8 * i));
    [data appendBytes:bytes length:width];
}

static NSString *displayPacked(NSData *data, NSString *type, NSUInteger *budget)
{
    NSUInteger wire = (NSUInteger)WQWireForType(type), pos = 0;
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    while (pos < data.length) {
        uint64_t bits;
        if (!*budget || !readNumber(data, &pos, wire, &bits)) return nil;
        --*budget;
        NSString *value = WQDisplayProtoNumber(bits, type);
        if (!value) return nil;
        [parts addObject:value];
    }
    return [parts componentsJoinedByString:@", "];
}

static NSData *encodePacked(NSString *text, NSString *type)
{
    NSMutableData *data = [NSMutableData data];
    if (!text.length) return data;
    NSUInteger wire = (NSUInteger)WQWireForType(type);
    NSArray<NSString *> *parts = [text componentsSeparatedByString:@","];
    if (parts.count > WQProtoFields) return nil;
    for (NSString *part in parts) {
        uint64_t bits;
        if (!WQParseProtoNumber(part, type, &bits)) return nil;
        appendNumber(data, wire, bits);
    }
    return data;
}

@interface WQProtoField ()
@property (nonatomic) uint32_t number;
@property (nonatomic) NSUInteger wire;
@property (nonatomic, copy) NSString *kind, *text, *initialText, *declaredName, *declaredType;
@property (nonatomic, copy) NSArray<WQProtoField *> *children;
@property (nonatomic, strong) NSData *tag, *original, *payload, *lengthPrefix, *endTag, *replacement;
@property (nonatomic, strong) NSDictionary *decoded;
@property (nonatomic, strong) WQJSONDocument *jsonDocument;
@end

@implementation WQProtoField
- (NSString *)title {
    return self.declaredName.length ? [NSString stringWithFormat:@"%@ (#%u)", self.declaredName, self.number] :
                                     [NSString stringWithFormat:@"#%u", self.number];
}
- (BOOL)setEditedText:(NSString *)text
{
    if (self.children || !text || text.length > WQProtoBytes * 2) return NO;
    if ([text isEqualToString:self.initialText]) {
        self.replacement = nil;
        self.text = self.initialText;
        return YES;
    }
    NSData *bytes = nil;
    if (self.declaredType && self.wire != 2) {
        uint64_t bits;
        if (!WQParseProtoNumber(text, self.declaredType, &bits)) return NO;
        NSMutableData *encoded = [NSMutableData data];
        appendNumber(encoded, self.wire, bits);
        bytes = encoded;
    } else if ([self.declaredType hasPrefix:@"packed_"]) {
        bytes = encodePacked(text, [self.declaredType substringFromIndex:7]);
    } else if ([self.declaredType isEqual:@"bytes_hex"]) {
        bytes = WQParseProtoHex(text);
    } else if (self.wire != 2) {
        uint64_t n = 0, limit = self.wire == 5 ? UINT32_MAX : UINT64_MAX;
        if (!text.length || text.length > 20) return NO;
        for (NSUInteger i = 0; i < text.length; i++) {
            unichar digit = [text characterAtIndex:i];
            if (digit < '0' || digit > '9' || n > (limit - (digit - '0')) / 10) return NO;
            n = n * 10 + digit - '0';
        }
        NSMutableData *encoded = [NSMutableData data];
        appendNumber(encoded, self.wire, n);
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
                            NSUInteger depth, NSUInteger *budget, NSDictionary *definitions)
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
        NSDictionary *definition = definitions ? definitions[[NSString stringWithFormat:@"%u", number]] : nil;
        f.declaredType = definition[@"type"];
        f.declaredName = definition[@"name"];
        if (definition && WQWireForType(f.declaredType) != (NSInteger)wire) return nil;
        if (wire == 0 || wire == 1 || wire == 5) {
            uint64_t bits;
            if (!readNumber(data, pos, wire, &bits)) return nil;
            f.kind = f.declaredType ?: (wire == 0 ? @"Varint" : wire == 1 ? @"Fixed64" : @"Fixed32");
            f.text = WQDisplayProtoNumber(bits, f.declaredType);
            if (!f.text) return nil;
        } else if (wire == 2) {
            uint64_t length;
            if (!readVarint(data, pos, &length) || length > data.length - *pos) return nil;
            f.lengthPrefix = [data subdataWithRange:NSMakeRange(afterTag, *pos - afterTag)];
            f.payload = [data subdataWithRange:NSMakeRange(*pos, (NSUInteger)length)];
            *pos += (NSUInteger)length;
            if (definition) {
                f.kind = f.declaredType;
                if ([f.declaredType isEqual:@"message"]) {
                    NSUInteger childPos = 0;
                    f.children = parseFields(f.payload, &childPos, 0, NULL, depth + 1, budget, definition[@"message_typedef"]);
                    if (!f.children) return nil;
                } else {
                    if ([f.declaredType isEqual:@"string"]) f.text = [[NSString alloc] initWithData:f.payload encoding:NSUTF8StringEncoding];
                    else if ([f.declaredType isEqual:@"bytes_hex"]) f.text = WQDisplayProtoHex(f.payload);
                    else if ([f.declaredType hasPrefix:@"packed_"]) f.text = displayPacked(f.payload, [f.declaredType substringFromIndex:7], budget);
                    else {
                        f.kind = @"Bytes (Base64)";
                        f.text = [f.payload base64EncodedStringWithOptions:0];
                    }
                    if (!f.text) return nil;
                }
            } else {
                f.decoded = WQPDecodedPayload(f.payload);
                NSString *text = f.decoded[@"text"];
                if (length && (!text || [text characterAtIndex:0] < 32) && depth < WQProtoDepth) {
                    NSUInteger childPos = 0;
                    NSUInteger trialBudget = *budget;
                    f.children = parseFields(f.payload, &childPos, 0, NULL, depth + 1, &trialBudget, nil);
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
            }
        } else if (wire == 3) {
            NSData *closing = nil;
            f.children = parseFields(data, pos, number, &closing, depth + 1, budget, nil);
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

static BOOL validDefinitions(id object, NSUInteger depth, NSUInteger *budget)
{
    if (![object isKindOfClass:NSDictionary.class] || depth > WQProtoDepth) return NO;
    NSDictionary *types = object;
    for (NSString *key in types) {
        if (!*budget || !key.length || key.length > 9 || [key hasPrefix:@"0"]) return NO;
        --*budget;
        if ([key rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789"] invertedSet]].location != NSNotFound ||
            key.longLongValue > 0x1fffffff) return NO;
        id raw = types[key];
        if (![raw isKindOfClass:NSDictionary.class]) return NO;
        NSDictionary *field = raw;
        NSString *type = field[@"type"];
        if (![type isKindOfClass:NSString.class] || WQWireForType(type) < 0) return NO;
        if (field[@"name"] && ![field[@"name"] isKindOfClass:NSString.class]) return NO;
        if (field[@"message_type_name"]) return NO;
        id alternate = field[@"alt_typedefs"];
        if (alternate && (![alternate isKindOfClass:NSDictionary.class] || [alternate count])) return NO;
        if ([type isEqual:@"message"] && !validDefinitions(field[@"message_typedef"], depth + 1, budget)) return NO;
    }
    return YES;
}

@implementation WQProtobuf {
    NSUInteger _framedCapacity;
}
+ (instancetype)documentWithData:(NSData *)data
{
    if (!data || data.length > WQProtoBytes) return nil;
    NSUInteger pos = 0, budget = WQProtoFields;
    NSArray *fields = parseFields(data, &pos, 0, NULL, 0, &budget, nil);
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
                fields = parseFields(payload, &pos, 0, NULL, 0, &budget, nil);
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
- (BOOL)applyTypeDefinitionsFromJSON:(NSData *)json
{
    if (!json.length || json.length > 1024 * 1024) return NO;
    id parsed = [NSJSONSerialization JSONObjectWithData:json options:0 error:NULL];
    if (![parsed isKindOfClass:NSDictionary.class]) return NO;
    NSDictionary *definitions = parsed[@"typedef"] ?: parsed;
    NSUInteger budget = WQProtoFields;
    if (!validDefinitions(definitions, 0, &budget)) return NO;
    NSData *payload = encodeFields(self.fields);
    if (!payload) return NO;
    NSUInteger pos = 0;
    budget = WQProtoFields;
    NSArray *typed = parseFields(payload, &pos, 0, NULL, 0, &budget, definitions);
    if (!typed || ![encodeFields(typed) isEqualToData:payload]) return NO;
    _fields = typed;
    return YES;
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
