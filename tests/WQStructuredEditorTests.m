#include "csstore_fixture.h"
#import "WQProtobuf.h"
#import "WQMessagePack.h"
#import "WQBase64Document.h"
#import "WQEmbeddedPlist.h"
#import "WQBinaryInspector.h"
#import "WQStructuredProbe.h"
#import "WQPlistEditorSupport.h"
#import "WQRowCursor.h"
#import "WQFieldDocument.h"
#import "WQTextRuns.h"
#import "WQTextPages.h"
#import <assert.h>

#define Bytes(...) [NSData dataWithBytes:(const uint8_t[]){__VA_ARGS__} length:sizeof((const uint8_t[]){__VA_ARGS__})]

static void addLE(NSMutableData *d,uint64_t n,NSUInteger count) {
    for(NSUInteger i=0;i<count;i++){uint8_t b=(uint8_t)(n>>(8*i));[d appendBytes:&b length:1];}
}
static NSUInteger addBlock(NSMutableData *file,NSData *payload,uint8_t compression) {
    NSUInteger pos=file.length;
    NSMutableData *body=[NSMutableData dataWithData:payload];[body appendBytes:&compression length:1];
    const uint8_t *b=body.bytes;uint32_t crc=~0u;
    for(NSUInteger i=0;i<body.length;i++){crc^=b[i];for(unsigned j=0;j<8;j++)crc=(crc>>1)^(0x82f63b78u&(0u-(crc&1u)));}
    crc=~crc;[file appendData:body];addLE(file,((crc>>15)|(crc<<17))+0xa282ead8u,4);
    return pos;
}
static WQOpenMode detect(NSData *data, NSString *extension) {
    NSData *head = [data subdataWithRange:NSMakeRange(0, MIN(4096, data.length))];
    id<WQFieldDocument> doc = nil;
    return WQProbeStructured(head, data.length, extension, WQLevelDBTableFooter(data),
        ^NSData *(NSUInteger limit) { assert(limit > data.length); return data; }, &doc);
}
static void testContentRoutingAndWrappers(void) {
    // Fold the canonical encoding at a non-record boundary, including a tab.
    NSString *wrapped = [@"eyJhIjp0cnVlfQ==" stringByReplacingOccurrencesOfString:@"Ijp" withString:@"Ij\r\n\tp"];
    NSData *data = [wrapped dataUsingEncoding:NSUTF8StringEncoding];
    assert(detect(data, @"mp4") == WQOpenBase64);
    assert(detect(data, @"msgpack") == WQOpenBase64);
    WQBase64Document *doc = [WQBase64Document documentWithData:data];
    id<WQEditableField> record = doc.fields.firstObject;
    id<WQEditableField> inner = record.children.firstObject;
    assert([doc.encodedData isEqual:data] && [inner setEditedText:@"false"]);
    NSString *encoded = [[NSString alloc] initWithData:doc.encodedData encoding:NSUTF8StringEncoding];
    assert([encoded containsString:@"\r\n\t"]);
    assert([[[NSData alloc] initWithBase64EncodedString:encoded options:NSDataBase64DecodingIgnoreUnknownCharacters]
        isEqual:[@"{\"a\":false}" dataUsingEncoding:NSUTF8StringEncoding]]);
    assert(detect([@"hello world" dataUsingEncoding:NSUTF8StringEncoding], @"mp4") == WQOpenText);
    NSData *pb = Bytes(8,1,16,2);
    assert(detect(pb, @"mp4") == WQOpenProtobuf);
    WQBase64Document *wire = [WQBase64Document documentWithData:[pb base64EncodedDataWithOptions:0]];
    id<WQEditableField> wireRecord = wire.fields.firstObject;
    id<WQEditableField> varint = wireRecord.children.firstObject;
    assert([varint setEditedText:@"3"]);
    assert([wire.encodedData isEqual:[Bytes(8,3,16,2) base64EncodedDataWithOptions:0]]);
    NSDictionary *plist = @{@"enabled":@YES, @"tag":@"untouched"};
    NSData *raw = [NSPropertyListSerialization dataWithPropertyList:plist format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    NSData *carrier = [raw base64EncodedDataWithOptions:0];
    WQBase64Document *plistDoc = [WQBase64Document documentWithData:carrier];
    id<WQEditableField> plistRecord = plistDoc.fields.firstObject;
    id<WQEditableField> enabled = plistRecord.children.firstObject;
    assert([plistDoc.encodedData isEqual:carrier] && [enabled.title isEqual:@"enabled"] && [enabled setEditedText:@"false"]);
    NSData *changed = [[NSData alloc] initWithBase64EncodedData:plistDoc.encodedData options:0];
    NSDictionary *reopened = [NSPropertyListSerialization propertyListWithData:changed options:0 format:NULL error:NULL];
    assert([reopened[@"enabled"] isEqual:@NO] && [reopened[@"tag"] isEqual:@"untouched"]);
    assert([enabled setEditedText:@"true"] && [plistDoc.encodedData isEqual:carrier]);

    // Synthetic keyed archive in the same carrier found in Facebook preferences.
    NSString *archive = @"YnBsaXN0MDDUAQIDBAUGCQxZJGFyY2hpdmVyWCRvYmplY3RzVCR0b3BYJHZlcnNpb25fEA9OU0tleWVkQXJjaGl2ZXKiBwhVJG51bGxWc2FtcGxl0QoLVHJvb3SAARIAAYagCBEbJCkyREdNVFdcXgAAAAAAAAEBAAAAAAAAAA0AAAAAAAAAAAAAAAAAAABj";
    WQBase64Document *archiveDoc = [WQBase64Document binaryDocumentWithString:archive];
    id<WQEditableField> archiveRecord = archiveDoc.fields.firstObject;
    id<WQEditableField> archiveObjects = archiveRecord.children[1];
    id<WQEditableField> object = archiveObjects.children[1];
    assert([archiveObjects.title isEqual:@"$objects"] && [object setEditedText:@"patched"]);
    NSData *archiveBytes = [[NSData alloc] initWithBase64EncodedData:archiveDoc.encodedData options:0];
    NSDictionary *archiveResult = [NSPropertyListSerialization propertyListWithData:archiveBytes options:0 format:NULL error:NULL];
    assert([archiveResult[@"$objects"][1] isEqual:@"patched"]);
    assert([WQPlistArchiveUIDIndex(archiveResult[@"$top"][@"root"]) isEqual:@1]);
    // A single extensionless MessagePack container above the 4 MiB text preview limit.
    NSMutableData *largeMP = [Bytes(0x91,0xc6,0,0x40,0,1) mutableCopy];
    [largeMP increaseLengthBy:4*1024*1024+1];
    assert(detect(largeMP, @"mp3") == WQOpenMessagePack);
}
static void testMisleadingExtensionsAndLiteralSearch(void)
{
    assert(detect([@"cookie recipe" dataUsingEncoding:NSUTF8StringEncoding], @"data") == WQOpenText);
    assert(detect([@"bdsl notes" dataUsingEncoding:NSUTF8StringEncoding], @"txt") == WQOpenText);
    assert(detect([@"hi" dataUsingEncoding:NSUTF8StringEncoding], @"pb") == WQOpenText);
    assert(detect([@"settings overview" dataUsingEncoding:NSUTF8StringEncoding], @"json") == WQOpenText);
    assert(detect([@"notes about <plist> entries" dataUsingEncoding:NSUTF8StringEncoding], @"plist") == WQOpenText);
    assert(detect([@"<plist><broken" dataUsingEncoding:NSUTF8StringEncoding], @"data") == WQOpenText);
    assert(detect(Bytes(8, 17), @"data") == WQOpenHex);
    assert(detect(Bytes(8, 17), @"pb") == WQOpenProtobuf);
    assert(detect(Bytes(0x1f, 0x8b, 0x08, 0x00, 0x00), @"pb") == WQOpenHex);
    assert(detect(Bytes(0, 0, 0, 24, 'f','t','y','p','i','s','o','m'), @"data") == WQOpenMedia);
    assert(detect(Bytes(0, 0, 0, 24, 'f','t','y','p','a','v','i','f'), @"mp4") == WQOpenImage);
    uint8_t sqlite[512] = "SQLite format 3";
    sqlite[16] = 2;
    sqlite[18] = sqlite[19] = 1;
    sqlite[21] = 64;
    sqlite[22] = sqlite[23] = 32;
    assert(detect([NSData dataWithBytes:sqlite length:sizeof(sqlite)], @"plist") == WQOpenSQLite);
    assert(detect([NSData dataWithBytes:sqlite length:16], @"plist") == WQOpenBinaryReadOnly);
    assert(detect(Bytes(0x37,0x7f,6,0x82,0,0,0,0), @"sqlite") == WQOpenBinaryReadOnly);
    for (NSNumber *format in @[@(NSPropertyListXMLFormat_v1_0), @(NSPropertyListBinaryFormat_v1_0)]) {
        NSData *plist = [NSPropertyListSerialization dataWithPropertyList:@{@"ios_feature": @YES}
            format:format.unsignedIntegerValue options:0 error:NULL];
        assert(detect(plist, @"json") == WQOpenPlist);
    }

    assert(detect([@"{\"label\":\"👩‍💻\"}" dataUsingEncoding:NSUTF8StringEncoding], @"data") == WQOpenJSON);
    assert(WQPTextMatches(@"ios_café", @"IOS_CAFE"));
    NSString *identifier = @"other_IOS_Feature_v2";
    NSRange match = WQEditorMatchRange(identifier, @"ios_feature", NSMakeRange(0, identifier.length));
    assert(NSEqualRanges(match, NSMakeRange(6, 11)));
    assert(WQPTextMatches(identifier, @"ios_feature") && !WQPTextMatches(identifier, @"iosfeature"));
    NSUInteger page = 0;
    NSRange range = NSMakeRange(0, 0);
    assert(WQFindInTextPages(@[@"flag ios_", @"feature_enabled"], @"ios_feature", 0, 0, &page, &range, nil));
    assert(page == 0 && NSEqualRanges(range, NSMakeRange(5, 4)));
}

static void testCoreServicesStore(void)
{
    uint8_t bytes[WQCSTestLength];
    WQCSBuildTestStore(bytes);
    NSData *data = [NSData dataWithBytes:bytes length:sizeof(bytes)];
    assert(detect(data, @"png") == WQOpenInspect);
    WQBinaryInspector *doc = [WQBinaryInspector documentWithData:data];
    assert(doc.fields.count == 3 && !doc.encodedData);
    id<WQEditableField> catalog = doc.fields[1];
    assert([catalog.title isEqual:@"Catalog"] && catalog.children.count == 1);
    id<WQEditableField> stringTable = doc.fields[2];
    assert([stringTable.title isEqual:@"<string>"] && stringTable.children.count == 1);
    id<WQEditableField> field = stringTable.children.firstObject;
    assert([field.text isEqual:@"ios_feature"] && ![field setEditedText:@"other"]);
    assert(detect([NSData dataWithBytes:bytes length:sizeof(bytes) - 1], @"csstore") == WQOpenBinaryReadOnly);
    WQCSTestPut32(bytes, 0xd8, 0xFFFFFFFF);
    assert(detect([NSData dataWithBytes:bytes length:sizeof(bytes)], @"") == WQOpenInspect);
}

static void testNestedBinaryCarriers(void)
{
    // Single-entry feature map captured in the editor screenshot.
    NSString *fitness = @"CgoKBHZpZXcSAgoA";
    WQBase64Document *feature = [WQBase64Document binaryDocumentWithString:fitness];
    assert([feature.payloadKind isEqual:@"Base64 Protobuf"]);
    id<WQEditableField> view = feature.embeddedFields.firstObject;
    assert([view.title isEqual:@"view"] && view.children.count == 1);
    assert([feature.encodedData isEqualToData:[fitness dataUsingEncoding:NSUTF8StringEncoding]]);

    // Two encoded layers, with a single field at the start of the message.
    NSData *wire = Bytes(10, 12, 10, 6, 's','a','m','p','l','e', 18, 2, 24, 1);
    NSString *inner = [wire base64EncodedStringWithOptions:0];
    NSData *outer = [[inner dataUsingEncoding:NSUTF8StringEncoding] base64EncodedDataWithOptions:0];
    NSString *outerString = [[NSString alloc] initWithData:outer encoding:NSUTF8StringEncoding];
    WQBase64Document *wrapped = [WQBase64Document binaryDocumentWithString:outerString];
    id<WQEditableField> entry = wrapped.embeddedFields.firstObject;
    id<WQEditableField> number = entry.children.firstObject;
    assert([entry.title isEqual:@"sample"] && [number.kind isEqual:@"Varint"] && [number.text isEqual:@"1"]);
    assert([wrapped.encodedData isEqualToData:outer] && [number setEditedText:@"2"]);
    NSString *newOuter = [[NSString alloc] initWithData:wrapped.encodedData encoding:NSUTF8StringEncoding];
    WQBase64Document *reopened = [WQBase64Document binaryDocumentWithString:newOuter];
    entry = reopened.embeddedFields.firstObject;
    assert([[entry.children.firstObject text] isEqual:@"2"]);
    assert([number setEditedText:@"1"] && [wrapped.encodedData isEqualToData:outer]);

    // The same carriers inside a nested binary plist `items` array.
    NSDictionary *root = @{@"items": @[@[wire], @[outer], @[fitness]]};
    NSData *plist = [NSPropertyListSerialization dataWithPropertyList:root
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    WQEmbeddedPlist *doc = [WQEmbeddedPlist documentWithData:plist];
    id<WQEditableField> items = doc.fields.firstObject;
    id<WQEditableField> first = items.children[0];
    id<WQEditableField> second = items.children[1];
    id<WQEditableField> third = items.children[2];
    id<WQEditableField> rawCarrier = first.children.firstObject;
    id<WQEditableField> encodedCarrier = second.children.firstObject;
    id<WQEditableField> textCarrier = third.children.firstObject;
    id<WQEditableField> field = rawCarrier.children.firstObject;
    assert([field.title isEqual:@"sample"] && [[field.children.firstObject text] isEqual:@"1"]);
    assert([[encodedCarrier.children.firstObject title] isEqual:@"sample"]);
    assert([[textCarrier.children.firstObject title] isEqual:@"view"]);
    assert([doc.encodedData isEqual:plist]);
    assert([field.children.firstObject setEditedText:@"128"]);
    NSDictionary *edited = [NSPropertyListSerialization propertyListWithData:doc.encodedData options:0 format:NULL error:NULL];
    assert([edited[@"items"][1][0] isEqual:outer] && [edited[@"items"][2][0] isEqual:fitness]);
    WQProtobuf *saved = [WQProtobuf documentWithData:edited[@"items"][0][0]];
    assert([[[saved.configurationFields.firstObject children][0] text] isEqual:@"128"]);
    assert([field.children.firstObject setEditedText:@"1"] && [doc.encodedData isEqual:plist]);

    NSMutableData *mp = [Bytes(0x91, 0xc4, 14) mutableCopy];
    [mp appendData:wire];
    WQMessagePack *pack = [WQMessagePack documentWithData:mp];
    id<WQEditableField> array = pack.fields.firstObject;
    id<WQEditableField> packedCarrier = array.children.firstObject;
    field = packedCarrier.children.firstObject;
    assert(pack.singleContainer && [pack.encodedData isEqual:mp] && [field.title isEqual:@"sample"]);
    assert([field.children.firstObject setEditedText:@"128"]);
    NSData *packBytes = pack.encodedData;
    const uint8_t *bytes = packBytes.bytes;
    assert(bytes[0] == 0x91 && bytes[1] == 0xc4 && bytes[2] == 15);
    assert([field.children.firstObject setEditedText:@"1"] && [pack.encodedData isEqual:mp]);
}

static void testProtobufTypeDefinitions(void)
{
    NSData *input = Bytes(0x08,1,0x10,0x81,0x00,0x1a,2,0xff,0x00,0x20,7);
    WQProtobuf *doc = [WQProtobuf documentWithData:input];
    assert(doc);
    NSData *defs = [@"{\"1\":{\"type\":\"bool\",\"name\":\"enabled\"},\"2\":{\"type\":\"sint\"},\"3\":{\"type\":\"bytes_hex\"}}"
        dataUsingEncoding:NSUTF8StringEncoding];
    assert([doc applyTypeDefinitionsFromJSON:defs]);
    assert([doc.encodedData isEqualToData:input]);
    assert([doc.fields[0].title isEqual:@"enabled (#1)"] && [doc.fields[0].text isEqual:@"true"]);
    assert([doc.fields[1].text isEqual:@"-1"] && [doc.fields[2].text isEqual:@"ff00"]);
    assert(![doc.fields[0] setEditedText:@"2"]);
    assert(![doc.fields[2] setEditedText:@"x0"]);
    assert([doc.fields[0] setEditedText:@"false"] && [doc.fields[2] setEditedText:@"11aaff"]);
    NSData *expected = Bytes(8,0,0x10,0x81,0,0x1a,3,0x11,0xaa,0xff,0x20,7);
    assert([doc.encodedData isEqualToData:expected]);
    NSArray *fields = doc.fields;
    NSData *incompatible = [@"{\"1\":{\"type\":\"string\"}}" dataUsingEncoding:NSUTF8StringEncoding];
    assert(![doc applyTypeDefinitionsFromJSON:incompatible] && doc.fields == fields);
    assert([doc applyTypeDefinitionsFromJSON:defs] && [doc.encodedData isEqualToData:expected]);
    assert([doc.fields[0].text isEqual:@"false"] && [doc.fields[3].title isEqual:@"#4"]);

    // An edited packed field can grow, while invalid and mismatched typedefs
    // leave the original wire representation intact.
    NSData *packed = Bytes(0x0a,2,1,4,0x15,0,0,0xc0,0x3f);
    WQProtobuf *packedDoc = [WQProtobuf documentWithData:packed];
    NSData *packedDefs = [@"{\"typedef\":{\"1\":{\"type\":\"packed_sint\"},\"2\":{\"type\":\"float\"}}}"
        dataUsingEncoding:NSUTF8StringEncoding];
    assert([packedDoc applyTypeDefinitionsFromJSON:packedDefs]);
    assert([packedDoc.fields[0].text isEqual:@"-1, 2"] && [packedDoc.fields[1].text isEqual:@"1.5"]);
    assert([packedDoc.fields[0] setEditedText:@"-2, 64"] && [packedDoc.fields[1] setEditedText:@"2.5"]);
    assert([packedDoc.encodedData isEqualToData:Bytes(0x0a,3,3,0x80,1,0x15,0,0,0x20,0x40)]);
}

static void testProtobufAgainstOracle(const char *path)
{
    NSData *fixture = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path]];
    assert(fixture);
    NSDictionary *test = [NSJSONSerialization JSONObjectWithData:fixture options:0 error:NULL];
    NSData *frame = [[NSData alloc] initWithBase64EncodedString:test[@"initial"] options:0];
    NSData *expected = [[NSData alloc] initWithBase64EncodedString:test[@"expected"] options:0];
    WQProtobuf *doc = [WQProtobuf documentWithData:frame];
    assert(doc && expected && [doc applyTypeDefinitionsFromJSON:fixture]);
    assert([doc.encodedData isEqualToData:frame]);
    assert([doc.fields[0].title isEqual:@"delta (#1)"]);
    assert([doc.fields[0] setEditedText:@"-64"] && [doc.fields[1].children[0] setEditedText:@"longer"]);
    assert([doc.fields[2] setEditedText:@"-2, 64"] && [doc.fields[3] setEditedText:@"2.5"]);
    assert([doc.encodedData isEqualToData:expected]);

    WQBase64Document *base64 = [WQBase64Document documentWithData:[frame base64EncodedDataWithOptions:0]];
    id<WQEditableField> record = base64.fields.firstObject;
    WQProtobuf *nested = record.protobufPayload;
    assert([nested applyTypeDefinitionsFromJSON:fixture]);
    assert([nested.fields[0] setEditedText:@"-64"] && [nested.fields[1].children[0] setEditedText:@"longer"]);
    assert([nested.fields[2] setEditedText:@"-2, 64"] && [nested.fields[3] setEditedText:@"2.5"]);
    assert([base64.encodedData isEqualToData:[expected base64EncodedDataWithOptions:0]]);
}

