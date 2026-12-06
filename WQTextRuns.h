// UTF-8 scalar boundaries for a byte-preserving view of binary data.
#ifndef WQTextRuns_h
#define WQTextRuns_h

#include <stddef.h>
#include <stdint.h>

static inline size_t WQPrintableScalar(const uint8_t *p, size_t left)
{
    if (!left) return 0;
    uint8_t lead = p[0];
    if (lead < 0x80) return lead >= 0x20 && lead != 0x7f ? 1 : 0;
    size_t width = lead < 0xe0 ? 2 : lead < 0xf0 ? 3 : 4;
    if (lead < 0xc2 || lead > 0xf4 || left < width) return 0;
    for (size_t i = 1; i < width; i++)
        if ((p[i] & 0xc0) != 0x80) return 0;
    if ((lead == 0xc2 && p[1] < 0xa0) || (lead == 0xe0 && p[1] < 0xa0) ||
        (lead == 0xed && p[1] >= 0xa0) || (lead == 0xf0 && p[1] < 0x90) ||
        (lead == 0xf4 && p[1] >= 0x90)) return 0;
    return width;
}

// 'end' is the nominal page end. Up to three lookahead bytes in 'size'
// allow the page containing a scalar's first byte to own the entire scalar.
static inline size_t WQNextTextRun(const uint8_t *bytes, size_t size, size_t end,
                                   size_t *cursor, size_t maxBytes)
{
    size_t pos = *cursor;
    while (pos < end && !WQPrintableScalar(bytes + pos, size - pos)) pos++;
    *cursor = pos;
    size_t length = 0;
    while (pos + length < end) {
        size_t width = WQPrintableScalar(bytes + pos + length, size - pos - length);
        if (!width || length + width > maxBytes) break;
        length += width;
    }
    return length;
}
#endif
