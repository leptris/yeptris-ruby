
/* json_ruby.c — fused RFC 8259 → Ruby VALUE (TODO.restructure/22).
 *
 * The stack-built materializer (yeptris-ruby#473). ONE non-recursive
 * walk: every value lands on a value stack, and a container is built
 * post-order from its members' contiguous run — rb_ary_new_from_values,
 * or rb_hash_new_capa + ONE rb_hash_bulk_insert at the exact pair
 * count. Nothing is allocated per member on the way in (the recursive
 * descent this replaces grew arrays push by push and staged each
 * object's pairs twice), so the cost per JSON value is one scan and
 * one MRI allocation, and nothing else. The json gem's own parser has
 * the same shape; what this file adds is the engine's scan kernels,
 * inline where they are hottest, and a key cache that never interns
 * the same key twice.
 *
 *   keys    — fstrings (rb_enc_interned_str) behind a per-parse
 *             open-addressed cache: a hit is two integer compares (the
 *             key's first 8 bytes and its length), and MRI never
 *             duplicates a frozen key at the insert
 *   values  — fresh unfrozen Strings, exactly JSON.parse's shape (a
 *             value cache was measured a LOSS: unique values pay the
 *             probe, and a shared value must be frozen)
 *   scan    — the clean-string and short-integer fast paths inline;
 *             everything else defers to the engine kernels, which stay
 *             the ONE grammar authority (every rejection — raw C0,
 *             unterminated, a YAML-only escape, a lone surrogate — is
 *             the byte-for-byte answer the previous route gave) */
#include <ruby.h>
/* rb_hash_new_capa is Ruby 3.2+; older Rubies grow dynamically (the
 * FFI fallback stays correct on every minor either way).
 * <ruby/version.h> is REQUIRED (yeptris-ruby#445): <ruby.h> alone does
 * not define RUBY_API_VERSION_MAJOR (verified with cc -E on 3.4 and
 * 4.0 — the compiler said so at every build: "'RUBY_API_VERSION_MAJOR'
 * is not defined, evaluates to 0"), so the branch always took
 * rb_hash_new() and the exact-capacity allocation never ran. */
#include <ruby/version.h>
#if defined(RUBY_API_VERSION_CODE) && RUBY_API_VERSION_CODE >= 40100
/* Ruby 4.1+ moved GC disable to per-Ractor holds on the process-wide
 * switch: the window below is held per Ractor through Ractor-local
 * storage (see the window comment). */
#define YEP_GC_RACTOR_HOLDS 1
#include <ruby/ractor.h>
#endif
#if RUBY_API_VERSION_MAJOR > 3 || (RUBY_API_VERSION_MAJOR == 3 && RUBY_API_VERSION_MINOR >= 2)
#define HASH_NEW_CAPA(n) rb_hash_new_capa(n)
#else
#define HASH_NEW_CAPA(n) rb_hash_new()
#endif

#include <ruby/encoding.h>
#include <ruby/intern.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include "parse/scalars.h"
#include <yeptris/visit.h>
#include <yeptris/tape.h> /* the columnar face's bulk reads (#445) */
#include "scan/json.h"

/* The nesting bound: a document deeper than this is an error, never a
 * recursion (the walk is iterative — the bound is the frame array's). */
#define YEP_JR_MAX 1000

/* The byte-lane helpers (inline/branch macros, the ctz, the 8-byte SWAR
 * filter for '"', '\\' and the C0 bytes), shared with the JSON writer. */
#include "json_swar.h"
#include "value_stack.h" /* the value-stack spill, shared with cbor_ruby.c */

/* the key cache (the struct, the open-addressed probe and the knob's
 * enum live in key_cache.h — shared with the CBOR sink, cbor_ruby.c) */
#include "key_cache.h"
#include "gc_window.h" /* the shared pause window and the GC knob's enum */

int yep_cache_mode = YEP_CACHE_ON;

/* Insert strategy (TODO.restructure/34): bulk = the object's whole
 * pair run in ONE rb_hash_bulk_insert; aset = the per-pair
 * rb_hash_aset loop (the evidence row — it pays the update path per
 * pair). The strict-dup verdict rides either (see jr_dup_after_bulk). */
enum { YEP_INS_BULK = 0, YEP_INS_ASET = 1 };
static int yep_ins_mode = YEP_INS_BULK;

/* Allocation-shape knob (TODO.restructure/39): pre = capa(8) up front;
 * natural = rb_ary_new() so small arrays stay EMBEDDED in the RVALUE.
 * The stack-built walk builds every container post-order at its exact
 * member count, which is the natural shape by construction — the knob
 * is kept (the CI matrix sets it per row) and the setter still
 * validates its two symbols, but the walk no longer branches on it. */
enum { YEP_SHAPE_PRE = 0, YEP_SHAPE_NATURAL = 1 };
#if defined(__aarch64__) || defined(__arm__) || defined(__ARMEL__) || defined(_M_ARM64)
#define YEP_SHAPE_DEFAULT YEP_SHAPE_NATURAL
#else
#define YEP_SHAPE_DEFAULT YEP_SHAPE_PRE
#endif
static int yep_shape_mode = YEP_SHAPE_DEFAULT;


/* ---- the value stack -----------------------------------------------------
 * A container's direct members accumulate here and collapse into ONE
 * object at its close. The first YEP_JR_STACK values live on the
 * machine stack (GC-scanned, and pinned under compaction); a wider
 * document spills into a TypedData-held buffer whose mark function
 * pins every staged value — never malloc'd memory the collector cannot
 * see (yeptris-ruby#279: the heap staging that recycled mid-parse
 * slots). `head` is kept equal to the live count across every
 * allocation, so the mark function sees exactly what is staged. */
#define YEP_JR_STACK 2048
/* Documents up to this size take their private copy on the C stack: the
 * malloc/free pair was a tenth of the 142-byte lane. */
#define YEP_JR_SBUF 4096

static void jr_spill_mark(void* ptr) {
    jspill* s = (jspill*)ptr;
    if (s != NULL && s->ptr != NULL) {
        for (long i = 0; i < s->head; i++) {
            rb_gc_mark(s->ptr[i]); /* rb_gc_mark PINS: the buffer's copies stay valid */
        }
    }
}

static void jr_spill_free(void* ptr) {
    jspill* s = (jspill*)ptr;
    if (s != NULL) {
        if (s->ptr != NULL) {
            ruby_xfree(s->ptr);
            s->ptr = NULL;
        }
        ruby_xfree(s);
    }
}

static size_t jr_spill_memsize(const void* ptr) {
    const jspill* s = (const jspill*)ptr;
    return sizeof(jspill) + (s != NULL && s->ptr != NULL ? (size_t)s->capa * sizeof(VALUE) : 0);
}

static const rb_data_type_t jr_spill_type = {
    "Yeptris/Native/json_stack",
    { jr_spill_mark, jr_spill_free, jr_spill_memsize, },
    0, 0, RUBY_TYPED_FREE_IMMEDIATELY
};

/* The spill's two operations, exported to the CBOR sink (value_stack.h):
 * cbor_ruby.c stages its container members on the same kind of stack. */
VALUE yep_jr_spill_new(size_t ncapa, const VALUE* from, size_t sp, jspill** out) {
    jspill* s;
    VALUE holder = TypedData_Make_Struct(0, jspill, &jr_spill_type, s);
    VALUE* ptr = ALLOC_N(VALUE, ncapa);
    if (sp > 0) {
        MEMCPY(ptr, from, VALUE, sp);
    }
    s->ptr = ptr;
    s->capa = (long)ncapa;
    s->head = (long)sp;
    *out = s;
    return holder;
}

