// Wire layout of a product-state map entry. Offsets refer to the entry payload.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
typedef struct {
    size_t key, keyLength, wrapper, end, text, textLength;
    uint64_t tag, number;
} WQProductEntry;

static inline bool WQMapVarint(const uint8_t *bytes, size_t end, size_t *pos, uint64_t *out)
{
    uint64_t value = 0;
    for (unsigned shift = 0; shift < 64 && *pos < end; shift += 7) {
        uint8_t b = bytes[(*pos)++];
        if (shift == 63 && b > 1) return false;
        value |= (uint64_t)(b & 127) << shift;
        if (!(b & 128)) { *out = value; return true; }
    }
    return false;
}

static inline bool WQMapRange(const uint8_t *b, size_t end, size_t *pos, size_t *length)
{
    uint64_t n;
    if (!WQMapVarint(b, end, pos, &n) || n > end - *pos) return false;
    *length = (size_t)n;
    return true;
}

static inline bool WQMapEntry(const uint8_t *b, size_t end, WQProductEntry *entry)
{
    size_t p = 0;
    bool key = false, value = false;
    while (p < end) {
        size_t start = p, length;
        uint64_t tag;
        if (!WQMapVarint(b, end, &p, &tag) || !WQMapRange(b, end, &p, &length)) return false;
        size_t limit = p + length;
        if (tag == 10 && !key && length) {
            entry->key = p;
            entry->keyLength = length;
            key = true;
        } else if (tag == 18 && !value) {
            entry->wrapper = start;
            entry->end = limit;
            if (!WQMapVarint(b, limit, &p, &entry->tag)) return false;
            if (entry->tag == 34) {
                if (!WQMapRange(b, limit, &p, &entry->textLength) || entry->textLength != limit - p) return false;
                entry->text = p;
            } else {
                if (entry->tag != 16 && entry->tag != 24) return false;
                if (!WQMapVarint(b, limit, &p, &entry->number) || p != limit) return false;
                if (entry->tag == 16 && entry->number > 1) return false;
            }
            value = true;
        } else return false;
        p = limit;
    }
    return key && value;
}