static void appendProperty(NSMutableData *data, uint8_t tag, NSData *value)
{
    assert(value.length < 128);
    uint8_t prefix[] = {tag, (uint8_t)value.length};
    [data appendBytes:prefix length:sizeof(prefix)];
    [data appendData:value];
}

static void appendConfiguration(NSMutableData *data, uint8_t type, NSData *value, NSString *component, NSString *name)
{
    NSMutableData *record = [NSMutableData data];
    appendProperty(record, type, value);
    appendProperty(record, 0x2a, [component dataUsingEncoding:NSUTF8StringEncoding]);
    appendProperty(record, 0x32, [name dataUsingEncoding:NSUTF8StringEncoding]);
    // Group ID and a field absent from the public schema.
    [record appendData:Bytes(0x40,0x91,1,0x48,0x95,1)];
    appendProperty(data, 0x0a, record);
}

static NSData *configurationFixture(BOOL toggled)
{
    NSMutableData *data = [NSMutableData data];
    appendConfiguration(data, 0x0a, toggled ? Bytes(8,1) : NSData.data, @"core", @"visible");
    appendConfiguration(data, 0x0a, toggled ? NSData.data : Bytes(8,1), @"server", @"visible");
    appendConfiguration(data, 0x12, Bytes(8,0x3c), @"core", @"duration");
    appendConfiguration(data, 0x1a, Bytes(0x0a,5,'W','h','i','t','e'), @"core", @"theme");
    // Root timestamp, assignment identifier and an unknown root field.
    [data appendData:Bytes(0x10,0x81,0x01,0x1a,1,'x',0x52,1,'v')];
    return data;
}

