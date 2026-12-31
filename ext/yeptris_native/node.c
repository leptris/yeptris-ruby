/* node.c — Yeptris::NativeNode: the direct-ABI traversal face
 * (yeptris-ruby#522).
 *
 * Every Yeptris::Node read crossed the FFI ladder (~100-130 ns per
 * call, measured; leptris-ruby's NativeNode measured 6.2x on raw
 * walks). This is the same shape over the YAML DOM: a TypedData
 * wrapper over the borrowed YeptrisNode handle, the per-node reads as
 * direct yeptris_node_* calls, child wrappers minted in C — no FFI
 * crossing, no FFI::Pointer per node, ONE yeptris_node_children drain
 * behind #each/#each_pair.
 *
 * THE CLASS IS A SUBCLASS of the Ruby Yeptris::Node, defined by the
 * Ruby call Yeptris::Native.init_native_node (node.rb's tail — the
 * bundle loads before that autoload, so Init_native cannot see the
 * class). Everything the Ruby class does beyond a node read is
 * inherited verbatim: #to_ruby's Psych walk, #marshal_fast, the
 * construction mutators (#map_add/#seq_add/#set_anchor/...), the
 * symbol/typed scalar classification. The C methods replace only the
 * reads, so the two routes agree by construction.
 *
 * LIFETIME — a node BORROWS its document (types.h: "borrowed from its
 * document — valid until the document is freed"). The wrapper holds
 * the Document VALUE and marks it: a live node keeps the document (and
 * its GC backstop) alive, so the C handle can never outlive the C
 * memory. dfree is RUBY_TYPED_DEFAULT_FREE — it releases THIS wrapper
 * struct only; the handle and the document are the document's to free
 * (yeptris_document_free). The Document VALUE is ALSO set as the
 * @document ivar: the inherited Ruby methods read it directly.
 *
 * LIVENESS — every read checks the document's Freed state first, the
 * same Yeptris::FreedError the Ruby route's #alive block raises: one
 * ivar read and a symbol compare (the Freed struct's identity is
 * fixed at Document construction, so the wrapper caches it).
 *
 * IDENTITY — Document#wrap_node's contract: one Ruby object per C node,
 * keyed on yeptris_node_id in the document's @wrapper_cache. The C
 * mint walks the same cache, so wrapper identity (alias targets,
 * equal?, the readonly memo) holds on both routes.
 *
 * GC — no VALUE lives in malloc'd memory: the drain buffer holds C
 * handles only, every minted VALUE sits on the caller's machine stack
 * (conservatively scanned) and in the wrapper cache, and the buffer's
 * release rides rb_ensure (the #520 discipline: EVERY exit frees, a
 * raise out of the block included). No GC-pause window: nothing here
 * reads the caller's bytes across unbounded allocations — the spans
 * are the document's own (the parse faces' window law, gc_window.h),
 * and the span->String copy is the same rb_str_new shape the FFI
 * route's read_bytes performs.
 *
 * RACTOR — no shared mutable state: every read is per-call stack plus
 * ivars of Ractor-owned objects; the class, IDs and the interned
 * kind/style/tag symbols are one-time-initialised at load (main
 * Ractor), the wrapper cache belongs to the document's own Ractor.
 * No FFI::Struct#[] on this face (the #456 law) and no finalizer is
 * registered (the Document already owns the backstop). */

#include <ruby.h>
#include <ruby/encoding.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include <yeptris/api.h>
#include <yeptris/dom.h>
#include <yeptris/error.h>
#include <yeptris/resolve.h>
#include <yeptris/types.h>

#include "node.h"

/* The wrapper: a borrowed node handle + the document that owns it.
 * Memory: every field is owned elsewhere — the handle by the document
 * (types.h), the two VALUEs by Ruby (both marked below). */
typedef struct {
    YeptrisNode handle; /* borrowed: valid until yeptris_document_free */
    VALUE document;     /* the owning Yeptris::Document */
    VALUE freed;        /* the Document's Freed state struct (liveness probe) */
} yep_nn;

static void nn_mark(void* p) {
    yep_nn* n = (yep_nn*)p;
    rb_gc_mark(n->document);
    rb_gc_mark(n->freed);
}

static size_t nn_memsize(const void* p) {
    (void)p;
    return sizeof(yep_nn);
}

