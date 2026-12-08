#import "WQEmbeddedPlist.h"
#import "WQPlistEditorSupport.h"
#import "WQBase64Document.h"
#import "WQProtobuf.h"
#import "WQJSONText.h"

id<WQFieldDocument> WQPlistCarrierDocument(id value, NSDictionary *payload, NSString **kind,
                                           id (^*reencode)(NSData *))
{
    BOOL isData = [value isKindOfClass:NSData.class];
    NSString *source = payload[@"text"];
    if ([payload[@"json"] boolValue]) {
        NSData *json = [source dataUsingEncoding:NSUTF8StringEncoding];
        if (!WQJSONPrefixMayBeContainer(json)) return nil;
        WQJSONDocument *doc = [WQJSONDocument documentWithData:json];
        if (doc) {
            *kind = WQPPayloadKind(payload);
            *reencode = ^id(NSData *bytes) {
                NSString *text = [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding];
                return text ? WQPEncodePayload(payload, value, source, text) : nil;
            };
        }
        return doc;
    }

    NSString *carrier = isData ? WQPReadableUTF8(value) : value;
    WQBase64Document *base64 = [WQBase64Document binaryDocumentWithString:carrier];
    if (base64.structuredPayload || (base64 && !payload)) {
        *kind = base64.payloadKind;
        *reencode = ^id(NSData *bytes) {
            return isData ? bytes : [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding];
        };
        return base64;
    }
    if (!isData || (carrier.length && [carrier characterAtIndex:0] >= 32)) return nil;
    id<WQFieldDocument> binary = WQDecodeBinaryPayload(value, kind);
    if (binary) *reencode = ^id(NSData *bytes) { return bytes; };
    return binary;
}

NSArray *WQPlistCarrierFields(id<WQFieldDocument> document)
{
    if ([document isKindOfClass:WQBase64Document.class]) return [(WQBase64Document *)document embeddedFields];
    if ([document isKindOfClass:WQProtobuf.class]) return [(WQProtobuf *)document configurationFields] ?: document.fields;
    return document.fields;
}

@implementation WQPlistPayloadField {
    NSArray *_children;
    BOOL _resolved;
}
- (NSString *)title { return self.field.title; }
- (NSString *)kind { return self.field.kind; }
- (NSString *)text { return self.field.text; }
- (NSString *)searchContext
{
    return [self.field respondsToSelector:@selector(searchContext)] ? [self.field searchContext] : nil;
}
+ (NSArray *)wrap:(NSArray *)fields commit:(BOOL (^)(void))commit
{
    if (!fields) return nil;
    NSMutableArray *rows = [NSMutableArray arrayWithCapacity:fields.count];
    for (id<WQEditableField> field in fields) {
        WQPlistPayloadField *row = [self new];
        row.field = field;
        row.commit = commit;
        [rows addObject:row];
    }
    return rows;
}
- (NSArray *)children
{
    if (!_resolved) {
        _children = [WQPlistPayloadField wrap:self.field.children commit:self.commit];
        _resolved = YES;
    }
    return _children;
}
- (BOOL)setEditedText:(NSString *)text
{
    if (!self.commit) return NO;
    NSString *previous = self.field.text;
    if (![self.field setEditedText:text]) return NO;
    if (self.commit()) return YES;
    [self.field setEditedText:previous];
    return NO;
}
@end

@interface WQPlistField : NSObject <WQEditableField>
@property (nonatomic, strong) id initial, value;
@property (nonatomic, copy) NSString *title, *kind;
@property (nonatomic, copy) NSArray *children;
@property (nonatomic, copy) void (^apply)(id, BOOL);
@end
@implementation WQPlistField
- (NSString *)text {
    if (self.children) return nil;
    if ([self.kind isEqual:@"Boolean"]) return [self.value boolValue] ? @"true" : @"false";
    if ([self.kind isEqual:@"UID"]) return [WQPlistArchiveUIDIndex(self.value) stringValue] ?: @"Reference";
    if ([self.kind isEqual:@"Data"]) return [self.value base64EncodedStringWithOptions:0];
    if ([self.kind isEqual:@"Date"]) return WQPDateText(self.value);
    return [self.value description];
}
- (BOOL)setEditedText:(NSString *)text {
    if (self.children || [self.kind isEqual:@"UID"] || text.length > WQPMaxDecodedPayloadBytes) return NO;
    id value = nil;
    if ([self.kind isEqual:@"String"]) value = text;
    else if ([self.kind isEqual:@"Boolean"]) {
        if ([text isEqual:@"true"]) value = @YES;
        if ([text isEqual:@"false"]) value = @NO;
    } else if ([self.kind isEqual:@"Integer"]) value = WQPParseInteger(text);
    else if ([self.kind isEqual:@"Real"]) value = WQPParseReal(text);
    else if ([self.kind isEqual:@"Date"]) value = WQPParseDate(text);
    else if ([self.kind isEqual:@"Data"]) value = [[NSData alloc] initWithBase64EncodedString:text options:0];
    if (!value) return NO;
    BOOL dirty = ![value isEqual:self.initial];
    self.value = dirty ? value : self.initial;
    self.apply(self.value, dirty);
    return YES;
}
@end

