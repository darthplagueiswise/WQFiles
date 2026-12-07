#import "WQBase64Document.h"
#import "WQMessagePack.h"
#import "WQProtobuf.h"
#import "WQEmbeddedPlist.h"
#import "WQPlistEditorSupport.h"

@interface WQB64Record : NSObject <WQEditableField>
@property(nonatomic,copy) NSString *title,*kind,*text,*initial,*original,*separator;
@property(nonatomic,strong) NSData *bytes,*replacement;
@property(nonatomic,strong) id<WQFieldDocument> nested;
@property(nonatomic,copy) NSArray<NSDictionary *> *layers;
@property(nonatomic) BOOL isText,structured;
- (NSString *)encodedLine;
@end
@implementation WQB64Record
- (NSArray *)children { return self.protobufPayload.configurationFields ?: self.nested.fields; }
- (WQProtobuf *)protobufPayload {
    return [self.nested isKindOfClass:WQProtobuf.class] ? (WQProtobuf *)self.nested : nil;
}
- (BOOL)setEditedText:(NSString *)text {
    if(self.nested || text.length > WQPMaxDecodedPayloadBytes*2)return NO;
    if([text isEqual:self.initial]){self.replacement=nil;self.text=self.initial;return YES;}
    NSData *data=nil;
    if(self.isText)data=[text dataUsingEncoding:NSUTF8StringEncoding];
    else {
        if(text.length%2)return NO;
        NSMutableData *hex=[NSMutableData dataWithCapacity:text.length/2];
        for(NSUInteger i=0;i<text.length;i+=2){
            uint8_t v=0;
            for(NSUInteger j=0;j<2;j++){
                unichar c=[text characterAtIndex:i+j];
                unsigned k=c>='0'&&c<='9'?c-'0':c>='a'&&c<='f'?c-'a'+10:c>='A'&&c<='F'?c-'A'+10:16;
                if(k>15)return NO;v=(uint8_t)((v<<4)|k);
            }
            [hex appendBytes:&v length:1];
        }
        data=hex;
    }
    if(!data.length || data.length>WQPMaxDecodedPayloadBytes)return NO;
    self.replacement=data;self.text=text;return YES;
}
- (NSString *)encodedLine {
    NSData *d=self.nested?self.nested.encodedData:self.replacement?:self.bytes;
    if(!d.length || d.length>WQPMaxDecodedPayloadBytes)return nil;
    if([d isEqual:self.bytes])return self.original;
    NSString *encoded = nil;
    for (NSDictionary *layer in self.layers.reverseObjectEnumerator) {
        encoded = WQPEncodeBase64Layer(d, layer);
        d = [encoded dataUsingEncoding:NSUTF8StringEncoding];
        if (d.length > 4 * 1024 * 1024) return nil;
    }
    return encoded;
}
@end