VALUE* yep_jr_spill_grow(jspill* s, size_t ncapa) {
    VALUE* old = s->ptr;
    VALUE* ptr = ALLOC_N(VALUE, ncapa);
    MEMCPY(ptr, old, VALUE, (size_t)s->head);
    s->ptr = ptr; /* published before the old buffer dies */
    s->capa = (long)ncapa;
    ruby_xfree(old);
    return ptr;
}

/* ---- container frames ---------------------------------------------------- */
enum { YEP_FR_SEQ = 0, YEP_FR_MAP = 1 };
/* seq: VALUE_OR_CLOSE | COMMA_OR_CLOSE. map: KEY_OR_CLOSE | COMMA_OR_CLOSE | COLON
 * (the key after a comma is consumed inline by the map arm). */
enum { YEP_EX_VALUE_OR_CLOSE = 0, YEP_EX_COMMA_OR_CLOSE = 1, YEP_EX_COLON = 2 };

typedef struct {
    uint32_t start; /* the stack index this container's members begin at */
    uint8_t kind;
    uint8_t expect;
} jframe;

typedef struct {
    const char* p;
    size_t len;
    size_t i;
    int err;
    rb_encoding* enc;
    int strict_dup; /* json gem >= 3: duplicate keys raise (issue #37) */
    VALUE dup_key;
    VALUE root;
    size_t nalloc; /* RVALUEs built in this window (the GC policy's input) */
    char* own;     /* the heap input copy for the documents past sbuf (NULL once released) */
    char sbuf[YEP_JR_SBUF]; /* the private input copy: no malloc on the small lane */
    int gc_paused; /* this call joined the GC-pause window */
    int gc_owner;  /* 1 when this call opened the window (paused the GC) */
    /* the value stack */
    VALUE inline_stack[YEP_JR_STACK];
    VALUE* stack;
    size_t capa;
    size_t sp;
    VALUE holder; /* the spill's TypedData object (Qnil while inline) */
    jspill* heap;
    /* the container frames */
    jframe fr[YEP_JR_MAX];
    int depth;
    /* the key cache */
    kcache kc;
} jr;

static JR_INLINE void jr_ws(jr* j) {
    const char* p = j->p;
    size_t i = j->i, len = j->len;
    /* one compare for the common case: any byte above 0x20 is not
     * whitespace (',' '}' ']' ':' '"' all land here); a control byte
     * outside the four whitespace stays for the grammar to reject */
    while (i < len) {
        unsigned char c = (unsigned char)p[i];
        if (c > ' ') {
            break;
        }
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
            i++;
            continue;
        }
        break;
    }
    j->i = i;
}

/* Grow the value stack. The new buffer is allocated and filled BEFORE
 * the old one is released: an allocation can run the GC, and the mark
 * function must be looking at a complete, valid buffer throughout. */
static JR_NOINLINE void jr_grow(jr* j) {
    size_t ncapa = j->capa * 2;
    if (ncapa > 0xFFFFFFFFu) {
        j->err = -2; /* a single container's members past 2^32: out of the walk's model */
        return;
    }
    if (j->holder == Qnil) {
        jspill* s;
        j->holder = yep_jr_spill_new(ncapa, j->stack, j->sp, &s);
        j->heap = s;
    } else {
        (void)yep_jr_spill_grow(j->heap, ncapa);
    }
    j->stack = j->heap->ptr;
    j->capa = ncapa;
}

/* Stage one value. A macro (not a call): every value of the document
 * passes through it, and the first cut's profile showed the call. The
 * grow path is cold and out of line; the spilled stack's live count is
 * kept equal to sp across every later allocation (the mark function
 * reads it). Callers are void functions — the error exit returns. */
#define JR_PUSH(j, v)                                                                        \
    do {                                                                                     \
        if (JR_UNLIKELY((j)->sp == (j)->capa)) {                                            \
            jr_grow(j);                                                                      \
            if (JR_UNLIKELY((j)->err != 0)) {                                               \
                return;                                                                      \
            }                                                                                \
        }                                                                                    \
        (j)->stack[(j)->sp++] = (v);                                                         \
        if (JR_UNLIKELY((j)->heap != NULL)) {                                               \
            (j)->heap->head = (long)(j)->sp;                                                 \
        }                                                                                    \
    } while (0)

/* ---- strings ------------------------------------------------------------- */

/* The clean-string fast path: no backslash, no C0, closed inside the
 * document. Returns 1 with *close at the closing quote; 0 hands the
 * string to the engine kernel unchanged (the cursor has not moved).
 * 16 bytes per step for long strings, then the 8- and 4-byte SWAR
 * lanes, so a key or value shorter than 16 bytes is one or two masked
 * loads instead of a word step plus a byte tail. */
static JR_INLINE int jr_scan_string(const char* p, size_t len, size_t open, size_t* close) {
    size_t i = open + 1;
    for (;;) {
        if (len - i >= 8) {
            uint64_t w;
            memcpy(&w, p + i, 8);
            uint64_t m = YEP_STR_MASK(w);
            if (m == 0) {
                i += 8;
                /* two clean words mean a long token: skip 16 bytes a
                 * step until a flagged word appears (the short keys and
                 * values never reach here) */
                if (i - (open + 1) >= 16) {
                    while (len - i >= 16) {
                        uint64_t a, b;
                        memcpy(&a, p + i, 8);
                        memcpy(&b, p + i + 8, 8);
                        if ((YEP_STR_MASK(a) | YEP_STR_MASK(b)) != 0) {
                            break;
                        }
                        i += 16;
                    }
                }
                continue;
            }
            i += (long)YEP_LANE(m);
        } else if (len - i >= 4) {
            uint32_t w;
            memcpy(&w, p + i, 4);
            uint32_t m = YEP_STR_MASK32(w);
            if (m == 0) {
                i += 4;
                continue;
            }
            i += YEP_LANE32(m);
        }
        if (i >= len) {
            return 0; /* unterminated */
        }
        unsigned char c = (unsigned char)p[i];
        if (c == '"') {
            *close = i;
            return 1;
        }
        if (c < 0x20 || c == '\\') {
            return 0; /* the kernel judges (and positions the error) */
        }
        i++;
    }
}

/* The byte after a literal or a number: the engine kernels' own
 * delimiter contract ("1x" and "truex" are a YAML plain, not JSON). */
static JR_INLINE int yep_json_delim(char c) {
    return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == ',' || c == ']' || c == '}' ||
           c == ':';
}

/* A string the fast path did not settle (escapes, or anything the
 * kernel rejects): the engine kernel is the ONE grammar authority —
 * its verdict, its cursor and its error position are what the previous
 * route produced. Escapes are then decoded IN PLACE inside the new
 * String — a JSON escape never expands (two bytes become one, \uXXXX
 * six become one to four), so the raw span's own copy is the largest
 * the decoded text can be and no scratch buffer is needed. as_key: an
 * fstring through the cache; else a fresh unfrozen String. */
static JR_NOINLINE VALUE jr_string_slow(jr* j, size_t open, int as_key) {
    size_t close = 0;
    int esc = 0;
    j->i = open;
    if (!yep_json_string(j->p, j->len, &j->i, &close, &esc)) {
        j->err = -2;
        return Qnil;
    }
    const char* sp = j->p + open + 1;
    size_t sl = close - open - 1;
    if (!esc) {
        if (as_key && yep_cache_mode == YEP_CACHE_ON) {
            return yep_cached(&j->kc, j->enc, sp, sl, 1);
        }
        j->nalloc += (as_key == 0);
        return rb_enc_str_new(sp, (long)sl, j->enc);
    }
    if (close > 0xFFFFFFFFu) {
        j->err = -2; /* the decoder's offsets are uint32 (the previous route's bound) */
        return Qnil;
    }
    VALUE s = rb_enc_str_new(sp, (long)sl, j->enc);
    uint32_t n = yep_finish_double_into(j->p, (uint32_t)(open + 1), (uint32_t)close, RSTRING_PTR(s),
                                        (uint32_t)sl);
    rb_str_set_len(s, (long)n);
    if (as_key) {
        /* the decoded bytes take the same road as a clean key */
        if (yep_cache_mode != YEP_CACHE_ON) {
            return s;
        }
        return yep_cached(&j->kc, j->enc, RSTRING_PTR(s), (size_t)n, 1);
    }
    j->nalloc++;
    return s;
}

