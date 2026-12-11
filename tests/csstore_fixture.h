#ifndef WQCSStoreFixture_h
#define WQCSStoreFixture_h
#include <stdint.h>
#include <string.h>

enum { WQCSTestLength = 0xfc };

static inline void WQCSTestPut32(uint8_t *bytes, size_t at, uint32_t value)
{
    for (unsigned i = 0; i < 4; i++) bytes[at + i] = (uint8_t)(value >> (8 * i));
}

static inline void WQCSBuildTestStore(uint8_t bytes[WQCSTestLength])
{
    memset(bytes, 0, WQCSTestLength);
    memcpy(bytes, "bdsl\x02", 5);
    WQCSTestPut32(bytes, 12, WQCSTestLength);
    WQCSTestPut32(bytes, 0x14, 0x7fffdb5d);
    WQCSTestPut32(bytes, 0x18, 0x48);
    memcpy(bytes + 0x1c, "<catalog>", 10);
    WQCSTestPut32(bytes, 0x60, 0xb4);
    WQCSTestPut32(bytes, 0x64, 0x40000001);
    WQCSTestPut32(bytes, 0x68, 0x48);
    memcpy(bytes + 0x6c, "<string>", 9);
    WQCSTestPut32(bytes, 0xb0, 0xc8);
    WQCSTestPut32(bytes, 0xb4, 1);
    WQCSTestPut32(bytes, 0xb8, 1);
    WQCSTestPut32(bytes, 0xbc, 0xc0);
    WQCSTestPut32(bytes, 0xc0, 4);
    WQCSTestPut32(bytes, 0xc4, 0x64);
    WQCSTestPut32(bytes, 0xc8, 1);
    WQCSTestPut32(bytes, 0xcc, 2);
    WQCSTestPut32(bytes, 0xd0, 0xd4);
    WQCSTestPut32(bytes, 0xd4, 4);
    WQCSTestPut32(bytes, 0xd8, 0xe4);
    WQCSTestPut32(bytes, 0xdc, 8);
    WQCSTestPut32(bytes, 0xe0, UINT32_MAX);
    WQCSTestPut32(bytes, 0xe4, 1);
    WQCSTestPut32(bytes, 0xe8, 11);
    memcpy(bytes + 0xec, "ios_feature", 11);

}
#endif
