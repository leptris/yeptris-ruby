/* yeptris_native.c — Ruby C-API materializer over libyeptris visit
 * (TODO.restructure/22). One Ruby→C call builds the whole object
 * graph via rb_hash_new / rb_ary_push / rb_str_new_len — the same
 * shape as JSON.parse, so the binding can beat it on the fused JSON
 * path. The extension is optional: LoadError falls back to the FFI
 * Marshal ladder. */

#include <ruby.h>
#include <ruby/encoding.h>

#include <stdlib.h>
#include <string.h>

#include <yeptris/api.h>
#include <yeptris/error.h>
#include <yeptris/resolve.h>
#include <yeptris/tape.h>
#include <yeptris/visit.h>

#include "node.h" /* the direct-ABI traversal face (#522) — Init hook below */

#define YEP_RB_MAX_DEPTH 1024

static rb_encoding* utf8_enc;

extern int yep_rb_gc_pause_enter(void);
extern void yep_rb_gc_pause_leave(void);
extern int yep_rb_gc_window_open(void);

typedef struct {
    VALUE stack[YEP_RB_MAX_DEPTH];
    VALUE keys[YEP_RB_MAX_DEPTH]; /* pending map key at this depth */
    int is_map[YEP_RB_MAX_DEPTH];
    int sp;
    VALUE root;
    VALUE anchors; /* Hash name=>object for YAML identity */
    VALUE pending_anchor; /* String name awaiting the next value */
    int failed;
} rb_ctx;

static void rb_fail(rb_ctx* c) {
    c->failed = 1;
}

static int rb_push_value(rb_ctx* c, VALUE v) {
    if (c->failed) {
        return -1;
    }
    /* bind pending anchor */
    if (!NIL_P(c->pending_anchor) && !NIL_P(c->anchors)) {
        rb_hash_aset(c->anchors, c->pending_anchor, v);
        c->pending_anchor = Qnil;
    }
    if (c->sp == 0) {
        c->root = v;
        return 0;
    }
    VALUE parent = c->stack[c->sp - 1];
    if (c->is_map[c->sp - 1]) {
        VALUE key = c->keys[c->sp - 1];
        if (NIL_P(key)) {
            rb_fail(c);
            return -1;
        }
        rb_hash_aset(parent, key, v);
        c->keys[c->sp - 1] = Qnil;
    } else {
        rb_ary_push(parent, v);
    }
    return 0;
}

static int on_null(void* ctx) {
    return rb_push_value((rb_ctx*)ctx, Qnil);
}

static int on_bool(void* ctx, int truthy) {
    return rb_push_value((rb_ctx*)ctx, truthy ? Qtrue : Qfalse);
}

static int on_int(void* ctx, int64_t v) {
    return rb_push_value((rb_ctx*)ctx, LL2NUM(v));
}

static int on_float(void* ctx, double v) {
    return rb_push_value((rb_ctx*)ctx, DBL2NUM(v));
}

static rb_encoding* utf8_enc;

static VALUE rb_utf8_str(const char* p, size_t len) {
    return rb_enc_str_new(p, (long)len, utf8_enc);
}

/* One-shot interned string (no intermediate alloc) — keys and the
 * short repeated values ("a"/"b"/…) share one VALUE. */
static VALUE rb_utf8_interned(const char* p, size_t len) {
    return rb_enc_interned_str(p, (long)len, utf8_enc);
}

static int on_string(void* ctx, const char* p, size_t len) {
    rb_ctx* c = (rb_ctx*)ctx;
    /* short strings are almost always repeated tokens in JSON corpora;
     * intern them. Longer payloads stay unique. */
    VALUE s = (len <= 16) ? rb_utf8_interned(p, len) : rb_utf8_str(p, len);
    return rb_push_value(c, s);
}

static int on_key(void* ctx, const char* p, size_t len) {
    rb_ctx* c = (rb_ctx*)ctx;
    if (c->sp == 0 || !c->is_map[c->sp - 1]) {
        rb_fail(c);
        return -1;
    }
    c->keys[c->sp - 1] = rb_utf8_interned(p, len);
    return 0;
}

static int on_seq_start(void* ctx) {
    rb_ctx* c = (rb_ctx*)ctx;
    if (c->failed || c->sp >= YEP_RB_MAX_DEPTH) {
        rb_fail(c);
        return -1;
    }
    VALUE a = rb_ary_new();
    /* bind anchor to the container before placing it */
    if (!NIL_P(c->pending_anchor) && !NIL_P(c->anchors)) {
        rb_hash_aset(c->anchors, c->pending_anchor, a);
        c->pending_anchor = Qnil;
    }
    if (c->sp == 0) {
        c->root = a;
    } else {
        VALUE parent = c->stack[c->sp - 1];
        if (c->is_map[c->sp - 1]) {
            VALUE key = c->keys[c->sp - 1];
            if (NIL_P(key)) {
                rb_fail(c);
                return -1;
            }
            rb_hash_aset(parent, key, a);
            c->keys[c->sp - 1] = Qnil;
        } else {
            rb_ary_push(parent, a);
        }
    }
    c->stack[c->sp] = a;
    c->is_map[c->sp] = 0;
    c->keys[c->sp] = Qnil;
    c->sp++;
    return 0;
}

