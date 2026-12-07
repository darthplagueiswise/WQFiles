// Content routing for ordinary files. The caller supplies already permitted
// bounded reads. Size limits come from each editor, independent of text preview.
#import "WQBase64Document.h"
#import "WQMessagePack.h"
#import "WQProtobuf.h"
#import "WQJSONText.h"
#import "WQBinaryInspector.h"

typedef NS_ENUM(NSInteger, WQOpenMode) { WQOpenAuto, WQOpenPlist, WQOpenText, WQOpenHex, WQOpenSQLite, WQOpenMedia, WQOpenJSON, WQOpenProtobuf, WQOpenMessagePack, WQOpenBase64, WQOpenInspect, WQOpenJSONText };

static inline WQOpenMode WQProbeStructured(NSData *head, unsigned long long size, NSString *ext,
        WQOpenMode fallback, BOOL media, NSData *(^readFile)(NSUInteger), id<WQFieldDocument> *result)
{
    const uint8_t *b = head.bytes;
    NSUInteger n = head.length;
    if (!n) return fallback;
    BOOL mpName = [@[@"msgpack", @"mpack"] containsObject:ext];
    BOOL pbName = [@[@"pb", @"protobuf", @"pbf"] containsObject:ext];
    BOOL b64Name = [@[@"b64", @"base64", @"properties"] containsObject:ext];
    BOOL jsonName = [ext isEqual:@"json"];
    BOOL json = jsonName || WQJSONPrefixMayBeContainer(head);
    BOOL mp = mpName || (b[0]>=0x80 && b[0]<=0x9f) || (b[0]>=0xdc && b[0]<=0xdf);
    BOOL possible64 = fallback == WQOpenText;
    BOOL control = NO;
    for (NSUInteger j=0; j<n; j++) {
        uint8_t c=b[j];
        if (c==' ' || c=='\t' || c=='\n' || c=='\r') continue;
        if (c<32 || c==127) control=YES;
        if (!((c>='a' && c<='z') || (c>='A' && c<='Z') || (c>='0' && c<='9') ||
              c=='+' || c=='/' || c=='_' || c=='-' || c=='=')) possible64=NO;
    }
    BOOL pb = pbName || control || fallback == WQOpenHex;
    BOOL cache = WQWebKitCachePrefix(head);
    NSUInteger limit = cache ? WQInspectorMaxBytes : json ? WQJSONMaxBytes : mp ? 16*1024*1024 : pb || possible64 ? 4*1024*1024 : 0;
    if (limit && size && size<=limit) {
        NSData *data = readFile((NSUInteger)size+1);
        if (data.length == size) {
            if (cache && (*result = [WQBinaryInspector documentWithData:data])) return WQOpenInspect;
            if (json) {
                *result = [WQJSONDocument documentWithData:data];
                if (*result) return WQOpenJSON;
                if (jsonName || WQJSONValidateText(data, NULL)) return WQOpenJSONText;
            }
            WQMessagePack *sequence = nil;
            if (mp && size <= 16*1024*1024) {
                WQMessagePack *doc = [WQMessagePack documentWithData:data];
                if (doc.singleContainer) { *result=doc; return WQOpenMessagePack; }
                if (mpName) sequence=doc;
            }
            if (possible64 && size<=4*1024*1024) {
                WQBase64Document *doc = [WQBase64Document documentWithData:data];
                if (doc && (doc.structuredPayload || b64Name)) { *result=doc; return WQOpenBase64; }
            }
            if (pb && size<=4*1024*1024 && (*result=[WQProtobuf documentWithData:data])) return WQOpenProtobuf;
            if (pb && (*result = [WQProtobuf productMapPreviewWithData:data])) return WQOpenProtobuf;
            if (sequence) { *result=sequence; return WQOpenMessagePack; }
        }
    }
    if (jsonName) return WQOpenJSONText;
    return media ? WQOpenMedia : fallback;
}
