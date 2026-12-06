#include "../WQTextRuns.h"
#include <assert.h>
#include <string.h>

int main(void)
{
    uint8_t bytes[] = {0xff, 0, 'A', 0xc3, 0xa9, 0, 0xf0, 0x9f, 0x98, 0x80, 'Z'};
    size_t cursor = 0;
    size_t n = WQNextTextRun(bytes, sizeof bytes, 4, &cursor, 256);
    assert(cursor == 2 && n == 3);
    memcpy(bytes + cursor, "NEW", n);
    assert(bytes[1] == 0 && bytes[5] == 0);
    cursor = 0;
    assert(WQNextTextRun(bytes + 5, 6, 6, &cursor, 256) == 5 && cursor == 1);
    assert(!WQPrintableScalar((const uint8_t *)"\xed\xa0\x80", 3));
    assert(!WQPrintableScalar((const uint8_t *)"\xf0\x9f", 2));
    return 0;
}
