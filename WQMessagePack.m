#import "WQMessagePack.h"
#import "WQPlistEditorSupport.h"
#import "WQEmbeddedPlist.h"

enum { WQMPMax = 16 * 1024 * 1024, WQMPNodes = 200000, WQMPDepth = 64 };
typedef NS_ENUM(NSUInteger, MPKind) { MPContainer, MPString, MPBinary, MPExt, MPBool, MPInteger, MPBits, MPNil };

static void putBE(NSMutableData *d, uint64_t n, NSUInteger width) {
    for (NSUInteger i = width; i; i--) { uint8_t b = (uint8_t)(n >> ((i-1)*8)); [d appendBytes:&b length:1]; }
}
static BOOL readBE(NSData *d, NSUInteger *p, NSUInteger width, uint64_t *n) {
    if (*p > d.length || width > d.length-*p) return NO;
    const uint8_t *b = d.bytes; *n = 0;
    for (NSUInteger i=0;i<width;i++) *n = (*n<<8) | b[(*p)++];
    return YES;
}
static void marker(NSMutableData *d, uint8_t b) { [d appendBytes:&b length:1]; }

static void appendMPBytes(NSMutableData *data, NSData *value, MPKind type, uint8_t extType)
{
    NSUInteger length = value.length;
    if (type == MPString && length < 32) marker(data, 0xa0 | (uint8_t)length);
    else {
        uint8_t base = type == MPString ? 0xd9 : type == MPBinary ? 0xc4 : 0xc7;
        NSUInteger width = length <= UINT8_MAX ? 1 : length <= UINT16_MAX ? 2 : 4;
        marker(data, base + (width == 1 ? 0 : width == 2 ? 1 : 2));
        putBE(data, length, width);
    }
    if (type == MPExt) marker(data, extType);
    [data appendData:value];
}

@interface WQMPField : NSObject <WQEditableField>
@property(nonatomic,copy) NSString *title, *kind, *text, *initial;
@property(nonatomic,copy) NSArray<WQMPField *> *children;
@property(nonatomic,strong) NSData *source, *replacement;
@property(nonatomic,strong) id<WQFieldDocument> nested;
@property(nonatomic,copy) id (^reencode)(NSData *);
@property(nonatomic) NSRange span;
@property(nonatomic) NSUInteger headerLength;
@property(nonatomic) MPKind type;
@property(nonatomic) BOOL signedValue;
@property(nonatomic) uint8_t extType, code;
@end

@implementation WQMPField
- (BOOL)setEditedText:(NSString *)text {
    if (self.children || self.type == MPNil || text.length > WQMPMax*2) return NO;
    if ([text isEqualToString:self.initial]) { self.replacement = nil; self.text = self.initial; return YES; }
    NSMutableData *d = [NSMutableData data];
    if (self.type == MPBool) {
        if ([text isEqual:@"true"]) marker(d,0xc3); else if ([text isEqual:@"false"]) marker(d,0xc2); else return NO;
    } else if (self.type == MPString || self.type == MPBinary || self.type == MPExt) {
        NSData *v = self.type == MPString ? [text dataUsingEncoding:NSUTF8StringEncoding] : [[NSData alloc] initWithBase64EncodedString:text options:0];
        if (!v || v.length > WQMPMax || (self.type != MPString && ![[v base64EncodedStringWithOptions:0] isEqual:text])) return NO;
        appendMPBytes(d, v, self.type, self.extType);
    } else if (self.type == MPBits) {
        NSUInteger width=self.code==0xca?4:8;
        if (text.length!=2+width*2 || ![text hasPrefix:@"0x"]) return NO;
        uint64_t n=0;
        for(NSUInteger i=2;i<text.length;i++) {
            unichar c=[text characterAtIndex:i]; unsigned k=c>='0'&&c<='9'?c-'0':c>='a'&&c<='f'?c-'a'+10:c>='A'&&c<='F'?c-'A'+10:16;
            if(k>15)return NO; n=(n<<4)|k;
        }
        marker(d,self.code); putBE(d,n,width);
    } else if(self.type==MPInteger) {
        BOOL negative=[text hasPrefix:@"-"];
        if(negative && !self.signedValue)return NO;
        NSUInteger i=negative?1:0;
        if(i==text.length || text.length>21)return NO;
        uint64_t n=0,limit=negative?((uint64_t)INT64_MAX+1):self.signedValue?(uint64_t)INT64_MAX:UINT64_MAX;
        for(;i<text.length;i++){unichar c=[text characterAtIndex:i];if(c<'0'||c>'9'||n>(limit-(c-'0'))/10)return NO;n=n*10+c-'0';}
        if(self.signedValue){marker(d,0xd3);putBE(d,negative?(uint64_t)0-n:n,8);}
        else {marker(d,0xcf);putBE(d,n,8);}
    } else return NO;
    self.replacement=d; self.text=text; return YES;
}
@end