static int on_seq_end(void* ctx) {
    rb_ctx* c = (rb_ctx*)ctx;
    if (c->sp <= 0) {
        rb_fail(c);
        return -1;
    }
    c->sp--;
    return 0;
}

static int on_map_start(void* ctx) {
    rb_ctx* c = (rb_ctx*)ctx;
    if (c->failed || c->sp >= YEP_RB_MAX_DEPTH) {
        rb_fail(c);
        return -1;
    }
    VALUE h = rb_hash_new();
    if (!NIL_P(c->pending_anchor) && !NIL_P(c->anchors)) {
        rb_hash_aset(c->anchors, c->pending_anchor, h);
        c->pending_anchor = Qnil;
    }
    if (c->sp == 0) {
        c->root = h;
    } else {
        VALUE parent = c->stack[c->sp - 1];
        if (c->is_map[c->sp - 1]) {
            VALUE key = c->keys[c->sp - 1];
            if (NIL_P(key)) {
                rb_fail(c);
                return -1;
            }
            rb_hash_aset(parent, key, h);
            c->keys[c->sp - 1] = Qnil;
        } else {
            rb_ary_push(parent, h);
        }
    }
    c->stack[c->sp] = h;
    c->is_map[c->sp] = 1;
    c->keys[c->sp] = Qnil;
    c->sp++;
    return 0;
}

static int on_map_end(void* ctx) {
    rb_ctx* c = (rb_ctx*)ctx;
    if (c->sp <= 0) {
        rb_fail(c);
        return -1;
    }
    c->sp--;
    return 0;
}

static int on_anchor(void* ctx, const char* name, size_t len) {
    rb_ctx* c = (rb_ctx*)ctx;
    c->pending_anchor = rb_utf8_str(name, len);
    return 0;
}

static int on_alias(void* ctx, const char* name, size_t len) {
    rb_ctx* c = (rb_ctx*)ctx;
    VALUE key = rb_utf8_str(name, len);
    VALUE v = rb_hash_lookup2(c->anchors, key, Qundef);
    if (v == Qundef) {
        v = Qnil;
    }
    return rb_push_value(c, v);
}

static int on_doc(void* ctx) {
    /* multi-doc: for load_all we'd collect; single-load takes first.
     * reset root so subsequent docs replace — load_stream uses a
     * different entry that accumulates. */
    (void)ctx;
    return 0;
}

static const YeptrisVisitVTable k_vt = {
    on_null, on_bool, on_int, on_float, on_string,
    on_seq_start, on_seq_end, on_map_start, on_map_end,
    on_key, on_doc, on_anchor, on_alias,
};

/* fused JSON→Ruby (json_ruby.c) — no vtable, beats JSON.parse */
VALUE yep_rb_parse_json(VALUE input, int strict_dup);
void yep_rb_init_json(void); /* the GC window's one-time state (main thread) */
VALUE yep_rb_cbor_load(const char* p, size_t len, int strict);
/* fused Ruby→JSON (json_dump.c, yeptris-ruby#445) — the dump mirror */
VALUE yep_rb_dump_json(VALUE obj);
void yep_rb_init_dump(void); /* the registered Date/Time class caches (main thread) */
/* fused Ruby→CBOR (cbor_dump.c, yeptris-ruby#514) — Qundef when the tree
 * holds a shape the walk declines (the Ruby side keeps its ladder) */
VALUE yep_rb_dump_cbor(VALUE obj, int canonical);

#ifndef YEP_NO_D2S_JSON
static VALUE native_dump_json(VALUE self, VALUE obj) {
    (void)self;
    return yep_rb_dump_json(obj);
}
#endif

/* yeptris-ruby#514: the CBOR dump face. Returns nil on a declined shape
 * (nil is not a valid CBOR dump answer — the Ruby side routes it to the
 * marshal/tree ladder with the same two-argument contract). */
static VALUE native_dump_cbor(int argc, VALUE* argv, VALUE self) {
    (void)self;
    VALUE obj, canonical;
    if (argc == 2) {
        obj = argv[0];
        canonical = argv[1];
    } else {
        rb_scan_args(argc, argv, "11", &obj, &canonical);
    }
    VALUE out = yep_rb_dump_cbor(obj, RTEST(canonical));
    return out == Qundef ? Qnil : out;
}

/* the columnar face's bulk reads (json_ruby.c, yeptris-ruby#445): the
 * tape arrives as its FFI struct address (Tape#c_ptr.address) — the
 * bundle is compiled against the vendored engine's tape.h, so it reads
 * the SAME struct the FFI layout mirrors (spec/json_tape_layout_spec) */
