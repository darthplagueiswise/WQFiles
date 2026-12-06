#import "WQProtobuf.h"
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
        for (NSString *bad in @[@"[1,]", @"{\"a\":1", @"null more", @"[0,,1]"])
            assert(![WQJSONDocument documentWithData:[bad dataUsingEncoding:NSUTF8StringEncoding]]);
    }
    return 0;
}