static void testConfigurationPresentation(void)
{
    NSData *data = configurationFixture(NO);
    assert(detect(data, @"txt") == WQOpenProtobuf);
    WQProtobuf *doc = [WQProtobuf documentWithData:data];
    assert(doc.configurationFields.count == 4 && [doc.encodedData isEqual:data]);
    NSArray<id<WQEditableField>> *fields = doc.configurationFields;
    assert([fields[0].title isEqual:@"visible"] && [fields[0].kind isEqual:@"Boolean"]);
    assert([fields[0].text isEqual:@"false"] && [fields[1].text isEqual:@"true"]);
    assert(!fields[0].children && [fields[1] rowContext] && [[fields[0] rowContext] isEqual:@"core"]);
    assert([fields[2].kind isEqual:@"Number"] && [fields[2].text isEqual:@"60"]);
    assert([fields[3].kind isEqual:@"String"] && [fields[3].text isEqual:@"White"]);
    assert(![fields[2] setEditedText:@"2147483648"] && ![fields[0] setEditedText:@"1"]);
    assert([fields[0] setEditedText:@"true"] && [fields[1] setEditedText:@"false"]);
    NSData *expected = configurationFixture(YES);
    assert([doc.encodedData isEqual:expected]);
    WQProtobuf *reopened = [WQProtobuf documentWithData:doc.encodedData];
    assert([reopened.configurationFields[0].text isEqual:@"true"]);
    assert([reopened.configurationFields[1].text isEqual:@"false"]);

    WQRowCursor *cursor = [WQRowCursor new];
    WQWalkFrame *frame = [WQWalkFrame new];
    frame.items = fields;
    cursor.stack = [NSMutableArray arrayWithObject:frame];
    cursor.query = @"server";
    NSMutableArray *matches = [NSMutableArray array], *levels = [NSMutableArray array];
    [cursor readPage:matches levels:levels operation:[NSOperation new]];
    assert([matches isEqual:@[fields[1]]] && [levels isEqual:@[@0]]);

    assert([fields[0] setEditedText:@"false"] && [fields[1] setEditedText:@"true"]);
    assert([doc.encodedData isEqual:data]);
    assert([fields[2] setEditedText:@"-30"] && [fields[3] setEditedText:@"A longer value"]);
    reopened = [WQProtobuf documentWithData:doc.encodedData];
    assert([reopened.configurationFields[2].text isEqual:@"-30"]);
    assert([reopened.configurationFields[3].text isEqual:@"A longer value"]);
    assert([WQProtobuf documentWithData:Bytes(0x0a,0x07,'{','"','x','"',':','0','}',0x10,2)].configurationFields == nil);
    assert([WQProtobuf documentWithData:Bytes(0x08,1)].configurationFields == nil);
}