VALUE yep_rb_tape_ints(yeptris_json_tape* t, const char* p);
VALUE yep_rb_tape_floats(yeptris_json_tape* t);
VALUE yep_rb_tape_strings(yeptris_json_tape* t, const char* p);

static yeptris_json_tape* native_tape_ptr(VALUE addr) {
    return (yeptris_json_tape*)(uintptr_t)NUM2ULL(addr);
}

static VALUE native_tape_ints(VALUE self, VALUE addr) {
    (void)self;
    yeptris_json_tape* t = native_tape_ptr(addr);
    return yep_rb_tape_ints(t, (const char*)t->_src);
}

static VALUE native_tape_floats(VALUE self, VALUE addr) {
    (void)self;
    return yep_rb_tape_floats(native_tape_ptr(addr));
}

static VALUE native_tape_strings(VALUE self, VALUE addr) {
    (void)self;
    yeptris_json_tape* t = native_tape_ptr(addr);
    return yep_rb_tape_strings(t, (const char*)t->_src);
}

static VALUE ctx_result(rb_ctx* c, YeptrisStatus st) {
    if (st != YEPTRIS_OK || c->failed) {
        if (st == YEPTRIS_ERROR_PARSE) {
            rb_raise(rb_path2class("Yeptris::ParseError"), "native parse failed");
        }
        if (st == YEPTRIS_ERROR_MEMORY) {
            rb_raise(rb_eNoMemError, "yeptris native");
        }
        rb_raise(rb_path2class("Yeptris::Error"), "native materialize failed (%d)", (int)st);
    }
    return c->root;
}

static VALUE native_cbor_load(int argc, VALUE* argv, VALUE self) {
    (void)self;
    VALUE input, strict;
    rb_scan_args(argc, argv, "11", &input, &strict);
    StringValue(input);
    VALUE v = yep_rb_cbor_load(RSTRING_PTR(input), (size_t)RSTRING_LEN(input), RTEST(strict));
    if (v == Qundef) {
        rb_raise(rb_path2class("Yeptris::ParseError"), "native cbor decode failed");
    }
    return v;
}

static VALUE native_load_json(int argc, VALUE* argv, VALUE self) {
    (void)self;
    VALUE input, strict;
    if (argc == 2) { /* the binding's own call: skip the argument scan */
        input = argv[0];
        strict = argv[1];
    } else {
        rb_scan_args(argc, argv, "11", &input, &strict);
    }
    return yep_rb_parse_json(input, RTEST(strict));
}

/* The visit's arguments travel in one struct: rb_ensure passes a
 * single VALUE through to both callbacks (the json_ruby.c idiom). */
typedef struct {
    rb_ctx* c;
    VALUE input;
    int sch;
    YeptrisStatus st;
    char* own; /* private input copy when the window did not pause the GC */
    size_t own_len;
} rb_load_call;

static VALUE native_load_body(VALUE arg) {
    rb_load_call* lc = (rb_load_call*)arg;
    const char* p = lc->own != NULL ? lc->own : RSTRING_PTR(lc->input);
    size_t len = lc->own != NULL ? lc->own_len : (size_t)RSTRING_LEN(lc->input);
    lc->st = yeptris_visit(p, len, (YeptrisSchema)lc->sch, &k_vt, lc->c);
    return Qnil;
}

/* The shared GC-pause window must be left on the raise path too: an
 * exception out of an allocation inside a visit callback (NoMemoryError
 * — the callbacks build every node) unwound past the leave and left the
 * GC disabled process-wide (json_ruby.c and cbor_ruby.c carry the same
 * ensure for the same reason). */
static VALUE native_load_ensure(VALUE arg) {
    rb_load_call* lc = (rb_load_call*)arg;
    if (lc->own != NULL) {
        free(lc->own);
        lc->own = NULL;
    }
    yep_rb_gc_pause_leave();
    return Qnil;
}

static VALUE native_load(VALUE self, VALUE input, VALUE schema) {
    (void)self;
    StringValue(input);
    int sch = YEPTRIS_SCHEMA_11_COMPAT;
    if (!NIL_P(schema)) {
        Check_Type(schema, T_SYMBOL);
        if (rb_sym2id(schema) == rb_intern("core_12")) {
            sch = YEPTRIS_SCHEMA_12_CORE;
        }
    }
    rb_ctx c;
    memset(&c, 0, sizeof(c));
    c.root = Qnil;
    c.pending_anchor = Qnil;
    c.anchors = rb_hash_new();
    rb_load_call lc;
    lc.c = &c;
    lc.input = input;
    lc.sch = sch;
    lc.st = YEPTRIS_OK;
    lc.own = NULL;
    lc.own_len = 0;
    (void)yep_rb_gc_pause_enter();
    /* The visit reads the input across callback allocations: when the
     * window's opener has not finished disabling the GC (a joiner in a
     * parallel Ractor), read a private copy instead of the source
     * string's bytes (gc_window.h: yep_rb_gc_window_open). */
    if (!yep_rb_gc_window_open()) {
        size_t len = (size_t)RSTRING_LEN(input);
        lc.own = malloc(len ? len : 1);
        if (lc.own == NULL) {
            yep_rb_gc_pause_leave();
            rb_raise(rb_eNoMemError, "yeptris native yaml");
        }
        memcpy(lc.own, RSTRING_PTR(input), len);
        lc.own_len = len;
    }
    rb_ensure(native_load_body, (VALUE)&lc, native_load_ensure, (VALUE)&lc);
    return ctx_result(&c, lc.st);
}

