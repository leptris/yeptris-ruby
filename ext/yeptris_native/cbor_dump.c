/* cbor_dump.c — fused Ruby VALUE → CBOR bytes (yeptris-ruby#514): the
 * CBOR mirror of json_dump.c's native dump walk (#445).
 *
 * One C walk of the host tree writes the engine's CBOR item bytes
 * (lib/yeptris/cbor/encode.c's ledger: minimal-width heads, preferred
 * float widths, the reserved diagnostic words, canonical maps sorted
 * bytewise on their encoded keys) into a byte buffer and the caller
 * receives ONE binary String. The routes before it: Marshal.dump +
 * yeptris_cbor_from_marshal (a Ruby Marshal emit, a re-read of those
 * bytes, and a malloc'd key buffer per map) or the YAMLTree document
 * walk — both ~10x the cbor gem on the medium fixture.
 *
 * The walk covers the plain data model and DECLINES everything else
 * (returns Qundef; the Ruby side keeps its ladder: marshal route ->
 * tree walk, whose error classes and bytes are the reference). The
 * declined shapes are exactly the per-node route's edge warts: floats
 * NaN/Infinity, strings outside UTF-8/US-ASCII/ASCII-8BIT or with
 * invalid bytes, symbols with invalid UTF-8, nil/other map keys,
 * bignums past int64, shared or cyclic containers (the anchor law),
 * nesting past 512 levels, and any host object outside the model.
 *
 * Byte parity is by construction for the item kernels below — they are
 * the engine's cbor/encode.c kernels, copied because they are not
 * exported from the shared library (the json_dump.c escape-table
 * precedent: one copy, pinned by the load-time self-check in
 * yeptris_native.c and the binding's differential suite).
 * spec/cbor_native_dump_spec.rb compares every fixture against the
 * FFI routes byte-for-byte.
 */
#include <ruby.h>
#include <ruby/version.h>
#include <ruby/encoding.h>
#include <ruby/intern.h>
#include <math.h>
#include <stdint.h>
#include <string.h>
#include <stdlib.h>

#include "json_swar.h" /* JR_INLINE / JR_NOINLINE / JR_UNLIKELY */
#include "gc_window.h" /* the shared GC-pause window and the strategy knob */

/* The nesting bound: the marshal route's CM_MAX_DEPTH (from_marshal.c);
 * a deeper host is declined to the ladder, which owns the same bound. */
#define YEP_CD_MAX_DEPTH 512

enum { YEP_CD_OK = 0, YEP_CD_DECLINE = 1, YEP_CD_NO_MEMORY = 2 };

/* ---- the engine's item kernels (cbor/encode.c, v0.6.119) ------------- */

/* RFC 8949 s3: the encoded size of argument arg. */
static size_t cd_arg_bytes(uint64_t arg) {
    if (arg < 24) {
        return 1;
    }
    if (arg <= 0xFFull) {
        return 2;
    }
    if (arg <= 0xFFFFull) {
        return 3;
    }
    if (arg <= 0xFFFFFFFFull) {
        return 5;
    }
    return 9;
}

/* RFC 8949 s3: one head (major type + minimally encoded argument). */
static void cd_put_head(uint8_t* out, size_t* pos, uint8_t mt, uint64_t arg) {
    /* payload bytes -> additional info: 1->24, 2->25, 4->26, 8->27 */
    static const uint8_t ai_of[9] = {0, 24, 25, 25, 26, 26, 26, 26, 27};
    size_t n = cd_arg_bytes(arg) - 1;
    out[(*pos)++] = (uint8_t)((mt << 5) | (n == 0 ? (uint8_t)arg : ai_of[n]));
    for (size_t k = 0; k < n; k++) { /* network byte order */
        out[(*pos)++] = (uint8_t)(arg >> (8 * (n - 1 - k)));
    }
}

/* half -> double */
static double cd_h2d(uint16_t h) {
    unsigned exp = (h >> 10) & 0x1fu;
    unsigned mant = h & 0x3ffu;
    double val;
    if (exp == 0) {
        val = (double)mant;
        for (int k = 0; k < 24; k++) {
            val *= 0.5;
        }
    } else if (exp != 31) {
        val = (double)(mant + 1024);
        for (int k = 0; k < (int)exp - 25; k++) { /* halves above 2048 */
            val *= 2.0;
        }
        for (int k = 0; k < 25 - (int)exp; k++) {
            val *= 0.5;
        }
    } else {
        val = mant == 0 ? (double)INFINITY : (double)NAN;
    }
    if (h & 0x8000u) {
        val = -val;
    }
    return val;
}

/* Round-to-nearest-even double -> half. */
static uint16_t cd_d2h(double d) {
    uint64_t bits;
    memcpy(&bits, &d, sizeof(bits));
    uint32_t sign = (uint32_t)((bits >> 48) & 0x8000u);
    uint32_t exp = (uint32_t)((bits >> 52) & 0x7ffu);
    uint64_t man = bits & 0xfffffffffffffull;
    if (exp == 0x7ffu) {
        /* canonical NaN: f9 7e00, sign DROPPED — NaN sign is not
         * meaningful (and (double)NAN carries a SET sign bit on
         * arm64-MSVC, which turned the "canonical" form negative) */
        return man ? 0x7e00u : (uint16_t)(sign | 0x7c00u); /* inf keeps sign */
    }
    int e2 = (int)exp - 1023 + 15;
    if (e2 >= 0x1f) {
        return (uint16_t)(sign | 0x7c00u); /* overflow -> infinity */
    }
    if (e2 > 0) {
        uint32_t m10 = (uint32_t)(man >> 42);
        uint64_t round = (man >> 41) & 1;
        uint64_t sticky = man & ((1ull << 41) - 1);
        if (round && (sticky || (m10 & 1))) {
            m10++;
            if (m10 == 0x400u) {
                m10 = 0;
                e2++;
                if (e2 >= 0x1f) {
                    return (uint16_t)(sign | 0x7c00u);
                }
            }
        }
        return (uint16_t)(sign | ((uint32_t)e2 << 10) | m10);
    }
    if (e2 < -10) {
        return (uint16_t)sign; /* underflow to signed zero */
    }
    /* subnormal half: m10 = round_even((2^52+man) / 2^shift) with the
     * result carrying the implicit one (values 0x200..0x3ff here) */
    uint64_t full = man | (1ull << 52);
    uint32_t shift = (uint32_t)(43 - e2); /* m10 = full / 2^(43-e2): e2=0
                                             -> shift 43 (subnormal MSB) */
    uint32_t m10 = (uint32_t)(full >> shift);
    uint32_t round = (uint32_t)((full >> (shift - 1)) & 1);
    uint64_t sticky = full & ((1ull << (shift - 1)) - 1);
    if (round && (sticky || (m10 & 1))) {
        m10++;
        if (m10 == 0x400u) {
            return (uint16_t)(sign | (1u << 10)); /* promoted to min normal */
        }
    }
    return (uint16_t)(sign | m10);
}