static WQB64Record *decodeRecord(NSString *source)
{
    NSMutableArray *layers = [NSMutableArray array];
    NSData *bytes = nil;
    NSString *text = source;
    while (text && layers.count < 8) {
        BOOL url = NO, unpadded = NO;
        NSData *decoded = WQPDecodeBase64(text, &url, &unpadded);
        if (!decoded) break;
        // A readable first layer is evidence. Deeper speculative decoding of
        // plain words may produce arbitrary bytes, so only accept a binary
        // inner layer when its format is independently recognizable.
        NSString *inner = WQPReadableUTF8(decoded);
        if (layers.count && !inner &&
            !(decoded.length >= 8 && !memcmp(decoded.bytes, "bplist00", 8))) break;
        [layers addObject:@{@"original":text, @"url":@(url), @"unpadded":@(unpadded)}];
        bytes = decoded;
        text = inner;
        if (text && WQPIsJSONPayload(bytes)) break;
    }
    if (!bytes) return nil;
    WQB64Record *r = [WQB64Record new];
    r.original = source; r.bytes = bytes; r.layers = layers;
    if (text && WQPIsJSONPayload(bytes)) {
        r.nested = [WQJSONDocument documentWithData:bytes];
        r.kind = @"Base64 JSON";
        NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        r.structured = r.nested && ([trimmed hasPrefix:@"{"] || [trimmed hasPrefix:@"["]);
    } else if (!text) {
        r.nested = [WQEmbeddedPlist documentWithData:bytes];
        if (r.nested) r.kind = @"Base64 binary plist";
        else {
            WQMessagePack *mp = [WQMessagePack documentWithData:bytes];
            if (mp.singleContainer) { r.nested = mp; r.kind = @"Base64 MessagePack"; }
            else {
                WQProtobuf *pb = [WQProtobuf documentWithData:bytes];
                if (pb.fields.count >= 2 && [pb.encodedData isEqual:bytes]) {
                    r.nested = pb; r.kind = @"Base64 Protobuf (wire candidate)";
                }
            }
        }
        r.structured = r.nested != nil;
    }
    if (!r.nested) {
        r.isText = text != nil;
        r.kind = text ? @"Base64 UTF-8" : @"Base64 binary (hex)";
        if (text) r.text = text;
        else {
            const uint8_t *raw = bytes.bytes;
            NSMutableString *hex = [NSMutableString stringWithCapacity:bytes.length*2];
            for (NSUInteger i=0; i<bytes.length; i++) [hex appendFormat:@"%02x",raw[i]];
            r.text = hex;
        }
    }
    r.initial = r.text;
    return r;
}
@implementation WQBase64Document
+ (instancetype)binaryDocumentWithString:(NSString *)value {
    if (value.length < 4 || value.length > 4*1024*1024) return nil;
    BOOL marked = [value rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"=+/-_"]].location != NSNotFound;
    if (!marked && value.length < 8) return nil;
    NSData *bytes = WQPDecodeBase64(value, NULL, NULL);
    if (!bytes.length || WQPReadableUTF8(bytes)) return nil;
    WQBase64Document *doc = [self documentWithData:[value dataUsingEncoding:NSUTF8StringEncoding]];
    return marked || doc.structuredPayload ? doc : nil;
}
+ (instancetype)documentWithData:(NSData *)data {
    if (!data.length || data.length > 4*1024*1024) return nil;
    NSString *source = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!source.length) return nil;
    NSMutableArray *records = [NSMutableArray array];
    // Wrapped structured content is one record, even when a backup inserts
    // tabs or CRLF at positions that happen to be valid Base64 boundaries.
    WQB64Record *whole = decodeRecord(source);
    if (whole && (whole.structured || [source rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location == NSNotFound)) {
        whole.title = @"Record 1"; whole.separator = @"";
        [records addObject:whole];
    } else {
        NSUInteger p = 0;
        while (p < source.length) {
            NSUInteger start = p;
            while (p < source.length && [source characterAtIndex:p]!='\n' && [source characterAtIndex:p]!='\r') p++;
            WQB64Record *record = decodeRecord([source substringWithRange:NSMakeRange(start,p-start)]);
            if (!record || records.count >= 65536) return nil;
            NSUInteger sep = p;
            if (p < source.length && [source characterAtIndex:p]=='\r') p++;
            if (p < source.length && [source characterAtIndex:p]=='\n') p++;
            record.separator = [source substringWithRange:NSMakeRange(sep,p-sep)];
            record.title = [NSString stringWithFormat:@"Record %lu", (unsigned long)records.count+1];
            [records addObject:record];
        }
    }
    WQBase64Document *doc = [self new];
    doc->_fields = records;
    doc->_multipleRecords = records.count > 1;
    for (WQB64Record *r in records) if (r.structured) { doc->_structuredPayload = YES; break; }
    return doc;
}
- (NSData *)encodedData {
    NSMutableString *out=[NSMutableString string];
    for(WQB64Record *r in self.fields){NSString *s=[r encodedLine];if(!s)return nil;[out appendString:s];[out appendString:r.separator];if(out.length>4*1024*1024)return nil;}
    return [out dataUsingEncoding:NSUTF8StringEncoding];
}
@end