/* dfree is RUBY_TYPED_DEFAULT_FREE: it releases only the wrapper struct
 * xmalloc'd by TypedData_Make_Struct. The node handle and the document
 * are borrowed — the document's yeptris_document_free reclaims them,
 * and a live wrapper marks the document so that free cannot race it. */
static const rb_data_type_t nn_type = {
    "Yeptris/NativeNode",
    {nn_mark, RUBY_TYPED_DEFAULT_FREE, nn_memsize},
    0,
    0,
    RUBY_TYPED_FREE_IMMEDIATELY,
};

static VALUE c_native_node; /* Yeptris::NativeNode (defined at Ruby's call) */
static VALUE c_node_error;  /* Yeptris::Error */
static VALUE c_freed_error; /* Yeptris::FreedError */
static VALUE c_parse_error; /* Yeptris::ParseError */
static VALUE m_ffi;         /* Yeptris::FFI (the ONE last_error_message) */
static VALUE c_ffi_pointer; /* FFI::Pointer (the lazy #c_ptr mint) */
static rb_encoding* utf8_enc;
static int nn_globals_registered = 0;

static ID id_document;     /* "@document" */
static ID id_freed_ivar;   /* "@freed" */
static ID id_state;        /* "state" (Freed = Struct.new(:state)) */
static ID id_wrapper_cache; /* "@wrapper_cache" */
static ID id_c_ptr;        /* "@c_ptr" */
static ID id_to_s;         /* "to_s" */
static ID id_new;          /* "new" */
static ID id_last_error_message;

static VALUE sym_freed;
static VALUE sym_scalar, sym_sequence, sym_mapping, sym_alias;
static VALUE sym_plain, sym_single_quoted, sym_double_quoted, sym_literal, sym_folded;
static VALUE sym_str, sym_int, sym_float, sym_bool, sym_null, sym_timestamp, sym_binary;

#define NN_GET(self, var) TypedData_Get_Struct(self, yep_nn, &nn_type, var)

/* The document's liveness gate: Freed#state == :freed raises the same
 * FreedError the Ruby route's Document#ensure_alive! raises — before
 * any call can touch the freed C handle. Freed is `Struct.new(:state)`
 * (document.rb): its members live in the struct's slots, not in ivars,
 * so the state reads through rb_struct_getmember (the member by ID —
 * no method dispatch, the C path Struct#state itself takes). */
static void nn_check(const yep_nn* n) {
    if (NIL_P(n->freed) || rb_struct_getmember(n->freed, id_state) == sym_freed) {
        rb_raise(c_freed_error, "document is freed");
    }
}

/* Mint (or return the cached wrapper for) a node handle. `document` is
 * the owning Yeptris::Document VALUE (GC-protected by the caller's
 * stack); `handle` is borrowed from it. Returns nil for a NULL handle —
 * Document#wrap_node's contract (a missing key, an out-of-range index,
 * a non-alias target). The wrapper cache is keyed on the stable node
 * id, so the same C node always yields the SAME Ruby object. */
static VALUE nn_wrap(VALUE document, YeptrisNode handle) {
    if (handle == NULL) {
        return Qnil;
    }
    VALUE cache = rb_ivar_get(document, id_wrapper_cache);
    if (!RB_TYPE_P(cache, T_HASH)) {
        rb_raise(c_node_error, "yeptris native node: not a yeptris Document");
    }
    VALUE key = UINT2NUM(yeptris_node_id(handle));
    VALUE existing = rb_hash_aref(cache, key);
    if (!NIL_P(existing)) {
        return existing; /* the wrapper cache is strong: same node, same object */
    }
    yep_nn* n;
    VALUE self = TypedData_Make_Struct(c_native_node, yep_nn, &nn_type, n);
    n->handle = handle;
    n->document = document;
    n->freed = rb_ivar_get(document, id_freed_ivar);
    rb_ivar_set(self, id_document, document);
    rb_hash_aset(cache, key, self);
    return self;
}

#ifdef _MSC_VER
#define NN_NORETURN __declspec(noreturn)
#elif defined(__GNUC__)
#define NN_NORETURN __attribute__((noreturn))
#else
#define NN_NORETURN
#endif

/* A non-OK status is the FFI route's check_status: ParseError carrying
 * the engine's message (one Ruby call — the error path only). */
static NN_NORETURN void nn_status_raise(YeptrisStatus st, const char* action) {
    (void)st;
    VALUE msg = rb_funcall(m_ffi, id_last_error_message, 0);
    rb_raise(c_parse_error, "%s failed: %s", action, StringValueCStr(msg));
}

