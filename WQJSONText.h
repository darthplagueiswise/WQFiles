// UTF-8 JSON text is saved verbatim after structure validation.
#import "WQFieldDocument.h"
#include "vendor/yyjson/yyjson.h"
#include <string.h>
#include <stdlib.h>

static inline BOOL WQJSONHasBOM(NSData *data)
{
    return data.length >= 3 && memcmp(data.bytes, "\xef\xbb\xbf", 3) == 0;
}

static inline BOOL WQJSONPrefixMayBeContainer(NSData *data)
{
    const uint8_t *bytes = data.bytes;
    NSUInteger i = WQJSONHasBOM(data) ? 3 : 0;
    while (i < data.length && (bytes[i] == ' ' || bytes[i] == '\t' || bytes[i] == '\r' || bytes[i] == '\n')) i++;
    return data.length && (i == data.length || bytes[i] == '[' || bytes[i] == '{');
}

// The parser estimates its token allocation before reading the input.
enum { WQJSONValidationBlockLimit = 192 * 1024 * 1024 };

static inline void *WQJSONValidationAlloc(void *context, size_t size)
{
    (void)context;
    return size <= WQJSONValidationBlockLimit ? malloc(size) : NULL;
}

static inline void *WQJSONValidationRealloc(void *context, void *bytes, size_t oldSize, size_t size)
{
    (void)context;
    (void)oldSize;
    return size <= WQJSONValidationBlockLimit ? realloc(bytes, size) : NULL;
}

static inline void WQJSONValidationFree(void *context, void *bytes)
{
    (void)context;
    free(bytes);
}

static inline BOOL WQJSONValidateText(NSData *data, NSString **reason)
{
    NSUInteger start = WQJSONHasBOM(data) ? 3 : 0;
    if (data.length <= start) {
        if (reason) *reason = @"The JSON document is empty.";
        return NO;
    }
    yyjson_read_err error = {0};
    yyjson_alc allocator = {WQJSONValidationAlloc, WQJSONValidationRealloc, WQJSONValidationFree, NULL};
    // The library does not modify the input without YYJSON_READ_INSITU.
    yyjson_doc *doc = yyjson_read_opts((char *)data.bytes + start, data.length - start,
                                     YYJSON_READ_NUMBER_AS_RAW, &allocator, &error);
    if (!doc) {
        if (reason) {
            *reason = error.code == YYJSON_READ_ERROR_MEMORY_ALLOCATION ? @"The JSON exceeds the validation memory limit." :
                [NSString stringWithFormat:@"Invalid JSON at byte %lu. %s", (unsigned long)(start + error.pos + 1),
                    error.msg ?: "Check the JSON syntax."];
        }
        return NO;
    }
    yyjson_doc_free(doc);
    return YES;
}

static inline NSData *WQJSONTextCandidate(NSArray<NSString *> *pages, BOOL bom, NSString **reason)
{
    NSMutableData *bytes = [NSMutableData data];
    if (bom) [bytes appendBytes:"\xef\xbb\xbf" length:3];
    for (NSString *page in pages) {
        @autoreleasepool {
            NSData *part = [page dataUsingEncoding:NSUTF8StringEncoding];
            if (!part || part.length > WQJSONMaxBytes - bytes.length) {
                if (reason) *reason = @"The JSON exceeds the 64 MiB editor limit or cannot be encoded as UTF-8.";
                return nil;
            }
            [bytes appendData:part];
        }
    }
    return WQJSONValidateText(bytes, reason) ? bytes : nil;
}
