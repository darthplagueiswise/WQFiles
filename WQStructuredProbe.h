// The caller supplies a prefix and a bounded read of the same file version.
#import "WQBase64Document.h"
#import "WQMessagePack.h"
#import "WQProtobuf.h"
#import "WQJSONText.h"
#import "WQBinaryInspector.h"
#import "WQPlistEditorSupport.h"
#import "WQTextSupport.h"

typedef NS_ENUM(NSInteger, WQOpenMode) { WQOpenAuto, WQOpenPlist, WQOpenText, WQOpenHex, WQOpenSQLite, WQOpenMedia, WQOpenJSON, WQOpenProtobuf, WQOpenMessagePack, WQOpenBase64, WQOpenInspect, WQOpenJSONText, WQOpenPlistSource, WQOpenImage, WQOpenBinaryReadOnly };

static inline BOOL WQProbeMagic(NSData *data, NSUInteger offset, const char *magic, NSUInteger length)
{
    return offset <= data.length && length <= data.length - offset &&
        memcmp((const uint8_t *)data.bytes + offset, magic, length) == 0;
}

static inline BOOL WQProbeSQLiteHeader(NSData *head)
{
    return WQProbeMagic(head, 0, "SQLite format 3\0", 16);
}

static inline BOOL WQProbeValidSQLite(NSData *head, unsigned long long size)
{
    if (head.length < 100) return NO;
    const uint8_t *b = head.bytes;
    NSUInteger page = (NSUInteger)b[16] << 8 | b[17];
    if (page == 1) page = 65536;
    return page >= 512 && page <= 65536 && !(page & (page - 1)) && size >= page &&
        (b[18] == 1 || b[18] == 2) && (b[19] == 1 || b[19] == 2) &&
        b[21] == 64 && b[22] == 32 && b[23] == 32;
}