static void appendMapEntry(NSMutableData *map, NSString *key, NSData *scalar)
{
    NSMutableData *entry = [NSMutableData data];
    appendProperty(entry, 10, [key dataUsingEncoding:NSUTF8StringEncoding]);
    appendProperty(entry, 18, scalar);
    appendProperty(map, 10, entry);
}

static void testProductMap(void)
{
    NSMutableData *map = [NSMutableData data];
    appendMapEntry(map, @"sample", Bytes(24,1));
    appendMapEntry(map, @"toggled", Bytes(16,0));
    appendMapEntry(map, @"label", Bytes(34,1,'A'));
    NSData *metadata = Bytes(18,1,'v',34,1,'u');
    [map appendData:metadata];
    WQProtobuf *doc = [WQProtobuf documentWithData:map];
    NSArray<id<WQEditableField>> *rows = doc.configurationFields;
    assert(rows.count == 3 && [rows[0].kind isEqual:@"Number"] && [rows[0].text isEqual:@"1"]);
    assert([rows[1].title isEqual:@"toggled"] && [rows[1].text isEqual:@"false"]);
    assert([rows[2].text isEqual:@"A"] && [doc.encodedData isEqual:map]);
    assert([rows[1] setEditedText:@"true"] && [rows[2] setEditedText:@"longer"]);
    NSMutableData *expected = [NSMutableData data];
    appendMapEntry(expected, @"sample", Bytes(24,1));
    appendMapEntry(expected, @"toggled", Bytes(16,1));
    appendMapEntry(expected, @"label", Bytes(34,6,'l','o','n','g','e','r'));
    [expected appendData:metadata];
    assert([expected isEqual:doc.encodedData]);
    WQProtobuf *reopened = [WQProtobuf documentWithData:doc.encodedData];
    assert([reopened.configurationFields[1].text isEqual:@"true"]);
    assert([reopened.configurationFields[2].text isEqual:@"longer"]);
    assert([rows[1] setEditedText:@"false"] && [rows[2] setEditedText:@"A"]);
    assert([doc.encodedData isEqual:map]);
    assert(![rows[0] setEditedText:@"true"] && ![rows[1] setEditedText:@"1"]);
    WQBase64Document *wrapped = [WQBase64Document documentWithData:[map base64EncodedDataWithOptions:0]];
    id<WQEditableField> outer = wrapped.fields.firstObject;
    assert([outer.children count] == 3 && [outer.children[1] setEditedText:@"true"]);
    NSData *decoded = [[NSData alloc] initWithBase64EncodedData:wrapped.encodedData options:0];
    assert([[WQProtobuf documentWithData:decoded].configurationFields[1].text isEqual:@"true"]);

    NSMutableData *damaged = [map mutableCopy];
    NSUInteger trailer = damaged.length - metadata.length;
    [damaged replaceBytesInRange:NSMakeRange(trailer, 0) withBytes:(uint8_t[]){10,255,0} length:3];
    WQProtobuf *preview = [WQProtobuf productMapPreviewWithData:damaged];
    assert(preview.recoveredPreview && preview.configurationFields.count == 5);
    assert(!preview.encodedData && ![preview.configurationFields[0] setEditedText:@"0"]);
    assert(detect(damaged, @"txt") == WQOpenProtobuf);

    // Product State's typed String row must expose and save the nested wire
    // value through the original Base64 carrier and both Protobuf envelopes.
    NSData *wire = Bytes(10, 12, 10, 6, 's','a','m','p','l','e', 18, 2, 24, 1);
    NSMutableData *scalar = [NSMutableData data];
    appendProperty(scalar, 34, [wire base64EncodedDataWithOptions:0]);
    NSMutableData *nestedMap = [NSMutableData data];
    appendMapEntry(nestedMap, @"feature", scalar);
    NSMutableData *jsonWrapper = [NSMutableData data];
    NSData *json = [@"{\"enabled\":true}" dataUsingEncoding:NSUTF8StringEncoding];
    appendProperty(jsonWrapper, 34, [json base64EncodedDataWithOptions:0]);
    appendMapEntry(nestedMap, @"json", jsonWrapper);
    [nestedMap appendData:metadata];
    WQProtobuf *nestedDoc = [WQProtobuf documentWithData:nestedMap];
    id<WQEditableField> feature = nestedDoc.configurationFields.firstObject;
    id<WQEditableField> entry = feature.children.firstObject;
    id<WQEditableField> number = entry.children.firstObject;
    id<WQEditableField> jsonRow = nestedDoc.configurationFields.lastObject;
    id<WQEditableField> toggle = jsonRow.children.firstObject;
    assert([feature.kind isEqual:@"Base64 Protobuf"] && [entry.title isEqual:@"sample"]);
    assert([number.text isEqual:@"1"] && [nestedDoc.encodedData isEqual:nestedMap]);
    assert([toggle.kind isEqual:@"Boolean"] && [toggle.text isEqual:@"true"]);
    assert([number setEditedText:@"128"] && [toggle setEditedText:@"false"]);
    WQProtobuf *saved = [WQProtobuf documentWithData:nestedDoc.encodedData];
    feature = saved.configurationFields.firstObject;
    entry = feature.children.firstObject;
    assert([[entry.children.firstObject text] isEqual:@"128"]);
    jsonRow = saved.configurationFields.lastObject;
    assert([[jsonRow.children.firstObject text] isEqual:@"false"]);
    assert([number setEditedText:@"1"] && [toggle setEditedText:@"true"] &&
           [nestedDoc.encodedData isEqual:nestedMap]);
}