/* ---- numbers ------------------------------------------------------------- */

/* The kernel's number walk: float text, 19+ digits, the int64 edge.
 * The inline fast path in jr_run settled every short integer that a
 * delimiter closes; this is everything else, with the kernel's grammar
 * and conversion (ONE walk, values out). */
static JR_NOINLINE VALUE jr_number_slow(jr* j, size_t start) {
    int shape = 0;
    int64_t iv = 0;
    double dv = 0.0;
    j->i = start;
    if (!yep_json_number_scan(j->p, j->len, &j->i, &shape, &iv, &dv)) {
        j->err = -2;
        return Qnil;
    }
    j->nalloc++;
    if (shape == 0) {
        return LL2NUM(iv);
    }
    if (shape == 1) {
        return DBL2NUM(dv);
    }
    /* integer text beyond int64: exact Bignum from the validated span
     * (JSON.parse's behavior). Absurd lengths degrade to the approximate
     * double. */
    size_t n = j->i - start;
    if (n < 512) {
        char buf[512];
        memcpy(buf, j->p + start, n);
        buf[n] = '\0';
        return rb_cstr_to_inum(buf, 10, TRUE);
    }
    return DBL2NUM(dv);
}

/* ---- the strict-dup verdict --------------------------------------------- */

/* The first key that repeats in a pair run (error path only). */
static JR_NOINLINE VALUE jr_find_dup(size_t pn, const VALUE* pv) {
    VALUE set = HASH_NEW_CAPA((long)(pn / 2));
    for (size_t i = 0; i + 1 < pn; i += 2) {
        long before = (long)RHASH_SIZE(set);
        rb_hash_aset(set, pv[i], Qtrue);
        if ((long)RHASH_SIZE(set) == before) {
            return pv[i];
        }
    }
    return Qnil;
}

/* rb_hash_bulk_insert is last-wins, so a duplicate key collapses
 * entries — one RHASH_SIZE compare against the pairs that landed
 * settles it in O(1), the shape of json 3.1.0's own parser
 * (json_decode_object). The offending key is located only on the error
 * path. Returns nonzero when j->err is set. */
static JR_INLINE int jr_dup_after_bulk(jr* j, VALUE h, size_t pn, const VALUE* pv) {
    if (JR_UNLIKELY(j->strict_dup) && (size_t)RHASH_SIZE(h) != pn / 2) {
        j->err = -3;
        j->dup_key = jr_find_dup(pn, pv);
        return 1;
    }
    return 0;
}

/* ---- the walk ------------------------------------------------------------ */

/* Build the top frame's container from its members' run, pop the frame,
 * and stage the container where the run began. */
static void jr_close(jr* j) {
    jframe* f = &j->fr[j->depth - 1];
    size_t n = j->sp - f->start;
    VALUE* run = j->stack + f->start;
    VALUE c;
    if (f->kind == YEP_FR_SEQ) {
        c = n ? rb_ary_new_from_values((long)n, run) : rb_ary_new();
        j->nalloc++;
    } else if (n == 0 || yep_ins_mode == YEP_INS_BULK) {
        c = n ? HASH_NEW_CAPA((long)(n / 2)) : rb_hash_new();
        j->nalloc++;
        if (n) {
            rb_hash_bulk_insert((long)n, (const VALUE*)run, c);
            if (jr_dup_after_bulk(j, c, n, run)) {
                return;
            }
        }
    } else {
        /* the aset evidence row: the per-pair update path, with the
         * strict probe per pair */
        c = HASH_NEW_CAPA((long)(n / 2));
        j->nalloc++;
        for (size_t i = 0; i + 1 < n; i += 2) {
            if (j->strict_dup && !NIL_P(rb_hash_aref(c, run[i]))) {
                j->err = -3;
                j->dup_key = run[i];
                return;
            }
            rb_hash_aset(c, run[i], run[i + 1]);
        }
    }
    j->sp = f->start;
    j->depth--;
    JR_PUSH(j, c);
}

/* The whole document in ONE loop: `value` parses the value the cursor
 * owes (a scalar is staged and control falls to the delimiter logic;
 * an opened container loops back for its first member), and the
 * delimiter logic hands the next value back to it. Every error
 * position is the byte the recursive route reported (its grammar points
 * are reproduced one for one), so the message a consumer pinned stays:
 * the depth bound is judged BEFORE the whitespace except for a sequence
 * that has just opened (that route skipped it first), a string's
 * failure lands on its opening quote, and every structural error lands
 * on the offending byte or the end of the document. */
