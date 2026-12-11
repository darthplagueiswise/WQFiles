#include "../WQJSONIndex.h"
#include <assert.h>
#include <stdio.h>
static void check(const char *source, bool valid) {
    WQJSONIndex index={0};
    assert(WQBuildIndex(&index,source,strlen(source),500000)==valid);
    WQFreeIndex(&index);
}
int main(void) {
    check("\xef\xbb\xbf  {\"x\":[{},-0.2e+4],\"x\":true}",true);
    check("[\"\\uD83D\\uDE00\",\"é\",null]",true);
    check("[1,]",false);
    check("{\"x\" 1}",false);
    check("{\"x\":1 \"y\":2}",false);
    check("[1 2]",false);
    check("[tru]",false);
    check("[01]",false);
    check("[2e+]",false);
    check("{\"x\":}",false);
    check("[\"\\ud800\"]",false);
    check("[\"\xf4\x90\x80\x80\"]",false);
    check("[\"a\tb\"]",false);
    check("[] extra",false);
    WQJSONIndex index={0};
    const char *s="{\"a\":[1,2],\"b\":{\"c\":[]}}";
    assert(WQBuildIndex(&index,s,strlen(s),6));
    int b=index.children[index.childBase[0]+1];
    assert(index.values==6 && index.tokens[b].type==JSMN_OBJECT);
    int c=index.children[index.childBase[b]];
    assert(index.tokens[c].type==JSMN_ARRAY && index.tokens[c].size==0);
    WQFreeIndex(&index);
    assert(!WQBuildIndex(&index,s,strlen(s),5));
    return 0;
}
