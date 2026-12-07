//
//  WQPlistEditorSupport.h
//  WQ Files
//
//  Portable limits shared by the property-list editor and its regression tests.
//

#import <Foundation/Foundation.h>
#include <errno.h>
#include <limits.h>
#include <math.h>
#include <stdlib.h>

NS_ASSUME_NONNULL_BEGIN

enum {
    WQPMaxDisplayedStringCharacters = 512,
    WQPMaxStringInputCharacters = 64 * 1024,
    WQPMaxDataBytes = 4 * 1024,
    WQPMaxDataInputCharacters = 16 * 1024,
    WQPMaxSerializedBytes = 64 * 1024 * 1024,
};

static inline BOOL WQPStringInputWithinLimit(NSString *text)
{
    return text.length <= WQPMaxStringInputCharacters;
}

static inline BOOL WQPDataInputWithinLimit(NSString *text)
{
    return text.length <= WQPMaxDataInputCharacters;
}

static inline BOOL WQPSerializedDataWithinLimit(NSData *data)
{
    return data.length <= WQPMaxSerializedBytes;
}

// CoreFoundation can write only XML and binary property lists. OpenStep and
// unknown formats are readable but must be treated as read-only documents.
static inline BOOL WQPlistFormatIsWritable(NSPropertyListFormat format)
{
    return format == NSPropertyListXMLFormat_v1_0 || format == NSPropertyListBinaryFormat_v1_0;
}

static inline NSString *WQPlistFormatName(NSPropertyListFormat format)
{
    switch (format) {
        case NSPropertyListXMLFormat_v1_0: return @"XML";
        case NSPropertyListBinaryFormat_v1_0: return @"Binary";
        case NSPropertyListOpenStepFormat: return @"OpenStep";
        default: return @"Unknown";
    }
}

static inline NSString *WQPBoundedStringPreview(NSString *value)
{
    if (value.length == 0) return @"(empty)";
    if (value.length <= WQPMaxDisplayedStringCharacters) return value;

    NSString *suffix = [NSString stringWithFormat:@" … (%lu chars)", (unsigned long)value.length];
    NSUInteger prefixLength = suffix.length < WQPMaxDisplayedStringCharacters
        ? WQPMaxDisplayedStringCharacters - suffix.length : 0;
    return [[value substringToIndex:prefixLength] stringByAppendingString:suffix];
}

// NSKeyedArchiver stores object references as CFKeyedArchiverUID values. They
// are not NSNumber/NSString/NSData, and they do not implement -stringValue or
// NSCopying. They are nevertheless valid property-list leaves and must be
// preserved when the document is re-serialized.
static inline BOOL WQPlistIsKeyedArchiveUID(id value)
{
    if (!value) return NO;
    NSString *className = NSStringFromClass([value class]);
    if (![className isEqualToString:@"__NSCFType"] && ![className containsString:@"KeyedArchiverUID"])
        return NO;
    NSString *description = [value description];
    return [description hasPrefix:@"<CFKeyedArchiverUID "];
}

// Immutable, serializable copy of the editor's mutable document. Keyed-archive
// A UID is an opaque Foundation value; only parse the explicit value
// label, and leave the reference unresolved on unfamiliar representations.
static inline NSNumber *_Nullable WQPlistArchiveUIDIndex(id value)
{
    if (!WQPlistIsKeyedArchiveUID(value)) return nil;
    NSString *s = [value description];
    NSRange marker = [s rangeOfString:@"value ="];
    if (marker.location == NSNotFound) return nil;
    NSScanner *scanner = [NSScanner scannerWithString:[s substringFromIndex:NSMaxRange(marker)]];
    unsigned long long index = 0;
    if (![scanner scanUnsignedLongLong:&index] || index > NSUIntegerMax) return nil;
    return @(index);
}