static void jr_run(jr* j) {
    const char* p = j->p;
    const size_t len = j->len;
    rb_encoding* enc = j->enc;

value: /* a value is expected at j->i */
    if (j->depth > 0 && j->fr[j->depth - 1].kind == YEP_FR_SEQ &&
        j->fr[j->depth - 1].expect == YEP_EX_VALUE_OR_CLOSE) {
        /* a sequence has just opened: the empty form, or its first member
         * (a map in this state is handled by its own arm, below) */
        jr_ws(j);
        if (j->i < len && p[j->i] == ']') {
            j->i++;
            jr_close(j);
            goto after_value;
        }
        j->fr[j->depth - 1].expect = YEP_EX_COMMA_OR_CLOSE; /* before the value: it may open a container */
        if (j->depth >= YEP_JR_MAX) {
            j->err = -2;
            return;
        }
    } else if (j->depth >= YEP_JR_MAX) {
        j->err = -2;
        return;
    }
    jr_ws(j);
    if (j->i >= len) {
        j->err = -2;
        return;
    }
    {
        const size_t at = j->i;
        const unsigned char c = (unsigned char)p[at];
        if (c == '"') {
            size_t close;
            if (jr_scan_string(p, len, at, &close)) {
                j->i = close + 1;
                j->nalloc++;
                VALUE s = rb_enc_str_new(p + at + 1, (long)(close - at - 1), enc);
                JR_PUSH(j, s);
                goto after_value;
            }
            VALUE s = jr_string_slow(j, at, 0);
            if (JR_UNLIKELY(j->err != 0)) {
                return;
            }
            JR_PUSH(j, s);
            goto after_value;
        }
        if (c == '{') {
            jframe* f = &j->fr[j->depth];
            f->start = (uint32_t)j->sp;
            f->kind = YEP_FR_MAP;
            f->expect = YEP_EX_VALUE_OR_CLOSE; /* the first key, or '}' */
            j->depth++;
            j->i = at + 1;
            goto after_value; /* the map arm: a key or the empty form */
        }
        if (c == '[') {
            jframe* f = &j->fr[j->depth];
            f->start = (uint32_t)j->sp;
            f->kind = YEP_FR_SEQ;
            f->expect = YEP_EX_VALUE_OR_CLOSE;
            j->depth++;
            j->i = at + 1;
            goto value; /* "just opened": the empty form or the first member */
        }
        if (c == 't' || c == 'f' || c == 'n') {
            /* the literals inline: a 4-byte compare and the delimiter rule */
            const size_t need = (c == 'f') ? 5u : 4u;
            int ok = 0;
            if (len - at >= need) {
                uint32_t w;
                memcpy(&w, p + at, 4);
                ok = (c == 't') ? (w == YEP_U32('t', 'r', 'u', 'e'))
                                : (c == 'f') ? (w == YEP_U32('f', 'a', 'l', 's'))
                                             : (w == YEP_U32('n', 'u', 'l', 'l'));
                if (ok && c == 'f') {
                    ok = (p[at + 4] == 'e');
                }
            }
            if (ok && (at + need >= len || yep_json_delim(p[at + need]))) {
                j->i = at + need;
                JR_PUSH(j, (c == 't') ? Qtrue : (c == 'f') ? Qfalse : Qnil);
                goto after_value;
            }
            if (!yep_json_literal(p, len, &j->i,
                                  (c == 't') ? "true" : (c == 'f') ? "false" : "null")) {
                j->err = -2;
                return;
            }
            JR_PUSH(j, (c == 't') ? Qtrue : (c == 'f') ? Qfalse : Qnil);
            goto after_value;
        }
        if (c == '-' || (c >= '0' && c <= '9')) {
            /* the short-integer fast path: -?(0|[1-9][0-9]{0,17}) closed
             * by a delimiter — the kernel's own grammar and contract, so a
             * number it rejects ("01", "1x") never settles here */
            const int neg = (c == '-');
            size_t k = at + (size_t)neg;
            uint64_t mag = 0;
            unsigned nd = 0;
            while (k < len && nd <= 18) {
                unsigned char d = (unsigned char)p[k];
                if (d < '0' || d > '9') {
                    break;
                }
                mag = mag * 10u + (uint64_t)(d - '0');
                nd++;
                k++;
            }
            if (nd >= 1 && nd <= 18 && !(nd > 1 && p[at + (size_t)neg] == '0') &&
                (k >= len || yep_json_delim(p[k]))) {
                j->i = k;
                j->nalloc++;
                JR_PUSH(j, LL2NUM(neg ? -(int64_t)mag : (int64_t)mag));
                goto after_value;
            }
            VALUE v = jr_number_slow(j, at);
            if (JR_UNLIKELY(j->err != 0)) {
                return;
            }
            JR_PUSH(j, v);
            goto after_value;
        }
        j->err = -2;
        return;
    }

after_value: /* a value is staged for the frame below (or the document is done) */
    for (;;) {
        if (j->depth == 0) {
            break;
        }
        jframe* f = &j->fr[j->depth - 1];
        jr_ws(j);
        const size_t at = j->i;
        if (f->kind == YEP_FR_SEQ) {
            if (at < len && p[at] == ',') {
                j->i = at + 1;
                goto value;
            }
            if (at < len && p[at] == ']') {
                j->i = at + 1;
                jr_close(j);
                if (JR_UNLIKELY(j->err != 0)) {
                    return;
                }
                continue; /* the array is staged in ITS parent */
            }
            j->err = -2; /* at is the offending byte, or the end of the document */
            return;
        }
        if (f->expect == YEP_EX_COLON) {
            if (at >= len || p[at] != ':') {
                j->err = -2;
                return;
            }
            j->i = at + 1;
            f->expect = YEP_EX_COMMA_OR_CLOSE; /* before the value: it may open a container */
            goto value;
        }
        if (at < len && p[at] == '}') {
            j->i = at + 1;
            jr_close(j);
            if (JR_UNLIKELY(j->err != 0)) {
                return;
            }
            continue; /* the object is staged in ITS parent */
        }
        if (f->expect == YEP_EX_COMMA_OR_CLOSE) {
            /* after a pair, only , or } */
            if (at >= len || p[at] != ',') {
                j->err = -2;
                return;
            }
            j->i = at + 1;
            jr_ws(j);
        }
        /* the first member and every member after a comma: a string key */
        if (j->i >= len || p[j->i] != '"') {
            j->err = -2;
            return;
        }
        {
            const size_t open = j->i;
            size_t close;
            VALUE key;
            if (jr_scan_string(p, len, open, &close)) {
                j->i = close + 1;
                key = (yep_cache_mode == YEP_CACHE_ON)
                          ? yep_cached(&j->kc, enc, p + open + 1, close - open - 1, 1)
                          : rb_enc_str_new(p + open + 1, (long)(close - open - 1), enc);
            } else {
                key = jr_string_slow(j, open, 1);
                if (JR_UNLIKELY(j->err != 0)) {
                    return;
                }
            }
            JR_PUSH(j, key);
        }
        f->expect = YEP_EX_COLON;
    }
    if (j->err == 0) {
        jr_ws(j);
        if (j->i != len) {
            j->err = -2; /* trailing content */
        }
    }
    if (j->err == 0) {
        j->root = j->sp == 1 ? j->stack[0] : Qnil;
    }
}


/* GC strategy for the parse window (TODO.restructure/34): JSON.parse
 * pays minor GCs mid-parse and recycles slots continuously; a blanket
 * disable defers every collection — fresh pages each iteration, which
 * is cheap idle and expensive exactly under memory contention (the
 * loaded-box regression). The strategy is a runtime choice so the CI
 * referee can A/B without rebuilds:
 *   disable  — pause GC for the window
 *   none     — never pause
 *   start    — pause, then one gc_start before returning
 *              (pay the minor GC in-window, like JSON.parse)
 *   adaptive — the pause with the heap bounded (below)
 */
/* YEP_GC_*: gc_window.h (the knob's spelling is shared with cbor_ruby.c) */
/* Default per arch (TODO.restructure/35, two CI rounds of evidence):
 * - aarch64/darwin: NONE — +0 heap pages, the stdlib's own GC cadence
 *   (0.745x mean, h2h 91% on mac runners; disable was 0.899x/48%).
 * - x86_64: DISABLE — fresh CI VMs have free pages and cheaper page
 *   faults than minor GCs (0.911-0.922x vs none's 1.06-1.20x).
 * ADAPTIVE is opt-in on both (yeptris-ruby#473): the same pause with
 * the heap bounded, which a plain DISABLE pause is not — the collector
 * cannot run inside the window and nothing else allocates, so a parse
 * loop never collects (measured on the 2.3 MB fixture, 1.6 GB in 200
 * parses). It stays opt-in because its window-edge collections are
 * billed to the timed call: on the ubuntu referee it reads 0.964x mean
 * against DISABLE's 0.706x (same run, #477), so it is the choice for a
 * long-lived process that parses in a loop, not the faster one.
 * The mechanism cuts both ways under load: a pause's page growth is
 * exactly what a LOADED box punishes — set YEPTRIS_NATIVE_GC=none there
 * (documented in README). */
#if defined(__aarch64__) || defined(__arm__) || defined(__ARMEL__) || defined(_M_ARM64)
#define YEP_GC_DEFAULT YEP_GC_NONE
#else
#define YEP_GC_DEFAULT YEP_GC_DISABLE
#endif
static int yep_gc_mode = YEP_GC_DEFAULT;

/* adaptive — the pause of `disable` without its unbounded heap. A minor GC
 * fired mid-parse marks the whole tree built so far, and a big document
 * fires one or two: on the 2.3 MB fixture that marking is ~15% of the
 * incumbent's whole parse. So the window is paused like `disable`, and
 * the garbage the paused windows ran up is collected at the EDGE of the
 * next window instead, where a tree the caller has dropped is garbage
 * (sweep only, nothing marked) and a retained tree costs the one mark it
 * would have paid anyway:
 *
 *   the objects built in paused windows accumulate as debt (per thread —
 *   no shared state across Ractors); past YEP_GC_ADAPTIVE_MIN the next
 *   window starts with one minor GC. The heap is bounded by one window
 *   plus the debt floor.
 *
 * A plain pause in a parse loop never collects — the collector cannot run
 * inside the window and nothing else allocates: it grew 1.6 GB in 200
 * parses of the large fixture. A free-slot query cannot replace the
 * counter (windows too small to ask never collect at all), and neither
 * can an allocation probe at the edge (the pause leaves a fresh page's
 * tail free, so the probe always finds a slot: measured identical to the
 * plain pause). A caller that paused the GC itself is left alone. */
