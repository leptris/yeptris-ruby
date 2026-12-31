/* cbor_ruby.c — CBOR decode → Ruby VALUE in one C pass (#157).
 *
 * The FFI ladder's CBOR.load pays decode + a Marshal emit/load round
 * trip; this walks the decoded stream directly, building the same
 * VALUEs the materializer builds (tag-driven scalar semantics,
 * insertion-order mappings), with no intermediate representation.
 *
 * The stack-built sink (yeptris-ruby#514): the decoder's grammar
 * drives callbacks, every scalar lands on a value stack, and a
 * container is built post-order at its close from its members'
 * contiguous run — rb_ary_new_from_values, or rb_hash_new_capa + ONE
 * rb_hash_bulk_insert — the shape the JSON materializer (json_ruby.c,
 * #473) measured cheapest. The previous sink kept the container stack
 * in a Ruby Array (three Array operations per value, plus an
 * rb_hash_aset per pair); the run is the same objects, the same
 * insertion order, the same shapes.
 */
#include <ruby.h>
/* rb_hash_new_capa is Ruby 3.2+; older Rubies grow dynamically (the
 * json_ruby.c guard, verbatim — including its <ruby/version.h>
 * requirement, yeptris-ruby#445: <ruby.h> alone leaves
 * RUBY_API_VERSION_MAJOR undefined). */
#include <ruby/version.h>
#if RUBY_API_VERSION_MAJOR > 3 || (RUBY_API_VERSION_MAJOR == 3 && RUBY_API_VERSION_MINOR >= 2)
#define HASH_NEW_CAPA(n) rb_hash_new_capa(n)
#else
#define HASH_NEW_CAPA(n) rb_hash_new()
#endif
#include <ruby/encoding.h>
#include <stdlib.h>
#include <string.h>

#include "value_stack.h" /* the value-stack spill (json_ruby.c) */
#include "json_swar.h" /* the inline/branch macros */
#include "key_cache.h" /* the per-parse key cache (json_ruby.c #473) */
#include "gc_window.h" /* the shared GC-pause window and the strategy knob */

static rb_encoding* cr_utf8_enc;

#include "cbor/sink.h"
#include "dom/dom.h"
#include "doc.h" /* the public YeptrisDocument wrapper: ->dom */
#include <yeptris/cbor.h>
#include <yeptris/dom.h>
#include <yeptris/resolve.h>

/* ---- the VALUE sink (#157, stack-built #514): bytes -> VALUE in ONE pass
 *
 * The decode grammar drives; these callbacks stage every value and
 * build the containers post-order (the json_ruby.c walk). The value
 * shapes are the previous sink's, verbatim (verified by the binding's
 * differential suite): nil/true/false by tag, ints via LL2NUM (the
 * INT64_MIN text parity wart kept), floats via DBL2NUM (no text round
 * trip), strings copied utf8 (byte strings today ride the same utf8
 * String), map keys interned (values never are).
 *
 * GC: the staging stack lives on the machine stack (conservatively
 * scanned and pinned) and spills into a TypedData-held buffer whose
 * mark function pins every staged value, exactly like the JSON
 * materializer's jr stack. The input buffer is read directly, so
 * decode runs inside the shared GC-pause window (the caller's String
 * may move otherwise — the #160 bus error). */

/* the nesting bound: matches the JSON materializer's frame array */
#define YEP_CR_MAX 1024
/* documents with at most this many staged members stay inline; a
 * wider container spills into the TypedData buffer */
#define YEP_CR_STACK 2048
/* a GC-live window copies an input of this size onto the C stack rather
 * than reading bytes a compacting GC could move (json_ruby.c's sbuf) */
#define YEP_CR_SBUF 4096

typedef struct {
    uint32_t start; /* value-stack index this container's members begin at */
    uint8_t is_map;
} crframe;

typedef struct {
    VALUE stack_inline[YEP_CR_STACK];
    VALUE* stack;
    size_t capa;
    size_t sp;
    VALUE holder; /* the spill's TypedData object (Qnil while inline) */
    jspill* heap;
    crframe fr[YEP_CR_MAX];
    int depth;
    VALUE root;
    int failed;
    kcache kc; /* the per-parse key cache */
    /* the call's arguments travel here (the ensure value is one VALUE) */
    const char* in;
    size_t in_len;
    int strict;
    char sbuf[YEP_CR_SBUF]; /* the private input copy of a GC-live window */
    char* own;              /* the heap copy past sbuf (NULL once released) */
    int gc_paused;          /* this call joined the pause window */
} cr_ctx;

static void cr_fail(cr_ctx* c) { c->failed = 1; }