/* load_stream: accumulate documents into an Array. */
typedef struct {
    rb_ctx inner;
    VALUE docs;
    int in_doc;
} rb_stream_ctx;

static int stream_on_doc(void* ctx) {
    rb_stream_ctx* s = (rb_stream_ctx*)ctx;
    if (s->in_doc && !NIL_P(s->inner.root)) {
        rb_ary_push(s->docs, s->inner.root);
    }
    s->inner.root = Qnil;
    s->inner.sp = 0;
    s->in_doc = 1;
    return 0;
}

static VALUE native_load_stream(VALUE self, VALUE input, VALUE schema) {
    (void)self;
    StringValue(input);
    int sch = YEPTRIS_SCHEMA_11_COMPAT;
    if (!NIL_P(schema) && rb_sym2id(schema) == rb_intern("core_12")) {
        sch = YEPTRIS_SCHEMA_12_CORE;
    }
    rb_stream_ctx s;
    memset(&s, 0, sizeof(s));
    s.inner.root = Qnil;
    s.inner.pending_anchor = Qnil;
    s.inner.anchors = rb_hash_new();
    s.docs = rb_ary_new();
    YeptrisVisitVTable vt = k_vt;
    vt.on_doc = stream_on_doc;
    /* trick: the ctx for scalar callbacks is &s.inner, but on_doc needs
     * &s. Use a unified ctx — rebind all callbacks to take stream ctx
     * by making inner the first field (already is). on_doc uses outer;
     * others use inner via same pointer since inner is first field. */
    YeptrisStatus st = yeptris_visit(RSTRING_PTR(input), (size_t)RSTRING_LEN(input),
                                     (YeptrisSchema)sch, &vt, &s);
    if (st == YEPTRIS_OK && !s.inner.failed) {
        if (!NIL_P(s.inner.root) || s.in_doc) {
            rb_ary_push(s.docs, s.inner.root);
        }
        return s.docs;
    }
    return ctx_result(&s.inner, st == YEPTRIS_OK ? YEPTRIS_ERROR_INTERNAL : st);
}

/* GC-strategy surface (TODO.restructure/34): ENV at load sets the
 * default; the setter re-picks at runtime so the CI referee can A/B
 * in-process. Symbols: :disable, :none, :start. */
extern int yep_rb_gc_mode(void);
extern void yep_rb_set_gc_mode(int mode);
extern int yep_rb_ins_mode(void);
extern void yep_rb_set_ins_mode(int mode);
extern int yep_rb_cache_mode(void);
extern void yep_rb_set_cache_mode(int mode);
extern int yep_rb_shape_mode(void);
extern void yep_rb_set_shape_mode(int mode);
extern double yep_rb_scan_time(const char* p, size_t len, int n);

static VALUE native_gc_mode(VALUE self) {
    (void)self;
    switch (yep_rb_gc_mode()) {
    case 1: return ID2SYM(rb_intern("none"));
    case 2: return ID2SYM(rb_intern("start"));
    case 3: return ID2SYM(rb_intern("adaptive"));
    default: return ID2SYM(rb_intern("disable"));
    }
}

static VALUE native_ins_mode(VALUE self) {
    (void)self;
    return yep_rb_ins_mode() == 1 ? ID2SYM(rb_intern("aset")) : ID2SYM(rb_intern("bulk"));
}

static VALUE native_ins_mode_set(VALUE self, VALUE mode) {
    (void)self;
    Check_Type(mode, T_SYMBOL);
    ID id = rb_sym2id(mode);
    if (id == rb_intern("bulk")) yep_rb_set_ins_mode(0);
    else if (id == rb_intern("aset")) yep_rb_set_ins_mode(1);
    else rb_raise(rb_eArgError, "ins_mode must be :bulk or :aset");
    return mode;
}

static VALUE native_cache_mode(VALUE self) {
    (void)self;
    return yep_rb_cache_mode() == 1 ? ID2SYM(rb_intern("off")) : ID2SYM(rb_intern("on"));
}

static VALUE native_cache_mode_set(VALUE self, VALUE mode) {
    (void)self;
    Check_Type(mode, T_SYMBOL);
    ID id = rb_sym2id(mode);
    if (id == rb_intern("on")) yep_rb_set_cache_mode(0);
    else if (id == rb_intern("off")) yep_rb_set_cache_mode(1);
    else rb_raise(rb_eArgError, "cache_mode must be :on or :off");
    return mode;
}