#define YEP_GC_ADAPTIVE_MIN 131072 /* eight heap pages' worth of built objects */
#if defined(_MSC_VER)
#define JR_TLS __declspec(thread)
#else
#define JR_TLS _Thread_local
#endif
static JR_TLS size_t yep_gc_debt = 0;
static VALUE yep_gc_minor_opts = Qnil; /* frozen {full_mark: false, immediate_sweep: true} */

/* GC.start(full_mark: false, immediate_sweep: true): a minor GC whose
 * sweep completes before it returns (the heap's free slots tell the
 * truth afterwards). rb_check_funcall_kw is the keyword-call face every
 * supported minor carries (rb_funcallkw is not in 3.x's public headers). */
/* Built once, at Init (the main thread, before any Ractor can run a
 * window): a C global is invisible to the collector, so the hash is
 * held through a REGISTERED ADDRESS — the collector marks and pins it
 * (rb_gc_register_mark_object would only park it in the VM's mark
 * array, which is itself movable: under GC.compact the hash moves and
 * this C copy goes stale). */
#ifdef YEP_GC_RACTOR_HOLDS
/* the window's per-Ractor state slot (created once at Init, main thread) */
static rb_ractor_local_key_t yep_gc_hold_key = NULL;
#endif

void yep_rb_init_json(void) {
#ifdef YEP_GC_RACTOR_HOLDS
    if (yep_gc_hold_key == NULL) {
        yep_gc_hold_key = rb_ractor_local_storage_value_newkey();
    }
#endif
    if (yep_gc_minor_opts == Qnil) {
        VALUE opts = rb_hash_new();
        rb_hash_aset(opts, ID2SYM(rb_intern("full_mark")), Qfalse);
        rb_hash_aset(opts, ID2SYM(rb_intern("immediate_sweep")), Qtrue);
        rb_obj_freeze(opts);
        rb_gc_register_address(&yep_gc_minor_opts);
        yep_gc_minor_opts = opts;
    }
}

static void yep_gc_minor(void) {
    (void)rb_check_funcall_kw(rb_mGC, rb_intern("start"), 1, &yep_gc_minor_opts, RB_PASS_KEYWORDS);
}

/* Is compaction armed? Only a compacting GC moves objects (and with it the
 * source String's bytes, when they are embedded or shared): with it off,
 * a GC-live window reads the caller's bytes directly and the private copy
 * is not made. `GC.auto_compact` (the reader form, Ruby 2.7+) is the
 * public face on every supported minor (rb_gc_auto_compact_get is not in
 * 3.x's public headers). Exported to the CBOR sink (gc_window.h). */
int yep_rb_gc_compacting(void) {
    static ID id_auto_compact = 0;
    if (id_auto_compact == 0) {
        id_auto_compact = rb_intern("auto_compact");
    }
    return RTEST(rb_funcall(rb_mGC, id_auto_compact, 0));
}

/* ---- the shared GC-pause window ----------------------------------------
 * rb_gc_disable/rb_gc_enable drive Ruby's GC-off switch. Ruby < 4.1 keeps
 * ONE process-wide flag, and concurrent disable/enable pairs from parallel
 * Ractors lose updates: a balanced pair can leave GC disabled (verified on
 * Ruby 4.0.7 — parallel Ractors doing GC.disable/GC.enable leave the main
 * Ractor's GC off). Ruby 4.1 moved the switch to PER-RACTOR holds
 * (NEWS 4.1: "GC.disable in any Ractor stops automatic GC in all Ractors
 * until every Ractor that called it has called GC.enable. One Ractor's
 * GC.enable no longer overrides another Ractor's GC.disable"), and
 * rb_gc_disable/rb_gc_enable act on the CALLING Ractor's objspace flag.
 *
 * Every pause window in this extension (the JSON parse, the CBOR decode,
 * the YAML loader) therefore funnels through yep_rb_gc_pause_enter/leave:
 *
 *   Ruby < 4.1 (the #else branch): the FIRST entrant disables GC
 *   (paused_on remembers whether GC was on, so a caller that had disabled
 *   GC itself keeps it disabled), later entrants ride the open window, and
 *   the LAST leaver re-enables only when the opener paused it. The
 *   spinlock guards ONLY the window's state transitions and is never held
 *   across rb_gc_disable(), because rb_gc_disable() finishes any pending
 *   incremental marking or lazy sweep through gc_rest(): that call runs
 *   arbitrary object dfree callbacks, takes Ruby's VM lock, and (when
 *   incremental marking is pending) enters a Ractor barrier that waits
 *   for every other Ractor to reach a checkpoint. A Ractor waiting on this
 *   spinlock never reaches one, and a dfree that re-enters a Yeptris native
 *   face would wait on the same lock from the same thread — either way the
 *   process hangs (yeptris-ruby#544). The opener therefore disables the GC
 *   outside the lock and publishes `open` afterwards; an entrant that joins
 *   the window before the opener's rb_gc_disable() has returned sees
 *   `open == 0` and runs the GC-live lane instead of assuming the pause
 *   (yep_rb_gc_window_open). rb_gc_enable() is a single flag store that
 *   runs no GC work, so the last leaver keeps it under the lock: a new
 *   window cannot open between the re-enable and the state reset.
 *
 *   Ruby >= 4.1 (the #ifdef branch): the single global window cannot hold
 *   — its opener disables the OPENER's Ractor and the last leaver,
 *   whichever Ractor that is, re-enables ITS OWN, leaving the opener's
 *   hold behind for as long as that Ractor lives (the ubuntu-latest ruby
 *   4.1 failure of the #544 Ractor spec: the main Ractor opened, a worker
 *   left last, the main Ractor's GC stayed off). The window is held per
 *   Ractor through Ractor-local storage instead: each entrant takes its
 *   own Ractor's hold (rb_gc_disable() outside the lock — no spinlock is
 *   ever held across it, the #544 rule above holds unchanged), the hold
 *   keeps automatic GC off in every Ractor while it lasts, and the last
 *   leaver of each Ractor releases that Ractor's hold. Entries nested or
 *   sibling-threaded inside one Ractor ride a per-Ractor active count;
 *   `paused_on` records that the window turned GC off (not a caller's own
 *   disable) so the release never overrides a caller's hold. A Ractor
 *   whose rb_gc_disable() observed the flag of an ending window that then
 *   re-enabled (the generation moved) retries the observation: the
 *   process-wide enable that raced it cannot leak a stale `paused` claim.
 */
#if defined(_MSC_VER)
#include <intrin.h>
typedef long yep_gc_lock_t;
static void yep_gc_lock(yep_gc_lock_t* l) { while (_InterlockedExchange(l, 1)) { ; } }
static void yep_gc_unlock(yep_gc_lock_t* l) { _InterlockedExchange(l, 0); }
#else
typedef volatile int yep_gc_lock_t;
static void yep_gc_lock(yep_gc_lock_t* l) { while (__sync_lock_test_and_set(l, 1)) { ; } }
static void yep_gc_unlock(yep_gc_lock_t* l) { __sync_lock_release(l); }
#endif

static yep_gc_lock_t yep_gc_win_lock = 0; /* guards only the state transitions */

#ifdef YEP_GC_RACTOR_HOLDS

/* the per-Ractor window state, packed into one Fixnum (31-bit safe):
 *   active     bits 0..11   (clamped at 4095: nested/sibling entries)
 *   open       bit 12       (the Ractor's window is published)
 *   paused_on  bit 13       (this window turned GC off: release re-enables)
 *   gen        bits 14..29  (bumped on every release; the retry witness) */
