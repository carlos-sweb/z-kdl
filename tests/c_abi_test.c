#include "zkdl.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond)                                                               \
    do {                                                                          \
        if (!(cond)) {                                                            \
            fprintf(stderr, "CHECK failed at %s:%d: %s\n", __FILE__, __LINE__, #cond); \
            abort();                                                              \
        }                                                                         \
    } while (0)

int main(void) {
    CHECK(zkdl_abi_version() == 1);
    printf("z-kdl C-ABI v%u (%s)\n", zkdl_abi_version(), zkdl_version());

    const char *src = "(app)server \"main\" port=8080 tls=#true { worker 4; }\n";
    ZKdlDocument *doc = zkdl_parse(src, strlen(src));
    CHECK(doc != NULL);
    CHECK(zkdl_doc_node_count(doc) == 1);

    const ZKdlNode *n = zkdl_doc_node_at(doc, 0);
    CHECK(n != NULL);

    zkdl_str_t name = zkdl_node_name(n);
    CHECK(name.len == 6 && memcmp(name.ptr, "server", 6) == 0);

    zkdl_str_t ty = zkdl_node_type(n);
    CHECK(ty.ptr != NULL && ty.len == 3 && memcmp(ty.ptr, "app", 3) == 0);

    CHECK(zkdl_node_arg_count(n) == 1);
    CHECK(zkdl_node_arg_kind(n, 0) == ZKDL_VAL_STRING);
    zkdl_str_t arg0 = zkdl_node_arg_str(n, 0);
    CHECK(arg0.len == 4 && memcmp(arg0.ptr, "main", 4) == 0);

    CHECK(zkdl_node_prop_count(n) == 2);
    CHECK(zkdl_node_prop_kind(n, 0) == ZKDL_VAL_INTEGER);
    CHECK(zkdl_node_prop_i64(n, 0) == 8080);
    CHECK(zkdl_node_prop_kind(n, 1) == ZKDL_VAL_BOOL);
    CHECK(zkdl_node_prop_bool(n, 1) == true);

    /* O(1) property index lookup */
    CHECK(zkdl_node_prop_index(n, "port", 4) == 0);
    CHECK(zkdl_node_prop_index(n, "tls", 3) == 1);
    CHECK(zkdl_node_prop_index(n, "missing", 7) == ZKDL_INVALID_INDEX);
    CHECK(zkdl_node_prop_index(n, NULL, 4) == ZKDL_INVALID_INDEX);
    CHECK(zkdl_node_prop_index(NULL, "port", 4) == ZKDL_INVALID_INDEX);

    /* Out-of-range and NULL kind sentinels */
    CHECK(zkdl_node_arg_kind(n, 999) == ZKDL_VAL_INVALID);
    CHECK(zkdl_node_arg_kind(NULL, 0) == ZKDL_VAL_INVALID);
    CHECK(zkdl_node_prop_kind(n, 999) == ZKDL_VAL_INVALID);
    CHECK(zkdl_node_prop_kind(NULL, 0) == ZKDL_VAL_INVALID);

    CHECK(zkdl_node_child_count(n) == 1);
    const ZKdlNode *child = zkdl_node_child_at(n, 0);
    CHECK(zkdl_node_arg_i64(child, 0) == 4);

    zkdl_str_t out = zkdl_stringify(doc, 4);
    CHECK(out.ptr != NULL && out.len > 0);
    zkdl_string_free(out);
    zkdl_free(doc);

    /* Empty type annotation ("") vs absent annotation */
    const char *ann_src = "(\"\")tagged (\"\")1 a=(\"\")2; plain 3 b=4\n";
    ZKdlDocument *ann_doc = zkdl_parse(ann_src, strlen(ann_src));
    CHECK(ann_doc != NULL);
    CHECK(zkdl_doc_node_count(ann_doc) == 2);

    const ZKdlNode *tagged = zkdl_doc_node_at(ann_doc, 0);
    const ZKdlNode *plain = zkdl_doc_node_at(ann_doc, 1);

    zkdl_str_t t_node = zkdl_node_type(tagged);
    CHECK(t_node.ptr != NULL && t_node.len == 0);
    zkdl_str_t t_arg = zkdl_node_arg_type(tagged, 0);
    CHECK(t_arg.ptr != NULL && t_arg.len == 0);
    zkdl_str_t t_prop = zkdl_node_prop_type(tagged, 0);
    CHECK(t_prop.ptr != NULL && t_prop.len == 0);

    zkdl_str_t p_node = zkdl_node_type(plain);
    CHECK(p_node.ptr == NULL && p_node.len == 0);
    zkdl_str_t p_arg = zkdl_node_arg_type(plain, 0);
    CHECK(p_arg.ptr == NULL && p_arg.len == 0);
    zkdl_str_t p_prop = zkdl_node_prop_type(plain, 0);
    CHECK(p_prop.ptr == NULL && p_prop.len == 0);

    /* NULL node / out-of-range type queries must return {NULL, 0} */
    CHECK(zkdl_node_type(NULL).ptr == NULL);
    CHECK(zkdl_node_arg_type(plain, 99).ptr == NULL);
    CHECK(zkdl_node_prop_type(plain, 99).ptr == NULL);
    zkdl_free(ann_doc);

    /* zkdl_stringify(NULL, ...) returns {NULL, 0}; valid empty doc returns "\n" */
    zkdl_str_t null_out = zkdl_stringify(NULL, 4);
    CHECK(null_out.ptr == NULL && null_out.len == 0);
    zkdl_string_free(null_out);

    ZKdlDocument *empty_doc = zkdl_parse("", 0);
    CHECK(empty_doc != NULL);
    zkdl_str_t empty_out = zkdl_stringify(empty_doc, 4);
    CHECK(empty_out.ptr != NULL && empty_out.len == 1 && empty_out.ptr[0] == '\n');
    zkdl_string_free(empty_out);
    zkdl_free(empty_doc);

    /* Invalid KDL must return NULL and populate thread-local diagnostic */
    const char *bad = "ok 1\nnode true\n";
    CHECK(zkdl_parse(bad, strlen(bad)) == NULL);
    CHECK(zkdl_last_error_code() == ZKDL_ERR_INVALID_IDENTIFIER);
    CHECK(strcmp(zkdl_error_name(ZKDL_ERR_INVALID_IDENTIFIER), "INVALID_IDENTIFIER") == 0);
    CHECK(strstr(zkdl_last_error_message(), "INVALID_IDENTIFIER") != NULL);

    zkdl_error_info_t info;
    CHECK(zkdl_last_error_info(&info) == true);
    CHECK(info.code == ZKDL_ERR_INVALID_IDENTIFIER);
    CHECK(strcmp(info.name, "INVALID_IDENTIFIER") == 0);
    CHECK(info.line == 2);
    CHECK(info.column >= 6);
    CHECK(info.offset >= 10);
    CHECK(zkdl_last_error_info(NULL) == false);

    /* zkdl_validate clears last_err on valid input and populates it on invalid input */
    CHECK(zkdl_validate("a 1\n", 4) == true);
    CHECK(zkdl_last_error_code() == ZKDL_ERR_OK);
    CHECK(zkdl_last_error_info(&info) == false);
    CHECK(strcmp(zkdl_last_error_message(), "") == 0);

    const char *unclosed = "parent {\n  child 1\n";
    CHECK(zkdl_validate(unclosed, strlen(unclosed)) == false);
    CHECK(zkdl_last_error_code() == ZKDL_ERR_UNCLOSED_BLOCK);
    CHECK(zkdl_last_error_info(&info) == true);
    CHECK(strcmp(info.name, "UNCLOSED_BLOCK") == 0);

    /* FFI boundary safety: NULL with len > 0 sets INVALID_ARGUMENT; free({NULL, 10}) is safe */
    CHECK(zkdl_parse(NULL, 10) == NULL);
    CHECK(zkdl_last_error_code() == ZKDL_ERR_INVALID_ARGUMENT);
    CHECK(zkdl_validate(NULL, 5) == false);
    CHECK(zkdl_last_error_code() == ZKDL_ERR_INVALID_ARGUMENT);
    CHECK(zkdl_stringify(NULL, 4).ptr == NULL);
    CHECK(zkdl_last_error_code() == ZKDL_ERR_INVALID_ARGUMENT);
    zkdl_str_t bad_str = { NULL, 10 };
    zkdl_string_free(bad_str);

    /* Huge indent_spaces must clamp safely without overflow and clear last_err */
    ZKdlDocument *d2 = zkdl_parse("a { b; }", 8);
    CHECK(d2 != NULL);
    CHECK(zkdl_last_error_code() == ZKDL_ERR_OK);
    zkdl_str_t clamped = zkdl_stringify(d2, (size_t)-1);
    CHECK(clamped.ptr != NULL && clamped.len > 0 && clamped.len < 256);
    CHECK(zkdl_last_error_code() == ZKDL_ERR_OK);
    zkdl_string_free(clamped);
    zkdl_free(d2);

    printf("z-kdl C-ABI assertions OK!\n");
    return 0;
}