// UID leaves are immutable and are passed through unchanged; unsupported
// objects fail the copy instead of reaching NSPropertyListSerialization.
static inline id _Nullable WQPlistImmutableCopy(id value, NSString *_Nullable *_Nullable errorOut)
{
    if (!value) {
        if (errorOut) *errorOut = @"The property list contains a nil value.";
        return nil;
    }
    if (WQPlistIsKeyedArchiveUID(value)) return value;
    if ([value isKindOfClass:NSDictionary.class]) {
        NSDictionary *source = value;
        NSMutableDictionary *copy = [NSMutableDictionary dictionaryWithCapacity:source.count];
        for (id key in source) {
            if (![key isKindOfClass:NSString.class]) {
                if (errorOut) *errorOut = @"A dictionary key is not a string.";
                return nil;
            }
            id child = WQPlistImmutableCopy(source[key], errorOut);
            if (!child) return nil;
            copy[key] = child;
        }
        return [copy copy];
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSArray *source = value;
        NSMutableArray *copy = [NSMutableArray arrayWithCapacity:source.count];
        for (id childValue in source) {
            id child = WQPlistImmutableCopy(childValue, errorOut);
            if (!child) return nil;
            [copy addObject:child];
        }
        return [copy copy];
    }
    if ([value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class] ||
        [value isKindOfClass:NSDate.class] || [value isKindOfClass:NSData.class]) {
        return [value copy];
    }
    if (errorOut) *errorOut = @"The property list contains an unsupported value.";
    return nil;
}

// Date text for the scalar editor. Whole-second dates keep the short form
// (2026-11-09T15:00:00Z); dates with a fraction show milliseconds so the
// value the user sees is the value that is written back. The editor also
// keeps the original NSDate when the text is left unchanged, which preserves
// sub-millisecond precision exactly.
static inline NSISO8601DateFormatter *WQPDateFormatter(BOOL fractional)
{
    static NSISO8601DateFormatter *whole, *fraction;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        whole = [NSISO8601DateFormatter new];
        fraction = [NSISO8601DateFormatter new];
        fraction.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    });
    return fractional ? fraction : whole;
}

static inline NSString *WQPDateText(NSDate *date)
{
    NSTimeInterval t = date.timeIntervalSinceReferenceDate;
    return [WQPDateFormatter(t != floor(t)) stringFromDate:date];
}

// Whether a property list holds a date with a fraction of a second. XML
// property lists store dates to the second, so saving one there would
// silently round it (review DR-38).
static inline BOOL WQPHasFractionalDate(id value)
{
    if ([value isKindOfClass:NSDate.class]) {
        NSTimeInterval t = [(NSDate *)value timeIntervalSinceReferenceDate];
        return t != floor(t);
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        for (id v in [(NSDictionary *)value objectEnumerator]) if (WQPHasFractionalDate(v)) return YES;
    } else if ([value isKindOfClass:NSArray.class]) {
        for (id v in (NSArray *)value) if (WQPHasFractionalDate(v)) return YES;
    }
    return NO;
}

static inline NSDate *_Nullable WQPParseDate(NSString *text)
{
    NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!trimmed.length) return nil;
    return [WQPDateFormatter(NO) dateFromString:trimmed] ?: [WQPDateFormatter(YES) dateFromString:trimmed];
}

// Reals: "." or, as typed in many regions, "," as the decimal separator;
// sign and exponent allowed. Not finite (1e999) or anything else: nil.
static inline NSNumber *_Nullable WQPParseReal(NSString *text)
{
    NSString *t = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!t.length || t.length > 64) return nil;
    if (![t containsString:@"."] && [t componentsSeparatedByString:@","].count == 2)
        t = [t stringByReplacingOccurrencesOfString:@"," withString:@"."];
    NSScanner *scanner = [NSScanner scannerWithString:t];
    scanner.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    scanner.charactersToBeSkipped = nil;
    double d = 0;
    if (![scanner scanDouble:&d] || !scanner.isAtEnd || !isfinite(d)) return nil;
    return @(d);
}