static void testExpandedRows(void)
{
    NSData *source = [@"{\"settings\":{\"enabled\":false,\"items\":[1,2]},\"tail\":9}"
        dataUsingEncoding:NSUTF8StringEncoding];
    WQJSONDocument *doc = [WQJSONDocument documentWithData:source];
    WQWalkFrame *root = [WQWalkFrame new];
    root.items = doc.fields;
    WQRowCursor *cursor = [WQRowCursor new];
    cursor.stack = [NSMutableArray arrayWithObject:root];
    cursor.pageSize = 3;
    NSMutableArray<id<WQEditableField>> *rows = [NSMutableArray array];
    NSMutableArray *levels = [NSMutableArray array];
    NSOperation *op = [NSOperation new];
    [cursor readPage:rows levels:levels operation:op];
    assert(([[rows valueForKey:@"title"] isEqual:@[@"settings", @"enabled", @"items"]]));
    assert(([levels isEqual:@[@0, @1, @1]]) && cursor.stack.count);
    assert([rows[1] setEditedText:@"true"]);
    [rows removeAllObjects];
    [levels removeAllObjects];
    [cursor readPage:rows levels:levels operation:op];
    assert(([[rows valueForKey:@"title"] isEqual:@[@"[0]", @"[1]", @"tail"]]));
    assert(([levels isEqual:@[@2, @2, @0]]) && !cursor.stack.count);

    root = [WQWalkFrame new];
    root.items = doc.fields;
    cursor.stack = [NSMutableArray arrayWithObject:root];
    cursor.query = @"enabled";
    [rows removeAllObjects];
    [levels removeAllObjects];
    [cursor readPage:rows levels:levels operation:op];
    assert(([[rows valueForKey:@"title"] isEqual:@[@"settings", @"enabled"]]));
    assert([rows[1].text isEqual:@"true"]);
    NSData *expected = [@"{\"settings\":{\"enabled\":true,\"items\":[1,2]},\"tail\":9}"
        dataUsingEncoding:NSUTF8StringEncoding];
    assert([doc.encodedData isEqual:expected]);

    root = [WQWalkFrame new];
    root.items = doc.fields;
    cursor.stack = [NSMutableArray arrayWithObject:root];
    cursor.query = @"settings";
    [rows removeAllObjects];
    [levels removeAllObjects];
    [cursor readPage:rows levels:levels operation:op];
    assert(([[rows valueForKey:@"title"] isEqual:@[@"settings", @"enabled", @"items"]]));
    [rows removeAllObjects];
    [levels removeAllObjects];
    [cursor readPage:rows levels:levels operation:op];
    assert(([[rows valueForKey:@"title"] isEqual:@[@"[0]", @"[1]"]]));
}

static void testSettingsRecords(void)
{
    NSData *bytes = Bytes(10,10,10,2,10,0,16,6,26,2,16,0,
                         10,11,10,2,10,0,16,11,26,3,24,240,46,
                         10,10,10,2,10,0,16,22,26,2,10,0);
    assert(detect(bytes, @"") == WQOpenProtobuf);
    WQProtobuf *doc = [WQProtobuf documentWithData:bytes];
    NSArray<id<WQEditableField>> *rows = doc.configurationFields;
    assert(rows.count == 3 && [doc.encodedData isEqual:bytes]);
    assert([rows[0].title isEqual:@"ID 6"] && [rows[0].text isEqual:@"false"]);
    assert([rows[1].text isEqual:@"6000"] && [rows[2].text isEqual:@""]);
    assert([rows[0] setEditedText:@"true"]);
    NSMutableData *expected = [bytes mutableCopy];
    ((uint8_t *)expected.mutableBytes)[11] = 1;
    assert([doc.encodedData isEqual:expected]);
    WQProtobuf *reopened = [WQProtobuf documentWithData:doc.encodedData];
    assert([reopened.configurationFields[0].text isEqual:@"true"]);
    assert(![rows[0] setEditedText:@"1"] && [rows[0] setEditedText:@"false"]);
    assert([doc.encodedData isEqual:bytes]);
}