/* ---- kind ---- */

static VALUE nn_kind(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    switch (yeptris_node_kind(n->handle)) {
    case YEPTRIS_NODE_SCALAR: return sym_scalar;
    case YEPTRIS_NODE_SEQUENCE: return sym_sequence;
    case YEPTRIS_NODE_MAPPING: return sym_mapping;
    case YEPTRIS_NODE_ALIAS: return sym_alias;
    default: return Qnil;
    }
}

static VALUE nn_scalar_p(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    return yeptris_node_kind(n->handle) == YEPTRIS_NODE_SCALAR ? Qtrue : Qfalse;
}

static VALUE nn_sequence_p(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    return yeptris_node_kind(n->handle) == YEPTRIS_NODE_SEQUENCE ? Qtrue : Qfalse;
}

static VALUE nn_mapping_p(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    return yeptris_node_kind(n->handle) == YEPTRIS_NODE_MAPPING ? Qtrue : Qfalse;
}

static VALUE nn_alias_p(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    return yeptris_node_kind(n->handle) == YEPTRIS_NODE_ALIAS ? Qtrue : Qfalse;
}

/* ---- scalar content and properties ---- */

/* A freshly-allocated UTF-8 String over the borrowed span — the FFI
 * route's read_bytes().force_encoding(UTF_8). Ownership: the String
 * copies the bytes; nothing borrowed crosses. nil for a NULL span
 * (collections have no value). */
static VALUE nn_value(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    size_t len = 0;
    const char* p = yeptris_node_value(n->handle, &len);
    if (p == NULL) {
        return Qnil;
    }
    return rb_enc_str_new(p, (long)len, utf8_enc);
}

static VALUE nn_style(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    switch (yeptris_node_style(n->handle)) {
    case YEPTRIS_STYLE_PLAIN: return sym_plain;
    case YEPTRIS_STYLE_SINGLE_QUOTED: return sym_single_quoted;
    case YEPTRIS_STYLE_DOUBLE_QUOTED: return sym_double_quoted;
    case YEPTRIS_STYLE_LITERAL: return sym_literal;
    case YEPTRIS_STYLE_FOLDED: return sym_folded;
    default: return Qnil;
    }
}

static VALUE nn_tag(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    size_t len = 0;
    const char* p = yeptris_node_tag(n->handle, &len);
    if (p == NULL) {
        return Qnil;
    }
    return rb_enc_str_new(p, (long)len, utf8_enc);
}

static VALUE nn_anchor(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    size_t len = 0;
    const char* p = yeptris_node_anchor(n->handle, &len);
    if (p == NULL) {
        return Qnil;
    }
    return rb_enc_str_new(p, (long)len, utf8_enc);
}

static VALUE nn_alias_target(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    return nn_wrap(n->document, yeptris_node_alias_target(n->handle));
}

/* ---- typed scalar reads (the tag id decides eligibility) ---- */

static VALUE nn_to_i(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    int64_t v = 0;
    YeptrisStatus st = yeptris_node_int(n->handle, &v);
    if (st != YEPTRIS_OK) {
        nn_status_raise(st, "yeptris_node_int");
    }
    return LL2NUM(v);
}

static VALUE nn_to_f(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    double v = 0.0;
    YeptrisStatus st = yeptris_node_float(n->handle, &v);
    if (st != YEPTRIS_OK) {
        nn_status_raise(st, "yeptris_node_float");
    }
    return DBL2NUM(v);
}

static VALUE nn_to_bool(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    int v = 0;
    YeptrisStatus st = yeptris_node_bool(n->handle, &v);
    if (st != YEPTRIS_OK) {
        nn_status_raise(st, "yeptris_node_bool");
    }
    return v != 0 ? Qtrue : Qfalse;
}

static VALUE nn_tag_id(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    switch (yeptris_node_tag_id(n->handle)) {
    case YEPTRIS_TAG_STR: return sym_str;
    case YEPTRIS_TAG_INT: return sym_int;
    case YEPTRIS_TAG_FLOAT: return sym_float;
    case YEPTRIS_TAG_BOOL: return sym_bool;
    case YEPTRIS_TAG_NULL: return sym_null;
    case YEPTRIS_TAG_TIMESTAMP: return sym_timestamp;
    case YEPTRIS_TAG_BINARY: return sym_binary;
    default: return Qnil;
    }
}