static VALUE native_scan_time(VALUE self, VALUE input, VALUE count) {
    (void)self;
    StringValue(input);
    int n = NUM2INT(count);
    double secs = yep_rb_scan_time(RSTRING_PTR(input), (size_t)RSTRING_LEN(input), n);
    return DBL2NUM(secs / (double)n);
}

static VALUE native_shape_mode(VALUE self) {
    (void)self;
    return yep_rb_shape_mode() == 1 ? ID2SYM(rb_intern("natural")) : ID2SYM(rb_intern("pre"));
}

static VALUE native_shape_mode_set(VALUE self, VALUE mode) {
    (void)self;
    Check_Type(mode, T_SYMBOL);
    ID id = rb_sym2id(mode);
    if (id == rb_intern("pre")) yep_rb_set_shape_mode(0);
    else if (id == rb_intern("natural")) yep_rb_set_shape_mode(1);
    else rb_raise(rb_eArgError, "shape_mode must be :pre or :natural");
    return mode;
}

static VALUE native_gc_mode_set(VALUE self, VALUE mode) {
    (void)self;
    Check_Type(mode, T_SYMBOL);
    ID id = rb_sym2id(mode);
    if (id == rb_intern("disable")) yep_rb_set_gc_mode(0);
    else if (id == rb_intern("none")) yep_rb_set_gc_mode(1);
    else if (id == rb_intern("start")) yep_rb_set_gc_mode(2);
    else if (id == rb_intern("adaptive")) yep_rb_set_gc_mode(3);
    else rb_raise(rb_eArgError, "gc_mode must be :disable, :none, :start, or :adaptive");
    return mode;
}

/* ABI-drift self-check (the #157-audit silent-nil class): the bundle
 * is compiled against a specific yep_dom layout; engine drift makes
 * the walkers read fields at stale offsets — cbor_load returned NIL
 * on valid CBOR in the dev-checkout audit, with no error anywhere.
 * Both walkers must round-trip a known document at load, or Init
 * raises LoadError: lib/yeptris.rb's existing rescue falls back to
 * the FFI ladder (loudly), and the stale bundle never answers with
 * garbage. Runs inside rb_protect so a drifted walk raises instead of
 * crashing the load. */