static void testWebKitCache(void)
{
    // Synthetic v18 cache metadata with a UTF-16LE URL and an external body.
    NSString *fixture =
        @"EgAAAAwAAAABZXhhbXBsZS50ZXN0CAAAAAFSZXNvdXJjZR0AAAAAaAB0AHQAcABzADoALwAvAGUAeABh"
        @"AG0AcABsAGUALgB0AGUAcwB0AC8AcgBlAHMAbwB1AHIAYwBlAP////8AAAAAAAAAAAAAAAAAAAAAAAAA"
        @"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIIAAAAAAAAAAAAA"
        @"AAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAADkSwfxu/u/WE4yybuD+937upSungAdAAAAAWh0dHBzOi8v"
        @"ZXhhbXBsZS50ZXN0L3Jlc291cmNlCgAAAAF0ZXh0L3BsYWluBAAAAAAAAAAFAAAAAXV0Zi04AgAAAAFP"
        @"SwgAAAABSFRUUC8zLjABAAAAAAAAAAwAAAABQ29udGVudC1UeXBlCgAAAAF0ZXh0L3BsYWluyAA=";
    NSData *bytes = [[NSData alloc] initWithBase64EncodedString:fixture options:0];
    assert(detect(bytes, @"") == WQOpenInspect);
    WQBinaryInspector *doc = [WQBinaryInspector documentWithData:bytes];
    assert(doc.webKitCacheRecord && !doc.encodedData);
    NSArray<id<WQEditableField>> *rows = doc.fields;
    assert([rows[2].text isEqual:@"https://example.test/resource"]);
    assert([rows.lastObject.title isEqual:@"Content-Type"] && [rows.lastObject.text isEqual:@"text/plain"]);
    NSMutableData *changed = [bytes mutableCopy];
    ((uint8_t *)changed.mutableBytes)[9] ^= 1;
    assert(![WQBinaryInspector documentWithData:changed]);
    assert(![WQBinaryInspector documentWithData:[bytes subdataWithRange:NSMakeRange(0, bytes.length - 1)]]);
}

