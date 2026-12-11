#import "WQBinaryInspector.h"
#import "WQPlistEditorSupport.h"
#import "WQCSStore.h"
#import "WQEmbeddedPlist.h"
#import <CommonCrypto/CommonDigest.h>
#include <stdlib.h>

static uint64_t le(const uint8_t *b, NSUInteger w) {
    uint64_t v=0;for(NSUInteger i=0;i<w;i++)v|=(uint64_t)b[i]<<(8*i);return v;
}
static uint32_t be32(const uint8_t *b) { return (uint32_t)b[0]<<24 | (uint32_t)b[1]<<16 | (uint32_t)b[2]<<8 | b[3]; }
static BOOL rangeOK(NSUInteger p, uint64_t n, NSUInteger end) {return p<=end && n<=end-p;}
static BOOL varint(const uint8_t *b,NSUInteger end,NSUInteger *p,uint64_t *v) {
    *v=0;
    for(unsigned shift=0;shift<64 && *p<end;shift+=7){uint8_t c=b[(*p)++];if(shift==63&&c>1)return NO;*v|=(uint64_t)(c&127)<<shift;if(!(c&128))return YES;}
    return NO;
}
static BOOL magic(NSData *d,NSUInteger pos,const char *s,NSUInteger len) {
    return rangeOK(pos,len,d.length) && !memcmp((const uint8_t *)d.bytes+pos,s,len);
}
BOOL WQBinaryInspectorHeader(NSData *d) {
    return magic(d,0,"bdsl",4)||magic(d,0,"cook",4)||magic(d,4,"FBLP",4)||magic(d,4,"ET12",4)||
        magic(d,0,"\xc6\x1f\xbc\x03\xc1\x03\x19\x1f",8)||
        magic(d,16,"\xde\xc0\xef\xbe",4);
}
BOOL WQLevelDBTableFooter(NSData *d) {
    return d.length>=8 && magic(d,d.length-8,"\x57\xfb\x80\x8b\x24\x75\x47\xdb",8);
}

@interface WQInspectionField : NSObject <WQEditableField>
@property(nonatomic,copy) NSString *title,*kind,*text;
@property(nonatomic,copy) NSArray *children;
@end
@implementation WQInspectionField
- (BOOL)setEditedText:(NSString *__unused)text {return NO;}
@end
static WQInspectionField *leaf(NSString *title,NSString *kind,NSString *text) {
    WQInspectionField *f=[WQInspectionField new];f.title=title;f.kind=kind;f.text=text;return f;
}
static WQInspectionField *number(NSString *title,uint64_t v) {
    return leaf(title,@"Unsigned integer",[NSString stringWithFormat:@"%llu",(unsigned long long)v]);
}
static WQInspectionField *offset(NSString *title,uint64_t v) {
    return leaf(title,@"Offset",[NSString stringWithFormat:@"0x%llx",(unsigned long long)v]);
}
static WQInspectionField *group(NSString *title,NSString *kind,NSArray *children) {
    WQInspectionField *f=leaf(title,kind,nil);f.children=children;return f;
}
static WQInspectionField *blob(NSString *title,NSData *bytes) {
    NSString *s=WQPReadableUTF8(bytes);
    return leaf(title,s?@"UTF-8":@"Bytes (Base64)",s?:[bytes base64EncodedStringWithOptions:0]);
}
static NSString *cString(const uint8_t *b,NSUInteger start,NSUInteger end) {
    if(start>=end)return nil;
    const uint8_t *z=memchr(b+start,0,end-start);
    if(!z)return nil;
    return [[NSString alloc]initWithBytes:b+start length:(NSUInteger)(z-(b+start)) encoding:NSUTF8StringEncoding];
}