#define YEP_WIN_ACTIVE_BITS 12
#define YEP_WIN_ACTIVE_MAX ((1L << YEP_WIN_ACTIVE_BITS) - 1)
#define YEP_WIN_OPEN_BIT 12
#define YEP_WIN_PAUSED_BIT 13
#define YEP_WIN_GEN_SHIFT 14
#define YEP_WIN_GEN_BITS 16
#define YEP_WIN_MASK(bits) ((1L << (bits)) - 1)

static long yep_gc_win_state_read(void) {
    VALUE v = Qnil;
    if (yep_gc_hold_key == NULL) {
        return 0;
    }
    if (rb_ractor_local_storage_value_lookup(yep_gc_hold_key, &v) && FIXNUM_P(v)) {
        return FIX2LONG(v);
    }
    return 0;
}

static void yep_gc_win_state_write(long st) {
    if (yep_gc_hold_key != NULL) {
        rb_ractor_local_storage_value_set(yep_gc_hold_key, LONG2FIX(st));
    }
}

/* First entry in this Ractor: the Ractor-local slot is created OUTSIDE
 * the lock (the first non-main set grows the Ractor's storage table
 * through xmalloc; the lock is never held across an allocation). */
static void yep_gc_win_state_init(void) {
    VALUE v = Qnil;
    if (yep_gc_hold_key == NULL) {
        return;
    }
    if (!rb_ractor_local_storage_value_lookup(yep_gc_hold_key, &v)) {
        rb_ractor_local_storage_value_set(yep_gc_hold_key, LONG2FIX(0));
    }
}

/* Returns 1 when this call opened THIS Ractor's window. This Ractor's GC
 * hold is already taken when it returns (rb_gc_disable() ran first, and
 * `open` is published after it — every joiner of this Ractor rides that
 * state, a joiner arriving earlier sees open == 0 and runs GC-live). */
int yep_rb_gc_pause_enter(void) {
    yep_gc_win_state_init();
    for (;;) {
        long gen0;
        int turned_off;
        long st;
        long active;
        long gen;
        int open;
        int paused_on;
        int owner;
        yep_gc_lock(&yep_gc_win_lock);
        gen0 = (yep_gc_win_state_read() >> YEP_WIN_GEN_SHIFT) & YEP_WIN_MASK(YEP_WIN_GEN_BITS);
        yep_gc_unlock(&yep_gc_win_lock);
        /* this Ractor's hold; rb_gc_disable() may gc_rest() this Ractor's
         * objspace and must never run under the lock (the #544 rule) */
        turned_off = (rb_gc_disable() == Qfalse);
        yep_gc_lock(&yep_gc_win_lock);
        st = yep_gc_win_state_read();
        active = st & YEP_WIN_MASK(YEP_WIN_ACTIVE_BITS);
        gen = (st >> YEP_WIN_GEN_SHIFT) & YEP_WIN_MASK(YEP_WIN_GEN_BITS);
        open = (int)((st >> YEP_WIN_OPEN_BIT) & 1);
        paused_on = (int)((st >> YEP_WIN_PAUSED_BIT) & 1);
        if (!turned_off && active == 0 && gen != gen0) {
            /* an ending window re-enabled after our disable observed its
             * flag: the observation is stale, take our own hold again */
            yep_gc_unlock(&yep_gc_win_lock);
            continue;
        }
        owner = (active == 0);
        if (active < YEP_WIN_ACTIVE_MAX) {
            active++;
        }
        if (turned_off) {
            paused_on = 1;
        }
        if (owner) {
            open = 1;
        }
        yep_gc_win_state_write(active | ((long)open << YEP_WIN_OPEN_BIT) |
                               ((long)paused_on << YEP_WIN_PAUSED_BIT) |
                               (gen << YEP_WIN_GEN_SHIFT));
        yep_gc_unlock(&yep_gc_win_lock);
        return owner;
    }
}

/* 1 while THIS Ractor's window is published (the entrant that turned the
 * hold on); 0 before any entry or while the Ractor's own opener is still
 * inside rb_gc_disable(). A joiner that reads 0 runs the GC-live lane. */
int yep_rb_gc_window_open(void) {
    long st;
    yep_gc_lock(&yep_gc_win_lock);
    st = yep_gc_win_state_read();
    yep_gc_unlock(&yep_gc_win_lock);
    return (int)((st >> YEP_WIN_OPEN_BIT) & 1);
}

void yep_rb_gc_pause_leave(void) {
    long st;
    long active;
    long gen;
    int open;
    int paused_on;
    yep_gc_lock(&yep_gc_win_lock);
    st = yep_gc_win_state_read();
    active = st & YEP_WIN_MASK(YEP_WIN_ACTIVE_BITS);
    gen = (st >> YEP_WIN_GEN_SHIFT) & YEP_WIN_MASK(YEP_WIN_GEN_BITS);
    open = (int)((st >> YEP_WIN_OPEN_BIT) & 1);
    paused_on = (int)((st >> YEP_WIN_PAUSED_BIT) & 1);
    if (active == 0) {
        yep_gc_unlock(&yep_gc_win_lock);
        return;
    }
    active--;
    if (active == 0) {
        /* the Ractor's last leaver: reset the state, bump the generation
         * (the retry witness), release this Ractor's hold — a flag store
         * plus the holder count, no GC work, safe under the lock */
        gen = (gen + 1) & YEP_WIN_MASK(YEP_WIN_GEN_BITS);
        yep_gc_win_state_write(gen << YEP_WIN_GEN_SHIFT);
        if (paused_on) {
            rb_gc_enable();
        }
    } else {
        yep_gc_win_state_write(active | ((long)open << YEP_WIN_OPEN_BIT) |
                               ((long)paused_on << YEP_WIN_PAUSED_BIT) |
                               (gen << YEP_WIN_GEN_SHIFT));
    }
    yep_gc_unlock(&yep_gc_win_lock);
}

#else /* Ruby < 4.1: the one process-wide flag */

static int yep_gc_win_active = 0;
static int yep_gc_win_paused_on = 0;
static int yep_gc_win_open = 0;

/* Returns 1 when this call opened the window (paused the GC). On
 * return 1 the GC is already disabled and `open` is published. */
int yep_rb_gc_pause_enter(void) {
    int owner;
    yep_gc_lock(&yep_gc_win_lock);
    owner = (yep_gc_win_active == 0);
    yep_gc_win_active++;
    yep_gc_unlock(&yep_gc_win_lock);
    if (owner) {
        int paused_on = (rb_gc_disable() == Qfalse);
        yep_gc_lock(&yep_gc_win_lock);
        yep_gc_win_paused_on = paused_on;
        yep_gc_win_open = 1;
        yep_gc_unlock(&yep_gc_win_lock);
    }
    return owner;
}

/* 1 while the window's opener has the GC disabled (the open window
 * every joiner rides); 0 when no window is open or its opener is still
 * inside rb_gc_disable(). A joiner that reads 0 must take the GC-live
 * lane for its parse. */
int yep_rb_gc_window_open(void) {
    int open;
    yep_gc_lock(&yep_gc_win_lock);
    open = yep_gc_win_open;
    yep_gc_unlock(&yep_gc_win_lock);
    return open;
}

void yep_rb_gc_pause_leave(void) {
    yep_gc_lock(&yep_gc_win_lock);
    if (--yep_gc_win_active == 0) {
        yep_gc_win_open = 0;
        if (yep_gc_win_paused_on) {
            yep_gc_win_paused_on = 0;
            rb_gc_enable(); /* flag store only: no GC work, safe under the lock */
        }
    }
    yep_gc_unlock(&yep_gc_win_lock);
}

#endif /* YEP_GC_RACTOR_HOLDS */