static void testReadOnlyInspectors(void)
{
    // Minimal cookie page, one record with four terminated strings.
    NSMutableData *cookie = [Bytes('c','o','o','k', 0,0,0,1, 0,0,0,80,
                                    0,0,1,0, 1,0,0,0, 16,0,0,0, 0,0,0,0) mutableCopy];
    NSUInteger recordOffset = cookie.length;
    [cookie increaseLengthBy:56];
    uint8_t *bytes = cookie.mutableBytes;
    bytes[recordOffset] = 64;
    for (NSUInteger i = 0; i < 4; i++) bytes[recordOffset + 16 + 4*i] = (uint8_t)(56 + 2*i);
    [cookie appendData:Bytes('d',0,'n',0,'/',0,'v',0)];
    WQBinaryInspector *cookieDoc = [WQBinaryInspector documentWithData:cookie];
    id<WQEditableField> pages = cookieDoc.fields.lastObject;
    id<WQEditableField> page = pages.children.firstObject;
    id<WQEditableField> record = page.children.firstObject;
    id<WQEditableField> value = record.children.lastObject;
    assert([value.text isEqual:@"v"] && !cookieDoc.encodedData);
    ((uint8_t *)cookie.mutableBytes)[recordOffset + 16] = 64;
    assert(![WQBinaryInspector documentWithData:cookie]);

    // The LMDB view lists physical metadata and never attempts a rewrite.
    NSMutableData *lmdb = [NSMutableData dataWithLength:1024];
    bytes = lmdb.mutableBytes;
    for (NSUInteger pageOffset = 0; pageOffset < 1024; pageOffset += 512) {
        bytes[pageOffset] = (uint8_t)(pageOffset / 512);
        memcpy(bytes + pageOffset + 16, "\xde\xc0\xef\xbe", 4);
        bytes[pageOffset + 41] = 2;
    }
    WQBinaryInspector *lmdbDoc = [WQBinaryInspector documentWithData:lmdb];
    assert(lmdbDoc.fields.count == 4 && !lmdbDoc.encodedData);
    [lmdb setLength:600];
    assert(![WQBinaryInspector documentWithData:lmdb]);

    NSMutableData *hermes = [Bytes(0xc6,0x1f,0xbc,0x03,0xc1,0x03,0x19,0x1f, 96,0,0,0) mutableCopy];
    [hermes setLength:60];
    bytes = hermes.mutableBytes;
    bytes[32] = 60;
    bytes[40] = 1;
    WQBinaryInspector *hermesDoc = [WQBinaryInspector documentWithData:hermes];
    assert(hermesDoc.fields.count == 9 && !hermesDoc.encodedData);
    [hermes setLength:59];
    assert(![WQBinaryInspector documentWithData:hermes]);

    NSData *program = Bytes(16,0,0,0,'E','T','1','2', 6,0,8,0,4,0,0,0,8,0,0,0,123,0,0,0);
    WQBinaryInspector *programDoc = [WQBinaryInspector documentWithData:program];
    assert(programDoc.fields.count == 6 && !programDoc.encodedData);
}
static void testLargeJSONTextEditing(void)
{
    NSString *filler = [@"" stringByPaddingToLength:5 * 1024 * 1024 withString:@"x" startingAtIndex:0];
    NSString *source = [NSString stringWithFormat:@"{\"x\":\"%@\",\r\n\"tag\":18446744073709551616,\"tag\":true}\n", filler];
    NSMutableArray<NSString *> *pages = WQTextPages(source, 8192);
    assert(pages.count > 512);
    for (NSString *page in pages) assert(page.length <= 8192);
    NSData *data = WQJSONTextCandidate(pages, YES, NULL);
    assert(data.length > 4 * 1024 * 1024 && WQJSONHasBOM(data));
    assert(detect(data, @"bin") == WQOpenJSON);
    NSString *reason = nil;
    assert(!WQJSONTextCandidate(@[@"{\"tag\":", @"}"], NO, &reason) && [reason containsString:@"byte"]);
    assert(detect([@"{\"tag\":}" dataUsingEncoding:NSUTF8StringEncoding], @"json") == WQOpenJSONText);
    NSString *indented = [[@"" stringByPaddingToLength:5000 withString:@" " startingAtIndex:0] stringByAppendingString:@"[]"];
    assert(detect([indented dataUsingEncoding:NSUTF8StringEncoding], @"data") == WQOpenJSON);
    NSUInteger page = 0, offset = 0;
    NSRange range = NSMakeRange(0, 0);
    assert(WQFindInTextPages(pages, @"18446744073709551616", 0, 0, &page, &range, nil));
    assert(page == pages.count - 1 && [pages[page] rangeOfString:@"18446744073709551616"].location == range.location);
    pages[page] = [pages[page] stringByReplacingOccurrencesOfString:@"true" withString:@"false"];
    NSData *candidate = WQJSONTextCandidate(pages, YES, &reason);
    NSString *expected = [@"\uFEFF" stringByAppendingString:[source stringByReplacingOccurrencesOfString:@"true" withString:@"false"]];
    assert([candidate isEqualToData:[expected dataUsingEncoding:NSUTF8StringEncoding]]);
    assert(detect(candidate, @"json") == WQOpenJSON);
    assert(WQFindInTextPages(@[@"zznee", @"dle!"], @"needle", 1, 0, &page, &range, nil));
    assert(page == 0 && NSEqualRanges(range, NSMakeRange(2, 3)));
    assert(WQFindTextLine(@[@"one\r", @"\ntwo\nthree"], 2, &page, &offset) && page == 1 && offset == 1);
    assert(WQFindTextLine(@[@"one\r", @"\ntwo\nthree"], 3, &page, &offset) && page == 1 && offset == 5);
    assert(!WQFindTextLine(@[@"one"], 2, &page, &offset));
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
        testContentRoutingAndWrappers();
        testMisleadingExtensionsAndLiteralSearch();
        testCoreServicesStore();
        testNestedBinaryCarriers();
        testLargeJSONTextEditing();
        testProtobufTypeDefinitions();
        testConfigurationPresentation();
        testProductMap();
        testExpandedRows();
        testSettingsRecords();
        testWebKitCache();
        testReadOnlyInspectors();
        if (argc > 1) testProtobufAgainstOracle(argv[1]);
        NSData *input = Bytes(0x08,0x81,0x00, 0x12,0x05,0x0a,0x03,'o','l','d', 0x1b,0x08,0x01,0x1c);
        WQProtobuf *pb = [WQProtobuf documentWithData:input];
        assert([pb.encodedData isEqual:input]);
        WQProtoField *leaf = pb.fields[1].children[0];
        assert([leaf.text isEqual:@"old"]);
        assert([leaf setEditedText:@"longer"]);
        NSData *edited = Bytes(0x08,0x81,0x00, 0x12,0x08,0x0a,0x06,'l','o','n','g','e','r', 0x1b,0x08,0x01,0x1c);
        assert([pb.encodedData isEqual:edited]);
        assert([leaf setEditedText:@"old"]);
        assert([pb.encodedData isEqual:input]);
        assert(![pb.fields[0] setEditedText:@"18446744073709551616"]);
        assert([pb.fields[0] setEditedText:@"18446744073709551615"]);
        assert([[[WQProtobuf documentWithData:pb.encodedData].fields[0] text] isEqual:@"18446744073709551615"]);
        assert(![WQProtobuf documentWithData:Bytes(0x0a,0x08,'a')]);
        assert(![WQProtobuf documentWithData:Bytes(0x0b,0x14)]);
        assert(![WQProtobuf documentWithData:Bytes(0x80)]);

        NSString *s = @" { \"id\":18446744073709551615, \"id\":1e2,\"v\":\"eyJhIjp0cnVlfQ==\",\"nested\":\"{\\\"x\\\":1}\" }\n";
        NSData *original = [s dataUsingEncoding:NSUTF8StringEncoding];
        WQJSONDocument *doc = [WQJSONDocument documentWithData:original];
        assert(doc.fields.count == 4 && [doc.encodedData isEqual:original]);
        id<WQEditableField> wrappedParent = doc.fields[2];
        id<WQEditableField> field = wrappedParent.children[0];
        assert([field.title isEqual:@"a"] && [field.text isEqual:@"true"]);
        assert(![field setEditedText:@"tru"]);
        assert([field setEditedText:@"false"]);
        id<WQEditableField> embeddedParent = doc.fields[3];
        id<WQEditableField> embedded = embeddedParent.children[0];
        assert([embedded setEditedText:@"2"]);
        NSString *expected = [[s stringByReplacingOccurrencesOfString:@"eyJhIjp0cnVlfQ==" withString:@"eyJhIjpmYWxzZX0="]
            stringByReplacingOccurrencesOfString:@"x\\\":1" withString:@"x\\\":2"];
        assert([doc.encodedData isEqual:[expected dataUsingEncoding:NSUTF8StringEncoding]]);
        NSMutableData *framed = [NSMutableData dataWithData:Bytes(5,0,0,0,0x0a,3,'o','l','d')];
        [framed setLength:32768];
        WQProtobuf *frame = [WQProtobuf documentWithData:framed];
        assert(frame && [frame.encodedData isEqual:framed]);
        assert([frame.fields[0] setEditedText:@"longer"]);
        NSData *updated = frame.encodedData;
        assert(updated.length == framed.length && ((const uint8_t *)updated.bytes)[0] == 8);
        assert([[[WQProtobuf documentWithData:updated].fields[0] text] isEqual:@"longer"]);

        NSMutableString *large = [NSMutableString stringWithString:@"["];
        for (NSUInteger i = 0; i < 150682; i++) [large appendString:i ? @",1234567890123456789" : @"1234567890123456789"];
        [large appendString:@",\""];
        [large appendString:[@"" stringByPaddingToLength:20 * 1024 * 1024 withString:@"a" startingAtIndex:0]];
        [large appendString:@"\"]"];
        NSData *big = [large dataUsingEncoding:NSUTF8StringEncoding];
        WQJSONDocument *bigDoc = [WQJSONDocument documentWithData:big];
        assert(big.length > 20 * 1024 * 1024 && bigDoc.fields.count == 150683);
        WQWalkFrame *rootFrame = [WQWalkFrame new];
        rootFrame.items = bigDoc.fields;
        WQRowCursor *cursor = [WQRowCursor new];
        cursor.stack = [NSMutableArray arrayWithObject:rootFrame];
        cursor.query = @"1234567890123456789";
        NSMutableArray *hits = [NSMutableArray array], *levels = [NSMutableArray array];
        NSOperation *operation = [NSOperation new];
        [cursor readPage:hits levels:levels operation:operation];
        assert(rootFrame.next == 300 && hits.count == 300);
        [hits removeAllObjects]; [levels removeAllObjects];
        [cursor readPage:hits levels:levels operation:operation];
        id<WQEditableField> nextPage = hits.firstObject;
        assert(rootFrame.next == 600 && [nextPage.title isEqual:@"[300]"]);
        [operation cancel];
        [hits removeAllObjects]; [levels removeAllObjects];
        [cursor readPage:hits levels:levels operation:operation];
        assert(rootFrame.next == 600 && hits.count == 0);
        assert([bigDoc.encodedData isEqual:big]);
        id<WQEditableField> first = bigDoc.fields.firstObject;
        assert([first setEditedText:@"7"]);
        assert([WQJSONDocument documentWithData:bigDoc.encodedData]);
        NSMutableString *spaced = [NSMutableString stringWithString:s];
        [spaced appendString:[@"" stringByPaddingToLength:300000 withString:@" " startingAtIndex:0]];
        WQJSONDocument *indexed = [WQJSONDocument documentWithData:[spaced dataUsingEncoding:NSUTF8StringEncoding]];
        @autoreleasepool {
            id<WQEditableField> outer = indexed.fields[2];
            id<WQEditableField> nested = outer.children[0];
            assert([nested setEditedText:@"false"]);
        }
        NSString *patched = [spaced stringByReplacingOccurrencesOfString:@"eyJhIjp0cnVlfQ==" withString:@"eyJhIjpmYWxzZX0="];
        assert([indexed.encodedData isEqual:[patched dataUsingEncoding:NSUTF8StringEncoding]]);

        // Ordered map with duplicate key and non-string key, nested array,
        // bin8 and signed integer. Preserve all untouched encodings.
        NSData *mp = Bytes(0x83,0xa1,'a',0xc3,0xa1,'a',0xc4,0x02,0,255,0x01,0x92,0xd0,0xff,0xa3,'o','l','d');
        WQMessagePack *mpDoc = [WQMessagePack documentWithData:mp];
        assert(mpDoc.singleContainer && [mpDoc.encodedData isEqual:mp]);
        id<WQEditableField> mpRoot = mpDoc.fields[0];
        id<WQEditableField> mpArray = mpRoot.children[5];
        id<WQEditableField> mpLeaf = mpArray.children[1];
        assert([mpLeaf setEditedText:@"longer"]);
        NSData *mpEdited = Bytes(0x83,0xa1,'a',0xc3,0xa1,'a',0xc4,0x02,0,255,0x01,0x92,0xd0,0xff,0xa6,'l','o','n','g','e','r');
        assert([mpDoc.encodedData isEqual:mpEdited]);
        assert([[WQMessagePack documentWithData:mpEdited].encodedData isEqual:mpEdited]);
        assert(![WQMessagePack documentWithData:Bytes(0x82,0xa1,'a',0xc3)]);
        assert(![WQMessagePack documentWithData:Bytes(0xc1)]);
        WQMessagePack *sequence = [WQMessagePack documentWithData:Bytes(0xc3,0x91,0x01)];
        assert(sequence.fields.count == 2 && !sequence.singleContainer);

        NSData *b64 = [@"b2xk\r\nAP8=\n" dataUsingEncoding:NSUTF8StringEncoding];
        WQBase64Document *records = [WQBase64Document documentWithData:b64];
        assert(records.multipleRecords && [records.encodedData isEqual:b64]);
        id<WQEditableField> rec = records.fields[0];
        assert([rec setEditedText:@"longer"]);
        assert([records.encodedData isEqual:[@"bG9uZ2Vy\r\nAP8=\n" dataUsingEncoding:NSUTF8StringEncoding]]);
        id<WQEditableField> bin = records.fields[1];
        assert([bin setEditedText:@"00ffff"]);
        assert([records.encodedData isEqual:[@"bG9uZ2Vy\r\nAP//\n" dataUsingEncoding:NSUTF8StringEncoding]]);

        NSData *flat=Bytes(16,0,0,0,'F','B','L','P',6,0,8,0,4,0,0,0,8,0,0,0,123,0,0,0);
        assert(WQBinaryInspectorHeader(flat));
        WQBinaryInspector *flatDoc=[WQBinaryInspector documentWithData:flat];
        assert(flatDoc.fields.count==6 && !flatDoc.encodedData);
        assert(![WQBinaryInspector documentWithData:Bytes('c','o','o','k',0,0,0,1)]);
        NSMutableData *table=[NSMutableData data];
        NSData *block=Bytes(0,9,1,'k',1,1,0,0,0,0,0,0,'v',0,0,0,0,1,0,0,0);
        NSMutableData *compressed=[NSMutableData dataWithData:Bytes(21,80)];
        [compressed appendData:block];
        assert(addBlock(table,compressed,1)==0);
        NSData *emptyBlock=Bytes(0,0,0,0,1,0,0,0);
        NSUInteger metaOff=addBlock(table,emptyBlock,0);
        NSData *indexBlock=Bytes(0,1,2,'z',0,23,0,0,0,0,1,0,0,0);
        NSUInteger indexOff=addBlock(table,indexBlock,0),footer=table.length;
        assert(metaOff<128&&indexOff<128);
        uint8_t handles[]={(uint8_t)metaOff,8,(uint8_t)indexOff,(uint8_t)indexBlock.length};
        [table appendBytes:handles length:4];[table setLength:footer+40];
        [table appendData:Bytes(0x57,0xfb,0x80,0x8b,0x24,0x75,0x47,0xdb)];
        assert(WQLevelDBTableFooter(table));
        WQBinaryInspector *sst=[WQBinaryInspector documentWithData:table];
        assert(sst.fields.count==4 && !sst.encodedData);
        ((uint8_t *)table.mutableBytes)[3]^=1;
        assert(![WQBinaryInspector documentWithData:table]);

        NSData *binaryJSON=[@"{\"v\":\"AAECA/8=\",\"plain\":\"true\"}" dataUsingEncoding:NSUTF8StringEncoding];
        WQJSONDocument *binaryDoc=[WQJSONDocument documentWithData:binaryJSON];
        assert(binaryDoc.containsWrappedValues && [binaryDoc.encodedData isEqual:binaryJSON]);
        id<WQEditableField> binaryParent=binaryDoc.fields[0];
        id<WQEditableField> binaryLeaf=binaryParent.children[0];
        assert([binaryLeaf setEditedText:@"00010203ffff"]);
        assert([binaryDoc.encodedData isEqual:[@"{\"v\":\"AAECA///\",\"plain\":\"true\"}" dataUsingEncoding:NSUTF8StringEncoding]]);

        NSString *pageSource = @"abc😀def";
        NSMutableArray<NSString *> *pageParts = WQTextPages(pageSource, 4);
        assert(pageParts.count == 3 && [pageParts[0] isEqual:@"abc"]);
        assert([[pageParts componentsJoinedByString:@""] isEqual:pageSource]);
        pageParts[0] = @"longer";
        assert([[pageParts componentsJoinedByString:@""] isEqual:@"longer😀def"]);

        for (NSString *bad in @[@"[1,]", @"{\"a\":1", @"null more", @"[0,,1]"])
            assert(![WQJSONDocument documentWithData:[bad dataUsingEncoding:NSUTF8StringEncoding]]);
    }
    return 0;
}