// The identifier identifies the family; no schema means no reliable
// distinction between scalars, relative offsets, vectors and strings.
static NSArray *flatbuffer(NSData *d) {
    if(d.length<12)return nil;
    const uint8_t *b=d.bytes;NSUInteger root=(NSUInteger)le(b,4);
    if(root<8||!rangeOK(root,4,d.length))return nil;
    int32_t back=(int32_t)le(b+root,4);int64_t vt=(int64_t)root-back;
    if(vt<0||!rangeOK((NSUInteger)vt,4,d.length))return nil;
    NSUInteger vl=(NSUInteger)le(b+vt,2),ol=(NSUInteger)le(b+vt+2,2);
    if(vl<4||(vl&1)||ol<4||!rangeOK((NSUInteger)vt,vl,d.length)||!rangeOK(root,ol,d.length))return nil;
    NSString *idString=[[NSString alloc]initWithBytes:b+4 length:4 encoding:NSASCIIStringEncoding];
    NSMutableArray *slots=[NSMutableArray array];
    for(NSUInteger i=4;i<vl;i+=2) {
        NSUInteger off=(NSUInteger)le(b+vt+i,2);
        if(!off)continue;
        if(off<4||off>=ol)return nil;
        NSString *title=[NSString stringWithFormat:@"Slot %lu",(unsigned long)(i-4)/2];
        NSUInteger pos=root+off;
        NSMutableArray *children=[NSMutableArray arrayWithObjects:offset(@"Object-relative offset",off),offset(@"File offset",pos),nil];
        NSUInteger available=MIN((NSUInteger)8,ol-off);
        [children addObject:blob(@"Raw bytes (overlapping preview)",[d subdataWithRange:NSMakeRange(pos,available)])];
        if(rangeOK(pos,4,root+ol)) {
            uint64_t candidate=le(b+pos,4);
            if(candidate>=4&&candidate<d.length-pos)[children addObject:offset(@"Possible relative target (untyped)",pos+candidate)];
        }
        [slots addObject:group(title,@"Untyped field",children)];
    }
    return @[leaf(@"Format",@"Read only",idString),offset(@"Root table",root),offset(@"VTable",(uint64_t)vt),number(@"VTable bytes",vl),number(@"Root object bytes",ol),group(@"Root slots",@"Schema required for typed interpretation",slots)];
}
static NSArray *hermes(NSData *d) {
    if(d.length<60)return nil;
    const uint8_t *b=d.bytes;
    uint64_t length=le(b+32,4);
    if(length!=d.length || le(b+36,4)>=le(b+40,4))return nil;
    return @[leaf(@"Format",@"Read only",@"Hermes bytecode"),number(@"Version",le(b+8,4)),number(@"File bytes",length),
        number(@"Global code index",le(b+36,4)),number(@"Functions",le(b+40,4)),
        number(@"String kind count",le(b+44,4)),number(@"Identifiers",le(b+48,4)),
        number(@"String count",le(b+52,4)),number(@"Overflow strings",le(b+56,4))];
}
static NSArray *cookies(NSData *d) {
    if(d.length<8)return nil;
    const uint8_t *b=d.bytes;NSUInteger count=be32(b+4);
    if(count>65536||!rangeOK(8,4*count,d.length))return nil;
    NSUInteger pos=8+4*count,total=0;NSMutableArray *pages=[NSMutableArray array];
    for(NSUInteger i=0;i<count;i++){
        NSUInteger n=be32(b+8+4*i);
        if(n<12||!rangeOK(pos,n,d.length)||be32(b+pos)!=0x100)return nil;
        NSUInteger rc=(NSUInteger)le(b+pos+4,4);
        if(rc>65536-total||!rangeOK(8,4*rc+4,n))return nil;
        total+=rc;NSMutableArray *records=[NSMutableArray array];
        NSMutableIndexSet *occupied=[NSMutableIndexSet indexSet];
        for(NSUInteger j=0;j<rc;j++){
            NSUInteger off=(NSUInteger)le(b+pos+8+4*j,4);
            if(off<12+4*rc||!rangeOK(off,56,n))return nil;
            NSUInteger s=pos+off, size=(NSUInteger)le(b+s,4);
            if(size<56||!rangeOK(off,size,n)||[occupied intersectsIndexesInRange:NSMakeRange(off,size)])return nil;
            [occupied addIndexesInRange:NSMakeRange(off,size)];
            NSMutableArray *fields=[NSMutableArray arrayWithObjects:offset(@"Record offset",s),number(@"Record size",size),number(@"Flags",le(b+s+8,4)),nil];
            NSArray *names=@[@"Domain",@"Name",@"Path",@"Value"];
            for(NSUInteger k=0;k<4;k++){
                NSUInteger strOff=(NSUInteger)le(b+s+16+4*k,4);
                if(strOff<56||strOff>=size)return nil;
                NSString *str=cString(b,s+strOff,s+size);
                if(!str)return nil;
                [fields addObject:leaf(names[k],@"UTF-8",str)];
            }
            [records addObject:group([NSString stringWithFormat:@"Cookie %lu",(unsigned long)j+1],@"Record",fields)];
        }
        [pages addObject:group([NSString stringWithFormat:@"Page %lu",(unsigned long)i],@"Cookie records",records)];pos+=n;
    }
    return @[leaf(@"Format",@"Read only",@"Apple BinaryCookies"),number(@"Pages",count),number(@"Records",total),number(@"Trailer bytes",d.length-pos),group(@"Pages",@"Records",pages)];
}
// Physical page inspection, not a transactional LMDB reader. Old and free
// pages may still contain records, so never present these as current state.
static NSArray *lmdb(NSData *d) {
    if(d.length<144)return nil;
    const uint8_t *b=d.bytes;
    NSUInteger pageSize=(NSUInteger)le(b+40,4);
    if(pageSize<512||pageSize>65536||(pageSize&(pageSize-1))||d.length%pageSize||d.length<2*pageSize)return nil;
    if(!magic(d,pageSize+16,"\xde\xc0\xef\xbe",4))return nil;
    NSMutableArray *pages=[NSMutableArray array];NSUInteger pageCount=d.length/pageSize;
    for(NSUInteger i=0;i<pageCount;i++){
        NSUInteger at=i*pageSize;
        uint64_t pageNo=le(b+at,8);NSUInteger flags=(NSUInteger)le(b+at+10,2);
        if(pageNo!=i)continue;
        NSMutableArray *fields=[NSMutableArray arrayWithObjects:offset(@"Offset",at),number(@"Flags",flags),nil];
        if(i<2){
            [fields addObject:number(@"Data version",le(b+at+20,4))];
            [fields addObject:number(@"Map size",le(b+at+32,8))];
            [fields addObject:number(@"Page size",le(b+at+40,4))];
        }else if(flags==2||flags==1){
            NSUInteger lower=(NSUInteger)le(b+at+12,2),upper=(NSUInteger)le(b+at+14,2);
            if(lower>=16&&lower<=upper&&upper<=pageSize&&!(lower&1)){
                NSUInteger n=(lower-16)/2;[fields addObject:number(@"Physical slots",n)];
                NSMutableArray *records=[NSMutableArray array];
                for(NSUInteger j=0;j<n;j++){
                    NSUInteger off=(NSUInteger)le(b+at+16+j*2,2);
                    if(off<upper||!rangeOK(off,8,pageSize))continue;
                    const uint8_t *node=b+at+off;
                    NSUInteger keyLen=(NSUInteger)le(node+6,2),nodeFlags=(NSUInteger)le(node+4,2);
                    if(!rangeOK(off+8,keyLen,pageSize))continue;
                    NSData *key=[d subdataWithRange:NSMakeRange(at+off+8,keyLen)];
                    NSMutableArray *kv=[NSMutableArray arrayWithObject:blob(@"Key",key)];
                    if(flags==1){uint64_t child=le(node,4)|((uint64_t)nodeFlags<<32);[kv addObject:number(@"Child page",child)];}
                    else {
                        NSUInteger vlen=(NSUInteger)le(node,4),vp=off+8+keyLen;
                        [kv addObject:number(@"Value bytes",vlen)];[kv addObject:number(@"Node flags",nodeFlags)];
                        if(!(nodeFlags&7)&&rangeOK(vp,vlen,pageSize))[kv addObject:blob(@"Value",[d subdataWithRange:NSMakeRange(at+vp,vlen)])];
                    }
                    [records addObject:group([NSString stringWithFormat:@"Slot %lu",(unsigned long)j],@"Physical record",kv)];
                }
                [fields addObject:group(@"Slots",@"Physical (may be stale)",records)];
            }
        }
        [pages addObject:group([NSString stringWithFormat:@"Page %lu",(unsigned long)i],i<2?@"Metadata":@"Physical page",fields)];
    }
    return @[leaf(@"Format",@"Read only",@"LMDB physical page inspection; not a live database view"),number(@"Page bytes",pageSize),number(@"Physical pages",pageCount),group(@"Page map",@"May contain obsolete pages",pages)];
}