@implementation WQEmbeddedPlist {
    NSData *_original;
    id _root;
    NSPropertyListFormat _format;
    NSMutableSet *_changed;
}
- (WQPlistField *)fieldFor:(id)value name:(NSString *)name parent:(id)parent key:(id)key
                      depth:(NSUInteger)depth budget:(NSUInteger *)budget {
    if (depth > 64 || !*budget) return nil;
    --*budget;
    WQPlistField *field = [WQPlistField new];
    field.title = name;
    BOOL dict = [value isKindOfClass:NSDictionary.class];
    if (dict || [value isKindOfClass:NSArray.class]) {
        field.kind = dict ? @"Dictionary" : @"Array";
        if ([value count] > *budget) return nil;
        NSArray *keys = dict ? [[value allKeys] sortedArrayUsingSelector:@selector(compare:)] : nil;
        NSMutableArray *items = [NSMutableArray array];
        for (NSUInteger i=0; i<[value count]; i++) {
            id slot = dict ? keys[i] : @(i);
            NSString *title = dict ? slot : [NSString stringWithFormat:@"[%lu]", (unsigned long)i];
            id child = dict ? [value objectForKey:slot] : [value objectAtIndex:i];
            WQPlistField *node = [self fieldFor:child name:title parent:value key:slot depth:depth+1 budget:budget];
            if (!node) return nil;
            [items addObject:node];
        }
        field.children = items;
        return field;
    }
    if (WQPlistIsKeyedArchiveUID(value)) field.kind = @"UID";
    else if ([value isKindOfClass:NSString.class]) field.kind = @"String";
    else if ([value isKindOfClass:NSData.class]) field.kind = @"Data";
    else if ([value isKindOfClass:NSDate.class]) field.kind = @"Date";
    else if ([value isKindOfClass:NSNumber.class]) {
        if (CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) field.kind = @"Boolean";
        else field.kind = CFNumberIsFloatType((__bridge CFNumberRef)value) ? @"Real" : @"Integer";
    } else return nil;
    field.initial = field.value = value;
    __weak WQEmbeddedPlist *weak = self;
    __weak WQPlistField *weakField = field;
    field.apply = ^(id edited, BOOL dirty) {
        WQEmbeddedPlist *doc = weak;
        if (!doc) return;
        if (!parent) doc->_root = edited;
        else if ([parent isKindOfClass:NSDictionary.class]) [parent setObject:edited forKey:key];
        else [parent replaceObjectAtIndex:[key unsignedIntegerValue] withObject:edited];
        if (dirty) [doc->_changed addObject:weakField];
        else [doc->_changed removeObject:weakField];
    };
    if ([field.kind isEqual:@"String"] || [field.kind isEqual:@"Data"]) {
        NSString *kind = nil;
        id (^reencode)(NSData *) = nil;
        id<WQFieldDocument> nested = WQPlistCarrierDocument(value, WQPDecodedPayload(value), &kind, &reencode);
        if (nested) {
            field.kind = kind;
            field.children = [WQPlistPayloadField wrap:WQPlistCarrierFields(nested) commit:^BOOL {
                WQPlistField *owner = weakField;
                NSData *encoded = nested.encodedData;
                id updated = encoded ? reencode(encoded) : nil;
                if (!owner || !updated) return NO;
                BOOL dirty = ![updated isEqual:owner.initial];
                owner.value = dirty ? updated : owner.initial;
                owner.apply(owner.value, dirty);
                return YES;
            }];
        }
    }
    return field;
}
+ (instancetype)documentWithData:(NSData *)data {
    if (data.length < 8 || data.length > WQPMaxDecodedPayloadBytes || memcmp(data.bytes, "bplist00", 8)) return nil;
    WQEmbeddedPlist *doc = [self new];
    doc->_root = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListMutableContainers
        format:&doc->_format error:NULL];
    if (!doc->_root || doc->_format != NSPropertyListBinaryFormat_v1_0) return nil;
    NSUInteger budget = 65536;
    WQPlistField *root = [doc fieldFor:doc->_root name:@"Plist" parent:nil key:nil depth:0 budget:&budget];
    if (!root) return nil;
    doc->_fields = root.children ?: @[root];
    doc->_original = data;
    doc->_changed = [NSMutableSet set];
    return doc;
}
- (NSData *)encodedData {
    if (!_changed.count) return _original;
    NSData *bytes = [NSPropertyListSerialization dataWithPropertyList:_root format:_format options:0 error:NULL];
    if (!bytes || bytes.length > WQPMaxDecodedPayloadBytes) return nil;
    return [NSPropertyListSerialization propertyListWithData:bytes options:0 format:NULL error:NULL] ? bytes : nil;
}
@end