static inline BOOL WQProbePlist(NSData *head, NSString *text, NSString *ext)
{
    if (WQProbeMagic(head, 0, "bplist00", 8)) return YES;
    BOOL utf16 = WQProbeMagic(head, 0, "\xff\xfe", 2) || WQProbeMagic(head, 0, "\xfe\xff", 2);
    NSString *xml = utf16 ? [[NSString alloc] initWithData:head encoding:NSUTF16StringEncoding] : text;
    NSString *trimmed = [xml stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return [trimmed hasPrefix:@"<plist"] || [trimmed hasPrefix:@"<!DOCTYPE plist"] ||
        ([trimmed hasPrefix:@"<?xml"] && ([trimmed containsString:@"<plist"] || [trimmed containsString:@"<!DOCTYPE plist"])) ||
        ([ext isEqual:@"plist"] && [trimmed hasPrefix:@"{"]);
}

static inline WQOpenMode WQProbeStructured(NSData *head, unsigned long long size, NSString *ext,
        BOOL levelDB, NSData *(^readFile)(NSUInteger), id<WQFieldDocument> *result)
{
    *result = nil;
    if (!head.length) return WQOpenText;
    if (WQProbeSQLiteHeader(head)) return WQProbeValidSQLite(head, size) ? WQOpenSQLite : WQOpenBinaryReadOnly;
    if (WQProbeMagic(head, 0, "\x37\x7f\x06\x82", 4) || WQProbeMagic(head, 0, "\x37\x7f\x06\x83", 4) ||
        WQProbeMagic(head, 0, "\xd9\xd5\x05\xf9\x20\xa1\x63\xd7", 8))
        return WQOpenBinaryReadOnly;

    const uint8_t *bytes = head.bytes;
    BOOL bmff = WQProbeMagic(head, 4, "ftyp", 4);
    BOOL bmffImage = bmff && (WQProbeMagic(head, 8, "avif", 4) || WQProbeMagic(head, 8, "avis", 4) ||
        WQProbeMagic(head, 8, "heic", 4) || WQProbeMagic(head, 8, "heix", 4) || WQProbeMagic(head, 8, "mif1", 4));
    if (bmffImage || WQProbeMagic(head, 0, "\x89PNG\r\n\x1a\n", 8) || WQProbeMagic(head, 0, "\xff\xd8\xff", 3) ||
        WQProbeMagic(head, 0, "GIF87a", 6) || WQProbeMagic(head, 0, "GIF89a", 6) ||
        WQProbeMagic(head, 0, "II\x2a\x00", 4) || WQProbeMagic(head, 0, "MM\x00\x2a", 4) ||
        WQProbeMagic(head, 0, "\x00\x00\x01\x00", 4) ||
        (WQProbeMagic(head, 0, "RIFF", 4) && WQProbeMagic(head, 8, "WEBP", 4))) return WQOpenImage;
    BOOL id3 = head.length >= 10 && WQProbeMagic(head, 0, "ID3", 3) && bytes[3] >= 2 && bytes[3] <= 4 &&
        !((bytes[6] | bytes[7] | bytes[8] | bytes[9]) & 0x80);
    if ((bmff && head.length >= 12) || (head.length >= 27 && WQProbeMagic(head, 0, "OggS\0", 5)) ||
        (head.length >= 8 && WQProbeMagic(head, 0, "fLaC", 4)) || id3 ||
        WQProbeMagic(head, 0, "caff", 4) || WQProbeMagic(head, 0, "MThd", 4) ||
        (WQProbeMagic(head, 0, "RIFF", 4) && (WQProbeMagic(head, 8, "WAVE", 4) || WQProbeMagic(head, 8, "AVI ", 4))) ||
        (WQProbeMagic(head, 0, "FORM", 4) && (WQProbeMagic(head, 8, "AIFF", 4) || WQProbeMagic(head, 8, "AIFC", 4))))
        return WQOpenMedia;

    // Only strip an incomplete trailing UTF-8 character from a partial sample.
    NSUInteger textLength = head.length < size ? WQUTF8CompletePrefixLength(head) : head.length;
    NSString *text = [[NSString alloc] initWithBytes:bytes length:textLength encoding:NSUTF8StringEncoding];
    BOOL readable = text != nil;
    for (NSUInteger i = 0; readable && i < textLength; i++) {
        uint8_t c = bytes[i];
        readable = (c >= 0x20 && c != 0x7f) || c == '\t' || c == '\r' || c == '\n' || c == '\f';
    }
    WQOpenMode fallback = readable ? WQOpenText : WQOpenHex;

    BOOL plist = WQProbePlist(head, text, ext);
    BOOL jsonContainer = WQJSONPrefixMayBeContainer(head);
    BOOL jsonName = [ext isEqual:@"json"];
    BOOL json = readable && (jsonContainer || jsonName);
    BOOL mpName = [@[@"msgpack", @"mpack"] containsObject:ext];
    BOOL pbName = [@[@"pb", @"protobuf", @"pbf"] containsObject:ext];
    BOOL b64Name = [@[@"base64", @"b64"] containsObject:ext];
    BOOL mp = mpName || (bytes[0] >= 0x80 && bytes[0] <= 0x9f) || (bytes[0] >= 0xdc && bytes[0] <= 0xdf);
    BOOL inspectorSignature = levelDB || WQBinaryInspectorHeader(head);
    BOOL binaryPlist = WQProbeMagic(head, 0, "bplist00", 8);
    BOOL inspector = inspectorSignature || WQWebKitCachePrefix(head);
    // Short signatures like "cook" can also begin ordinary prose.
    BOOL protectedBinary = binaryPlist || (inspectorSignature && !readable);
    BOOL base64 = readable;
    for (NSUInteger i = 0; base64 && i < head.length; i++) {
        uint8_t c = bytes[i];
        base64 = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
            c == '+' || c == '/' || c == '_' || c == '-' || c == '=' || c == ' ' || c == '\t' || c == '\n' || c == '\r';
    }
    if (!readable && !inspector && !plist &&
        (WQProbeMagic(head, 0, "PK\x03\x04", 4) || WQProbeMagic(head, 0, "\x1f\x8b", 2) ||
         WQProbeMagic(head, 0, "\x7f" "ELF", 4) || WQProbeMagic(head, 0, "\xcf\xfa\xed\xfe", 4)))
        return WQOpenHex;

    NSUInteger limit = plist || json || inspector ? WQJSONMaxBytes :
        mp ? 16 * 1024 * 1024 : (pbName || !readable || base64) ? 4 * 1024 * 1024 : 0;
    if (!limit || !size || size > limit)
        return protectedBinary ? WQOpenBinaryReadOnly : fallback;
    NSData *data = readFile((NSUInteger)size + 1);
    if (data.length != size) return protectedBinary ? WQOpenBinaryReadOnly : fallback;

    if (inspector && (*result = [WQBinaryInspector documentWithData:data])) return WQOpenInspect;
    if (protectedBinary && !binaryPlist) return WQOpenBinaryReadOnly;
    if (json) {
        *result = [WQJSONDocument documentWithData:data];
        if (*result) return WQOpenJSON;
        if (WQJSONValidateText(data, NULL)) return WQOpenJSONText;
    }
    if (plist) {
        if ([NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:NULL]) return WQOpenPlist;
        if (binaryPlist) return WQOpenBinaryReadOnly;
    }
    // Keep validation available for malformed JSON that still has a JSON-shaped prefix.
    if (json && jsonName && jsonContainer) return WQOpenJSONText;
    WQMessagePack *pack = mp && size <= 16 * 1024 * 1024 ? [WQMessagePack documentWithData:data] : nil;
    if (pack.singleContainer) { *result = pack; return WQOpenMessagePack; }

    if (size <= 4 * 1024 * 1024) {
        WQBase64Document *wrapped = base64 ? [WQBase64Document documentWithData:data] : nil;
        if (wrapped && (wrapped.structuredPayload || b64Name)) { *result = wrapped; return WQOpenBase64; }
        if (!readable || (pbName && bytes[0] <= 0x20)) {
            WQProtobuf *pb = [WQProtobuf documentWithData:data];
            if ([pb hasWireEvidenceForNamedFile:pbName]) { *result = pb; return WQOpenProtobuf; }
            if ((*result = [WQProtobuf productMapPreviewWithData:data])) return WQOpenProtobuf;
        }
    }
    if (mpName && !readable && pack) { *result = pack; return WQOpenMessagePack; }
    return fallback;
}
