// Bounds-checked reader for CoreServicesStore v2 catalogs and hash buckets.
// Format reference: JJTech0130/launchservices, launchservices/csstore.py.
#ifndef WQCSStore_h
#define WQCSStore_h

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

typedef struct {
    const uint8_t *bytes;
    size_t end;
} WQCSStore;

typedef struct {
    uint32_t id;
    uint32_t offset;
    uint32_t length;
} WQCSRecord;

typedef struct {
    WQCSStore store;
    size_t bucket;
    size_t bucketsEnd;
    size_t item;
    size_t itemsEnd;
    bool valid;
} WQCSMap;

static inline uint32_t WQCSRead32(const uint8_t *b)
{
    return (uint32_t)b[0] | (uint32_t)b[1] << 8 | (uint32_t)b[2] << 16 | (uint32_t)b[3] << 24;
}

static inline bool WQCSInRange(WQCSStore store, size_t offset, size_t length)
{
    return offset <= store.end && length <= store.end - offset;
}

static inline bool WQCSReadRecord(WQCSStore store, uint32_t offset, WQCSRecord *record)
{
    if (offset < 0x14 || offset % 4 || !WQCSInRange(store, offset, 8)) return false;
    uint32_t length = WQCSRead32(store.bytes + offset + 4);
    if (!WQCSInRange(store, (size_t)offset + 8, length)) return false;
    *record = (WQCSRecord){ (WQCSRead32(store.bytes + offset) & 0x3fffffffu) << 2, offset, length };
    return true;
}

static inline bool WQCSOpen(const uint8_t *bytes, size_t length, WQCSStore *store, WQCSRecord *catalog)
{
    if (length < 0x64 || memcmp(bytes, "bdsl", 4) || bytes[4] != 2 || bytes[5]) return false;
    uint32_t end = WQCSRead32(bytes + 12);
    if (end < 0x64 || end > length) return false;
    *store = (WQCSStore){ bytes, end };
    return WQCSReadRecord(*store, 0x14, catalog) && catalog->length >= 0x48 &&
        (WQCSRead32(bytes + 0x14) & 0x40000000u) && !memcmp(bytes + 0x1c, "<catalog>\0", 10);
}

static inline bool WQCSOpenMap(WQCSStore store, WQCSRecord table, WQCSMap *map)
{
    if (table.length < 0x48) return false;
    uint32_t offset = WQCSRead32(store.bytes + table.offset + 8 + 0x44);
    *map = (WQCSMap){ .store = store, .valid = true };
    if (!offset) return true; // An empty table can have no hash map.
    if (offset < 0x14 || offset % 4 || !WQCSInRange(store, offset, 4)) return false;
    size_t start = (size_t)offset + 4;
    uint32_t count = WQCSRead32(store.bytes + offset);
    if (count > 131072 || count > (store.end - start) / 8) return false;
    map->bucket = start;
    map->bucketsEnd = start + (size_t)count * 8;
    return true;
}

// A discarded record is marked with an all-ones offset. Active keys must
// match the record header, so a corrupt index cannot relabel unrelated bytes.
static inline bool WQCSNext(WQCSMap *map, WQCSRecord *record, size_t *budget)
{
    while (map->valid) {
        if (map->item == map->itemsEnd) {
            if (map->bucket == map->bucketsEnd) return false;
            size_t count = WQCSRead32(map->store.bytes + map->bucket);
            size_t start = WQCSRead32(map->store.bytes + map->bucket + 4);
            map->bucket += 8;
            if (*budget == 0) break;
            --*budget;
            if (!count) continue;
            if (start < 0x14 || start % 4 || start > map->store.end || count > (map->store.end - start) / 8) break;
            map->item = start;
            map->itemsEnd = start + count * 8;
        }
        if (*budget == 0) break;
        --*budget;
        uint32_t key = WQCSRead32(map->store.bytes + map->item);
        uint32_t offset = WQCSRead32(map->store.bytes + map->item + 4);
        map->item += 8;
        if (offset == UINT32_MAX) continue;
        if (!WQCSReadRecord(map->store, offset, record) || record->id != key) break;
        return true;
    }
    map->valid = false;
    return false;
}

#endif
