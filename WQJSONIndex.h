// Compact indexes for large UTF-8 JSON documents. Offsets include the BOM.
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#define JSMN_STATIC
#define JSMN_STRICT
#define JSMN_PARENT_LINKS
#include "vendor/jsmn/jsmn.h"

typedef struct {
    jsmntok_t *tokens;
    int *childBase, *children;
    int count, values;
} WQJSONIndex;

static inline void WQFreeIndex(WQJSONIndex *x) {
    free(x->tokens);
    free(x->childBase);
    free(x->children);
    *x = (WQJSONIndex){0};
}
static inline int WQTokenStart(jsmntok_t t) { return t.start - (t.type == JSMN_STRING); }
static inline int WQTokenEnd(jsmntok_t t) { return t.end + (t.type == JSMN_STRING); }
static inline size_t WQSkipJSONSpace(const char *s, size_t n, size_t p) {
    while (p < n && (s[p]==' ' || s[p]=='\n' || s[p]=='\r' || s[p]=='\t')) ++p;
    return p;
}
static inline bool WQJSONDigit(char c) { return c >= '0' && c <= '9'; }
static inline bool WQJSONPrimitive(const char *s, int n) {
    if ((n==4 && (!memcmp(s,"true",4) || !memcmp(s,"null",4))) || (n==5 && !memcmp(s,"false",5))) return true;
    int p = (s[0]=='-');
    if (p==n || !WQJSONDigit(s[p])) return false;
    if (s[p++]!='0') while (p<n && WQJSONDigit(s[p])) ++p;
    if (p<n && s[p]=='.') {
        if (++p==n || !WQJSONDigit(s[p])) return false;
        while (p<n && WQJSONDigit(s[p])) ++p;
    }
    if (p<n && (s[p]=='e' || s[p]=='E')) {
        ++p;
        if (p<n && (s[p]=='+' || s[p]=='-')) ++p;
        if (p==n || !WQJSONDigit(s[p])) return false;
        while (p<n && WQJSONDigit(s[p])) ++p;
    }
    return p==n;
}
static inline int WQJSONHex4(const char *s) {
    int value=0;
    for (int j=0; j<4; ++j) {
        char c=s[j];
        int digit = WQJSONDigit(c) ? c-'0' : c>='a' && c<='f' ? c-'a'+10 : c>='A' && c<='F' ? c-'A'+10 : -1;
        if (digit<0) return -1;
        value=(value<<4)|digit;
    }
    return value;
}
// jsmn validates escape spelling, but permits raw controls and arbitrary octets.
static inline bool WQJSONStringBytes(const char *s, int n) {
    for (int i=0; i<n;) {
        unsigned c=(unsigned char)s[i++];
        if (c<32) return false;
        if (c=='\\') {
            if (i>=n) return false;
            if (s[i++]!='u') continue;
            if (n-i<4) return false;
            int unit=WQJSONHex4(s+i);
            i+=4;
            if (unit<0 || (unit>=0xdc00 && unit<=0xdfff)) return false;
            if (unit>=0xd800 && unit<=0xdbff) {
                if (n-i<6 || s[i]!='\\' || s[i+1]!='u') return false;
                int low=WQJSONHex4(s+i+2);
                if (low<0xdc00 || low>0xdfff) return false;
                i+=6;
            }
            continue;
        }
        if (c<128) continue;
        int tail = c<0xe0 ? 1 : c<0xf0 ? 2 : 3;
        if (c<0xc2 || c>0xf4 || n-i<tail) return false;
        unsigned second=(unsigned char)s[i];
        if ((c==0xe0 && second<0xa0) || (c==0xed && second>=0xa0) ||
            (c==0xf0 && second<0x90) || (c==0xf4 && second>=0x90)) return false;
        while (tail--) if (((unsigned char)s[i++] & 0xc0)!=0x80) return false;
    }
    return true;
}
typedef struct {
    WQJSONIndex *index;
    const char *s;
    size_t n;
    int token, edge, maxValues;
} WQJSONIndexReader;
static bool WQIndexValue(WQJSONIndexReader *r, int depth) {
    WQJSONIndex *x=r->index;
    if (depth>64 || r->token>=x->count || ++x->values>r->maxValues) return false;
    int id=r->token++;
    jsmntok_t t=x->tokens[id];
    if (t.type==JSMN_STRING) return WQJSONStringBytes(r->s+t.start,t.end-t.start);
    if (t.type==JSMN_PRIMITIVE) return WQJSONPrimitive(r->s+t.start,t.end-t.start);
    bool object=t.type==JSMN_OBJECT;
    int base=r->edge;
    if (t.size>x->count-base) return false;
    x->childBase[id]=base;
    r->edge+=t.size;
    size_t p=(size_t)t.start+1;
    for (int i=0; i<t.size; i++) {
        p=WQSkipJSONSpace(r->s,r->n,p);
        if (i && (p>=r->n || r->s[p++]!=',')) return false;
        p=WQSkipJSONSpace(r->s,r->n,p);
        if (object) {
            if (r->token>=x->count) return false;
            jsmntok_t k=x->tokens[r->token++];
            if (k.type!=JSMN_STRING || (size_t)WQTokenStart(k)!=p || !WQJSONStringBytes(r->s+k.start,k.end-k.start)) return false;
            p=WQSkipJSONSpace(r->s,r->n,WQTokenEnd(k));
            if (p>=r->n || r->s[p++]!=':') return false;
            p=WQSkipJSONSpace(r->s,r->n,p);
        }
        if (r->token>=x->count || (size_t)WQTokenStart(x->tokens[r->token])!=p) return false;
        int child=r->token;
        x->children[base+i]=child;
        if (!WQIndexValue(r,depth+1)) return false;
        p=WQTokenEnd(x->tokens[child]);
    }
    return WQSkipJSONSpace(r->s,r->n,p)==(size_t)t.end-1;
}
static inline bool WQBuildIndex(WQJSONIndex *x, const char *s, size_t n, int maxValues) {
    if (!s || !n || n>64u*1024*1024 || memchr(s,0,n)) return false;
    size_t start=n>=3 && !memcmp(s,"\xef\xbb\xbf",3) ? 3 : 0;
    jsmn_parser parser;
    jsmn_init(&parser);
    parser.pos=(unsigned)start;
    int count=jsmn_parse(&parser,s,n,NULL,0);
    if (count<1 || count>2*maxValues) return false;
    x->tokens=calloc(count,sizeof(*x->tokens));
    x->childBase=calloc(count,sizeof(int));
    x->children=calloc(count,sizeof(int));
    x->count=count;
    jsmn_init(&parser);
    parser.pos=(unsigned)start;
    WQJSONIndexReader r={x,s,n,0,0,maxValues};
    if (x->tokens && x->childBase && x->children &&
        jsmn_parse(&parser,s,n,x->tokens,count)==count &&
        WQSkipJSONSpace(s,n,start)==(size_t)WQTokenStart(x->tokens[0]) &&
        WQIndexValue(&r,0) && r.token==count &&
        WQSkipJSONSpace(s,n,WQTokenEnd(x->tokens[0]))==n) return true;
    WQFreeIndex(x);
    return false;
}