// LevelDB SSTable: verified physical records. CRC32C includes compression
// byte; Snappy is raw (not framed). No comparator, MANIFEST or log replay.
static uint32_t maskedCRC(const uint8_t *b,NSUInteger n) {
    uint32_t crc=~0u;
    for(NSUInteger i=0;i<n;i++){crc^=b[i];for(unsigned j=0;j<8;j++)crc=(crc>>1)^(0x82f63b78u & (0u-(crc&1u)));}
    crc=~crc;return ((crc>>15)|(crc<<17))+0xa282ead8u;
}
static NSData *snappy(NSData *d) {
    const uint8_t *b=d.bytes;NSUInteger p=0,out=0;uint64_t expected;
    if(!varint(b,d.length,&p,&expected)||expected>16*1024*1024)return nil;
    NSMutableData *dst=[NSMutableData dataWithLength:(NSUInteger)expected];uint8_t *o=dst.mutableBytes;
    while(p<d.length){
        uint8_t c=b[p++];NSUInteger type=c&3;uint64_t len=0,dist=0;
        if(type==0){
            len=c>>2;
            if(len>=60){NSUInteger w=(NSUInteger)len-59;if(!rangeOK(p,w,d.length))return nil;len=le(b+p,w);p+=w;}
            len++;
            if(!rangeOK(p,len,d.length)||!rangeOK(out,len,(NSUInteger)expected))return nil;
            memcpy(o+out,b+p,(NSUInteger)len);p+=(NSUInteger)len;out+=(NSUInteger)len;
        }else{
            NSUInteger w=type==1?1:type==2?2:4;
            if(!rangeOK(p,w,d.length))return nil;
            dist=le(b+p,w);p+=w;
            if(type==1){dist|=(uint64_t)(c&0xe0)<<3;len=4+((c>>2)&7);}else len=1+(c>>2);
            if(!dist||dist>out||!rangeOK(out,len,(NSUInteger)expected))return nil;
            for(NSUInteger i=0;i<(NSUInteger)len;i++){o[out]=o[out-(NSUInteger)dist];out++;}
        }
    }
    return out==expected?dst:nil;
}
static NSData *tableBlock(NSData *d,uint64_t off,uint64_t size,NSUInteger footer) {
    if(off>footer||size>footer-off||footer-off-size<5)return nil;
    const uint8_t *b=(const uint8_t *)d.bytes+(NSUInteger)off;
    if(maskedCRC(b,(NSUInteger)size+1)!=(uint32_t)le(b+size+1,4))return nil;
    NSData *payload=[d subdataWithRange:NSMakeRange((NSUInteger)off,(NSUInteger)size)];
    if(b[size]==0)return payload;
    if(b[size]==1)return snappy(payload);
    return nil;
}
static NSArray<NSArray<NSData *> *> *blockEntries(NSData *d,NSUInteger *budget) {
    if(d.length<8)return nil;
    const uint8_t *b=d.bytes;NSUInteger count=(NSUInteger)le(b+d.length-4,4);
    if(!count||count>(d.length-4)/4)return nil;
    NSUInteger end=d.length-4-4*count,p=0;
    if(le(b+end,4)!=0)return nil;
    NSMutableIndexSet *restarts=[NSMutableIndexSet indexSet];
    for(NSUInteger i=0;i<count;i++){
        NSUInteger off=(NSUInteger)le(b+end+4*i,4);
        if(off>end||(i&&off<=restarts.lastIndex))return nil;
        [restarts addIndex:off];
    }
    NSMutableArray *rows=[NSMutableArray array];NSData *last=[NSData data];
    while(p<end){
        if(!*budget)return nil;--*budget;
        NSUInteger start=p;uint64_t shared,unshared,value;
        if(!varint(b,end,&p,&shared)||!varint(b,end,&p,&unshared)||!varint(b,end,&p,&value)||shared>last.length||
            !rangeOK(p,unshared,end)||!rangeOK(p+(NSUInteger)unshared,value,end))return nil;
        if([restarts containsIndex:start]){if(shared)return nil;[restarts removeIndex:start];}
        NSMutableData *key=[NSMutableData dataWithData:[last subdataWithRange:NSMakeRange(0,(NSUInteger)shared)]];
        [key appendBytes:b+p length:(NSUInteger)unshared];p+=(NSUInteger)unshared;
        NSData *v=[d subdataWithRange:NSMakeRange(p,(NSUInteger)value)];p+=(NSUInteger)value;
        [rows addObject:@[key,v]];last=key;
    }
    if(!end)[restarts removeIndex:0];
    return restarts.count?nil:rows;
}
static NSArray *sstable(NSData *d) {
    if(d.length<48)return nil;
    const uint8_t *b=d.bytes;NSUInteger footer=d.length-48,p=footer;uint64_t mo,ms,io,is;
    if(!varint(b,footer+40,&p,&mo)||!varint(b,footer+40,&p,&ms)||!varint(b,footer+40,&p,&io)||!varint(b,footer+40,&p,&is))return nil;
    NSUInteger budget=200000;
    NSData *meta=tableBlock(d,mo,ms,footer),*idx=tableBlock(d,io,is,footer);
    if(!meta||!idx||!blockEntries(meta,&budget))return nil;
    NSArray<NSArray<NSData *> *> *index=blockEntries(idx,&budget);if(!index)return nil;
    NSMutableArray *blocks=[NSMutableArray array];NSUInteger total=0,expandedBytes=0;
    uint64_t previousEnd=0;
    for(NSArray<NSData *> *entry in index){
        NSData *handle=entry[1];p=0;uint64_t off,size;
        if(!varint(handle.bytes,handle.length,&p,&off)||!varint(handle.bytes,handle.length,&p,&size)||p!=handle.length||off<previousEnd)return nil;
        NSData *raw=tableBlock(d,off,size,footer);if(!raw)return nil;
        previousEnd=off+size+5;
        if(raw.length>64*1024*1024-expandedBytes)return nil;expandedBytes+=raw.length;
        NSArray<NSArray<NSData *> *> *records=blockEntries(raw,&budget);if(!records)return nil;
        NSMutableArray *rows=[NSMutableArray array];
        for(NSArray<NSData *> *record in records){
            NSData *key=record[0],*value=record[1];if(key.length<8)return nil;
            uint64_t sequence=le((const uint8_t *)key.bytes+key.length-8,8);
            NSData *userKey=[key subdataWithRange:NSMakeRange(0,key.length-8)];
            [rows addObject:group([NSString stringWithFormat:@"Entry %lu",(unsigned long)total++],@"Physical internal record",
                @[blob(@"Key",userKey),number(@"Sequence",sequence>>8),number(@"Value type",sequence&255),blob(@"Value",value)])];
        }
        [blocks addObject:group([NSString stringWithFormat:@"Block at 0x%llx",(unsigned long long)off],@"CRC32C verified",rows)];
    }
    return @[leaf(@"Format",@"Read only",@"LevelDB SSTable (physical records, not database state)"),number(@"Data blocks",blocks.count),
        number(@"Internal records",total),group(@"Data blocks",@"CRC32C verified; Snappy supported",blocks)];
}

