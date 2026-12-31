/* key_cache.h — the per-parse key cache (json_ruby.c #473, shared with
 * the CBOR sink #514): open addressing over a bitmap-initialized
 * table.
 *
 * Only the bitmap is cleared per parse (64 bytes — a full memset was a
 * third of the 142-byte lane's time). An entry carries the key's
 * first min(8, len) bytes and its length (the leptris nametab trick):
 * a hit on a key of up to 8 bytes is two integer compares and NOTHING
 * else — no library call, no memcmp — and a longer key proves its tail
 * with one memcmp. So an equal key never reaches the fstring table
 * twice and an unequal key costs one compare. Entries are fstrings —
 * frozen, and never duplicated at the insert. */
#ifndef YEP_NATIVE_KEY_CACHE_H
#define YEP_NATIVE_KEY_CACHE_H

#include <stdint.h>
#include <string.h>
#include <ruby.h>
#include <ruby/encoding.h>

#include "json_swar.h" /* JR_INLINE / JR_NOINLINE / JR_UNLIKELY */

#define YEP_KC 512
#define YEP_KC_PROBES 8
#define YEP_KC_WORDS (YEP_KC / 64)

typedef struct {
    uint64_t k8;
    uint32_t len;
    VALUE v;
} kcent;

typedef struct {
    uint64_t used[YEP_KC_WORDS];
    kcent e[YEP_KC];
} kcache;

/* Token-cache knob (TODO.restructure/37): on = keys through the cache
 * above (fstrings); off = a fresh String per key, which MRI interns
 * itself at the insert. The CI referee A/Bs the net sign per arch.
 * The knob's storage lives in json_ruby.c (the tuning surface). */
enum { YEP_CACHE_ON = 0, YEP_CACHE_OFF = 1 };
extern int yep_cache_mode;

/* min(8, sl) bytes of sp as an integer: zero-padded below 5 bytes, and
 * for 5..7 two overlapping 4-byte loads (an exact encoding of all the
 * bytes at that length). Never reads past sp + sl. */
static JR_INLINE uint64_t yep_load8(const char* sp, size_t sl) {
    if (sl >= 8) {
        uint64_t k;
        memcpy(&k, sp, 8);
        return k;
    }
    if (sl >= 5) {
        uint32_t lo, hi;
        memcpy(&lo, sp, 4);
        memcpy(&hi, sp + sl - 4, 4);
        return (uint64_t)lo | ((uint64_t)hi << 32);
    }
    if (sl == 4) {
        uint32_t v;
        memcpy(&v, sp, 4);
        return (uint64_t)v;
    }
    uint64_t k = 0;
    for (size_t t = 0; t < sl; t++) {
        k |= (uint64_t)(unsigned char)sp[t] << (8 * t);
    }
    return k;
}

static JR_INLINE int yep_kc_used(const kcache* c, uint32_t i) {
    return (int)((c->used[i >> 6] >> (i & 63)) & 1u);
}

static JR_INLINE void yep_kc_set_used(kcache* c, uint32_t i) {
    c->used[i >> 6] |= 1ull << (i & 63);
}

/* Insert (k8, sl, sp) at slot i: an fstring (the keys), or a plain frozen
 * String when !intern (the tape column's token cache — its documented
 * shape). Out of line: it allocates, and a hit never reaches it. */
static JR_NOINLINE VALUE yep_kc_insert(kcache* c, uint32_t i, rb_encoding* enc, uint64_t k8, size_t sl,
                                        const char* sp, int intern) {
    VALUE s;
    if (intern) {
        s = rb_enc_interned_str(sp, (long)sl, enc);
    } else {
        s = rb_enc_str_new(sp, (long)sl, enc);
        rb_str_freeze(s); /* shared between equal tokens: must be frozen */
    }
    /* the entry is written AFTER the allocation (it can run the GC): a
     * half-published slot would hand back a stale VALUE */
    c->e[i].k8 = k8;
    c->e[i].len = (uint32_t)sl;
    c->e[i].v = s;
    yep_kc_set_used(c, i);
    return s;
}

static JR_NOINLINE VALUE yep_kc_uncached(rb_encoding* enc, const char* sp, size_t sl, int intern) {
    if (!intern) {
        VALUE s = rb_enc_str_new(sp, (long)sl, enc);
        rb_str_freeze(s);
        return s;
    }
    return rb_enc_interned_str(sp, (long)sl, enc);
}

/* The cached frozen string for (sp, sl). A table too crowded to probe
 * falls through to the uncached build; correctness never depends on it. */
static JR_INLINE VALUE yep_cached(kcache* c, rb_encoding* enc, const char* sp, size_t sl, int intern) {
    uint64_t k8 = yep_load8(sp, sl);
    uint64_t tag = (k8 ^ (uint64_t)sl * 0x9E3779B97F4A7C15ull) * 0xC2B2AE3D27D4EB4Full;
    uint32_t i = (uint32_t)(tag ^ (tag >> 29)) & (YEP_KC - 1);
    for (int probe = 0; probe < YEP_KC_PROBES; probe++, i = (i + 1) & (YEP_KC - 1)) {
        if (JR_UNLIKELY(!yep_kc_used(c, i))) {
            return yep_kc_insert(c, i, enc, k8, sl, sp, intern);
        }
        const kcent* e = &c->e[i];
        if (e->k8 == k8 && e->len == (uint32_t)sl &&
            (sl <= 8 || memcmp(RSTRING_PTR(e->v) + 8, sp + 8, sl - 8) == 0)) {
            return e->v;
        }
    }
    return yep_kc_uncached(enc, sp, sl, intern);
}

#endif /* YEP_NATIVE_KEY_CACHE_H */