/* s4.2.2: the smallest of half/single/double that round-trips. */
static uint8_t cd_float_width(double d) {
    if (d != d) {
        return 2; /* NaN: the canonical f9 7e00 (s4.2.2) */
    }
    if (cd_h2d(cd_d2h(d)) == d) {
        return 2;
    }
    float f = (float)d;
    if ((double)f == d) {
        return 4;
    }
    return 8;
}

/* s4.2.2: one float at the requested width (NaN canonicalizes). */
static void cd_put_float_at(uint8_t* out, size_t* pos, double d, uint8_t width) {
    out[(*pos)++] = (uint8_t)((7 << 5) | (width == 2 ? 25 : width == 4 ? 26 : 27));
    uint64_t bits = 0;
    if (width == 2) {
        bits = (uint64_t)cd_d2h(d) << 48;
    } else if (width == 4) {
        float f = (float)d;
        uint32_t w;
        memcpy(&w, &f, sizeof(w));
        bits = (uint64_t)w << 32;
    } else {
        memcpy(&bits, &d, sizeof(bits));
    }
    for (uint8_t k = 0; k < width; k++) { /* bits holds the value top-aligned */
        out[(*pos)++] = (uint8_t)(bits >> (8 * (7 - k)));
    }
}

/* The diagnostic round-trip ledger: decode renders undefined and
 * simple(N) as text, so the encoder recognizes those words back — with
 * the >9-byte gate that leaves single-digit simple(N) as text. Returns
 * the simple value, or -1 when the text is not a reserved word. The
 * first-byte gate: only "undefined" (len 9, 'u') and "simple(N)"
 * (len > 9, 's') are reserved, so almost every string is two compares
 * without a memcmp call. */
static JR_INLINE int cd_simple_of(const char* p, size_t len) {
    if (JR_LIKELY(len < 9)) {
        return -1;
    }
    if (p[0] == 'u') {
        if (len == 9 && memcmp(p, "undefined", 9) == 0) {
            return 23;
        }
        return -1;
    }
    if (p[0] != 's' || len == 9 || memcmp(p, "simple(", 7) != 0 || p[len - 1] != ')') {
        return -1;
    }
    {
        uint64_t val = 0;
        for (size_t i = 7; i + 1 < len; i++) {
            if (p[i] < '0' || p[i] > '9') {
                return -1;
            }
            val = val * 10 + (uint64_t)(p[i] - '0');
            if (val > 255) {
                return -1;
            }
        }
        if (val >= 24 && val < 32) {
            return -1; /* 24..31 have no well-formed encoding */
        }
        return (int)val;
    }
}

/* ---- the output buffer -------------------------------------------------
 * The first YEP_CD_STACK bytes on the C stack — a small document never
 * allocates a buffer — and past that the RESULT String's own buffer,
 * grown x4 (json_dump.c's jb). */

#define YEP_CD_STACK 512

typedef struct {
    uint32_t off; /* into the arena (arena-staged keys only) */
    uint32_t len; /* arena span length, or the text key's byte length */
    uint32_t seq; /* insertion index: the sort's stability tiebreak */
    VALUE val;    /* kept alive by the hash on the walk's stack */
    const char* p; /* plain text key: RSTRING_PTR(key), NULL for an
                      arena-staged key. Valid for the whole dump: the
                      walk runs either inside the GC-pause window or
                      with compaction off (yep_rb_dump_cbor declines a
                      compacting host), the key String is held by the
                      hash on the walk's stack, and the root stays
                      conservatively marked on the walk's stack. */
} cdkey;

typedef struct {
    VALUE* tab; /* the seen-container set (open addressing, 0 = empty) */
    size_t cap; /* power of two */
    size_t len;
} cdset;

typedef struct {
    char sbuf[YEP_CD_STACK];
    VALUE out; /* Qnil while the document fits sbuf; then the buffer — the result itself */
    char* ptr;
    size_t len;
    size_t capa;
    int err;
    int canonical;
    int depth;
    uint32_t seq; /* per-map insertion serial (the sort's tiebreak) */
    int gc_paused;
    cdset seen;
    /* canonical map scratch: key records + their encoded bytes */
    cdkey* recs;
    size_t nrecs, recs_cap;
    uint8_t* arena;
    size_t arena_len, arena_cap;
    cdkey* sort_tmp; /* the merge sort's scratch (recs_cap wide) */
    size_t sort_tmp_cap;
    /* cached encoding indices */
    int enc_utf8, enc_usascii, enc_binary;
    VALUE root; /* the object being dumped */
} cb;

static int cd_value_slow(cb* b, VALUE v);

static void cb_release(cb* b) {
    free(b->seen.tab);
    b->seen.tab = NULL;
    free(b->recs);
    b->recs = NULL;
    free(b->arena);
    b->arena = NULL;
    free(b->sort_tmp);
    b->sort_tmp = NULL;
    if (b->gc_paused) {
        b->gc_paused = 0;
        yep_rb_gc_pause_leave();
    }
}

static JR_NOINLINE int cb_out_reserve_slow(cb* b, size_t need) {
    if (b->out == Qnil) {
        size_t capa = 4096;
        while (capa < need) {
            capa *= 4;
        }
        b->out = rb_str_new(0, 0); /* ASCII-8BIT: the output is CBOR bytes */
        rb_str_resize(b->out, (long)capa);
        char* np = RSTRING_PTR(b->out);
        memcpy(np, b->sbuf, b->len);
        b->ptr = np;
        b->capa = capa;
        return 1;
    }
    size_t capa = b->capa * 4;
    if (capa < need) {
        capa = need;
    }
    if (capa > (size_t)LONG_MAX) {
        b->err = YEP_CD_NO_MEMORY;
        return 0;
    }
    rb_str_resize(b->out, (long)capa);
    b->ptr = RSTRING_PTR(b->out); /* the buffer can have moved */
    b->capa = capa;
    return 1;
}