// WebKit NetworkCache v18. Persistence strings store a code-unit count
// followed by a Latin-1/UTF-16 flag. The metadata checksum includes a salt
// for each serialized type (WebKit WTF Persistence::Encoder).
typedef struct {
    const uint8_t *bytes;
    NSUInteger pos, end;
    CC_SHA1_CTX *checksum;
} WQCacheReader;

enum { WQCacheBool = 3, WQCacheU32 = 11, WQCacheU64 = 13, WQCacheDouble = 29, WQCacheBytes = 101 };

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations" // WebKit's on-disk checksum is SHA-1.
static const uint8_t *cacheTake(WQCacheReader *reader, NSUInteger length, uint32_t salt)
{
    if (!rangeOK(reader->pos, length, reader->end)) return NULL;
    const uint8_t *bytes = reader->bytes + reader->pos;
    reader->pos += length;
    if (reader->checksum) {
        CC_SHA1_Update(reader->checksum, &salt, sizeof(salt));
        if (length) CC_SHA1_Update(reader->checksum, bytes, (CC_LONG)length);
    }
    return bytes;
}

static NSString *cacheString(WQCacheReader *reader)
{
    const uint8_t *length = cacheTake(reader, 4, WQCacheU32);
    if (!length) return nil;
    uint64_t units = le(length, 4);
    if (units == UINT32_MAX) return @"";
    const uint8_t *latin = cacheTake(reader, 1, WQCacheBool);
    if (!latin || *latin > 1) return nil;
    uint64_t size = units * (*latin ? 1 : 2);
    if (!rangeOK(reader->pos, size, reader->end)) return nil;
    const uint8_t *bytes = cacheTake(reader, (NSUInteger)size, WQCacheBytes);
    NSStringEncoding encoding = *latin ? NSISOLatin1StringEncoding : NSUTF16LittleEndianStringEncoding;
    return size ? [[NSString alloc] initWithBytes:bytes length:(NSUInteger)size encoding:encoding] : @"";
}

