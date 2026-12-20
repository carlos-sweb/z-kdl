#ifndef ZKDL_H
#define ZKDL_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ZKdlDocument ZKdlDocument;
typedef struct ZKdlNode ZKdlNode;

typedef struct {
    const char *ptr;
    size_t len;
} zkdl_str_t;

typedef enum {
    ZKDL_VAL_STRING  = 0,
    ZKDL_VAL_INTEGER = 1,
    ZKDL_VAL_FLOAT   = 2,
    ZKDL_VAL_BOOL    = 3,
    ZKDL_VAL_NULL    = 4,
    ZKDL_VAL_INF     = 5,
    ZKDL_VAL_NEG_INF = 6,
    ZKDL_VAL_NAN     = 7
} zkdl_val_kind_t;

#define ZKDL_INVALID_INDEX ((size_t)-1)
#define ZKDL_VAL_INVALID   ((uint32_t)0xFFFFFFFFu)

uint32_t zkdl_abi_version(void);
const char *zkdl_version(void);

/* Parse KDL v2.0.0 input into a Document. Returns NULL on parse or OOM error. */
ZKdlDocument *zkdl_parse(const char *input, size_t input_len);
void zkdl_free(ZKdlDocument *doc);

/* Serialize Document to canonical KDL v2.0.0 (an empty document serializes to "\n").
 * Returns {NULL, 0} if doc is NULL or allocation fails. Free owned result with zkdl_string_free(). */
zkdl_str_t zkdl_stringify(const ZKdlDocument *doc, size_t indent_spaces);
void zkdl_string_free(zkdl_str_t s);

/* Document root nodes */
size_t zkdl_doc_node_count(const ZKdlDocument *doc);
const ZKdlNode *zkdl_doc_node_at(const ZKdlDocument *doc, size_t index);

/* Node inspection (all returned zkdl_str_t are BORROWED until zkdl_free(doc)) */
zkdl_str_t zkdl_node_name(const ZKdlNode *node);
/* Returns {NULL, 0} if node is NULL or has no type annotation;
 * returns non-NULL ptr with len == 0 for an explicit empty annotation (""). */
zkdl_str_t zkdl_node_type(const ZKdlNode *node);
size_t zkdl_node_arg_count(const ZKdlNode *node);
size_t zkdl_node_prop_count(const ZKdlNode *node);
size_t zkdl_node_child_count(const ZKdlNode *node);
const ZKdlNode *zkdl_node_child_at(const ZKdlNode *node, size_t index);

/* Argument value inspection */
/* Returns one of zkdl_val_kind_t, or ZKDL_VAL_INVALID if node is NULL or index out of range. */
uint32_t zkdl_node_arg_kind(const ZKdlNode *node, size_t index);
/* Returns {NULL, 0} if no annotation (or invalid); ptr != NULL && len == 0 for (""). */
zkdl_str_t zkdl_node_arg_type(const ZKdlNode *node, size_t index);
zkdl_str_t zkdl_node_arg_str(const ZKdlNode *node, size_t index);
bool zkdl_node_arg_bool(const ZKdlNode *node, size_t index);
int64_t zkdl_node_arg_i64(const ZKdlNode *node, size_t index);
double zkdl_node_arg_f64(const ZKdlNode *node, size_t index);

/* Property inspection */
/* O(1) lookup by key; returns ZKDL_INVALID_INDEX if not found or invalid args. */
size_t zkdl_node_prop_index(const ZKdlNode *node, const char *key, size_t key_len);
zkdl_str_t zkdl_node_prop_key(const ZKdlNode *node, size_t index);
/* Returns one of zkdl_val_kind_t, or ZKDL_VAL_INVALID if node is NULL or index out of range. */
uint32_t zkdl_node_prop_kind(const ZKdlNode *node, size_t index);
/* Returns {NULL, 0} if no annotation (or invalid); ptr != NULL && len == 0 for (""). */
zkdl_str_t zkdl_node_prop_type(const ZKdlNode *node, size_t index);
zkdl_str_t zkdl_node_prop_str(const ZKdlNode *node, size_t index);
bool zkdl_node_prop_bool(const ZKdlNode *node, size_t index);
int64_t zkdl_node_prop_i64(const ZKdlNode *node, size_t index);
double zkdl_node_prop_f64(const ZKdlNode *node, size_t index);

#ifdef __cplusplus
}
#endif

#endif /* ZKDL_H */