static void cr_grow(cr_ctx* c) {
    size_t ncapa = c->capa * 2;
    if (ncapa > 0xFFFFFFFFu) {
        cr_fail(c);
        return;
    }
    if (c->holder == Qnil) {
        jspill* s;
        c->holder = yep_jr_spill_new(ncapa, c->stack, c->sp, &s);
        c->heap = s;
    } else {
        (void)yep_jr_spill_grow(c->heap, ncapa);
    }
    c->stack = c->heap->ptr;
    c->capa = ncapa;
}

/* Stage one value (the JR_PUSH macro of json_ruby.c). */
#define CR_PUSH(c, v)                                                    \
    do {                                                                 \
        if ((c)->sp == (c)->capa) {                                      \
            cr_grow(c);                                                  \
            if ((c)->failed) {                                           \
                return 0;                                                \
            }                                                            \
        }                                                                \
        (c)->stack[(c)->sp++] = (v);                                     \
        if ((c)->heap != NULL) {                                         \
            (c)->heap->head = (long)(c)->sp;                             \
        }                                                                \
    } while (0)

/* Map keys repeat across records in CBOR corpora; interning shares one
 * VALUE per distinct key (the json_ruby.c on_key pattern, #157). The
 * fstring table itself is reached once per distinct key: the per-parse
 * open-addressed cache answers a repeat with two integer compares
 * (#514 — rb_enc_interned_str per key was a sixth of the medium
 * fixture's load). The cache knob rides the JSON face's. */
#define cr_key_str(c, p, len)                                                                      \
    ((yep_cache_mode == YEP_CACHE_ON) ? yep_cached(&(c)->kc, cr_utf8_enc, (p), (size_t)(len), 1)                 \
                                      : rb_enc_interned_str((p), (long)(len), cr_utf8_enc))

static int rv_text(void* ctx, const char* s, uint32_t n, uint8_t tag_id, int is_key,
                   const char* tag, uint32_t tag_len) {
    (void)tag;
    (void)tag_len;
    cr_ctx* c = ctx;
    VALUE v;
    switch (tag_id) {
    case YEPTRIS_TAG_NULL:
        v = Qnil;
        break;
    case YEPTRIS_TAG_BOOL:
        v = (n == 4 && memcmp(s, "true", 4) == 0) ? Qtrue : Qfalse;
        break;
    default: /* rendered text (diagnostics, simple(N), key ints) */
        v = rb_utf8_str_new(s, (long)n);
        break;
    }
    (void)is_key;
    CR_PUSH(c, v);
    return 1;
}

static int rv_int(void* ctx, int negative, uint64_t mag, int is_key, const char* tag,
                  uint32_t tag_len) {
    (void)tag;
    (void)tag_len;
    (void)is_key;
    cr_ctx* c = ctx;
    VALUE v;
    if (negative && mag == (uint64_t)1 << 63) {
        /* parity: the DOM path's strtoll guard renders INT64_MIN a
         * String today; the differential suite pins it */
        v = rb_utf8_str_new("-9223372036854775808", 20);
    } else {
        v = LL2NUM(negative ? -(int64_t)mag : (int64_t)mag);
    }
    CR_PUSH(c, v);
    return 1;
}

static int rv_float(void* ctx, double dv, int is_key, const char* tag, uint32_t tag_len) {
    (void)is_key;
    (void)tag;
    (void)tag_len;
    CR_PUSH((cr_ctx*)ctx, DBL2NUM(dv));
    return 1;
}

static int rv_str(void* ctx, const unsigned char* p, uint32_t n, int borrowed, int is_key,
                  const char* tag, uint32_t tag_len) {
    (void)borrowed;
    (void)tag;
    (void)tag_len;
    cr_ctx* c = ctx;
    VALUE v = is_key ? cr_key_str(c, (const char*)p, n) : rb_utf8_str_new((const char*)p, (long)n);
    CR_PUSH(c, v);
    return 1;
}

static int rv_bytes(void* ctx, const unsigned char* p, uint32_t n, int borrowed, int is_key,
                    const char* tag, uint32_t tag_len) {
    /* parity: byte strings ride the same utf8 String today */
    return rv_str(ctx, p, n, borrowed, is_key, tag, tag_len);
}

static int rv_open(void* ctx, int is_map, uint64_t cap, const char* tag, uint32_t tag_len) {
    (void)cap;
    (void)tag;
    (void)tag_len;
    cr_ctx* c = ctx;
    if (c->failed || c->depth >= YEP_CR_MAX) {
        cr_fail(c);
        return 0;
    }
    c->fr[c->depth].start = (uint32_t)c->sp;
    c->fr[c->depth].is_map = (uint8_t)(is_map != 0);
    c->depth++;
    return 1;
}