// Whole numbers: optional sign and ASCII digits only. Values from LLONG_MIN
// through ULLONG_MAX are accepted exactly (above LLONG_MAX as an unsigned
// 64-bit NSNumber); anything outside is rejected instead of being clamped.
static inline NSNumber *_Nullable WQPParseInteger(NSString *text)
{
    NSString *t = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!t.length || t.length > 64) return nil;
    unichar first = [t characterAtIndex:0];
    BOOL negative = first == '-';
    NSUInteger start = (first == '-' || first == '+') ? 1 : 0;
    if (start >= t.length) return nil;
    for (NSUInteger i = start; i < t.length; i++) {
        unichar c = [t characterAtIndex:i];
        if (c < '0' || c > '9') return nil;
    }
    const char *digits = t.UTF8String;   // ASCII only at this point
    char *end = NULL;
    errno = 0;
    if (negative) {
        long long value = strtoll(digits, &end, 10);
        if (errno == ERANGE || !end || *end) return nil;
        return @(value);
    }
    unsigned long long value = strtoull(digits, &end, 10);
    if (errno == ERANGE || !end || *end) return nil;
    if (value <= (unsigned long long)LLONG_MAX) return @((long long)value);
    return [NSNumber numberWithUnsignedLongLong:value];
}

// Decoded payloads are a presentation layer only. The model keeps its original
// NSString/NSData storage type, including when the bytes are UTF-8 JSON.
enum { WQPMaxDecodedPayloadBytes = 2 * 1024 * 1024 };

static inline BOOL WQPIsJSONPayload(NSData *data)
{
    return data.length > 0 && data.length <= WQPMaxDecodedPayloadBytes &&
        [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingFragmentsAllowed error:NULL] != nil;
}

static inline NSString *_Nullable WQPReadableUTF8(NSData *data)
{
    if (!data.length || data.length > WQPMaxDecodedPayloadBytes) return nil;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text.length) return nil;
    NSMutableCharacterSet *controls = [NSCharacterSet.controlCharacterSet mutableCopy];
    [controls removeCharactersInString:@"\t\r\n"];
    if ([text rangeOfCharacterFromSet:controls].location != NSNotFound) return nil;
    return text;
}

// Strict canonical Base64 (standard or URL-safe, padded or unpadded).
// Ignore ASCII wrapping whitespace only; never ignore arbitrary garbage.
static inline NSData *_Nullable WQPDecodeBase64(NSString *input, BOOL *_Nullable urlSafe, BOOL *_Nullable unpadded)
{
    if (input.length > WQPMaxDecodedPayloadBytes * 2) return nil;
    NSString *compact = [[input componentsSeparatedByCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@" \t\r\n"]] componentsJoinedByString:@""];
    if (compact.length < 2 || compact.length % 4 == 1) return nil;
    BOOL url = [compact containsString:@"-"] || [compact containsString:@"_"];
    if (url && ([compact containsString:@"+"] || [compact containsString:@"/"])) return nil;
    NSString *standard = [[compact stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
                                   stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    BOOL noPadding = ![standard hasSuffix:@"="] && standard.length % 4 != 0;
    if ([standard containsString:@"="] && standard.length % 4 != 0) return nil;
    NSString *padded = [standard stringByPaddingToLength:(standard.length + 3) / 4 * 4
                                              withString:@"=" startingAtIndex:0];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:padded options:0];
    if (!data.length || data.length > WQPMaxDecodedPayloadBytes ||
        ![[data base64EncodedStringWithOptions:0] isEqualToString:padded]) return nil;
    if (urlSafe) *urlSafe = url;
    if (unpadded) *unpadded = noPadding || (url && ![standard hasSuffix:@"="]);
    return data;
}