static void jr_release(jr* j) {
    if (j->holder != Qnil) {
        /* release the buffer now: the parse is over, and the object
         * must not describe freed memory when the collector finds it */
        jspill* s = j->heap;
        if (s != NULL) {
            if (s->ptr != NULL) {
                ruby_xfree(s->ptr);
                s->ptr = NULL;
            }
            s->head = 0;
            RTYPEDDATA_DATA(j->holder) = NULL;
            ruby_xfree(s);
        }
        j->heap = NULL;
        j->holder = Qnil;
        j->stack = j->inline_stack;
    }
    if (j->own != NULL) {
        free(j->own);
        j->own = NULL;
    }
    if (j->gc_paused) {
        /* this call joined the pause window: leave it even on the raise path */
        j->gc_paused = 0;
        yep_rb_gc_pause_leave();
    }
}

static VALUE jr_body(VALUE arg) {
    jr* j = (jr*)arg;
    jr_run(j);
    return Qnil;
}

static VALUE jr_ensure(VALUE arg) {
    jr* j = (jr*)arg;
    jr_release(j);
    return Qnil;
}

/* The entry takes the source as a VALUE, not a pointer: deciding whether
 * a private copy is needed can call into Ruby (`GC.auto_compact`), and a
 * pointer read before that decision would dangle if that call ran a
 * compacting GC — the bytes are read only once the decision is made. */
VALUE yep_rb_parse_json(VALUE input, int strict_dup) {
    jr j;
    StringValue(input);
    /* Only the header and the cache bitmap are initialized per call:
     * the value stack, the frames and the cache entries are written
     * before they are read (and the stack is GC-scanned where it
     * lives), so the old 24 KB memset is gone. */
    j.p = NULL;
    j.len = 0;
    j.i = 0;
    j.err = 0;
    j.enc = rb_utf8_encoding();
    j.strict_dup = strict_dup;
    j.dup_key = Qnil;
    j.root = Qnil;
    j.nalloc = 0;
    j.own = NULL;
    j.gc_paused = 0;
    j.gc_owner = 0;
    j.stack = j.inline_stack;
    j.capa = YEP_JR_STACK;
    j.sp = 0;
    j.holder = Qnil;
    j.heap = NULL;
    j.depth = 0;
    memset(j.kc.used, 0, sizeof(j.kc.used));

    int adaptive = (yep_gc_mode == YEP_GC_ADAPTIVE);
    int in_window = adaptive || (yep_gc_mode != YEP_GC_NONE);
    if (in_window) {
        j.gc_owner = yep_rb_gc_pause_enter();
        j.gc_paused = 1; /* this call joined the window: it must leave it */
    }
    if (adaptive && j.gc_owner && yep_gc_debt >= YEP_GC_ADAPTIVE_MIN) {
        /* nothing of this parse exists yet: the earlier windows' trees are
         * garbage or retained, whichever the caller made of them. Runs
         * BEFORE j.p is read: GC.start can decide it needs a major GC, and
         * with GC.auto_compact that compaction moves the source string. */
        yep_gc_debt = 0;
        yep_gc_minor();
    }
    /* The parse holds j.p across unbounded allocations. While the window
     * is paused no collection can run, so nothing can move or free the
     * source and the cursor reads the caller's bytes directly. With the
     * GC live (`none`, or a joiner that arrived before the window's
     * opener finished disabling the GC: yep_rb_gc_window_open() == 0) a
     * compaction moving the source string would dangle every j->p read
     * after the move (yeptris-ruby#279's heap-layout-dependent SIGSEGV
     * class), so that lane runs on a private copy unless compaction is
     * off (it is, by default): one memcpy of the input, then no Ruby
     * object backs the cursor. The source pointer is read here, after
     * every call that can collect. */
    int paused = in_window && yep_rb_gc_window_open();
    size_t len = (size_t)RSTRING_LEN(input);
    j.len = len;
    if (!paused) {
        if (len <= sizeof(j.sbuf)) {
            memcpy(j.sbuf, RSTRING_PTR(input), len);
            j.p = j.sbuf;
        } else if (!yep_rb_gc_compacting()) {
            j.p = RSTRING_PTR(input); /* nothing can move it: the copy was a tenth of the large lane */
        } else {
            j.own = malloc(len ? len : 1);
            if (j.own == NULL) {
                if (j.gc_paused) { /* leave the window before raising */
                    j.gc_paused = 0;
                    yep_rb_gc_pause_leave();
                }
                rb_raise(rb_eNoMemError, "yeptris native json");
            }
            memcpy(j.own, RSTRING_PTR(input), len);
            j.p = j.own;
        }
    } else {
        j.p = RSTRING_PTR(input);
    }
    if (!j.gc_paused && j.own == NULL) {
        /* nothing to release: the GC was never paused, the copy is on
         * this frame, and the spill's buffer is its TypedData object's
         * to free — an ensure frame here was a fortieth of the 142-byte
         * lane (yeptris-ruby#473) */
        jr_run(&j);
    } else {
        /* rb_ensure: an exception out of an allocation (NoMemoryError)
         * must not leak the heap copy or leave the GC paused */
        rb_ensure(jr_body, (VALUE)&j, jr_ensure, (VALUE)&j);
    }
    if (yep_gc_mode == YEP_GC_START && j.err == 0) {
        rb_gc_start();
    }
    if (adaptive) {
        yep_gc_debt += j.nalloc;
    }
    if (j.err == -3) {
        if (RB_TYPE_P(j.dup_key, T_STRING)) {
            rb_raise(rb_path2class("Yeptris::ParseError"), "duplicate key \"%s\" in JSON object",
                     RSTRING_PTR(j.dup_key));
        }
        rb_raise(rb_path2class("Yeptris::ParseError"), "duplicate key in JSON object");
    }
    if (j.err != 0) {
        /* the tape engine's wording ("not strict JSON at byte N") so
         * consumers can pin one error shape across both routes
         * (yeptris-ruby#279's adjacent note) */
        rb_raise(rb_path2class("Yeptris::ParseError"), "not strict JSON at byte %zu", j.i);
    }
    return j.root;
}

int yep_rb_gc_mode(void) { return yep_gc_mode; }
int yep_rb_ins_mode(void) { return yep_ins_mode; }
int yep_rb_cache_mode(void) { return yep_cache_mode; }
int yep_rb_shape_mode(void) { return yep_shape_mode; }
void yep_rb_set_shape_mode(int mode) {
    if (mode == YEP_SHAPE_PRE || mode == YEP_SHAPE_NATURAL) yep_shape_mode = mode;
}
void yep_rb_set_cache_mode(int mode) {
    if (mode == YEP_CACHE_ON || mode == YEP_CACHE_OFF) yep_cache_mode = mode;
}
void yep_rb_set_ins_mode(int mode) {
    if (mode == YEP_INS_BULK || mode == YEP_INS_ASET) yep_ins_mode = mode;
}
void yep_rb_set_gc_mode(int mode) {
    if (mode >= YEP_GC_DISABLE && mode <= YEP_GC_ADAPTIVE) {
        yep_gc_mode = mode;
    }
}

/* Pure grammar walk, no materialization (TODO.restructure/37): the
 * same scan kernels through the null vtable. Decomposes scan vs
 * materialize cost. Returns seconds for n iterations. */
#include <time.h>

/* portable monotonic seconds: clock_gettime macro-expands to Ruby's
 * rb_w32_clock_gettime on mingw toolchains, which the windows-11-arm
 * Ruby does not export (undefined symbol at link) */
#ifdef _WIN32
#include <windows.h>
static double yep_now_s(void) {
    LARGE_INTEGER c, f;
    QueryPerformanceCounter(&c);
    QueryPerformanceFrequency(&f);
    return (double)c.QuadPart / (double)f.QuadPart;
}
#else
static double yep_now_s(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}
#endif