static int rv_close(void* ctx, int is_map) {
    (void)is_map;
    cr_ctx* c = ctx;
    if (c->failed || c->depth <= 0) {
        cr_fail(c);
        return 0;
    }
    c->depth--;
    const crframe* f = &c->fr[c->depth];
    size_t n = c->sp - f->start;
    VALUE* run = c->stack + f->start;
    VALUE v;
    if (!f->is_map) {
        v = n ? rb_ary_new_from_values((long)n, run) : rb_ary_new();
    } else if ((n & 1u) != 0) {
        cr_fail(c); /* the decoder never delivers an odd run */
        return 0;
    } else {
        v = n ? HASH_NEW_CAPA((long)(n / 2)) : rb_hash_new();
        if (n) {
            rb_hash_bulk_insert((long)n, (const VALUE*)run, v);
        }
    }
    c->sp = f->start;
    CR_PUSH(c, v);
    return 1;
}

static VALUE cr_body(VALUE arg) {
    cr_ctx* c = (cr_ctx*)arg;
    static const yep_cbor_sink RV_SINK = {
        NULL, rv_text, rv_int, rv_float, rv_str, rv_bytes, rv_open, rv_close,
    };
    yep_cbor_sink sink = RV_SINK;
    sink.ctx = c;
    YeptrisStatus st = yep_cbor_decode_gen((const unsigned char*)c->in, c->in_len, c->strict,
                                           NULL, &sink);
    if (st != YEPTRIS_OK || c->failed || c->sp != 1) {
        c->failed = 1;
    } else {
        c->root = c->stack[0];
    }
    return Qnil;
}

static VALUE cr_ensure(VALUE arg) {
    cr_ctx* c = (cr_ctx*)arg;
    if (c->holder != Qnil) {
        /* release the buffer now: the decode is over, and the object
         * must not describe freed memory when the collector finds it */
        jspill* s = c->heap;
        if (s != NULL) {
            if (s->ptr != NULL) {
                ruby_xfree(s->ptr);
                s->ptr = NULL;
            }
            s->head = 0;
            RTYPEDDATA_DATA(c->holder) = NULL;
            ruby_xfree(s);
        }
        c->heap = NULL;
        c->holder = Qnil;
        c->stack = c->stack_inline;
    }
    if (c->own != NULL) {
        free(c->own);
        c->own = NULL;
    }
    if (c->gc_paused) {
        c->gc_paused = 0;
        yep_rb_gc_pause_leave();
    }
    return Qnil;
}

VALUE yep_rb_cbor_load(const char* p, size_t len, int strict) {
    if (cr_utf8_enc == NULL) {
        cr_utf8_enc = rb_utf8_encoding();
    }
    cr_ctx c;
    c.stack = c.stack_inline;
    c.capa = YEP_CR_STACK;
    c.sp = 0;
    c.holder = Qnil;
    c.heap = NULL;
    c.depth = 0;
    c.failed = 0;
    c.root = Qnil;
    memset(c.kc.used, 0, sizeof(c.kc.used)); /* only the bitmap: the entries are written before read */
    c.in_len = len;
    c.strict = strict;
    c.own = NULL;
    c.gc_paused = 0;
    /* The GC strategy is the knob's (Yeptris::Native.gc_mode, the JSON
     * face's law): a paused window reads the caller's bytes directly —
     * nothing can move them while the collector cannot run — and the
     * window restores the prior state exactly (#259's polarity: a
     * pre-disabled GC stays disabled). A GC-live lane (`none`, the
     * arm64 default, or a joiner that arrived before the window's
     * opener finished disabling the GC: yep_rb_gc_window_open() == 0)
     * reads the bytes directly only while compaction is off (it is, by
     * default); otherwise a private copy backs the cursor (the #160
     * bus-error class, json_ruby.c's rule). The rb_ensure carries the
     * release (and the window's leave) across a raise out of any
     * allocation inside the decode. */
    int in_window = yep_rb_gc_mode() != YEP_GC_NONE;
    if (in_window) {
        (void)yep_rb_gc_pause_enter();
        c.gc_paused = 1;
    }
    int paused = in_window && yep_rb_gc_window_open();
    if (paused) {
        c.in = p;
    } else if (len <= sizeof(c.sbuf)) {
        memcpy(c.sbuf, p, len);
        c.in = c.sbuf;
    } else if (!yep_rb_gc_compacting()) {
        c.in = p;
    } else {
        c.own = malloc(len ? len : 1);
        if (c.own == NULL) {
            if (c.gc_paused) { /* leave the window before raising */
                c.gc_paused = 0;
                yep_rb_gc_pause_leave();
            }
            rb_raise(rb_eNoMemError, "yeptris native cbor");
        }
        memcpy(c.own, p, len);
        c.in = c.own;
    }
    rb_ensure(cr_body, (VALUE)&c, cr_ensure, (VALUE)&c);
    if (c.failed) {
        return Qundef;
    }
    return c.root;
}