static VALUE nn_node_id(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    return UINT2NUM(yeptris_node_id(n->handle));
}

/* ---- sequence / mapping counts ---- */

static VALUE nn_size(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    switch (yeptris_node_kind(n->handle)) {
    case YEPTRIS_NODE_SEQUENCE: return SIZET2NUM(yeptris_node_seq_count(n->handle));
    case YEPTRIS_NODE_MAPPING: return SIZET2NUM(yeptris_node_map_count(n->handle));
    default: return INT2FIX(1);
    }
}

static VALUE nn_seq_count(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    return SIZET2NUM(yeptris_node_seq_count(n->handle));
}

static VALUE nn_seq_at(VALUE self, VALUE index) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    size_t i = NUM2SIZET(index); /* RangeError on a negative index — the FFI conversion */
    return nn_wrap(n->document, yeptris_node_seq_at(n->handle, i));
}

static VALUE nn_map_count(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    return SIZET2NUM(yeptris_node_map_count(n->handle));
}

/* ---- the bulk child drain (#each / #each_pair) ----
 *
 * One yeptris_node_children walk fills a handle array (the #168 cure:
 * the per-index seq_at/map_at loop paid i sibling hops per element).
 * Memory: the array holds C handles only — never a VALUE (the GC
 * scans nothing here). A small drain rides the machine stack; a wide
 * one mallocs and rb_ensure releases it on EVERY exit, a raise out of
 * the yielded block included. */
#define NN_STACK_SLOTS 64

typedef struct {
    YeptrisNode* slots;
    YeptrisNode stack[NN_STACK_SLOTS];
    size_t n;
    VALUE document; /* on this struct for the yield loop's mint */
    int pairs;      /* yield key,value pairs (each_pair) */
} nn_walk;

static VALUE nn_walk_body(VALUE arg) {
    nn_walk* w = (nn_walk*)arg;
    if (!w->pairs) {
        for (size_t i = 0; i < w->n; i++) {
            rb_yield(nn_wrap(w->document, w->slots[i]));
        }
    } else {
        for (size_t i = 0; i + 1 < w->n; i += 2) {
            /* the two locals keep both minted wrappers on the scanned
             * stack while the second mints (the cache holds them too) */
            VALUE k = nn_wrap(w->document, w->slots[i]);
            VALUE v = nn_wrap(w->document, w->slots[i + 1]);
            rb_yield_values(2, k, v);
        }
    }
    return Qnil;
}

static VALUE nn_walk_ensure(VALUE arg) {
    nn_walk* w = (nn_walk*)arg;
    if (w->slots != w->stack) {
        xfree(w->slots);
    }
    return Qnil;
}

static VALUE nn_drain(VALUE self, yep_nn* n, size_t count, int pairs) {
    if (count == 0) {
        return self;
    }
    nn_walk w;
    w.document = n->document;
    w.pairs = pairs;
    w.n = count;
    w.slots = (count <= NN_STACK_SLOTS) ? w.stack : (YeptrisNode*)xmalloc(count * sizeof(YeptrisNode));
    size_t got = yeptris_node_children(n->handle, w.slots, count);
    if (got < count) {
        w.n = got; /* never read past what the walk filled */
    }
    return rb_ensure(nn_walk_body, (VALUE)&w, nn_walk_ensure, (VALUE)&w);
}

static VALUE nn_each(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    RETURN_ENUMERATOR(self, 0, 0);
    nn_check(n);
    if (yeptris_node_kind(n->handle) != YEPTRIS_NODE_SEQUENCE) {
        rb_raise(c_node_error, "#each is for sequences");
    }
    return nn_drain(self, n, yeptris_node_seq_count(n->handle), 0);
}

static VALUE nn_each_pair(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    RETURN_ENUMERATOR(self, 0, 0);
    nn_check(n);
    if (yeptris_node_kind(n->handle) != YEPTRIS_NODE_MAPPING) {
        rb_raise(c_node_error, "#each_pair is for mappings");
    }
    return nn_drain(self, n, yeptris_node_map_count(n->handle) * 2, 1);
}

/* ---- mapping access ---- */

/* The key a lookup takes: key.to_s's bytes (the Ruby route's
 * `key = key.to_s`). Ownership: ks is a Ruby String on the caller's
 * stack for the call; the engine reads it, nothing is retained. */