// Descriptor is transient and never inserted into a property list.
static inline NSDictionary *_Nullable WQPDecodedPayload(id value)
{
    BOOL isData = [value isKindOfClass:NSData.class];
    if (!isData && ![value isKindOfClass:NSString.class]) return nil;
    NSString *text = isData ? WQPReadableUTF8(value) : value;
    if (!text || text.length > WQPMaxDecodedPayloadBytes * 2) return nil;
    NSMutableArray *layers = [NSMutableArray array];
    BOOL json = NO;
    while (text.length) {
        NSData *bytes = [text dataUsingEncoding:NSUTF8StringEncoding];
        json = WQPIsJSONPayload(bytes);
        if (json || layers.count == 8) break;
        BOOL url = NO, unpadded = NO;
        NSData *decoded = WQPDecodeBase64(text, &url, &unpadded);
        NSString *inner = decoded ? WQPReadableUTF8(decoded) : nil;
        if (!inner) break;
        [layers addObject:@{@"original":text, @"url":@(url), @"unpadded":@(unpadded)}];
        text = inner;
    }
    if (!layers.count && !json && !isData) return nil;
    return @{@"text":text, @"json":@(json), @"base64":@(layers.count != 0),
             @"data":@(isData), @"layers":layers};
}

static inline NSString *WQPPayloadKind(NSDictionary *payload)
{
    if ([payload[@"base64"] boolValue])
        return [payload[@"json"] boolValue] ? @"Base64 JSON" : @"Base64 UTF-8";
    return [payload[@"json"] boolValue] ? @"JSON" : @"UTF-8";
}

// Indent JSON by changing whitespace outside strings only. Never parse and
// reserialize its objects: duplicate keys, number lexemes and escapes survive.
static inline NSString *WQPDisplayPayload(NSDictionary *payload)
{
    NSString *source = payload[@"text"];
    if (![payload[@"json"] boolValue] || source.length > 64 * 1024) return source;
    NSMutableString *out = [NSMutableString string];
    NSUInteger depth = 0;
    BOOL quoted = NO, escaped = NO;
    for (NSUInteger i = 0; i < source.length; i++) {
        unichar c = [source characterAtIndex:i];
        if (quoted) {
            [out appendFormat:@"%C", c];
            if (escaped) escaped = NO;
            else if (c == '\\') escaped = YES;
            else if (c == '"') quoted = NO;
            continue;
        }
        if (c == '"') { quoted = YES; [out appendString:@"\""]; continue; }
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') continue;
        if (c == '{' || c == '[') {
            [out appendFormat:@"%C", c];
            depth++;
        } else if (c == '}' || c == ']') {
            if (depth) depth--;
            if (![out hasSuffix:@"{"] && ![out hasSuffix:@"["]) {
                [out appendString:@"\n"];
                for (NSUInteger j = 0; j < MIN(depth, 40); j++) [out appendString:@"  "];
            }
            [out appendFormat:@"%C", c];
            continue;
        } else if (c == ',') {
            [out appendString:@","];
        } else if (c == ':') {
            [out appendString:@": "];
            continue;
        } else {
            [out appendFormat:@"%C", c];
            continue;
        }
        // No blank line for empty arrays/objects; trailing spaces are harmless.
        NSUInteger next = i + 1;
        while (next < source.length && [[NSCharacterSet whitespaceAndNewlineCharacterSet]
                                        characterIsMember:[source characterAtIndex:next]]) next++;
        if (next < source.length && [source characterAtIndex:next] != '}' &&
            [source characterAtIndex:next] != ']') {
            [out appendString:@"\n"];
            for (NSUInteger j = 0; j < MIN(depth, 40); j++) [out appendString:@"  "];
        }
        if (out.length > WQPMaxDecodedPayloadBytes) return source;
    }
    return out;
}

