// Large containers keep byte ranges and child indices. A field object exists
// only while a caller is using it. Saving splices only edited scalar tokens.
#import "WQIndexedJSON.h"
#import "WQJSONIndex.h"

@interface WQFieldList : NSArray
@property (nonatomic) NSUInteger length;
@property (nonatomic, copy) id (^item)(NSUInteger);
@end
@implementation WQFieldList
- (NSUInteger)count { return self.length; }
- (id)copyWithZone:(NSZone *)zone { (void)zone; return self; }
- (id)objectAtIndex:(NSUInteger)i {
    if (i >= self.length) [NSException raise:NSRangeException format:@"Field index %lu", (unsigned long)i];
    return self.item(i);
}
@end

static NSArray *fieldList(NSUInteger count, id (^item)(NSUInteger)) {
    WQFieldList *list = [WQFieldList new];
    list.length = count;
    list.item = item;
    return list;
}

// This proxy carries a nested edit back to its outer JSON token, including
// changes inside a Base64 or MessagePack field owned by another codec.
@interface WQTrackedField : NSObject <WQEditableField>
@property (nonatomic, strong) id<WQEditableField> field;
@property (nonatomic, strong) WQTrackedField *parent;
@property (nonatomic, copy) void (^changed)(void);
@end
@implementation WQTrackedField
- (NSString *)title { return self.field.title; }
- (NSString *)text { return self.field.text; }
- (NSString *)kind { return self.field.kind; }
- (WQProtobuf *)protobufPayload {
    return [self.field respondsToSelector:@selector(protobufPayload)] ? self.field.protobufPayload : nil;
}
- (NSString *)unopenedPreview {
    return [self.field respondsToSelector:@selector(unopenedPreview)] ? [self.field unopenedPreview] : nil;
}
- (NSString *)searchContext {
    return [self.field respondsToSelector:@selector(searchContext)] ? [self.field searchContext] : nil;
}
- (NSString *)rowContext {
    return [self.field respondsToSelector:@selector(rowContext)] ? [self.field rowContext] : nil;
}
- (NSUInteger)hash { return self.field.hash; }
- (BOOL)isEqual:(id)o { return [o isKindOfClass:WQTrackedField.class] && ((WQTrackedField *)o).field == self.field; }
- (BOOL)setEditedText:(NSString *)text {
    if (![self.field setEditedText:text]) return NO;
    self.changed();
    return YES;
}
- (NSArray *)children {
    NSArray *items = self.field.children;
    if (!items) return nil;
    return fieldList(items.count, ^id(NSUInteger i) {
        WQTrackedField *child = [WQTrackedField new];
        child.parent = self;
        child.field = items[i];
        child.changed = self.changed;
        return child;
    });
}
@end

@interface WQIndexContainer : NSObject <WQEditableField>
@property (nonatomic, copy) NSString *title, *kind;
@property (nonatomic, copy) NSArray *children;
@end
@implementation WQIndexContainer
- (NSString *)text { return nil; }
- (BOOL)setEditedText:(NSString *)text { (void)text; return NO; }
@end

@implementation WQIndexedJSON {
    NSData *_source;
    WQJSONIndex _index;
    NSMapTable<NSNumber *, id<WQEditableField>> *_active;
    NSMutableDictionary<NSNumber *, id<WQJSONToken>> *_edited;
}
+ (instancetype)documentWithData:(NSData *)data {
    WQIndexedJSON *doc = [self new];
    doc->_source = [data copy];
    if (!WQBuildIndex(&doc->_index, doc->_source.bytes, doc->_source.length, WQJSONMaxNodes)) return nil;
    doc->_active = [NSMapTable strongToWeakObjectsMapTable];
    doc->_edited = [NSMutableDictionary dictionary];
    return doc;
}
- (void)dealloc { WQFreeIndex(&_index); }
- (NSString *)sourceToken:(jsmntok_t)t {
    const uint8_t *bytes = _source.bytes;
    int start = WQTokenStart(t);
    return [[NSString alloc] initWithBytes:bytes+start length:WQTokenEnd(t)-start encoding:NSUTF8StringEncoding];
}
- (NSArray *)childrenOf:(int)parent {
    return fieldList(_index.tokens[parent].size, ^id(NSUInteger i) {
        int idx = self->_index.children[self->_index.childBase[parent]+i];
        return [self fieldAt:idx ordinal:i];
    });
}
- (id<WQEditableField>)fieldAt:(int)idx ordinal:(NSUInteger)i {
    @synchronized (self) {
        NSNumber *key = @(idx);
        id<WQEditableField> field = [_active objectForKey:key];
        if (field) return field;
        jsmntok_t t = _index.tokens[idx];
        NSString *name = @"JSON";
        if (idx) {
            jsmntok_t parent = _index.tokens[t.parent];
            name = parent.type == JSMN_STRING ? WQJSONStringFromToken([self sourceToken:parent])
                  : [NSString stringWithFormat:@"[%lu]", (unsigned long)i];
        }
        if (t.type == JSMN_ARRAY || t.type == JSMN_OBJECT) {
            WQIndexContainer *container = [WQIndexContainer new];
            container.title = name;
            container.kind = t.type == JSMN_OBJECT ? @"Object" : @"Array";
            container.children = [self childrenOf:idx];
            field = container;
        } else {
            id<WQJSONToken> scalar = _edited[key] ?: WQJSONScalarFromToken([self sourceToken:t], name);
            WQTrackedField *proxy = [WQTrackedField new];
            proxy.field = scalar;
            proxy.changed = ^{ self->_edited[key] = scalar; };
            field = proxy;
        }
        [_active setObject:field forKey:key];
        return field;
    }
}
- (NSArray *)fields {
    jsmntype_t type = _index.tokens[0].type;
    return (type==JSMN_OBJECT || type==JSMN_ARRAY) ? [self childrenOf:0] : @[[self fieldAt:0 ordinal:0]];
}
- (BOOL)containsWrappedValues {
    for (int i=0; i<_index.count; i++) {
        @autoreleasepool {
            jsmntok_t t = _index.tokens[i];
            if (t.type == JSMN_STRING && t.size == 0 &&
                ![[self fieldAt:i ordinal:0].kind isEqual:@"String"]) return YES;
        }
    }
    return NO;
}
- (NSData *)encodedData {
    if (!_edited.count) return _source;
    NSMutableData *out = [NSMutableData data];
    NSUInteger previous = 0;
    const uint8_t *bytes = _source.bytes;
    for (NSNumber *key in [_edited.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        @autoreleasepool {
            jsmntok_t t = _index.tokens[key.intValue];
            NSUInteger start = WQTokenStart(t);
            NSData *replacement = [[_edited[key] token] dataUsingEncoding:NSUTF8StringEncoding];
            if (!replacement || out.length + start-previous + replacement.length > WQJSONMaxBytes) return nil;
            [out appendBytes:bytes+previous length:start-previous];
            [out appendData:replacement];
            previous = WQTokenEnd(t);
        }
    }
    if (out.length + _source.length-previous > WQJSONMaxBytes) return nil;
    [out appendBytes:bytes+previous length:_source.length-previous];
    return out;
}
@end