/* The fast path is one compare in the caller (every scalar item
 * reserves); only the buffer-type switch slows down into the grow. */
static JR_INLINE int cb_out_reserve(cb* b, size_t extra) {
    size_t need = b->len + extra;
    if (!JR_UNLIKELY(need > b->capa)) {
        return 1;
    }
    return cb_out_reserve_slow(b, need);
}

/* A run of up to 16 bytes is two overlapping loads and stores (the
 * json_dump.c jb_put_run shape): most CBOR keys and short strings are
 * shorter than a library memcpy call is worth. Caller reserved n. */
static JR_INLINE void cb_put_run(char* d, const char* s, size_t n) {
    if (n > 32) {
        memcpy(d, s, n);
    } else if (n > 16) {
        /* two overlapping 16-byte moves: the compiler emits load/store
         * pairs instead of a libc memcpy call (timestamps, emails) */
        memcpy(d, s, 16);
        memcpy(d + n - 16, s + n - 16, 16);
    } else if (n >= 8) {
        uint64_t a, z;
        memcpy(&a, s, 8);
        memcpy(&z, s + n - 8, 8);
        memcpy(d, &a, 8);
        memcpy(d + n - 8, &z, 8);
    } else if (n >= 4) {
        uint32_t a, z;
        memcpy(&a, s, 4);
        memcpy(&z, s + n - 4, 4);
        memcpy(d, &a, 4);
        memcpy(d + n - 4, &z, 4);
    } else {
        for (size_t k = 0; k < n; k++) {
            d[k] = s[k];
        }
    }
}

static int cb_put(cb* b, const void* p, size_t n) {
    if (n == 0) {
        return 1;
    }
    if (!cb_out_reserve(b, n)) {
        return 0;
    }
    cb_put_run(b->ptr + b->len, (const char*)p, n);
    b->len += n;
    return 1;
}

static int cb_put_byte(cb* b, uint8_t v) {
    if (!cb_out_reserve(b, 1)) {
        return 0;
    }
    b->ptr[b->len++] = (char)v;
    return 1;
}

static int cb_put_head(cb* b, uint8_t mt, uint64_t arg) {
    if (!cb_out_reserve(b, 9)) {
        return 0;
    }
    size_t pos = 0;
    cd_put_head((uint8_t*)b->ptr + b->len, &pos, mt, arg);
    b->len += pos;
    return 1;
}

/* A container head: the common < 24-member form is one byte (0x60|n for
 * text, 0x80|n for arrays, 0xa0|n for maps), inline, no cd_put_head. */
static JR_INLINE int cb_put_nhead(cb* b, uint8_t mt, size_t n) {
    if (JR_LIKELY(n < 24)) {
        if (!cb_out_reserve(b, 1)) {
            return 0;
        }
        b->ptr[b->len++] = (char)((mt << 5) | (uint8_t)n);
        return 1;
    }
    return cb_put_head(b, mt, (uint64_t)n);
}

/* A text item's head + payload in ONE reserve and write. The reserved
 * diagnostic words are settled by the caller; the common short string
 * (< 24 bytes: a one-byte head) is inline, the wider head out of line.
 * Keys and string values are almost all shorter than 16 bytes: the run
 * copy avoids a libc memcpy call per item. */
static JR_NOINLINE int cb_put_text_long(cb* b, const char* p, size_t n) {
    if (!cb_out_reserve(b, 9 + n)) {
        return 0;
    }
    size_t pos = 0;
    cd_put_head((uint8_t*)b->ptr + b->len, &pos, 3, (uint64_t)n);
    cb_put_run(b->ptr + b->len + pos, p, n);
    b->len += pos + n;
    return 1;
}

static JR_INLINE int cb_put_text_plain(cb* b, const char* p, size_t n) {
    if (JR_LIKELY(n < 24)) {
        if (!cb_out_reserve(b, 1 + n)) {
            return 0;
        }
        char* d = b->ptr + b->len;
        d[0] = (char)(0x60u | (uint8_t)n);
        cb_put_run(d + 1, p, n);
        b->len += 1 + n;
        return 1;
    }
    return cb_put_text_long(b, p, n);
}

/* ---- scratch growth (canonical maps) ---------------------------------- */

/* Reserve n bytes at the arena cursor (no copy: the caller writes them). */
static int cb_arena_reserve(cb* b, size_t n) {
    if (b->arena_len + n > b->arena_cap) {
        size_t cap = b->arena_cap ? b->arena_cap : 256;
        while (cap < b->arena_len + n) {
            cap *= 2;
        }
        uint8_t* np = (uint8_t*)realloc(b->arena, cap);
        if (np == NULL) {
            b->err = YEP_CD_NO_MEMORY;
            return 0;
        }
        b->arena = np;
        b->arena_cap = cap;
    }
    return 1;
}

static JR_NOINLINE cdkey* cb_rec_push_slow(cb* b) {
    size_t cap = b->recs_cap ? b->recs_cap * 2 : 16;
    cdkey* nr = (cdkey*)realloc(b->recs, cap * sizeof(*nr));
    if (nr == NULL) {
        b->err = YEP_CD_NO_MEMORY;
        return NULL;
    }
    b->recs = nr;
    b->recs_cap = cap;
    return &b->recs[b->nrecs++];
}

static JR_INLINE cdkey* cb_rec_push(cb* b) {
    if (JR_UNLIKELY(b->nrecs == b->recs_cap)) {
        return cb_rec_push_slow(b);
    }
    return &b->recs[b->nrecs++];
}

/* ---- the seen-container set (the anchor law: one object, one node) ---- */

static JR_INLINE size_t cb_val_hash(VALUE v) {
    uint64_t x = (uint64_t)v;
    x ^= x >> 33;
    x *= 0xff51afd7ed558ccdull;
    x ^= x >> 33;
    return (size_t)x;
}

