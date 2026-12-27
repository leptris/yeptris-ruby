/* value_stack.h — the native faces' shared value stack spill (the
 * JSON materializer json_ruby.c and the CBOR sink cbor_ruby.c).
 *
 * A container's direct members accumulate on the caller's machine
 * stack (GC-scanned and pinned under compaction) and collapse into ONE
 * Ruby object at the container's close; a wider document spills into a
 * TypedData-held buffer whose mark function pins every staged value —
 * never malloc'd memory the collector cannot see (yeptris-ruby#279:
 * the heap staging that recycled mid-parse slots). The implementation
 * lives in json_ruby.c (one copy, two faces). */
#ifndef YEP_NATIVE_VALUE_STACK_H
#define YEP_NATIVE_VALUE_STACK_H

#include <ruby.h>

typedef struct {
    VALUE* ptr;
    long capa;
    long head;
} jspill;

/* Create a TypedData holder over a fresh buffer of ncapa values,
 * copying the sp staged values from `from` (may be NULL). Returns the
 * holder VALUE; *out receives the spill. */
VALUE yep_jr_spill_new(size_t ncapa, const VALUE* from, size_t sp, jspill** out);

/* Grow an existing spill to ncapa, copying its live head values. The
 * new buffer is filled before the old one is released (the mark
 * function must see a complete buffer across the allocation). */
VALUE* yep_jr_spill_grow(jspill* s, size_t ncapa);

#endif /* YEP_NATIVE_VALUE_STACK_H */
