#import "WQProtobuf.h"
#import "WQProductMap.h"
#import "WQProtobufTypes.h"
#import "WQBase64Document.h"
#import "WQEmbeddedPlist.h"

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
@property (nonatomic, strong) WQBase64Document *base64Document;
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
                if (!f.children && text && ![f.decoded[@"json"] boolValue]) {
                    NSString *source = WQPReadableUTF8(f.payload);
                    WQBase64Document *nested = [WQBase64Document binaryDocumentWithString:source];
                    if (nested.structuredPayload) {
                        f.base64Document = nested;
                        f.children = nested.embeddedFields;
                    }
                }
                if (f.base64Document) f.kind = f.base64Document.payloadKind;
                else if (f.jsonDocument) f.kind = WQPPayloadKind(f.decoded);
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
        if (!payload && f.base64Document) {
            payload = f.base64Document.encodedData;
            if (!payload) return nil;
        } else if (!payload && f.jsonDocument) {
            NSData *json = f.jsonDocument.encodedData;
            NSString *text = json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : nil;
            if (!text) return nil;
            payload = WQPEncodePayload(f.decoded, f.payload, f.decoded[@"text"], text);
            if (!payload) return nil;
        } else if (!payload && f.children) {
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

static NSArray *embeddedConfigurationValue(NSString *source, NSString **kind, BOOL (^apply)(NSString *))
{
    NSString *type = nil;
    id (^reencode)(NSData *) = nil;
    id<WQFieldDocument> document = WQPlistCarrierDocument(source, WQPDecodedPayload(source), &type, &reencode);
    if (!document || ([document isKindOfClass:WQBase64Document.class] &&
                      ![(WQBase64Document *)document structuredPayload])) return nil;
    *kind = type;
    return [WQPlistPayloadField wrap:WQPlistCarrierFields(document) commit:^BOOL {
        NSData *encoded = document.encodedData;
        NSString *value = encoded ? reencode(encoded) : nil;
        return value && apply(value);
    }];
}

// The GranularConfiguration value is a oneof of three messages. The selected
// wrapper remains present even when its inner value is omitted at its default.
@interface WQConfigurationField : NSObject <WQEditableField>
@property (nonatomic, copy) NSString *title, *kind, *text, *initialText, *component;
@property (nonatomic, copy) NSArray *children;
@property (nonatomic, strong) WQProtoField *wrapper;
@property (nonatomic) BOOL duplicateName;
@end

@implementation WQConfigurationField
- (NSString *)searchContext { return self.component; }
- (NSString *)rowContext { return self.duplicateName ? self.component : nil; }

- (BOOL)setEditedText:(NSString *)text
{
    if (!text || text.length > WQProtoBytes) return NO;
    NSMutableData *payload = [NSMutableData data];
    NSString *normalized = text;
    if (self.wrapper.number == 3) {
        NSData *value = [text dataUsingEncoding:NSUTF8StringEncoding];
        if (!value || value.length > WQProtoBytes - 8) return NO;
        if (value.length) {
            appendVarint(payload, 10);
            appendVarint(payload, value.length);
            [payload appendData:value];
        }
    } else {
        uint64_t bits;
        if (!WQParseProtoNumber(text, self.wrapper.number == 1 ? @"bool" : @"int", &bits)) return NO;
        if (self.wrapper.number == 2) {
            int64_t number = (int64_t)bits;
            if (number < INT32_MIN || number > INT32_MAX) return NO;
            normalized = [NSString stringWithFormat:@"%d", (int32_t)number];
        }
        if (bits) {
            appendVarint(payload, 8);
            appendVarint(payload, bits);
        }
    }
    self.wrapper.replacement = [normalized isEqual:self.initialText] ? nil : payload;
    self.text = normalized;
    return YES;
}
@end

static NSString *configurationValue(WQProtoField *field)
{
    NSData *payload = field.payload;
    if (!payload.length) return field.number == 1 ? @"false" : field.number == 2 ? @"0" : @"";
    NSUInteger pos = 0;
    uint64_t key, value;
    if (!readVarint(payload, &pos, &key) || !readVarint(payload, &pos, &value)) return nil;
    if (field.number == 3) {
        if (key != 10 || value != payload.length - pos) return nil;
        return [[NSString alloc] initWithBytes:(const uint8_t *)payload.bytes + pos
                                       length:(NSUInteger)value encoding:NSUTF8StringEncoding];
    }
    if (key != 8 || pos != payload.length) return nil;
    if (field.number == 1) return WQDisplayProtoNumber(value, @"bool");
    if (value > UINT32_MAX && value < (uint64_t)(int64_t)INT32_MIN) return nil;
    return [NSString stringWithFormat:@"%d", (int32_t)(uint32_t)value];
}

static WQConfigurationField *configurationField(NSArray<WQProtoField *> *members)
{
    WQProtoField *wrapper = nil;
    NSString *name = nil, *component = nil;
    for (WQProtoField *field in members) {
        if (field.number <= 3) {
            if (field.wire != 2 || wrapper) return nil;
            wrapper = field;
        } else if (field.number == 5 || field.number == 6) {
            if (field.wire != 2 || (field.number == 5 ? component : name)) return nil;
            NSString *label = WQPReadableUTF8(field.payload);
            if (!label.length) return nil;
            if (field.number == 5) component = label;
            else name = label;
        } else if (field.number == 8 && field.wire != 0) return nil;
    }
    if (!wrapper || !component || !name) return nil;
    NSString *value = configurationValue(wrapper);
    if (!value) return nil;
    WQConfigurationField *field = [WQConfigurationField new];
    field.wrapper = wrapper;
    field.title = name;
    field.component = component;
    field.kind = wrapper.number == 1 ? @"Boolean" : wrapper.number == 2 ? @"Number" : @"String";
    field.text = value;
    field.initialText = value;
    if (wrapper.number == 3) {
        NSString *kind = nil;
        __weak WQConfigurationField *weak = field;
        field.children = embeddedConfigurationValue(value, &kind, ^BOOL(NSString *encoded) {
            return [weak setEditedText:encoded];
        });
        if (kind) field.kind = kind;
    }
    return field;
}

static NSArray<id<WQEditableField>> *configurationFields(NSArray<WQProtoField *> *fields)
{
    NSMutableArray<WQConfigurationField *> *properties = [NSMutableArray array];
    NSCountedSet<NSString *> *names = [NSCountedSet new];
    NSMutableArray<WQProtoField *> *changedRecords = [NSMutableArray array];
    NSMutableArray<NSArray<WQProtoField *> *> *decodedMembers = [NSMutableArray array];
    NSUInteger budget = WQProtoFields;
    BOOL hasTimestamp = NO, hasAssignment = NO;
    for (WQProtoField *field in fields) {
        if (field.number == 2) {
            if (field.wire != 0 || hasTimestamp) return nil;
            hasTimestamp = YES;
        } else if (field.number == 3) {
            if (field.wire != 2 || hasAssignment || !WQPReadableUTF8(field.payload).length) return nil;
            hasAssignment = YES;
        } else if (field.number == 1) {
            if (field.wire != 2 || !field.payload.length) return nil;
            NSArray<WQProtoField *> *members = (field.jsonDocument || field.base64Document) ? nil : field.children;
            if (!members) {
                NSUInteger pos = 0;
                members = parseFields(field.payload, &pos, 0, NULL, 1, &budget, nil);
                if (!members) return nil;
                [changedRecords addObject:field];
                [decodedMembers addObject:members];
            }
            WQConfigurationField *property = configurationField(members);
            if (!property) return nil;
            [properties addObject:property];
            [names addObject:property.title];
        }
    }
    if ((!hasTimestamp && !hasAssignment) || !properties.count) return nil;
    for (NSUInteger i = 0; i < changedRecords.count; i++) {
        WQProtoField *record = changedRecords[i];
        record.children = decodedMembers[i];
        record.jsonDocument = nil;
        record.base64Document = nil;
        record.decoded = nil;
        record.kind = @"Message";
        record.text = nil;
    }
    for (WQConfigurationField *property in properties)
        property.duplicateName = [names countForObject:property.title] > 1;
    return properties;
}

@interface WQProductField : NSObject <WQEditableField>
@property (nonatomic, copy) NSString *title, *kind, *text, *initialText;
@property (nonatomic, copy) NSArray *children;
@property (nonatomic, strong) WQProtoField *record;
@property (nonatomic) WQProductEntry entry;
@end

@implementation WQProductField
- (BOOL)setEditedText:(NSString *)text
{
    if (!self.record || !text || text.length > WQProtoBytes) return NO;
    WQProductEntry e = self.entry;
    NSMutableData *scalar = [NSMutableData data];
    appendVarint(scalar, e.tag);
    if (e.tag == 34) {
        NSData *bytes = [text dataUsingEncoding:NSUTF8StringEncoding];
        if (!bytes || bytes.length > WQProtoBytes) return NO;
        appendVarint(scalar, bytes.length);
        [scalar appendData:bytes];
    } else {
        uint64_t bits;
        if (!WQParseProtoNumber(text, e.tag == 16 ? @"bool" : @"int", &bits)) return NO;
        appendVarint(scalar, bits);
        if (e.tag == 24) text = WQDisplayProtoNumber(bits, @"int");
    }
    NSMutableData *wrapper = [NSMutableData data];
    appendVarint(wrapper, 18);
    appendVarint(wrapper, scalar.length);
    [wrapper appendData:scalar];
    NSMutableData *payload = [self.record.payload mutableCopy];
    [payload replaceBytesInRange:NSMakeRange(e.wrapper, e.end - e.wrapper) withBytes:wrapper.bytes length:wrapper.length];
    if (payload.length > WQProtoBytes) return NO;
    self.record.replacement = [text isEqual:self.initialText] ? nil : payload;
    self.text = text;
    return YES;
}
@end

static WQProductField *productField(const uint8_t *b, NSUInteger n)
{
    WQProductEntry e = {0};
    if (!WQMapEntry(b, n, &e)) return nil;
    NSString *key = [[NSString alloc] initWithBytes:b + e.key length:e.keyLength encoding:NSUTF8StringEncoding];
    if (!key.length || [key rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return nil;
    NSString *value = e.tag == 34 ? [[NSString alloc] initWithBytes:b + e.text length:e.textLength encoding:NSUTF8StringEncoding] :
        WQDisplayProtoNumber(e.number, e.tag == 16 ? @"bool" : @"int");
    if (!value) return nil;
    WQProductField *field = [WQProductField new];
    field.entry = e;
    field.title = key;
    field.kind = e.tag == 34 ? @"String" : e.tag == 16 ? @"Boolean" : @"Number";
    field.text = field.initialText = value;
    if (e.tag == 34) {
        NSString *kind = nil;
        __weak WQProductField *weak = field;
        field.children = embeddedConfigurationValue(value, &kind, ^BOOL(NSString *encoded) {
            return [weak setEditedText:encoded];
        });
        if (kind) field.kind = kind;
    }
    return field;
}

static NSArray *productFields(NSArray<WQProtoField *> *fields)
{
    NSMutableArray *rows = [NSMutableArray array];
    BOOL hasVersion = NO, hasOwner = NO;
    for (WQProtoField *record in fields) {
        if (record.number == 2 && record.wire == 2) hasVersion = YES;
        if (record.number == 4 && record.wire == 2) hasOwner = YES;
        if (record.number != 1) continue; // Envelope metadata remains in the wire view.
        if (record.wire != 2) return nil;
        WQProductField *row = productField(record.payload.bytes, record.payload.length);
        if (!row) return nil;
        row.record = record;
        [rows addObject:row];
    }
    return rows.count && hasVersion && hasOwner ? [rows copy] : nil;
}

// The persistent settings store uses a numeric ID, a scope message, and a
// value message. Keep the ID and scope unchanged, including empty payloads.
@interface WQSettingsField : NSObject <WQEditableField>
@property (nonatomic, copy) NSString *title, *kind;
@property (nonatomic, strong) WQProtoField *value;
@end

@implementation WQSettingsField
- (NSString *)text { return self.value.text; }
- (NSArray *)children { return nil; }
- (BOOL)setEditedText:(NSString *)text { return [self.value setEditedText:text]; }
@end

@interface WQNamedProtoEntry : WQSettingsField
@end
@implementation WQNamedProtoEntry
- (NSArray *)children { return self.value.children; }
@end

static NSArray *namedEntries(NSArray<WQProtoField *> *fields)
{
    // Entries form a repeated #1 message with a string key and a value
    // envelope. Retain the envelope's wire types and the input order.
    NSMutableArray *rows = [NSMutableArray arrayWithCapacity:fields.count];
    for (WQProtoField *record in fields) {
        if (record.number != 1 || record.wire != 2 || record.children.count != 2 ||
            record.jsonDocument || record.base64Document || record.declaredType) return nil;
        WQProtoField *key = record.children[0], *value = record.children[1];
        if (key.number != 1 || key.wire != 2 || value.number != 2 || value.wire != 2) return nil;
        NSString *name = WQPReadableUTF8(key.payload);
        if (!name.length || [name rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound)
            return nil;
        WQNamedProtoEntry *entry = [WQNamedProtoEntry new];
        entry.title = name;
        entry.value = value;
        entry.kind = value.kind;
        [rows addObject:entry];
    }
    return rows.count ? [rows copy] : nil;
}

static NSArray<WQProtoField *> *settingsEntry(NSData *payload, NSUInteger *budget)
{
    NSDictionary *types = @{
        @"1": @{@"type": @"message", @"message_typedef": @{@"1": @{@"type": @"bytes_hex"}}},
        @"2": @{@"type": @"uint"},
        @"3": @{@"type": @"message", @"message_typedef": @{
            @"1": @{@"type": @"bytes_hex"}, @"2": @{@"type": @"bool"}, @"3": @{@"type": @"uint"}
        }}
    };
    NSUInteger pos = 0;
    NSArray<WQProtoField *> *members = parseFields(payload, &pos, 0, NULL, 1, budget, types);
    if (members.count != 3 || ![encodeFields(members) isEqual:payload]) return nil;
    WQProtoField *scope = members[0], *identifier = members[1], *wrapper = members[2];
    if (scope.number != 1 || scope.children.count != 1 || scope.children[0].number != 1 ||
        identifier.number != 2 || wrapper.number != 3 || wrapper.children.count != 1) return nil;
    WQProtoField *value = wrapper.children.firstObject;
    return value.number <= 3 ? members : nil;
}

static NSArray *settingsFields(NSArray<WQProtoField *> *fields)
{
    if (!fields.count) return nil;
    NSMutableArray *rows = [NSMutableArray arrayWithCapacity:fields.count];
    NSMutableArray *entries = [NSMutableArray arrayWithCapacity:fields.count];
    NSUInteger budget = WQProtoFields;
    for (WQProtoField *record in fields) {
        if (record.number != 1 || record.wire != 2) return nil;
        NSArray<WQProtoField *> *members = settingsEntry(record.payload, &budget);
        if (!members) return nil;
        WQProtoField *value = members[2].children.firstObject;
        WQSettingsField *row = [WQSettingsField new];
        row.title = [@"ID " stringByAppendingString:members[1].text];
        row.kind = value.number == 1 ? @"Hex" : value.number == 2 ? @"Boolean" : @"Number";
        row.value = value;
        [rows addObject:row];
        [entries addObject:members];
    }
    [fields enumerateObjectsUsingBlock:^(WQProtoField *record, NSUInteger i, BOOL *__unused stop) {
        record.children = entries[i];
        record.jsonDocument = nil;
        record.base64Document = nil;
        record.decoded = nil;
        record.kind = @"Message";
        record.text = nil;
    }];
    return [rows copy];
}

static WQProductField *rawProductSpan(NSData *data, NSUInteger start, NSUInteger end)
{
    WQProductField *row = [WQProductField new];
    row.title = [NSString stringWithFormat:@"0x%lX · %lu bytes", (unsigned long)start, (unsigned long)(end - start)];
    row.kind = @"Base64";
    row.text = [[data subdataWithRange:NSMakeRange(start, end - start)] base64EncodedStringWithOptions:0];
    return row;
}

@implementation WQProtobuf {
    NSUInteger _framedCapacity;
}
// Only inspect a damaged map with intact entries at its start and a complete
// product-state trailer. Raw spans stay visible, and this preview has no encoder.
+ (instancetype)productMapPreviewWithData:(NSData *)data
{
    NSUInteger n = data.length;
    const uint8_t *b = data.bytes;
    if (n < 8 || n > WQProtoBytes || b[0] != 10) return nil;
    NSMutableArray *rows = [NSMutableArray array];
    NSUInteger p = 0, covered = 0, entries = 0, gap = 0, work = 0;
    BOOL trailer = NO;
    while (p < n && rows.count < WQProtoFields) {
        NSUInteger start = p, cursor = p + 1, length;
        if (b[p] == 18 && WQMapRange(b, n, &cursor, &length)) {
            cursor += length;
            if (cursor < n && b[cursor++] == 34 && WQMapRange(b, n, &cursor, &length) && length == n - cursor) {
                trailer = YES;
                break;
            }
        }
        cursor = p + 1;
        WQProductField *row = nil;
        if (b[p] == 10 && WQMapRange(b, n, &cursor, &length) && length) {
            work += length;
            if (work > 8 * n) return nil;
            NSUInteger end = cursor + length;
            if (end < n && (b[end] == 10 || b[end] == 18))
                row = productField(b + cursor, length);
            if (row) p = end;
        }
        if (!row) {
            if (!entries) return nil;
            p = start + 1;
            continue;
        }
        if (gap < start) [rows addObject:rawProductSpan(data, gap, start)];
        [rows addObject:row];
        covered += p - start;
        gap = p;
        entries++;
    }
    if (!trailer || entries < 3 || covered < n / 2) return nil;
    if (gap < p) [rows addObject:rawProductSpan(data, gap, p)];
    [rows addObject:rawProductSpan(data, p, n)];
    WQProtobuf *doc = [self new];
    doc->_configurationFields = [rows copy];
    doc->_recoveredPreview = YES;
    return doc;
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
    doc->_configurationFields = [configurationFields(fields) copy] ?: productFields(fields) ?: settingsFields(fields) ?: namedEntries(fields);
    doc->_framedCapacity = capacity;
    return doc;
}
- (BOOL)hasWireEvidenceForNamedFile:(BOOL)named
{
    if (!self.fields.count) return NO;
    if (named || self.configurationFields.count || _framedCapacity) return YES;
    WQProtoField *first = self.fields.firstObject;
    if (first.number > 64) return NO;
    return self.fields.count >= 2 || first.children.count ||
        (first.wire == 2 && first.text.length > 0 && ![first.kind isEqual:@"Bytes (Base64)"]);
}
- (BOOL)applyTypeDefinitionsFromJSON:(NSData *)json
{
    if (_recoveredPreview || !json.length || json.length > 1024 * 1024) return NO;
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
    _configurationFields = [configurationFields(typed) copy] ?: productFields(typed) ?: settingsFields(typed);
    return YES;
}
- (NSData *)encodedData
{
    if (_recoveredPreview) return nil;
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