/* Returns 1 when v is already present (a shared/cyclic container), 0
 * when newly inserted, -1 on memory failure. Grow x4 at a 0.7 load:
 * the large fixtures' ~40k containers sit in a 65536-slot table
 * (512 KB) instead of 131072 (1 MB) — the random probe footprint is
 * the cost on wide documents — with a third fewer rehashes. */
static JR_NOINLINE int cb_seen_add_slow(cdset* s, VALUE v) {
    size_t ncap = s->cap ? s->cap * 4 : 256;
    VALUE* nt = (VALUE*)calloc(ncap, sizeof(VALUE));
    if (nt == NULL) {
        return -1;
    }
    for (size_t i = 0; i < s->cap; i++) {
        VALUE e = s->tab[i];
        if (e == 0) {
            continue;
        }
        size_t j = cb_val_hash(e) & (ncap - 1);
        while (nt[j] != 0) {
            j = (j + 1) & (ncap - 1);
        }
        nt[j] = e;
    }
    free(s->tab);
    s->tab = nt;
    s->cap = ncap;
    size_t j = cb_val_hash(v) & (ncap - 1);
    while (nt[j] != 0) {
        if (nt[j] == v) {
            return 1;
        }
        j = (j + 1) & (ncap - 1);
    }
    nt[j] = v;
    s->len++;
    return 0;
}

static JR_INLINE int cb_seen_add(cdset* s, VALUE v) {
    if (JR_UNLIKELY(s->len * 10 >= s->cap * 7)) {
        return cb_seen_add_slow(s, v);
    }
    size_t j = cb_val_hash(v) & (s->cap - 1);
    while (s->tab[j] != 0) {
        if (s->tab[j] == v) {
            return 1;
        }
        j = (j + 1) & (s->cap - 1);
    }
    s->tab[j] = v;
    s->len++;
    return 0;
}

/* ---- scalar emitters --------------------------------------------------- */

/* yep_utf8_validate, via Ruby's own coderange cache: UTF-8 strings must
 * be valid, US-ASCII / ASCII-8BIT strings ASCII-only; anything in
 * another encoding is declined (the ladder owns its bytes/errors).
 * Ruby 3.2+ exposes the cached range inline (ruby/internal/encoding/
 * coderange.h): a cached 7BIT/VALID/BROKEN answers without the
 * rb_enc_str_coderange call; an UNKNOWN range still calls it to
 * compute and cache. */
#if defined(RUBY_API_VERSION_CODE) && RUBY_API_VERSION_CODE >= 30200
#define YEP_CD_INLINE_CODERANGE 1
#endif

static JR_INLINE int cd_str_encodings_ok(const cb* b, VALUE s) {
    int idx = RB_ENCODING_GET(s);
    if (idx == b->enc_utf8) {
#if defined(YEP_CD_INLINE_CODERANGE)
        int cr = (int)RB_ENC_CODERANGE(s);
        if (cr == RUBY_ENC_CODERANGE_VALID || cr == RUBY_ENC_CODERANGE_7BIT) {
            return 1;
        }
        if (cr == RUBY_ENC_CODERANGE_BROKEN) {
            return 0;
        }
#endif
        return rb_enc_str_coderange(s) != ENC_CODERANGE_BROKEN;
    }
    if (idx == b->enc_usascii || idx == b->enc_binary) {
#if defined(YEP_CD_INLINE_CODERANGE)
        int cr = (int)RB_ENC_CODERANGE(s);
        if (cr == RUBY_ENC_CODERANGE_7BIT) {
            return 1;
        }
        if (cr == RUBY_ENC_CODERANGE_VALID || cr == RUBY_ENC_CODERANGE_BROKEN) {
            return 0;
        }
#endif
        return rb_enc_str_coderange(s) == ENC_CODERANGE_7BIT;
    }
    return 0;
}

/* The text item: the reserved-words ledger, else a text string. */
static JR_INLINE int cd_put_text(cb* b, const char* p, size_t n) {
    int sv = cd_simple_of(p, n);
    if (JR_UNLIKELY(sv >= 0)) {
        if (sv < 24) {
            return cb_put_byte(b, (uint8_t)(0xE0 | (uint8_t)sv));
        }
        return cb_put_byte(b, 0xF8) && cb_put_byte(b, (uint8_t)sv);
    }
    return cb_put_text_plain(b, p, n);
}

/* A symbol spells ":name" (the YAMLTree scalar the per-node route emits). */
static int cd_put_symbol(cb* b, VALUE sym) {
    VALUE s = rb_sym2str(sym);
    if (!cd_str_encodings_ok(b, s)) {
        b->err = YEP_CD_DECLINE;
        return 0;
    }
    long n = RSTRING_LEN(s);
    if (!cb_put_head(b, 3, (uint64_t)n + 1)) {
        return 0;
    }
    return cb_put_byte(b, ':') && cb_put(b, RSTRING_PTR(s), (size_t)n);
}

static int cd_put_int(cb* b, VALUE v) {
    if (FIXNUM_P(v)) {
        /* the common small non-negative integer: head + bytes in one
         * reserve, no cd_put_head call (ids, ages, counts) */
        long x = FIX2LONG(v);
        if (JR_LIKELY(x >= 0 && x <= 0xFFFF)) {
            if (x < 24) {
                if (!cb_out_reserve(b, 1)) {
                    return 0;
                }
                b->ptr[b->len++] = (char)x;
                return 1;
            }
            if (x <= 0xFF) {
                if (!cb_out_reserve(b, 2)) {
                    return 0;
                }
                b->ptr[b->len++] = (char)0x18;
                b->ptr[b->len++] = (char)x;
                return 1;
            }
            if (!cb_out_reserve(b, 3)) {
                return 0;
            }
            b->ptr[b->len++] = (char)0x19;
            b->ptr[b->len++] = (char)(x >> 8);
            b->ptr[b->len++] = (char)x;
            return 1;
        }
        if (x >= 0) {
            return cb_put_head(b, 0, (uint64_t)x);
        }
        return cb_put_head(b, 1, (uint64_t)(-(x + 1)));
    }
    {
        /* a Bignum inside int64 rides the integer law (the marshal
         * route's own rule); past either end the walk declines */
        static ID id_between = 0;
        if (id_between == 0) {
            id_between = rb_intern("between?");
        }
        VALUE lo = LL2NUM(INT64_MIN);
        VALUE hi = LL2NUM(INT64_MAX);
        if (!RTEST(rb_funcall(v, id_between, 2, lo, hi))) {
            b->err = YEP_CD_DECLINE;
            return 0;
        }
        int64_t x = rb_num2ll(v);
        if (x >= 0) {
            return cb_put_head(b, 0, (uint64_t)x);
        }
        return cb_put_head(b, 1, (uint64_t)(-(x + 1)));
    }
}