BOOL WQWebKitCachePrefix(NSData *data)
{
    if (data.length < 4 || le(data.bytes, 4) != 18) return NO;
    WQCacheReader reader = {data.bytes, 4, data.length, NULL};
    return cacheString(&reader) != nil && [cacheString(&reader) isEqual:@"Resource"];
}

static NSArray *webKitCache(NSData *data)
{
    CC_SHA1_CTX checksum;
    CC_SHA1_Init(&checksum);
    WQCacheReader reader = {data.bytes, 0, data.length, &checksum};
    if (!cacheTake(&reader, 4, WQCacheU32)) return nil;
    NSString *domain = cacheString(&reader), *type = cacheString(&reader);
    NSString *url = cacheString(&reader), *range = cacheString(&reader);
    if (!domain || !type || !range || !([url hasPrefix:@"https://"] || [url hasPrefix:@"http://"])) return nil;
    if (!cacheTake(&reader, 20, WQCacheBytes) || !cacheTake(&reader, 20, WQCacheBytes) ||
        !cacheTake(&reader, 8, WQCacheDouble) || !cacheTake(&reader, 20, WQCacheBytes)) return nil;
    const uint8_t *headerSize = cacheTake(&reader, 8, WQCacheU64);
    if (!headerSize || !cacheTake(&reader, 20, WQCacheBytes)) return nil;
    const uint8_t *bodySize = cacheTake(&reader, 8, WQCacheU64);
    const uint8_t *inlineBody = cacheTake(&reader, 1, WQCacheBool);
    if (!bodySize || !inlineBody || *inlineBody > 1) return nil;
    unsigned char expected[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1_Final(expected, &checksum);
    reader.checksum = NULL;
    const uint8_t *actual = cacheTake(&reader, sizeof(expected), WQCacheBytes);
    uint64_t headerBytes = le(headerSize, 8), bodyBytes = le(bodySize, 8);
    if (!actual || memcmp(actual, expected, sizeof(expected)) ||
        !rangeOK(reader.pos, headerBytes, reader.end) ||
        reader.end - reader.pos - headerBytes != (*inlineBody ? bodyBytes : 0)) return nil;

    NSMutableArray *rows = [NSMutableArray arrayWithArray:@[
        leaf(@"Format", @"Read-only format", @"WebKit NetworkCache"),
        leaf(@"Cache partition", @"String", domain),
        leaf(@"URL", @"String", url),
        number(@"Header bytes", headerBytes), number(@"Body bytes", bodyBytes)
    ]];
    if (range.length) [rows addObject:leaf(@"Range", @"String", range)];

    // Response metadata is distinct from the resource body, which can be
    // stored separately. Stop at the validated header boundary.
    reader.end = reader.pos + (NSUInteger)headerBytes;
    const uint8_t *isNull = cacheTake(&reader, 1, 0);
    if (!isNull || *isNull != 0) return rows;
    NSString *responseURL = cacheString(&reader), *mime = cacheString(&reader);
    if (!responseURL || !mime || !cacheTake(&reader, 8, 0)) return rows;
    NSString *encoding = cacheString(&reader), *statusText = cacheString(&reader), *version = cacheString(&reader);
    if (!encoding || !statusText || ![version hasPrefix:@"HTTP/"]) return rows;
    if (![responseURL isEqual:url]) [rows addObject:leaf(@"Response URL", @"String", responseURL)];
    [rows addObject:leaf(@"Media type", @"String", mime)];
    [rows addObject:leaf(@"Encoding", @"String", encoding)];
    [rows addObject:leaf(@"HTTP version", @"String", version)];
    const uint8_t *countBytes = cacheTake(&reader, 8, 0);
    if (!countBytes || le(countBytes, 8) > 1024) return rows;
    NSUInteger count = (NSUInteger)le(countBytes, 8);
    NSMutableArray *headers = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; i++) {
        NSString *name = cacheString(&reader), *value = cacheString(&reader);
        if (!name.length || [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound || !value) return rows;
        [headers addObject:leaf(name, @"String", value)];
    }
    const uint8_t *code = cacheTake(&reader, 2, 0);
    if (!code || le(code, 2) < 100 || le(code, 2) > 599) return rows;
    [rows addObject:number(@"HTTP status", le(code, 2))];
    [rows addObjectsFromArray:headers];
    return rows;
}
#pragma clang diagnostic pop

// The inspector consumes only the file the user opened. It follows the
// catalog and record indexes without opening any paths inside the database.
static int compareCSIDs(const void *left, const void *right)
{
    uint32_t a = ((const WQCSRecord *)left)->id;
    uint32_t b = ((const WQCSRecord *)right)->id;
    return (a > b) - (a < b);
}

static NSString *csString(NSData *data, WQCSRecord record)
{
    const uint8_t *bytes = (const uint8_t *)data.bytes + record.offset + 8;
    if (record.length > 32768 || memchr(bytes, 0, record.length)) return nil;
    return [[NSString alloc] initWithBytes:bytes length:record.length encoding:NSUTF8StringEncoding];
}

// WQRowCursor requests a page at a time. Store fixed-size indexes and decode
// values when the list or its search reaches them.
@interface WQCSStoreRecords : NSArray
- (instancetype)initWithData:(NSData *)data records:(NSData *)records strings:(NSData *)strings table:(NSString *)table;
@end

@implementation WQCSStoreRecords {
    NSData *_data, *_records, *_strings;
    NSString *_table;
}
- (instancetype)initWithData:(NSData *)data records:(NSData *)records strings:(NSData *)strings table:(NSString *)table
{
    if ((self = [super init])) {
        _data = data;
        _records = records;
        _strings = strings;
        _table = [table copy];
    }
    return self;
}
- (NSUInteger)count { return _records.length / sizeof(WQCSRecord); }
- (id)copyWithZone:(NSZone *__unused)zone { return self; }

- (NSString *)stringFromReference:(uint32_t)ref
{
    if (!ref || !_strings.length) return nil;
    WQCSRecord key = { .id = ref };
    const WQCSRecord *record = bsearch(&key, _strings.bytes, _strings.length / sizeof(*record),
                                      sizeof(*record), compareCSIDs);
    return record ? csString(_data, *record) : nil;
}

- (id)objectAtIndex:(NSUInteger)index
{
    if (index >= self.count) [NSException raise:NSRangeException format:@"CSStore row %lu", (unsigned long)index];
    WQCSRecord record = ((const WQCSRecord *)_records.bytes)[index];
    const uint8_t *payload = (const uint8_t *)_data.bytes + record.offset + 8;
    NSString *idText = [NSString stringWithFormat:@"#%u", record.id >> 2];
    if ([_table isEqual:@"<string>"]) {
        NSString *text = csString(_data, record);
        if (text) return leaf(idText, @"UTF-8", text);
    }
    NSString *name = nil, *value = nil;
    if ([_table isEqual:@"Bundle"] && (record.length == 0x250 || record.length == 0x25c)) {
        name = [self stringFromReference:WQCSRead32(payload + 0x0c)];
        NSUInteger display = record.length == 0x25c ? 0x78 : 0x74;
        value = [self stringFromReference:WQCSRead32(payload + display)] ?:
                [self stringFromReference:WQCSRead32(payload + display - 8)];
    } else if ([_table isEqual:@"Plugin"] && (record.length == 0x0f0 || record.length == 0x118 || record.length == 0x120)) {
        NSUInteger identifier = record.length == 0x118 ? 0 : 4;
        name = [self stringFromReference:WQCSRead32(payload + identifier)];
    } else if ([_table isEqual:@"Type"] && record.length == 0x60) {
        name = [self stringFromReference:WQCSRead32(payload + 0x0c)];
    } else if ([_table isEqual:@"PropertyList"] && record.length >= 8 && record.length <= 256 * 1024) {
        NSUInteger skip = record.length >= 12 && !memcmp(payload + 4, "bplist00", 8) ? 4 : 0;
        if (!memcmp(payload + skip, "bplist00", 8)) {
            NSData *bytes = [_data subdataWithRange:NSMakeRange(record.offset + 8 + skip, record.length - skip)];
            WQEmbeddedPlist *plist = [WQEmbeddedPlist documentWithData:bytes];
            if (plist) return group(idText, @"Binary plist", plist.fields);
        }
    }
    NSString *location = [NSString stringWithFormat:@"0x%x · %u B", record.offset, record.length];
    return leaf(name.length ? name : idText, @"Record", value.length ? value : location);
}
@end

static NSArray *coreServicesStore(NSData *data)
{
    WQCSStore store;
    WQCSRecord catalog;
    WQCSMap tables;
    if (!WQCSOpen(data.bytes, data.length, &store, &catalog) || !WQCSOpenMap(store, catalog, &tables)) return nil;
    NSMutableArray<NSString *> *titles = [NSMutableArray array];
    NSMutableArray<NSData *> *indexes = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSData *strings = nil;
    size_t budget = 600000;
    WQCSRecord table;
    while (WQCSNext(&tables, &table, &budget)) {
        if (titles.count == 256 || table.length < 0x48) return nil;
        NSUInteger start = table.offset + 8;
        NSString *title = cString(data.bytes, start, start + 0x30);
        if (!title.length || [seen containsObject:title]) return nil;
        [seen addObject:title];
        WQCSMap entries;
        if (!WQCSOpenMap(store, table, &entries)) return nil;
        NSMutableData *records = [NSMutableData data];
        WQCSRecord record;
        while (WQCSNext(&entries, &record, &budget)) [records appendBytes:&record length:sizeof(record)];
        if (!entries.valid) return nil;
        // Sort by record ID for stable display and indexed string resolution.
        if (records.length) qsort(records.mutableBytes, records.length / sizeof(record), sizeof(record), compareCSIDs);
        if ([title isEqual:@"<string>"]) strings = records;
        [titles addObject:title];
        [indexes addObject:records];
    }
    if (!tables.valid || !titles.count) return nil;

    NSMutableArray *summary = [NSMutableArray array], *groups = [NSMutableArray array];
    for (NSUInteger i = 0; i < titles.count; i++) {
        NSString *title = titles[i];
        NSData *records = indexes[i];
        [summary addObject:number(title, records.length / sizeof(WQCSRecord))];
        if (records.length) {
            NSArray *entries = [[WQCSStoreRecords alloc] initWithData:data records:records strings:strings table:title];
            [groups addObject:group(title, @"Records", entries)];
        }
    }
    NSMutableArray *rows = [NSMutableArray arrayWithArray:@[
        leaf(@"Format", @"Read-only format", @"CoreServicesStore v2"),
        group(@"Catalog", @"Tables", summary)
    ]];
    [rows addObjectsFromArray:groups];
    return rows;
}

@implementation WQBinaryInspector
+ (instancetype)documentWithData:(NSData *)data {
    if(!data.length||data.length>WQInspectorMaxBytes)return nil;
    NSArray *fields=nil;
    if(magic(data,0,"bdsl",4))fields=coreServicesStore(data);
    else if(magic(data,0,"cook",4))fields=cookies(data);
    else if(magic(data,4,"FBLP",4)||magic(data,4,"ET12",4))fields=flatbuffer(data);
    else if(magic(data,0,"\xc6\x1f\xbc\x03\xc1\x03\x19\x1f",8))fields=hermes(data);
    else if(magic(data,16,"\xde\xc0\xef\xbe",4))fields=lmdb(data);
    else if(WQLevelDBTableFooter(data))fields=sstable(data);
    BOOL cache = !fields && WQWebKitCachePrefix(data);
    if (cache) fields = webKitCache(data);
    if(!fields)return nil;
    WQBinaryInspector *doc=[self new];doc->_fields=fields;doc->_webKitCacheRecord=cache;return doc;
}
- (NSData *)encodedData {return nil;}
@end