static YeptrisNode nn_map_lookup(yep_nn* n, VALUE key) {
    VALUE ks = rb_funcall(key, id_to_s, 0);
    StringValue(ks);
    return yeptris_node_map_get(n->handle, RSTRING_PTR(ks), (size_t)RSTRING_LEN(ks));
}

static VALUE nn_aref(VALUE self, VALUE key) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    if (yeptris_node_kind(n->handle) != YEPTRIS_NODE_MAPPING) {
        rb_raise(c_node_error, "#[] is for mappings");
    }
    return nn_wrap(n->document, nn_map_lookup(n, key));
}

static VALUE nn_key_p(VALUE self, VALUE key) {
    yep_nn* n;
    NN_GET(self, n);
    nn_check(n);
    if (yeptris_node_kind(n->handle) != YEPTRIS_NODE_MAPPING) {
        rb_raise(c_node_error, "#[] is for mappings");
    }
    return nn_map_lookup(n, key) != NULL ? Qtrue : Qfalse;
}

/* ---- document / c_ptr / the lazy FFI bridge ---- */

static VALUE nn_document(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    return n->document;
}

/* The inherited Ruby-level methods that still ride FFI (the
 * construction mutators, #marshal_fast) read #c_ptr. For a NativeNode it
 * is minted LAZILY — a fresh FFI::Pointer over the same address, cached
 * in @c_ptr — so the hot reads never pay the allocation. */
static VALUE nn_c_ptr(VALUE self) {
    yep_nn* n;
    NN_GET(self, n);
    VALUE p = rb_ivar_get(self, id_c_ptr);
    if (NIL_P(p)) {
        p = rb_funcall(c_ffi_pointer, id_new, 1, ULL2NUM((unsigned long long)(uintptr_t)n->handle));
        rb_ivar_set(self, id_c_ptr, p);
    }
    return p;
}

/* ---- the factory + the lazy class definition ---- */

/* NativeNode.wrap(document, address) -> NativeNode | nil
 * The Document#wrap_node handoff: `address` is the FFI::Pointer's
 * Integer address of a handle the document owns (0 -> nil). The mint
 * still consults the wrapper cache, so identity is the same as the
 * FFI route's. */
static VALUE nn_s_wrap(VALUE self, VALUE document, VALUE address) {
    (void)self;
    unsigned long long addr = NUM2ULL(address);
    return nn_wrap(document, (YeptrisNode)(uintptr_t)addr);
}

static void nn_define_methods(VALUE klass) {
    rb_define_method(klass, "kind", nn_kind, 0);
    rb_define_method(klass, "scalar?", nn_scalar_p, 0);
    rb_define_method(klass, "sequence?", nn_sequence_p, 0);
    rb_define_method(klass, "mapping?", nn_mapping_p, 0);
    rb_define_method(klass, "alias?", nn_alias_p, 0);
    rb_define_method(klass, "value", nn_value, 0);
    rb_define_method(klass, "style", nn_style, 0);
    rb_define_method(klass, "tag", nn_tag, 0);
    rb_define_method(klass, "anchor", nn_anchor, 0);
    rb_define_method(klass, "alias_target", nn_alias_target, 0);
    rb_define_method(klass, "to_i", nn_to_i, 0);
    rb_define_method(klass, "to_f", nn_to_f, 0);
    rb_define_method(klass, "to_bool", nn_to_bool, 0);
    rb_define_method(klass, "tag_id", nn_tag_id, 0);
    rb_define_method(klass, "node_id", nn_node_id, 0);
    rb_define_method(klass, "size", nn_size, 0);
    rb_define_method(klass, "seq_count", nn_seq_count, 0);
    rb_define_method(klass, "seq_at", nn_seq_at, 1);
    rb_define_method(klass, "each", nn_each, 0);
    rb_define_method(klass, "map_count", nn_map_count, 0);
    rb_define_method(klass, "[]", nn_aref, 1);
    rb_define_method(klass, "key?", nn_key_p, 1);
    rb_define_method(klass, "each_pair", nn_each_pair, 0);
    rb_define_method(klass, "document", nn_document, 0);
    rb_define_method(klass, "c_ptr", nn_c_ptr, 0);
    rb_define_singleton_method(klass, "wrap", nn_s_wrap, 2);
}