static int cd_put_float(cb* b, VALUE v) {
    double d = RFLOAT_VALUE(v);
    if (!isfinite(d)) {
        b->err = YEP_CD_DECLINE; /* non-finite: the tree walk refuses it */
        return 0;
    }
    uint8_t width = cd_float_width(d);
    if (!cb_out_reserve(b, 9)) {
        return 0;
    }
    size_t pos = 0;
    cd_put_float_at((uint8_t*)b->ptr + b->len, &pos, d, width);
    b->len += pos;
    return 1;
}

/* The value dispatch: strings and integers — the scalars of a
 * record-shaped document — inline; containers and the rest go to the
 * out-of-line walker (cd_value_slow). Every recursive call site reads
 * this wrapper, so a nested string or integer pays no call. */
static JR_INLINE int cd_value(cb* b, VALUE v) {
    if (JR_UNLIKELY(b->err)) {
        return 0;
    }
    if (RB_TYPE_P(v, T_STRING)) {
        if (!cd_str_encodings_ok(b, v)) {
            b->err = YEP_CD_DECLINE;
            return 0;
        }
        return cd_put_text(b, RSTRING_PTR(v), (size_t)RSTRING_LEN(v));
    }
    if (RB_INTEGER_TYPE_P(v)) {
        return cd_put_int(b, v);
    }
    return cd_value_slow(b, v);
}

/* The remaining key kinds (float, bignum int) into the arena. Booleans,
 * nil and host objects are DECLINED: the per-node route sorts boolean
 * keys by their TEXT encoding ("true" 0x64.. < "false" 0x65..) while
 * emitting f5/f4, a split this walk keeps the ladder for (the marshal
 * route declines them too, so the ladder is the tree walk today). */
static int cd_arena_value_key(cb* b, VALUE k, uint32_t* off) {
    *off = (uint32_t)b->arena_len;
    uint8_t tmp[16];
    size_t pos = 0;
    if (RB_FLOAT_TYPE_P(k)) {
        double d = RFLOAT_VALUE(k);
        if (!isfinite(d)) {
            b->err = YEP_CD_DECLINE;
            return 0;
        }
        cd_put_float_at(tmp, &pos, d, cd_float_width(d));
    } else if (RB_INTEGER_TYPE_P(k)) {
        static ID id_between = 0;
        if (id_between == 0) {
            id_between = rb_intern("between?");
        }
        if (!RTEST(rb_funcall(k, id_between, 2, LL2NUM(INT64_MIN), LL2NUM(INT64_MAX)))) {
            b->err = YEP_CD_DECLINE;
            return 0;
        }
        int64_t x = rb_num2ll(k);
        if (x >= 0) {
            cd_put_head(tmp, &pos, 0, (uint64_t)x);
        } else {
            cd_put_head(tmp, &pos, 1, (uint64_t)(-(x + 1)));
        }
    } else {
        b->err = YEP_CD_DECLINE;
        return 0;
    }
    if (!cb_arena_reserve(b, pos)) {
        return 0;
    }
    memcpy(b->arena + b->arena_len, tmp, pos);
    b->arena_len += pos;
    return 1;
}

/* A map KEY's item, encoded once into the key arena (the canonical
 * path's sort compares these spans). Keys are short: the bound is the
 * head (9) plus the bytes. Returns 0 on decline/memory failure. */
static int cd_key_arena(cb* b, VALUE k, uint32_t* off, uint32_t* len) {
    if (RB_TYPE_P(k, T_STRING)) {
        if (!cd_str_encodings_ok(b, k)) {
            b->err = YEP_CD_DECLINE;
            return 0;
        }
        const char* sp = RSTRING_PTR(k);
        size_t sl = (size_t)RSTRING_LEN(k);
        if (sl > 0xFFFFFF00u) {
            b->err = YEP_CD_DECLINE; /* the arena's spans are 32-bit */
            return 0;
        }
        int sv = cd_simple_of(sp, sl);
        if (sv >= 0) {
            if (!cb_arena_reserve(b, 2)) {
                return 0;
            }
            *off = (uint32_t)b->arena_len;
            if (sv < 24) {
                b->arena[b->arena_len++] = (uint8_t)(0xE0 | (uint8_t)sv);
            } else {
                b->arena[b->arena_len++] = 0xF8;
                b->arena[b->arena_len++] = (uint8_t)sv;
            }
            *len = (uint32_t)(b->arena_len - *off);
            return 1;
        }
        if (!cb_arena_reserve(b, 9 + sl)) {
            return 0;
        }
        size_t pos = 0;
        uint8_t* dst = b->arena + b->arena_len;
        cd_put_head(dst, &pos, 3, sl);
        memcpy(dst + pos, sp, sl);
        *off = (uint32_t)b->arena_len;
        b->arena_len += pos + sl;
        *len = (uint32_t)(pos + sl);
        return 1;
    }
    if (RB_SYMBOL_P(k)) {
        VALUE s = rb_sym2str(k);
        if (!cd_str_encodings_ok(b, s)) {
            b->err = YEP_CD_DECLINE;
            return 0;
        }
        size_t sl = (size_t)RSTRING_LEN(s);
        if (sl > 0xFFFFFF00u) {
            b->err = YEP_CD_DECLINE;
            return 0;
        }
        if (!cb_arena_reserve(b, 10 + sl)) {
            return 0;
        }
        size_t pos = 0;
        uint8_t* dst = b->arena + b->arena_len;
        cd_put_head(dst, &pos, 3, (uint64_t)sl + 1);
        dst[pos++] = ':';
        memcpy(dst + pos, RSTRING_PTR(s), sl);
        *off = (uint32_t)b->arena_len;
        b->arena_len += pos + sl;
        *len = (uint32_t)(pos + sl);
        return 1;
    }
    if (FIXNUM_P(k)) {
        if (!cb_arena_reserve(b, 9)) {
            return 0;
        }
        int64_t x = FIX2LONG(k);
        size_t pos = 0;
        uint8_t* dst = b->arena + b->arena_len;
        if (x >= 0) {
            cd_put_head(dst, &pos, 0, (uint64_t)x);
        } else {
            cd_put_head(dst, &pos, 1, (uint64_t)(-(x + 1)));
        }
        *off = (uint32_t)b->arena_len;
        b->arena_len += pos;
        *len = (uint32_t)pos;
        return 1;
    }
    /* bignum, float and the rest: the general path (rare keys) */
    uint32_t off0 = (uint32_t)b->arena_len;
    if (!cd_arena_value_key(b, k, &off0)) {
        return 0;
    }
    *off = off0;
    *len = (uint32_t)(b->arena_len - off0);
    return 1;
}