static WQMPField *parseMP(NSData *d, NSUInteger *p, NSString *name, NSUInteger depth, NSUInteger *budget) {
    if(depth>WQMPDepth || !*budget || *p>=d.length)return nil;
    --*budget;
    NSUInteger start=*p; const uint8_t *b=d.bytes; uint8_t c=b[(*p)++];
    WQMPField *f=[WQMPField new]; f.title=name; f.source=d; f.code=c;
    uint64_t n=0; NSUInteger width=0; BOOL map=NO,container=NO,hasLength=NO;
    if(c<=0x7f || c>=0xe0){f.type=MPInteger;f.signedValue=c>=0xe0;n=c>=0xe0?(uint64_t)(int64_t)(int8_t)c:c;}
    else if((c&0xf0)==0x80){map=YES;container=YES;n=c&15;}
    else if((c&0xf0)==0x90){container=YES;n=c&15;}
    else if((c&0xe0)==0xa0){f.type=MPString;n=c&31;}
    else switch(c){
        case 0xc0:f.type=MPNil;break;
        case 0xc2:case 0xc3:f.type=MPBool;break;
        case 0xc4:case 0xc5:case 0xc6:f.type=MPBinary;width=1u<<(c-0xc4);hasLength=YES;break;
        case 0xc7:case 0xc8:case 0xc9:f.type=MPExt;width=1u<<(c-0xc7);hasLength=YES;break;
        case 0xca:case 0xcb:f.type=MPBits;width=c==0xca?4:8;break;
        case 0xcc:case 0xcd:case 0xce:case 0xcf:f.type=MPInteger;width=1u<<(c-0xcc);break;
        case 0xd0:case 0xd1:case 0xd2:case 0xd3:f.type=MPInteger;f.signedValue=YES;width=1u<<(c-0xd0);break;
        case 0xd4:case 0xd5:case 0xd6:case 0xd7:case 0xd8:f.type=MPExt;n=1u<<(c-0xd4);break;
        case 0xd9:case 0xda:case 0xdb:f.type=MPString;width=1u<<(c-0xd9);hasLength=YES;break;
        case 0xdc:case 0xdd:case 0xde:case 0xdf:container=YES;map=c>=0xde;width=(c&1)?4:2;hasLength=YES;break;
        default:return nil;
    }
    if(width && !readBE(d,p,width,&n))return nil;
    if(container){
        if(n>WQMPNodes || n*(map?2:1)>*budget)return nil;
        f.type=MPContainer;f.kind=map?@"Map (ordered key/value pairs)":@"Array";f.headerLength=*p-start;
        NSMutableArray *a=[NSMutableArray array];
        for(NSUInteger i=0;i<(NSUInteger)n*(map?2:1);i++){
            NSString *label=map?[NSString stringWithFormat:@"%@ %lu",i%2?@"Value":@"Key",(unsigned long)i/2]:[NSString stringWithFormat:@"[%lu]",(unsigned long)i];
            WQMPField *child=parseMP(d,p,label,depth+1,budget);if(!child)return nil;[a addObject:child];
        }
        f.children=a;
    }else if(f.type==MPInteger){
        if(f.signedValue && width && width<8 && (n & ((uint64_t)1<<(width*8-1)))) n|=UINT64_MAX<<(width*8);
        f.kind=f.signedValue?@"Signed integer":@"Unsigned integer";
        f.text=f.signedValue?[NSString stringWithFormat:@"%lld",(long long)(int64_t)n]:[NSString stringWithFormat:@"%llu",(unsigned long long)n];
    }else if(f.type==MPBool){f.kind=@"Boolean";f.text=c==0xc3?@"true":@"false";}
    else if(f.type==MPNil){f.kind=@"Nil";f.text=@"null";}
    else if(f.type==MPBits){f.kind=c==0xca?@"Float32 bits":@"Float64 bits";f.text=c==0xca?[NSString stringWithFormat:@"0x%08x",(unsigned)n]:[NSString stringWithFormat:@"0x%016llx",(unsigned long long)n];}
    else{
        if(f.type==MPExt){if(*p>=d.length)return nil;f.extType=b[(*p)++];}
        if(n>d.length-*p)return nil;
        NSData *v=[d subdataWithRange:NSMakeRange(*p,(NSUInteger)n)];*p+=(NSUInteger)n;
        if(f.type==MPString){f.kind=@"UTF-8";f.text=[[NSString alloc]initWithData:v encoding:NSUTF8StringEncoding];if(!f.text)return nil;}
        else {f.kind=f.type==MPExt?[NSString stringWithFormat:@"Extension %d (Base64)",(int)(int8_t)f.extType]:@"Binary (Base64)";f.text=[v base64EncodedStringWithOptions:0];}
        if (f.type == MPString || f.type == MPBinary) {
            id value = f.type == MPString ? (id)f.text : v;
            NSString *kind = nil;
            id (^reencode)(NSData *) = nil;
            f.nested = WQPlistCarrierDocument(value, WQPDecodedPayload(value), &kind, &reencode);
            if (f.nested) {
                f.reencode = reencode;
                f.headerLength = *p - start - v.length;
                f.children = WQPlistCarrierFields(f.nested);
                f.kind = kind;
                f.text = nil;
            }
        }
    }
    (void)hasLength;
    f.initial=f.text;f.span=NSMakeRange(start,*p-start);return f;
}
static BOOL encodeMP(WQMPField *f,NSMutableData *d){
    if(f.replacement)[d appendData:f.replacement];
    else if (f.nested) {
        NSData *encoded = f.nested.encodedData;
        id value = encoded ? f.reencode(encoded) : nil;
        NSData *bytes = f.type == MPString ? [value dataUsingEncoding:NSUTF8StringEncoding] : value;
        if (!bytes || bytes.length > WQMPMax) return NO;
        if (bytes.length == f.span.length - f.headerLength) {
            [d appendData:[f.source subdataWithRange:NSMakeRange(f.span.location, f.headerLength)]];
            [d appendData:bytes];
        } else appendMPBytes(d, bytes, f.type, f.extType);
    }
    else if(f.children){
        [d appendData:[f.source subdataWithRange:NSMakeRange(f.span.location,f.headerLength)]];
        for(WQMPField *c in f.children)if(!encodeMP(c,d))return NO;
    }else [d appendData:[f.source subdataWithRange:f.span]];
    return d.length<=WQMPMax;
}
@implementation WQMessagePack
+ (instancetype)documentWithData:(NSData *)data {
    if(!data.length||data.length>WQMPMax)return nil;
    NSUInteger p=0,budget=WQMPNodes;NSMutableArray *roots=[NSMutableArray array];
    while(p<data.length){
        WQMPField *f=parseMP(data,&p,[NSString stringWithFormat:@"Object %lu",(unsigned long)roots.count],0,&budget);
        if(!f)return nil;[roots addObject:f];
    }
    WQMessagePack *doc=[self new];WQMPField *first=roots.firstObject;
    doc->_singleContainer=roots.count==1 && first.type==MPContainer && first.children.count>0;
    doc->_fields=roots;return doc;
}
- (NSData *)encodedData {
    NSMutableData *d=[NSMutableData data];for(WQMPField *f in self.fields)if(!encodeMP(f,d))return nil;return d;
}
@end
