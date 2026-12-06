#import "WQProtobuf.h"
#import "WQMessagePack.h"
#import "WQBase64Document.h"
#import "WQFieldDocument.h"
#import "WQTextRuns.h"
#import <assert.h>

#define Bytes(...) [NSData dataWithBytes:(const uint8_t[]){__VA_ARGS__} length:sizeof((const uint8_t[]){__VA_ARGS__})]

int main(void)
{
    @autoreleasepool {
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
        assert([bigDoc.encodedData isEqual:big]);
        id<WQEditableField> first = bigDoc.fields.firstObject;
        assert([first setEditedText:@"7"]);
        assert([WQJSONDocument documentWithData:bigDoc.encodedData]);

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

        for (NSString *bad in @[@"[1,]", @"{\"a\":1", @"null more", @"[0,,1]"])
            assert(![WQJSONDocument documentWithData:[bad dataUsingEncoding:NSUTF8StringEncoding]]);
    }
    return 0;
}