/* ---- the canonical map sort (s4.2.1: bytewise on encoded keys) --------
 *
 * A plain T_STRING key that encodes as a text string (not one of the
 * reserved diagnostic words cd_put_text folds into simple values): the
 * encoded key is the text head + the payload, and the head's bytes are
 * monotonic in the length (0x60+len below 24, 0x78/0x79/0x7a then the
 * big-endian length above), so bytewise encoded-key order is exactly
 * (length, then payload bytes). Plain keys skip the arena (no copy, no
 * second memcpy at emit time); reserved words and non-string kinds stage
 * in the arena. */

/* Both records plain text keys: encoded order == (len, payload bytes).
 * Unequal lengths decide on two integer compares; equal lengths (rare in
 * record-shaped maps) fall to the byte compare. */
static JR_INLINE int cdkey_cmp_plain(const cb* b, const cdkey* x, const cdkey* y) {
    (void)b;
    if (x->len != y->len) {
        return x->len < y->len ? -1 : 1;
    }
    /* equal lengths decide on the first differing byte — an inline
     * walk for short keys (a libc memcmp call per compare was most of
     * the sort on the fixed-shape records), memcmp past 16 bytes */
    if (x->len <= 16) {
        for (size_t k = 0; k < x->len; k++) {
            unsigned char a = (unsigned char)x->p[k];
            unsigned char c = (unsigned char)y->p[k];
            if (a != c) {
                return a < c ? -1 : 1;
            }
        }
    } else {
        int c = memcmp(x->p, y->p, x->len);
        if (c != 0) {
            return c;
        }
    }
    return x->seq < y->seq ? -1 : (x->seq > y->seq ? 1 : 0); /* stable */
}

static int cdkey_cmp(const cb* b, const cdkey* x, const cdkey* y) {
    if (x->p != NULL && y->p != NULL) {
        return cdkey_cmp_plain(b, x, y);
    } else if (x->p == NULL && y->p == NULL) {
        size_t m = x->len < y->len ? x->len : y->len;
        int c = memcmp(b->arena + x->off, b->arena + y->off, m);
        if (c != 0) {
            return c;
        }
        if (x->len != y->len) {
            return x->len < y->len ? -1 : 1;
        }
    } else {
        /* mixed: compare the arena span with the plain key's virtual
         * encoding (head bytes + payload bytes) */
        const cdkey* s = x->p != NULL ? x : y;
        const cdkey* a = x->p != NULL ? y : x;
        uint8_t head[9];
        size_t hlen = 0;
        cd_put_head(head, &hlen, 3, (uint64_t)s->len);
        const uint8_t* sp = (const uint8_t*)s->p;
        const uint8_t* ap = b->arena + a->off;
        size_t slen = hlen + (size_t)s->len;
        size_t alen = a->len;
        size_t m = slen < alen ? slen : alen;
        int c = 0;
        for (size_t i = 0; i < m; i++) {
            uint8_t sb = i < hlen ? head[i] : sp[i - hlen];
            if (sb != ap[i]) {
                c = sb < ap[i] ? -1 : 1;
                break;
            }
        }
        if (c == 0 && slen != alen) {
            c = slen < alen ? -1 : 1;
        }
        if (c != 0) {
            return x->p != NULL ? c : -c;
        }
    }
    return x->seq < y->seq ? -1 : (x->seq > y->seq ? 1 : 0); /* stable */
}

/* bottom-up merge sort without the n^2 for wide maps; the comparator
 * is inlined through the macro (one instantiation per key mix) */
#define CD_MERGE_SORT(NAME, CMP_EXPR)                                                              \
    static void NAME(cb* b, cdkey* r, size_t n) {                                                  \
        if (b->sort_tmp_cap < n) {                                                                 \
            /* GC: scanned-holder — the dump runs inside the GC-paused window (b->gc_paused) */    \
            cdkey* nt = (cdkey*)realloc(b->sort_tmp, n * sizeof(*nt));                             \
            if (nt == NULL) {                                                                      \
                b->err = YEP_CD_NO_MEMORY;                                                         \
                return;                                                                            \
            }                                                                                      \
            b->sort_tmp = nt;                                                                      \
            b->sort_tmp_cap = n;                                                                   \
        }                                                                                          \
        cdkey* tmp = b->sort_tmp;                                                                  \
        for (size_t width = 1; width < n; width *= 2) {                                            \
            for (size_t lo = 0; lo < n; lo += 2 * width) {                                         \
                size_t mid = lo + width < n ? lo + width : n;                                      \
                size_t hi = lo + 2 * width < n ? lo + 2 * width : n;                               \
                size_t i = lo, j = mid, k = lo;                                                    \
                while (i < mid && j < hi) {                                                        \
                    if ((CMP_EXPR) < 0) {                                                          \
                        tmp[k++] = r[j++];                                                         \
                    } else {                                                                       \
                        tmp[k++] = r[i++];                                                         \
                    }                                                                              \
                }                                                                                  \
                while (i < mid) {                                                                  \
                    tmp[k++] = r[i++];                                                             \
                }                                                                                  \
                while (j < hi) {                                                                   \
                    tmp[k++] = r[j++];                                                             \
                }                                                                                  \
                memcpy(r + lo, tmp + lo, (hi - lo) * sizeof(*r));                                  \
            }                                                                                      \
        }                                                                                          \
    }

