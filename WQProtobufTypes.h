// Wire-compatible interpretations for Blackbox Protobuf JSON type definitions.
#import "WQPlistEditorSupport.h"
#import <float.h>

static inline NSInteger WQWireForType(NSString *type)
{
    if ([@[@"uint", @"int", @"sint", @"bool"] containsObject:type]) return 0;
    if ([@[@"fixed64", @"sfixed64", @"double"] containsObject:type]) return 1;
    if ([@[@"string", @"bytes", @"bytes_hex", @"message"] containsObject:type]) return 2;
    if ([@[@"fixed32", @"sfixed32", @"float"] containsObject:type]) return 5;
    if ([type hasPrefix:@"packed_"] && ![type isEqual:@"packed_"]) {
        NSString *element = [type substringFromIndex:7];
        if (![element hasPrefix:@"packed_"]) {
            NSInteger wire = WQWireForType(element);
            if (wire == 0 || wire == 1 || wire == 5) return 2;
        }
    }
    return -1;
}

static inline NSString *WQDisplayProtoNumber(uint64_t bits, NSString *type)
{
    if ([type isEqual:@"bool"]) return bits == 0 ? @"false" : bits == 1 ? @"true" : nil;
    if ([type isEqual:@"sint"]) bits = (bits >> 1) ^ (0 - (bits & 1));
    if ([type isEqual:@"sint"] || [type isEqual:@"int"] || [type isEqual:@"sfixed64"])
        return [NSString stringWithFormat:@"%lld", (long long)(int64_t)bits];
    if ([type isEqual:@"sfixed32"])
        return [NSString stringWithFormat:@"%d", (int32_t)bits];
    if ([type isEqual:@"float"]) {
        uint32_t low = (uint32_t)bits;
        float value;
        memcpy(&value, &low, sizeof(value));
        return [NSString stringWithFormat:@"%.*g", FLT_DECIMAL_DIG, (double)value];
    }
    if ([type isEqual:@"double"]) {
        double value;
        memcpy(&value, &bits, sizeof(value));
        return [NSString stringWithFormat:@"%.*g", DBL_DECIMAL_DIG, value];
    }
    return [NSString stringWithFormat:@"%llu", (unsigned long long)bits];
}

static inline BOOL WQParseProtoNumber(NSString *text, NSString *type, uint64_t *out)
{
    NSInteger wire = WQWireForType(type);
    if ([type isEqual:@"bool"]) {
        if (![text isEqual:@"true"] && ![text isEqual:@"false"]) return NO;
        *out = [text isEqual:@"true"];
        return YES;
    }
    if ([type isEqual:@"float"] || [type isEqual:@"double"]) {
        NSNumber *number = WQPParseReal(text);
        if (!number) return NO;
        double value = number.doubleValue;
        if (wire == 5) {
            float single = (float)value;
            if (!isfinite(single)) return NO;
            uint32_t bits;
            memcpy(&bits, &single, sizeof(bits));
            *out = bits;
        } else memcpy(out, &value, sizeof(value));
        return YES;
    }
    NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSNumber *number = WQPParseInteger(trimmed);
    if (!number) return NO;
    BOOL negative = [trimmed hasPrefix:@"-"];
    BOOL signedType = [type isEqual:@"int"] || [type isEqual:@"sint"] || [type hasPrefix:@"sfixed"];
    uint64_t bits = number.unsignedLongLongValue;
    if (signedType) {
        if (wire == 5 && (negative ? number.longLongValue < INT32_MIN : bits > INT32_MAX)) return NO;
        if (wire != 5 && !negative && bits > INT64_MAX) return NO;
        if ([type isEqual:@"sint"]) bits = (bits << 1) ^ (negative ? UINT64_MAX : 0);
    } else if (negative || (wire == 5 && bits > UINT32_MAX)) return NO;
    *out = wire == 5 ? (uint32_t)bits : bits;
    return YES;
}

static inline int WQHexDigit(unichar c)
{
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static inline NSData *WQParseProtoHex(NSString *text)
{
    if (text.length % 2) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:text.length / 2];
    uint8_t *bytes = data.mutableBytes;
    for (NSUInteger i = 0; i < data.length; i++) {
        int high = WQHexDigit([text characterAtIndex:i * 2]);
        int low = WQHexDigit([text characterAtIndex:i * 2 + 1]);
        if (high < 0 || low < 0) return nil;
        bytes[i] = (uint8_t)((high << 4) | low);
    }
    return data;
}

static inline NSString *WQDisplayProtoHex(NSData *data)
{
    static const char digits[] = "0123456789abcdef";
    NSMutableData *hex = [NSMutableData dataWithLength:data.length * 2];
    char *output = hex.mutableBytes;
    const uint8_t *bytes = data.bytes;
    for (NSUInteger i = 0; i < data.length; i++) {
        output[2 * i] = digits[bytes[i] >> 4];
        output[2 * i + 1] = digits[bytes[i] & 15];
    }
    return [[NSString alloc] initWithData:hex encoding:NSASCIIStringEncoding];
}
