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

/* Stable error codes returned by zkdl_last_error_code() / zkdl_error_info_t.code */
#define ZKDL_ERR_OK                      0u
#define ZKDL_ERR_INPUT_TOO_LARGE         1u
#define ZKDL_ERR_INVALID_UTF8            2u
#define ZKDL_ERR_DISALLOWED_CODE_POINT   3u
#define ZKDL_ERR_UNEXPECTED_EOF          4u
#define ZKDL_ERR_UNEXPECTED_TOKEN        5u
#define ZKDL_ERR_INVALID_STRING          6u
#define ZKDL_ERR_INVALID_ESCAPE          7u
#define ZKDL_ERR_INVALID_NUMBER          8u
#define ZKDL_ERR_INVALID_IDENTIFIER      9u
#define ZKDL_ERR_INVALID_KEYWORD         10u
#define ZKDL_ERR_INVALID_TYPE_ANNOTATION 11u
#define ZKDL_ERR_UNCLOSED_COMMENT        12u
#define ZKDL_ERR_UNCLOSED_BLOCK          13u
#define ZKDL_ERR_DEPTH_LIMIT_EXCEEDED    14u
#define ZKDL_ERR_NODE_LIMIT_EXCEEDED     15u
#define ZKDL_ERR_OUT_OF_MEMORY           16u
#define ZKDL_ERR_INVALID_ARGUMENT        17u

/* Structured diagnostic populated in thread-local storage on parse/validate/stringify failure.
 * Lifetime contract: `name` points to static read-only storage; `message` points to an internal
 * thread-local buffer valid ONLY until the next zkdl_* call on the same thread.
 * Callers MUST NOT pass `name` or `message` to free() or zkdl_string_free(). */
typedef struct {
    uint32_t    code;    /* ZKDL_ERR_* (0 = OK) */
    const char *name;    /* Stable SCREAMING_SNAKE_CASE code, e.g. "UNCLOSED_BLOCK" */
    const char *message; /* Human-readable reason with line:col (thread-local, do NOT free) */
    size_t      offset;  /* 0-based byte offset in input (0 if N/A) */
    uint32_t    line;    /* 1-based line number (0 if N/A) */
    uint32_t    column;  /* 1-based column number (0 if N/A) */
} zkdl_error_info_t;

uint32_t zkdl_abi_version(void);
const char *zkdl_version(void);

/* Thread-local error diagnostics (cleared on each parse/validate/stringify call).
 * Returned `const char *` from zkdl_last_error_message() points to an internal thread-local
 * buffer valid ONLY until the next zkdl_* call on the same thread; callers MUST NOT free() it. */
uint32_t zkdl_last_error_code(void);
const char *zkdl_error_name(uint32_t code);
const char *zkdl_last_error_message(void);
/* Populates *out with the last error on the current thread. Returns true if an error is active,
 * false if last error is OK or out is NULL. */
bool zkdl_last_error_info(zkdl_error_info_t *out);

/* Validate KDL v2.0.0 input without returning a Document. Clears thread-local last error at entry;
 * returns false and populates last error on invalid input or NULL with len > 0. */
bool zkdl_validate(const char *input, size_t input_len);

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