#define CD_CMP_PLAIN(b, x, y) cdkey_cmp_plain((b), (x), (y))
#define CD_CMP_GENERAL(b, x, y) cdkey_cmp((b), (x), (y))
CD_MERGE_SORT(cd_merge_sort_plain, CD_CMP_PLAIN(b, &r[j], &r[i]))
CD_MERGE_SORT(cd_merge_sort_general, CD_CMP_GENERAL(b, &r[j], &r[i]))
#undef CD_CMP_PLAIN
#undef CD_CMP_GENERAL
#undef CD_MERGE_SORT

/* stable insertion sort (the engine's own shape) for the common small
 * maps — the all-plain comparator inlined: the fixtures' maps sort on
 * two integer compares per pair; bottom-up merge sort without the n^2
 * for wide ones */
static void cd_recs_sort(cb* b, cdkey* r, size_t n, int all_plain) {
    if (n < 2) {
        return;
    }
    if (n <= 24) {
        if (all_plain) {
            for (size_t p = 1; p < n; p++) {
                cdkey cur = r[p];
                size_t j = p;
                while (j > 0 && cdkey_cmp_plain(b, &cur, &r[j - 1]) < 0) {
                    r[j] = r[j - 1];
                    j--;
                }
                r[j] = cur;
            }
        } else {
            for (size_t p = 1; p < n; p++) {
                cdkey cur = r[p];
                size_t j = p;
                while (j > 0 && cdkey_cmp(b, &cur, &r[j - 1]) < 0) {
                    r[j] = r[j - 1];
                    j--;
                }
                r[j] = cur;
            }
        }
        return;
    }
    if (all_plain) {
        cd_merge_sort_plain(b, r, n);
    } else {
        cd_merge_sort_general(b, r, n);
    }
}

/* ---- containers -------------------------------------------------------- */

typedef struct {
    cb* b;
    int first;
    int failed;
} cd_pair_arg;

/* a non-canonical key emitted straight into the output */
static int cd_pair_key_out(cb* b, VALUE k) {
    if (RB_TYPE_P(k, T_STRING)) {
        if (!cd_str_encodings_ok(b, k)) {
            b->err = YEP_CD_DECLINE;
            return 0;
        }
        return cd_put_text(b, RSTRING_PTR(k), (size_t)RSTRING_LEN(k));
    }
    if (RB_SYMBOL_P(k)) {
        return cd_put_symbol(b, k);
    }
    if (RB_INTEGER_TYPE_P(k)) {
        return cd_put_int(b, k);
    }
    if (RB_FLOAT_TYPE_P(k)) {
        return cd_put_float(b, k);
    }
    b->err = YEP_CD_DECLINE; /* nil, booleans and outside-the-model keys */
    return 0;
}

static int cd_pair_noncanon(VALUE key, VALUE val, VALUE arg) {
    cd_pair_arg* a = (cd_pair_arg*)arg;
    cb* b = a->b;
    if (b->err) {
        return ST_STOP;
    }
    if (!cd_pair_key_out(b, key)) {
        return ST_STOP;
    }
    if (!cd_value(b, val)) {
        return ST_STOP;
    }
    a->first = 0;
    return b->err ? ST_STOP : ST_CONTINUE;
}

typedef struct {
    cb* b;
} cd_key_arg;

static int cd_pair_key(VALUE key, VALUE val, VALUE arg) {
    cd_key_arg* a = (cd_key_arg*)arg;
    cb* b = a->b;
    if (b->err) {
        return ST_STOP;
    }
    cdkey* rec = cb_rec_push(b);
    if (rec == NULL) {
        return ST_STOP;
    }
    if (RB_TYPE_P(key, T_STRING)) {
        if (!cd_str_encodings_ok(b, key)) {
            b->err = YEP_CD_DECLINE;
            b->nrecs--;
            return ST_STOP;
        }
        const char* sp = RSTRING_PTR(key);
        size_t sl = (size_t)RSTRING_LEN(key);
        if (sl > 0xFFFFFF00u) {
            b->err = YEP_CD_DECLINE; /* the record's length field is 32-bit */
            b->nrecs--;
            return ST_STOP;
        }
        if (cd_simple_of(sp, sl) < 0) {
            /* plain text key: the hash on the walk's stack keeps the
             * key alive; p is its payload for the sort and the emit */
            rec->off = 0;
            rec->len = (uint32_t)sl;
            rec->seq = b->seq++;
            rec->val = val;
            rec->p = sp;
            return ST_CONTINUE;
        }
        /* the reserved diagnostic word: the arena path below */
    }
    if (b->arena_len > 0xFFFFFFFFu - 10) {
        b->err = YEP_CD_DECLINE;
        return ST_STOP;
    }
    uint32_t off, n;
    if (!cd_key_arena(b, key, &off, &n)) {
        b->nrecs--; /* the slot stays unwritten (the mark restores it) */
        return ST_STOP;
    }
    rec->off = off;
    rec->len = n;
    rec->seq = b->seq++;
    rec->val = val;
    rec->p = NULL;
    return ST_CONTINUE;
}

static int cd_single_pair(VALUE key, VALUE val, VALUE arg) {
    cb* b = (cb*)arg;
    if (!cd_pair_key_out(b, key)) {
        return ST_STOP;
    }
    if (!cd_value(b, val)) {
        return ST_STOP;
    }
    return ST_CONTINUE;
}

