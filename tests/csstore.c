// The optional path validates a store without printing its record contents.
#include "../WQCSStore.h"
#include "csstore_fixture.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>


static size_t countTables(const uint8_t *bytes, size_t length)
{
    WQCSStore store;
    WQCSRecord catalog, table, record;
    WQCSMap entries, tables;
    size_t budget = 600000, count = 0, records = 0;
    if (!WQCSOpen(bytes, length, &store, &catalog) || !WQCSOpenMap(store, catalog, &tables)) return 0;
    while (WQCSNext(&tables, &table, &budget)) {
        assert(WQCSOpenMap(store, table, &entries));
        while (WQCSNext(&entries, &record, &budget)) records++;
        assert(entries.valid);
        count++;
    }
    assert(tables.valid);
    printf("%zu tables, %zu active records\n", count, records);
    return count;
}

int main(int argc, char **argv)
{
    if (argc == 2) {
        FILE *file = fopen(argv[1], "rb");
        assert(file);
        assert(!fseek(file, 0, SEEK_END));
        long size = ftell(file);
        assert(size >= 0 && size <= 64 * 1024 * 1024 && !fseek(file, 0, SEEK_SET));
        uint8_t *bytes = malloc((size_t)size);
        assert(bytes && fread(bytes, 1, (size_t)size, file) == (size_t)size);
        assert(countTables(bytes, (size_t)size));
        free(bytes);
        fclose(file);
        return 0;
    }
    uint8_t bytes[WQCSTestLength];
    WQCSBuildTestStore(bytes);

    assert(countTables(bytes, sizeof(bytes)) == 1);
    WQCSStore store;
    WQCSRecord catalog, table, record;
    WQCSMap map;
    size_t budget = 32;
    assert(!WQCSOpen(bytes, sizeof(bytes) - 1, &store, &catalog));
    assert(WQCSOpen(bytes, sizeof(bytes), &store, &catalog));
    assert(WQCSOpenMap(store, catalog, &map) && WQCSNext(&map, &table, &budget));
    assert(WQCSOpenMap(store, table, &map) && WQCSNext(&map, &record, &budget));
    assert(record.id == 4 && record.offset == 0xe4 && record.length == 11);
    assert(!WQCSNext(&map, &record, &budget) && map.valid);
    WQCSTestPut32(bytes, 0xd8, 0xec); // An index pointing into the payload is invalid.
    assert(WQCSOpenMap(store, table, &map) && !WQCSNext(&map, &record, &budget) && !map.valid);
    WQCSTestPut32(bytes, 0xd8, 0xe4);
    budget = 0;
    assert(WQCSOpenMap(store, table, &map) && !WQCSNext(&map, &record, &budget) && !map.valid);
    return 0;
}