double yep_rb_scan_time(const char* p, size_t len, int n) {
    static const YeptrisVisitVTable none = {0};
    double s0 = yep_now_s();
    for (int i = 0; i < n; i++) {
        (void)yeptris_visit_json(p, len, &none, NULL);
    }
    return yep_now_s() - s0;
}

/* ---- the columnar face's bulk reads (yeptris-ruby#445) ---------------
 * ONE call per typed column: the C side walks the kinds column and
 * materializes only the records of that kind, so a column read costs
 * the materialization of its own values — the Ruby-side walk paid a
 * per-record decode_span (9 ms on the users document for 15k strings;
 * these land the same strings in ~0.3 ms). Spans borrow the source
 * (the tape's own contract): the tape and its source must be alive,
 * which Tape#columns guarantees from the Ruby side. The string shapes
 * are the token cache's: short strings through the cache (shared,
 * frozen — the column face's pinned shape), escapes decoded through
 * yep_finish_double_into.
 *
 * Scratch lifetime (yeptris-ruby#525 — the 2026-12-27 binding memory
 * audit): the ivals/dvals scratch and the escape scratch are plain
 * malloc/realloc blocks, so a raise out of any allocation inside the
 * loops (NoMemoryError from rb_ary_push / rb_enc_str_new /
 * rb_cstr_to_inum) unwound past the trailing free and leaked them —
 * an OOM-only class, low severity, real. Each helper runs its body
 * under rb_ensure so EVERY exit frees (the #520 discipline). */

static size_t jr_tape_count_kind(const yeptris_json_tape* t, uint8_t k) {
    size_t n = 0;
    for (size_t i = 0; i < t->count; i++) {
        n += (t->kinds[i] == k);
    }
    return n;
}

/* ivals/dvals scratch for the convert pass; NULL on OOM (raises). */
static void* jr_tape_scratch(size_t n) {
    void* p = malloc((n ? n : 1) * sizeof(int64_t));
    if (p == NULL) {
        rb_raise(rb_eNoMemError, "yeptris native tape column");
    }
    return p;
}

static void jr_tape_convert(yeptris_json_tape* t, int64_t* iv, double* dv) {
    size_t n = t->count;
    if (n == 0) {
        return;
    }
    if (yeptris_tape_convert(t, 0, n, iv, dv) == SIZE_MAX) {
        /* the caller's rb_ensure releases iv/dv (yeptris-ruby#525) */
        rb_raise(rb_path2class("Yeptris::JSON::Tape::Error"), "yeptris: tape convert failed");
    }
}

/* The column read's state; the ensure proc reads the scratch pointer
 * back from here so a raise mid-loop cannot leak it. */
typedef struct {
    yeptris_json_tape* t;
    const char* p;
    VALUE ary;
    void* scratch;
} tape_col;

static VALUE tape_col_ensure(VALUE arg) {
    tape_col* c = (tape_col*)arg;
    free(c->scratch);
    c->scratch = NULL;
    return Qnil;
}

static VALUE tape_ints_body(VALUE arg) {
    tape_col* c = (tape_col*)arg;
    yeptris_json_tape* t = c->t;
    const char* p = c->p;
    int64_t* iv = (int64_t*)c->scratch;
    size_t n = t->count;
    jr_tape_convert(t, iv, NULL);
    /* any integer text beyond int64: every INT rebuilds from its span
     * (exact Bignum, JSON.parse parity — int_min is convert's discovery) */
    int exact = t->int_min != 0;
    char buf[1100];
    for (size_t i = 0; i < n; i++) {
        if (t->kinds[i] != YEP_T_INT) {
            continue;
        }
        if (!exact) {
            rb_ary_push(c->ary, LL2NUM(iv[i]));
            continue;
        }
        size_t len = t->lens[i];
        if (len < sizeof(buf)) {
            memcpy(buf, p + t->offs[i], len);
            buf[len] = '\0';
            rb_ary_push(c->ary, rb_cstr_to_inum(buf, 10, TRUE));
        } else {
            /* absurd lengths degrade to the approximate double */
            rb_ary_push(c->ary, DBL2NUM((double)iv[i]));
        }
    }
    return c->ary;
}

VALUE yep_rb_tape_ints(yeptris_json_tape* t, const char* p) {
    size_t n = t->count;
    tape_col c;
    c.t = t;
    c.p = p;
    c.ary = rb_ary_new_capa((long)jr_tape_count_kind(t, YEP_T_INT));
    if (n == 0) {
        return c.ary;
    }
    c.scratch = jr_tape_scratch(n);
    return rb_ensure(tape_ints_body, (VALUE)&c, tape_col_ensure, (VALUE)&c);
}

static VALUE tape_floats_body(VALUE arg) {
    tape_col* c = (tape_col*)arg;
    yeptris_json_tape* t = c->t;
    double* dv = (double*)c->scratch;
    size_t n = t->count;
    jr_tape_convert(t, NULL, dv);
    for (size_t i = 0; i < n; i++) {
        if (t->kinds[i] == YEP_T_FLOAT) {
            rb_ary_push(c->ary, DBL2NUM(dv[i]));
        }
    }
    return c->ary;
}

VALUE yep_rb_tape_floats(yeptris_json_tape* t) {
    size_t n = t->count;
    tape_col c;
    c.t = t;
    c.p = NULL;
    c.ary = rb_ary_new_capa((long)jr_tape_count_kind(t, YEP_T_FLOAT));
    if (n == 0) {
        return c.ary;
    }
    c.scratch = jr_tape_scratch(n);
    return rb_ensure(tape_floats_body, (VALUE)&c, tape_col_ensure, (VALUE)&c);
}

static VALUE tape_strings_body(VALUE arg) {
    tape_col* c = (tape_col*)arg;
    yeptris_json_tape* t = c->t;
    const char* p = c->p;
    rb_encoding* enc = rb_utf8_encoding();
    kcache kc;
    memset(kc.used, 0, sizeof(kc.used));
    size_t scratch_cap = 0;
    for (size_t i = 0; i < t->count; i++) {
        if (t->kinds[i] != YEP_T_STR) {
            continue;
        }
        uint32_t off = t->offs[i];
        uint32_t len = t->lens[i];
        const char* sp;
        long sl;
        if (memchr(p + off, '\\', len) != NULL) {
            /* the decoded span never exceeds its raw length */
            if ((size_t)len + 1 > scratch_cap) {
                size_t cap = scratch_cap ? scratch_cap : 64;
                while (cap < (size_t)len + 1) cap *= 2;
                char* ns = realloc(c->scratch, cap);
                if (ns == NULL) {
                    /* rb_ensure releases the old block (c->scratch) */
                    rb_raise(rb_eNoMemError, "yeptris native tape column");
                }
                c->scratch = ns;
                scratch_cap = cap;
            }
            sl = (long)yep_finish_double_into(p, off, off + len, (char*)c->scratch, len);
            sp = (const char*)c->scratch;
        } else {
            sp = p + off;
            sl = (long)len;
        }
        if (yep_cache_mode == YEP_CACHE_ON && sl <= 24) {
            rb_ary_push(c->ary, yep_cached(&kc, enc, sp, (size_t)sl, 0));
        } else {
            rb_ary_push(c->ary, rb_enc_str_new(sp, sl, enc));
        }
    }
    return c->ary;
}

VALUE yep_rb_tape_strings(yeptris_json_tape* t, const char* p) {
    size_t cnt = jr_tape_count_kind(t, YEP_T_STR);
    tape_col c;
    c.t = t;
    c.p = p;
    c.ary = rb_ary_new_capa((long)cnt);
    if (cnt == 0) {
        return c.ary;
    }
    c.scratch = NULL; /* the escape scratch (malloc'd: it holds bytes, never a VALUE) */
    return rb_ensure(tape_strings_body, (VALUE)&c, tape_col_ensure, (VALUE)&c);
}