static int cd_map_canon(cb* b, VALUE h) {
    long count = (long)RHASH_SIZE(h);
    if (count == 0) {
        return cb_put_byte(b, 0xA0);
    }
    if (count == 1) {
        /* the common single-pair map ({"users" => ...}): nothing to sort */
        if (!cb_put_byte(b, 0xA1)) {
            return 0;
        }
        rb_hash_foreach(h, cd_single_pair, (VALUE)b);
        return b->err == YEP_CD_OK;
    }
    size_t rec_mark = b->nrecs;
    size_t arena_mark = b->arena_len;
    cd_key_arg arg;
    arg.b = b;
    rb_hash_foreach(h, cd_pair_key, (VALUE)&arg);
    if (b->err) {
        b->nrecs = rec_mark;
        b->arena_len = arena_mark;
        return 0;
    }
    size_t n = b->nrecs - rec_mark;
    cdkey* recs = b->recs + rec_mark;
    /* no arena bytes allocated means every record is a plain string key */
    cd_recs_sort(b, recs, n, b->arena_len == arena_mark);
    if (b->err) {
        b->nrecs = rec_mark;
        b->arena_len = arena_mark;
        return 0;
    }
    if (!cb_put_nhead(b, 5, n)) {
        return 0;
    }
    b->depth++;
    for (size_t i = 0; i < n; i++) {
        /* cd_value recurses: a nested canonical map pushes its own
         * records and can REALLOC b->recs. Re-read the slot from the
         * live array every iteration — a `recs = b->recs + rec_mark`
         * cached across the recursion dangled once the nested map
         * grew past recs_cap (the outer pairs then read freed memory:
         * wrong keys/values, or a crash on a garbage offset). */
        const cdkey* rec = &b->recs[rec_mark + i];
        if (rec->p != NULL) {
            /* plain text key: already past the reserved-word ledger —
             * head + payload straight from the String */
            if (!cb_put_text_plain(b, rec->p, rec->len)) {
                return 0;
            }
        } else if (!cb_put(b, b->arena + rec->off, rec->len)) {
            return 0;
        }
        if (!cd_value(b, rec->val)) {
            return 0;
        }
    }
    b->depth--;
    b->nrecs = rec_mark;
    b->arena_len = arena_mark;
    return 1;
}

static int cd_value_slow(cb* b, VALUE v) {
    if (b->err) {
        return 0;
    }
    /* strings and integers are handled inline by cd_value; the rest:
     * containers, then the leaf kinds */
    if (RB_TYPE_P(v, T_HASH)) {
        if (b->depth >= YEP_CD_MAX_DEPTH) {
            b->err = YEP_CD_DECLINE;
            return 0;
        }
        int seen = cb_seen_add(&b->seen, v);
        if (seen != 0) {
            b->err = seen > 0 ? YEP_CD_DECLINE : YEP_CD_NO_MEMORY;
            return 0;
        }
        long n = (long)RHASH_SIZE(v);
        if (!b->canonical) {
            if (!cb_put_nhead(b, 5, (size_t)n)) {
                return 0;
            }
            cd_pair_arg arg;
            arg.b = b;
            arg.failed = 0;
            b->depth++;
            rb_hash_foreach(v, cd_pair_noncanon, (VALUE)&arg);
            b->depth--;
            return b->err == YEP_CD_OK;
        }
        return cd_map_canon(b, v);
    }
    if (RB_TYPE_P(v, T_ARRAY)) {
        if (b->depth >= YEP_CD_MAX_DEPTH) {
            b->err = YEP_CD_DECLINE;
            return 0;
        }
        int seen = cb_seen_add(&b->seen, v);
        if (seen != 0) {
            b->err = seen > 0 ? YEP_CD_DECLINE : YEP_CD_NO_MEMORY;
            return 0;
        }
        long n = RARRAY_LEN(v);
        if (!cb_put_nhead(b, 4, (size_t)n)) {
            return 0;
        }
        b->depth++;
        for (long i = 0; i < n; i++) {
            if (!cd_value(b, RARRAY_AREF(v, i))) {
                return 0;
            }
        }
        b->depth--;
        return 1;
    }
    if (v == Qnil) {
        return cb_put_byte(b, 0xF6);
    }
    if (v == Qtrue) {
        return cb_put_byte(b, 0xF5);
    }
    if (v == Qfalse) {
        return cb_put_byte(b, 0xF4);
    }
    if (RB_FLOAT_TYPE_P(v)) {
        return cd_put_float(b, v);
    }
    if (RB_SYMBOL_P(v)) {
        return cd_put_symbol(b, v);
    }
    b->err = YEP_CD_DECLINE;
    return 0;
}

/* ---- the entry --------------------------------------------------------- */

static VALUE cd_body(VALUE arg) {
    cb* b = (cb*)arg;
    (void)cd_value(b, b->root);
    return Qnil;
}

static VALUE cd_ensure(VALUE arg) {
    cb_release((cb*)arg);
    return Qnil;
}

VALUE yep_rb_dump_cbor(VALUE obj, int canonical) {
    cb b;
    b.out = Qnil;
    b.ptr = b.sbuf;
    b.len = 0;
    b.capa = sizeof(b.sbuf);
    b.err = YEP_CD_OK;
    b.canonical = canonical;
    b.depth = 0;
    b.seq = 0;
    b.gc_paused = 0;
    b.seen.tab = NULL;
    b.seen.cap = 0;
    b.seen.len = 0;
    b.recs = NULL;
    b.nrecs = 0;
    b.recs_cap = 0;
    b.arena = NULL;
    b.arena_len = 0;
    b.arena_cap = 0;
    b.sort_tmp = NULL;
    b.sort_tmp_cap = 0;
    b.enc_utf8 = rb_utf8_encindex();
    b.enc_usascii = rb_usascii_encindex();
    b.enc_binary = rb_ascii8bit_encindex();
    b.root = obj;
    /* The seen-container set holds raw VALUEs and the walk compares
     * them by identity: a compacting GC could move a container mid-walk
     * (declined — the ladder answers). A paused window keeps them put
     * (the GC knob's strategy, gc_window.h; the walk allocates only the
     * result String). */
    int paused = yep_rb_gc_mode() != YEP_GC_NONE;
    if (!paused && yep_rb_gc_compacting()) {
        return Qundef;
    }
    if (paused) {
        (void)yep_rb_gc_pause_enter();
        b.gc_paused = 1;
    }
    rb_ensure(cd_body, (VALUE)&b, cd_ensure, (VALUE)&b);
    if (b.err == YEP_CD_DECLINE) {
        return Qundef;
    }
    if (b.err == YEP_CD_NO_MEMORY) {
        rb_raise(rb_eNoMemError, "yeptris native cbor dump");
    }
    if (b.out == Qnil) {
        return rb_str_new(b.ptr, (long)b.len); /* ASCII-8BIT bytes */
    }
    rb_str_set_len(b.out, (long)b.len);
    if (b.capa - b.len > 65536 && b.capa > b.len + b.len / 4) {
        rb_str_resize(b.out, (long)b.len); /* give the x4 overshoot back */
    }
    return b.out;
}