static VALUE native_self_check_body(VALUE unused) {
    /* JSON: {"a"=>[1, 2.5, "x", true, nil]} */
    const char* json = "{\"a\":[1,2.5,\"x\",true,null]}";
    VALUE j = yep_rb_parse_json(rb_utf8_str_new(json, strlen(json)), 0);
    if (j == Qundef || !RB_TYPE_P(j, T_HASH)) return Qfalse;
    VALUE a = rb_hash_lookup(j, rb_str_new_cstr("a"));
    if (!RB_TYPE_P(a, T_ARRAY) || RARRAY_LEN(a) != 5) return Qfalse;
    if (!RB_INTEGER_TYPE_P(rb_ary_entry(a, 0))) return Qfalse;
    if (!RB_FLOAT_TYPE_P(rb_ary_entry(a, 1))) return Qfalse;
    if (!RB_TYPE_P(rb_ary_entry(a, 2), T_STRING)) return Qfalse;
    if (rb_ary_entry(a, 3) != Qtrue || !NIL_P(rb_ary_entry(a, 4))) return Qfalse;

    /* CBOR: A1 61 6B 01 = {"k" => 1} (canonical, hand-encoded) */
    const char cbor[] = "\xA1\x61\x6B\x01";
    VALUE c = yep_rb_cbor_load(cbor, sizeof(cbor) - 1, 0);
    if (c == Qundef || !RB_TYPE_P(c, T_HASH)) return Qfalse;
    VALUE one = rb_hash_lookup(c, rb_str_new_cstr("k"));
    if (!RB_INTEGER_TYPE_P(one) || !rb_eql(one, INT2FIX(1))) return Qfalse;

    /* CBOR dump (yeptris-ruby#514): the item kernels are the engine's
     * cbor/encode.c law, compiled into this bundle (not exported from
     * the shared library) — pin the bytes they own: a preferred half
     * float, a single, a double, the diagnostic word, a simple(N), an
     * int64 edge, and the canonical key order. {"b"=>1,"a"=>[1,1.5]} ->
     * A2 61 61 82 01 F9 3E 00 61 62 01; "undefined" -> F7; "simple(32)"
     * -> F8 20; -2^63 -> 3B 7F FF FF FF FF FF FF FF. */
    {
        static const char want[] = {'\xA2', 'a', 'a', '\x82', '\x01', '\xF9', '>', '\x00',
                                    'a', 'b', '\x01'};
        VALUE h = rb_hash_new();
        VALUE seq = rb_ary_new();
        rb_ary_push(seq, INT2FIX(1));
        rb_ary_push(seq, DBL2NUM(1.5));
        rb_hash_aset(h, rb_utf8_str_new_cstr("b"), INT2FIX(1));
        rb_hash_aset(h, rb_utf8_str_new_cstr("a"), seq);
        VALUE d = yep_rb_dump_cbor(h, 1);
        if (!RB_TYPE_P(d, T_STRING) || RSTRING_LEN(d) != (long)sizeof(want) ||
            memcmp(RSTRING_PTR(d), want, sizeof(want)) != 0) {
            return Qfalse;
        }
        VALUE u = yep_rb_dump_cbor(rb_utf8_str_new_cstr("undefined"), 1);
        if (!RB_TYPE_P(u, T_STRING) || RSTRING_LEN(u) != 1 || RSTRING_PTR(u)[0] != '\xF7') {
            return Qfalse;
        }
        VALUE s32 = yep_rb_dump_cbor(rb_utf8_str_new_cstr("simple(32)"), 1);
        if (!RB_TYPE_P(s32, T_STRING) || RSTRING_LEN(s32) != 2 || RSTRING_PTR(s32)[0] != '\xF8' ||
            RSTRING_PTR(s32)[1] != 32) {
            return Qfalse;
        }
        static const char neg[] = {'\x3B', '\x7F', '\xFF', '\xFF', '\xFF', '\xFF', '\xFF',
                                   '\xFF', '\xFF'};
        VALUE mn = yep_rb_dump_cbor(LL2NUM(INT64_MIN), 1);
        if (!RB_TYPE_P(mn, T_STRING) || RSTRING_LEN(mn) != (long)sizeof(neg) ||
            memcmp(RSTRING_PTR(mn), neg, sizeof(neg)) != 0) {
            return Qfalse;
        }
        /* a declined shape answers Qundef (the Ruby side maps it): a
         * binary string whose bytes are not ASCII is the per-node
         * route's !binary refusal */
        VALUE bad = yep_rb_dump_cbor(rb_str_new("\xFF", 1), 1);
        if (bad != Qundef) return Qfalse;
    }

#ifndef YEP_NO_D2S_JSON
    /* dump (yeptris-ruby#445): the escape table's three marked bytes
     * in one string — quote, backslash, a C0 control — and the two
     * that must stay raw (0x7F, '/'). The #445 differential caught the
     * positional table with the backslash one slot off; the bytes are
     * pinned here so that can never load again. */
    static const char in[] = {'"', '\\', '\x1F', '\x7F', '/'};
    static const char want[] = {'"',    '\\', '"',  '\\', '\\', '\\', 'u', '0',
                                '0',    '1',  'f',  '\x7F', '/',  '"'};
    VALUE d = yep_rb_dump_json(rb_utf8_str_new(in, (long)sizeof(in)));
    if (!RB_TYPE_P(d, T_STRING) || RSTRING_LEN(d) != (long)sizeof(want) ||
        memcmp(RSTRING_PTR(d), want, sizeof(want)) != 0) {
        return Qfalse;
    }
    /* the round trip: the load face reads the dump face's bytes back */
    VALUE back = yep_rb_parse_json(d, 0);
    if (!RB_TYPE_P(back, T_STRING) || memcmp(RSTRING_PTR(back), in, sizeof(in)) != 0) return Qfalse;
#endif
    return Qtrue;
}

static void native_self_check(void) {
    int state = 0;
    VALUE ok = rb_protect(native_self_check_body, Qnil, &state);
    if (state != 0 || ok != Qtrue) {
        if (state != 0) rb_set_errinfo(Qnil);
        rb_raise(rb_eLoadError,
                 "yeptris: native materializer failed its ABI self-check "
                 "(stale build against a drifted engine?) — refusing to "
                 "register; the FFI ladder will carry the load");
    }
}

/* The per-minor init symbols (the org native-layer contract
 * clause 2): the DOT-FREE bundle name yeptris_native_<major>_<minor>
 * makes MRI dlsym Init_yeptris_native_<minor> from the basename cut
 * at the first dot. The gem-name prefix is load-bearing: the old
 * native_<major>_<minor> name resolved Init_native_<minor> — the
 * same symbol leptris's and teptris's bundles export — and Ruby
 * opens extensions RTLD_LAZY|RTLD_GLOBAL (ruby 3.4 dln.c:388), so on
 * glibc the first-loaded gem's init won and Yeptris::Native stayed
 * undefined (serialbench 2026-12-27). mkmf generates its own
 * .def/exports listing just Init_yeptris_native from the target
 * name, so the per-minor entries are exported here
 * (RUBY_FUNC_EXPORTED) and all route through the one
 * yeptris_native_init body — the moxml double-load lesson: two gems'
 * copies in one process re-running setup must stay idempotent,
 * which the AVAILABLE guard below already guarantees.
 *
 * The body is STATIC and must stay that way (serialbench 2026-12-31,
 * the 0.6.121-0.126 Linux FFI-ladder class): the gem-namespaced stub
 * fixed the require-time symbol lookup, but the body used to be an
 * exported `Init_native` called THROUGH THE PLT. Every tris bundle
 * exports an `Init_native` (leptris's lib/leptris/xml/
 * leptris_native_<minor>.so), and under RTLD_GLOBAL the dynamic
 * linker binds the first-loaded definition into the global scope —
 * so with leptris required first (serialbench boots leptris before
 * yeptris), yeptris's Init_yeptris_native_<minor> branched to
 * LEPTRIS's Init_native (idempotent no-op): the require succeeded,
 * Yeptris::Native stayed undefined, and every JSON/CBOR object-graph
 * call fell to the FFI ladder on glibc (the 12 bundle-bearing Linux
 * envs of the 2026-12-31 fold, ruby 3.3-4.1, 0.10-0.57x; the 3 Linux
 * 3.2 envs have no bundle by design; macOS's two-level namespace and
 * Windows's per-DLL imports bind their own copy, so those lanes were
 * unaffected). A static body is called directly (no PLT), is not
 * preemptible, and exports no `Init_native` for a later gem to hit. */
