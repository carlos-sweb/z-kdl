#include "zkdl.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

int main(void) {
    assert(zkdl_abi_version() == 1);
    printf("z-kdl C-ABI v%u (%s)\n", zkdl_abi_version(), zkdl_version());

    const char *src = "(app)server \"main\" port=8080 tls=#true { worker 4; }\n";
    ZKdlDocument *doc = zkdl_parse(src, strlen(src));
    assert(doc != NULL);
    assert(zkdl_doc_node_count(doc) == 1);

    const ZKdlNode *n = zkdl_doc_node_at(doc, 0);
    assert(n != NULL);

    zkdl_str_t name = zkdl_node_name(n);
    assert(name.len == 6 && memcmp(name.ptr, "server", 6) == 0);

    zkdl_str_t ty = zkdl_node_type(n);
    assert(ty.len == 3 && memcmp(ty.ptr, "app", 3) == 0);

    assert(zkdl_node_arg_count(n) == 1);
    assert(zkdl_node_arg_kind(n, 0) == ZKDL_VAL_STRING);
    zkdl_str_t arg0 = zkdl_node_arg_str(n, 0);
    assert(arg0.len == 4 && memcmp(arg0.ptr, "main", 4) == 0);

    assert(zkdl_node_prop_count(n) == 2);
    assert(zkdl_node_prop_kind(n, 0) == ZKDL_VAL_INTEGER);
    assert(zkdl_node_prop_i64(n, 0) == 8080);
    assert(zkdl_node_prop_kind(n, 1) == ZKDL_VAL_BOOL);
    assert(zkdl_node_prop_bool(n, 1) == true);

    assert(zkdl_node_child_count(n) == 1);
    const ZKdlNode *child = zkdl_node_child_at(n, 0);
    assert(zkdl_node_arg_i64(child, 0) == 4);

    zkdl_str_t out = zkdl_stringify(doc, 4);
    assert(out.len > 0);
    zkdl_string_free(out);
    zkdl_free(doc);

    /* Invalid KDL must return NULL */
    const char *bad = "node true\n";
    assert(zkdl_parse(bad, strlen(bad)) == NULL);

    printf("z-kdl C-ABI assertions OK!\n");
    return 0;
}
