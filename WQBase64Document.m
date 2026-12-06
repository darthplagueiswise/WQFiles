#import "WQBase64Document.h"
#import "WQMessagePack.h"
#import "WQPlistEditorSupport.h"

@interface WQB64Record : NSObject <WQEditableField>
@property(nonatomic,copy) NSString *title,*kind,*text,*initial,*original,*separator;
@property(nonatomic,strong) NSData *bytes,*replacement;
@property(nonatomic,strong) id<WQFieldDocument> nested;
@property(nonatomic) BOOL url,unpadded,isText;
- (NSString *)encodedLine;
@end
@implementation WQB64Record
- (NSArray *)children { return self.nested.fields; }
- (BOOL)setEditedText:(NSString *)text {
    if(self.nested || text.length > WQPMaxDecodedPayloadBytes*2)return NO;
    if([text isEqual:self.initial]){self.replacement=nil;self.text=self.initial;return YES;}
    NSData *data=nil;
    if(self.isText)data=[text dataUsingEncoding:NSUTF8StringEncoding];
    else {
        if(text.length%2)return NO;
        NSMutableData *hex=[NSMutableData dataWithCapacity:text.length/2];
        for(NSUInteger i=0;i<text.length;i+=2){
            uint8_t v=0;
            for(NSUInteger j=0;j<2;j++){
                unichar c=[text characterAtIndex:i+j];
                unsigned k=c>='0'&&c<='9'?c-'0':c>='a'&&c<='f'?c-'a'+10:c>='A'&&c<='F'?c-'A'+10:16;
                if(k>15)return NO;v=(uint8_t)((v<<4)|k);
            }
            [hex appendBytes:&v length:1];
        }
        data=hex;
    }
    if(!data.length || data.length>WQPMaxDecodedPayloadBytes)return NO;
    self.replacement=data;self.text=text;return YES;
}
- (NSString *)encodedLine {
    NSData *d=self.nested?self.nested.encodedData:self.replacement?:self.bytes;
    if(!d.length || d.length>WQPMaxDecodedPayloadBytes)return nil;
    if([d isEqual:self.bytes])return self.original;
    NSString *s=[d base64EncodedStringWithOptions:0];
    if(self.url)s=[[s stringByReplacingOccurrencesOfString:@"+" withString:@"-"] stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    if(self.unpadded)s=[s stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"="]];
    return s;
}
@end
@implementation WQBase64Document
+ (instancetype)binaryDocumentWithString:(NSString *)value {
    if(value.length<8 || [value rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"=+/-_"]].location==NSNotFound)return nil;
    BOOL url=NO, unpadded=NO;
    NSData *bytes=WQPDecodeBase64(value,&url,&unpadded);
    if(!bytes.length || WQPReadableUTF8(bytes))return nil;
    return [self documentWithData:[value dataUsingEncoding:NSUTF8StringEncoding]];
}
+ (instancetype)documentWithData:(NSData *)data {
    if(!data.length || data.length>4*1024*1024)return nil;
    NSString *source=[[NSString alloc]initWithData:data encoding:NSUTF8StringEncoding];
    if(!source.length)return nil;
    NSMutableArray *records=[NSMutableArray array];NSUInteger p=0;
    while(p<source.length){
        NSUInteger start=p;
        while(p<source.length && [source characterAtIndex:p]!='\n' && [source characterAtIndex:p]!='\r')p++;
        NSString *line=[source substringWithRange:NSMakeRange(start,p-start)];
        NSUInteger sep=p;
        if(p<source.length && [source characterAtIndex:p]=='\r')p++;
        if(p<source.length && [source characterAtIndex:p]=='\n')p++;
        if(!line.length || records.count>=65536 || [line rangeOfCharacterFromSet:NSCharacterSet.whitespaceCharacterSet].location!=NSNotFound)return nil;
        BOOL url=NO,unpadded=NO;NSData *bytes=WQPDecodeBase64(line,&url,&unpadded);
        if(!bytes.length)return nil;
        WQB64Record *r=[WQB64Record new];r.title=[NSString stringWithFormat:@"Record %lu",(unsigned long)records.count+1];r.original=line;
        r.separator=[source substringWithRange:NSMakeRange(sep,p-sep)];r.bytes=bytes;r.url=url;r.unpadded=unpadded;
        NSString *text=WQPReadableUTF8(bytes);
        if(text && WQPIsJSONPayload(bytes)){r.nested=[WQJSONDocument documentWithData:bytes];r.kind=@"Base64 JSON";}
        else if(!text){WQMessagePack *mp=[WQMessagePack documentWithData:bytes];if(mp.singleContainer){r.nested=mp;r.kind=@"Base64 MessagePack";}}
        if(!r.nested){
            r.isText=text!=nil;r.kind=text?@"Base64 UTF-8":@"Base64 binary (hex)";
            if(text)r.text=text;
            else {const uint8_t *b=bytes.bytes;NSMutableString *s=[NSMutableString stringWithCapacity:bytes.length*2];for(NSUInteger i=0;i<bytes.length;i++)[s appendFormat:@"%02x",b[i]];r.text=s;}
        }
        r.initial=r.text;[records addObject:r];
    }
    WQBase64Document *doc=[self new];doc->_fields=records;doc->_multipleRecords=records.count>1;return doc;
}
- (NSData *)encodedData {
    NSMutableString *out=[NSMutableString string];
    for(WQB64Record *r in self.fields){NSString *s=[r encodedLine];if(!s)return nil;[out appendString:s];[out appendString:r.separator];if(out.length>4*1024*1024)return nil;}
    return [out dataUsingEncoding:NSUTF8StringEncoding];
}
@end