RUBY_FUNC_EXPORTED void Init_yeptris_native_3_0(void);
RUBY_FUNC_EXPORTED void Init_yeptris_native_3_1(void);
RUBY_FUNC_EXPORTED void Init_yeptris_native_3_2(void);
RUBY_FUNC_EXPORTED void Init_yeptris_native_3_3(void);
RUBY_FUNC_EXPORTED void Init_yeptris_native_3_4(void);
RUBY_FUNC_EXPORTED void Init_yeptris_native_4_0(void);
RUBY_FUNC_EXPORTED void Init_yeptris_native_4_1(void);
static void yeptris_native_init(void) {
    /* Declare the extension Ractor-aware (Ruby 3.0+, yeptris-ruby
     * Ractor campaign): without this every Native method raises
     * Ractor::UnsafeError when called from a non-main Ractor — the
     * JSON.load / JSON.dump / CBOR.load fast paths and the tape
     * column reads all ride this bundle. The C side is audited for
     * it: per-call state lives on the caller's stack (jr, jb, rv_ctx,
     * the token cache); the only process-wide state is the tuning ints
     * (mode knobs, GVL-serialised), one-time-initialised caches
     * (encodings, interned IDs, the frozen GC key-words hash built in
     * yep_rb_init_json), and the GC disable/enable window (process-
     * wide by MRI's design; the was_disabled save restores the prior
     * state). Lazy initialisers publish in an order readers can see
     * (json_dump.c's Date/Time class pair). */
#if defined(HAVE_RB_EXT_RACTOR_SAFE)
    rb_ext_ractor_safe(true);
#endif
    utf8_enc = rb_utf8_encoding();
    yep_rb_init_json();
    yep_rb_init_dump();
    native_self_check();
    VALUE mYep = rb_define_module("Yeptris");
    VALUE mNat = rb_define_module_under(mYep, "Native");
    yep_rb_init_node(mNat); /* Yeptris::Native.init_native_node (node.c, #522) */
    rb_define_singleton_method(mNat, "load_json", native_load_json, -1);
    rb_define_singleton_method(mNat, "cbor_load", native_cbor_load, -1);
    rb_define_singleton_method(mNat, "load", native_load, 2);
    rb_define_singleton_method(mNat, "load_stream", native_load_stream, 2);
    rb_define_singleton_method(mNat, "gc_mode", native_gc_mode, 0);
    rb_define_singleton_method(mNat, "gc_mode=", native_gc_mode_set, 1);
    rb_define_singleton_method(mNat, "ins_mode", native_ins_mode, 0);
    rb_define_singleton_method(mNat, "ins_mode=", native_ins_mode_set, 1);
    rb_define_singleton_method(mNat, "cache_mode", native_cache_mode, 0);
    rb_define_singleton_method(mNat, "cache_mode=", native_cache_mode_set, 1);
    rb_define_singleton_method(mNat, "shape_mode", native_shape_mode, 0);
    rb_define_singleton_method(mNat, "shape_mode=", native_shape_mode_set, 1);
    /* The columnar face's bulk reads (yeptris-ruby#445): one call per
     * typed column over a live tape. The capability const is the
     * binding's probe (the #336 co-init law: the method alone proves
     * nothing when another gem's copy of this ext defined Native). */
    rb_define_singleton_method(mNat, "tape_ints", native_tape_ints, 1);
    rb_define_singleton_method(mNat, "tape_floats", native_tape_floats, 1);
    rb_define_singleton_method(mNat, "tape_strings", native_tape_strings, 1);
    /* The CBOR dump face (#514): ONE C walk of the host tree writes the
     * engine's item bytes (the JSON dump face's mirror). The capability
     * const is the binding's probe (#336 co-init law). */
    rb_define_singleton_method(mNat, "dump_cbor", native_dump_cbor, -1);
    if (!rb_const_defined_at(mNat, rb_intern("DUMP_CBOR"))) {
        rb_define_const(mNat, "DUMP_CBOR", Qtrue);
    }
    if (!rb_const_defined_at(mNat, rb_intern("TAPE_COLUMNS"))) {
        rb_define_const(mNat, "TAPE_COLUMNS", Qtrue);
    }
    rb_define_singleton_method(mNat, "scan_time", native_scan_time, 2);
    /* The dump face (yeptris-ruby#445): registered only when the
     * engine's float printer compiled in (emit/float/fpconv.c rides
     * the vendored tree; an older tree without it builds the bundle
     * with YEP_NO_D2S_JSON and JSON.dump keeps its FFI routes). The
     * capability const is the binding's probe — the leptris bridge's
     * copy of this ext may define Yeptris::Native first without the
     * face (the #336 co-init law), so the method alone proves nothing. */
#ifndef YEP_NO_D2S_JSON
    rb_define_singleton_method(mNat, "dump_json", native_dump_json, 1);
    if (!rb_const_defined_at(mNat, rb_intern("DUMP_JSON"))) {
        rb_define_const(mNat, "DUMP_JSON", Qtrue);
    }
#endif
    /* the leptris bridge vendors this same ext (leptris's
     * lib/leptris/xml/native_3_3.so), so both gems can co-initialize
     * in one process: the second init re-ran rb_define_const and
     * warned "already initialized constant Yeptris::Native::AVAILABLE"
     * — which moxml treated as an adapter load failure and fell back
     * to nokogiri for the rest of the process (yeptris-ruby#336).
     * Re-registration is idempotent: skip the const when the first
     * init (either gem's copy) already defined it. */
    if (!rb_const_defined_at(mNat, rb_intern("AVAILABLE"))) {
        rb_define_const(mNat, "AVAILABLE", Qtrue);
    }
    const char* env = getenv("YEPTRIS_NATIVE_GC");
    if (env != NULL && strcmp(env, "none") == 0) yep_rb_set_gc_mode(1);
    else if (env != NULL && strcmp(env, "start") == 0) yep_rb_set_gc_mode(2);
    else if (env != NULL && strcmp(env, "disable") == 0) yep_rb_set_gc_mode(0);
    else if (env != NULL && strcmp(env, "adaptive") == 0) yep_rb_set_gc_mode(3);
    const char* ins = getenv("YEPTRIS_NATIVE_INSERT");
    if (ins != NULL && strcmp(ins, "aset") == 0) yep_rb_set_ins_mode(1);
    const char* cache = getenv("YEPTRIS_NATIVE_CACHE");
    if (cache != NULL && strcmp(cache, "off") == 0) yep_rb_set_cache_mode(1);
    const char* shape = getenv("YEPTRIS_NATIVE_SHAPE");
    if (shape != NULL && strcmp(shape, "natural") == 0) yep_rb_set_shape_mode(1);
}
/* The per-minor init entries (the org native-layer contract
 * clause 2): the DOT-FREE bundle name yeptris_native_<major>_<minor>
 * makes MRI dlsym Init_yeptris_native_<minor> from the basename cut
 * at the first dot. The gem-name prefix is what makes the symbol
 * unique across the tris gems (leptris and teptris ship
 * Init_native_<minor>; a shared symbol under Ruby's RTLD_GLOBAL
 * dlopen let the first-loaded gem's init win on glibc — serialbench
 * 2026-12-27). mkmf generates its own exports listing just
 * Init_yeptris_native from the target name, so the per-minor entries
 * are exported here and all route through the one yeptris_native_init
 * body — whose AVAILABLE guard keeps a second init (two gems' copies in one
 * process, the #336 class) idempotent. The set covers SUPPORTED_MINORS
 * (3.2/3.3/3.4/4.0/4.1) plus the legacy windows mingw 3.0 leg; a minor
 * outside the set raises the friendly fallback warning instead.
 * 3.0/3.1 ride along for the windows mingw 3.0 leg — its mkmf
 * generates a .def listing Init_yeptris_native_3_0 from the target
 * name, and ld refuses to export a symbol the object does not define
 * ("cannot export Init_yeptris_native_3_0: symbol not defined", the
 * same class as run 45397564333). Each stub calls the file-local body
 * directly: no PLT hop, nothing for another gem's exported Init_native
 * to preempt (the Linux co-load class, serialbench 2026-12-31). */
RUBY_FUNC_EXPORTED void Init_yeptris_native_3_0(void) { yeptris_native_init(); }
RUBY_FUNC_EXPORTED void Init_yeptris_native_3_1(void) { yeptris_native_init(); }
RUBY_FUNC_EXPORTED void Init_yeptris_native_3_2(void) { yeptris_native_init(); }
RUBY_FUNC_EXPORTED void Init_yeptris_native_3_3(void) { yeptris_native_init(); }
RUBY_FUNC_EXPORTED void Init_yeptris_native_3_4(void) { yeptris_native_init(); }
RUBY_FUNC_EXPORTED void Init_yeptris_native_4_0(void) { yeptris_native_init(); }
RUBY_FUNC_EXPORTED void Init_yeptris_native_4_1(void) { yeptris_native_init(); }