static inline NSString *WQPEncodeBase64Layer(NSData *bytes, NSDictionary *layer)
{
    NSString *encoded = [bytes base64EncodedStringWithOptions:0];
    if ([layer[@"url"] boolValue])
        encoded = [[encoded stringByReplacingOccurrencesOfString:@"+" withString:@"-"]
                            stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    if ([layer[@"unpadded"] boolValue])
        encoded = [encoded stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"="]];
    // Keep separators from a line-wrapped Base64 string at their original columns.
    NSString *old = layer[@"original"];
    NSCharacterSet *spaces = [NSCharacterSet characterSetWithCharactersInString:@" \t\r\n"];
    NSMutableString *wrapped = [NSMutableString string];
    NSUInteger i = 0, j = 0;
    while (i < old.length) {
        NSRange gap = [old rangeOfCharacterFromSet:spaces options:0 range:NSMakeRange(i, old.length - i)];
        if (gap.location == NSNotFound) break;
        NSUInteger n = MIN(gap.location - i, encoded.length - j);
        [wrapped appendString:[encoded substringWithRange:NSMakeRange(j, n)]];
        j += n;
        i = gap.location;
        while (i < old.length && [spaces characterIsMember:[old characterAtIndex:i]]) i++;
        if (i == old.length) {
            [wrapped appendString:[encoded substringFromIndex:j]];
            j = encoded.length;
        }
        [wrapped appendString:[old substringWithRange:NSMakeRange(gap.location, i - gap.location)]];
    }
    [wrapped appendString:[encoded substringFromIndex:j]];
    return wrapped;
}

// Encode on every valid edit. A no-op returns the original bytes/string exactly.
static inline id _Nullable WQPEncodePayload(NSDictionary *payload, id original,
                                            NSString *initialText, NSString *text)
{
    if ([text isEqualToString:initialText]) return original;
    if (text.length > WQPMaxDecodedPayloadBytes) return nil;
    NSData *bytes = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!bytes || bytes.length > WQPMaxDecodedPayloadBytes) return nil;
    if ([payload[@"json"] boolValue] && !WQPIsJSONPayload(bytes)) return nil;
    NSString *result = text;
    for (NSDictionary *layer in [payload[@"layers"] reverseObjectEnumerator]) {
        result = WQPEncodeBase64Layer(bytes, layer);
        bytes = [result dataUsingEncoding:NSUTF8StringEncoding];
        if (bytes.length > WQPMaxDecodedPayloadBytes * 2) return nil;
    }
    return [payload[@"data"] boolValue] ? (id)bytes : result;
}

// Match full decoded values (not their truncated cell previews), dictionary
// keys, scalar values and descendants. Never mutate the model while searching.
static inline BOOL WQPTextMatches(NSString *text, NSString *query)
{
    return query.length == 0 || (text && [text rangeOfString:query
        options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound);
}

static inline BOOL WQPValueMatchesSearch(id value, NSString *query)
{
    if (!query.length) return YES;
    if ([value isKindOfClass:NSDictionary.class]) {
        for (NSString *key in (NSDictionary *)value) {
            if (WQPTextMatches(key, query) || WQPValueMatchesSearch(value[key], query)) return YES;
        }
        return NO;
    }
    if ([value isKindOfClass:NSArray.class]) {
        for (id child in (NSArray *)value)
            if (WQPValueMatchesSearch(child, query)) return YES;
        return NO;
    }
    NSDictionary *payload = WQPDecodedPayload(value);
    if (payload && WQPTextMatches(payload[@"text"], query)) return YES;
    if ([value isKindOfClass:NSString.class]) return WQPTextMatches(value, query);
    if ([value isKindOfClass:NSNumber.class]) {
        if (CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID())
            return WQPTextMatches([value boolValue] ? @"true YES" : @"false NO", query);
        return WQPTextMatches([value stringValue], query);
    }
    if ([value isKindOfClass:NSDate.class]) return WQPTextMatches(WQPDateText(value), query);
    return NO;
}

NS_ASSUME_NONNULL_END