/* Yeptris::Native.init_native_node(NativeNode) -> NativeNode
 *
 * Called from node.rb's tail, after the Ruby-side
 * `class Yeptris::NativeNode < Yeptris::Node; end` (the superclass
 * must exist, and the autoload must not have fired inside Init — the
 * #318 poisoned-process class). REGISTERS the C methods on that class:
 * the class is Ruby-defined so it can SUBCLASS the plain Ruby
 * Yeptris::Node (Init runs before the autoload; rb_define_class_under
 * cannot see the superclass there). Idempotent: a second call (the
 * #336 co-init, another gem's copy of this bundle) re-defines the same
 * methods. */
static VALUE native_init_node(VALUE self, VALUE klass) {
    (void)self;
    if (NIL_P(klass) || !RB_TYPE_P(klass, T_CLASS)) {
        rb_raise(rb_eArgError, "init_native_node expects the NativeNode class");
    }
    /* #wrap is the only constructor: a T_DATA class must not inherit
     * Class#allocate (MRI's rb_data_object_check undefines it at the
     * first allocation AND warns "undefining the allocator of T_DATA
     * class" — doing it here is the same act, silent). */
    rb_undef_alloc_func(klass);

    utf8_enc = rb_utf8_encoding();

    id_document = rb_intern("@document");
    id_freed_ivar = rb_intern("@freed");
    id_state = rb_intern("state");
    id_wrapper_cache = rb_intern("@wrapper_cache");
    id_c_ptr = rb_intern("@c_ptr");
    id_to_s = rb_intern("to_s");
    id_new = rb_intern("new");
    id_last_error_message = rb_intern("last_error_message");

    m_ffi = rb_path2class("Yeptris::FFI");
    c_ffi_pointer = rb_path2class("FFI::Pointer");
    c_node_error = rb_path2class("Yeptris::Error");
    c_freed_error = rb_path2class("Yeptris::FreedError");
    c_parse_error = rb_path2class("Yeptris::ParseError");

    sym_freed = ID2SYM(rb_intern("freed"));
    sym_scalar = ID2SYM(rb_intern("scalar"));
    sym_sequence = ID2SYM(rb_intern("sequence"));
    sym_mapping = ID2SYM(rb_intern("mapping"));
    sym_alias = ID2SYM(rb_intern("alias"));
    sym_plain = ID2SYM(rb_intern("plain"));
    sym_single_quoted = ID2SYM(rb_intern("single_quoted"));
    sym_double_quoted = ID2SYM(rb_intern("double_quoted"));
    sym_literal = ID2SYM(rb_intern("literal"));
    sym_folded = ID2SYM(rb_intern("folded"));
    sym_str = ID2SYM(rb_intern("str"));
    sym_int = ID2SYM(rb_intern("int"));
    sym_float = ID2SYM(rb_intern("float"));
    sym_bool = ID2SYM(rb_intern("bool"));
    sym_null = ID2SYM(rb_intern("null"));
    sym_timestamp = ID2SYM(rb_intern("timestamp"));
    sym_binary = ID2SYM(rb_intern("binary"));

    c_native_node = klass;
    nn_define_methods(c_native_node);
    return c_native_node;
}

/* Register the cached class/module VALUE addresses at Init (main
 * Ractor, before any Ractor runs): they are reachable from constants,
 * so a compacting GC (GC.compact / GC.auto_compact) moves them and
 * rewrites the constants — an unregistered C copy would go stale and
 * answer with whatever object now occupies the old slot (yeptris-ruby
 * #544: a String reached TypedData_Make_Struct's klass argument as
 * "wrong argument type String (expected Class)" after GC.compact).
 * Registered addresses are marked with rb_gc_mark_maybe (pinned), so
 * the copies stay valid. The sym_* values are static symbols
 * (immediates) and never move. */
void yep_rb_init_node_globals(void) {
    if (!nn_globals_registered) {
        rb_gc_register_address(&c_native_node);
        rb_gc_register_address(&c_node_error);
        rb_gc_register_address(&c_freed_error);
        rb_gc_register_address(&c_parse_error);
        rb_gc_register_address(&m_ffi);
        rb_gc_register_address(&c_ffi_pointer);
        nn_globals_registered = 1;
    }
}

void yep_rb_init_node(VALUE m_native) {
    yep_rb_init_node_globals();
    rb_define_singleton_method(m_native, "init_native_node", native_init_node, 1);
    /* The capability const (the #336 co-init law): the method alone
     * proves nothing when another gem's copy of this ext defined
     * Native first. node.rb probes both before defining the class. */
    if (!rb_const_defined_at(m_native, rb_intern("NODE"))) {
        rb_define_const(m_native, "NODE", Qtrue);
    }
}
