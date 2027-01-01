/* json_swar.h — the byte-lane helpers shared by the JSON materializer
 * (json_ruby.c) and the JSON writer (json_dump.c): ONE declaration of
 * the inline/branch macros, the ctz, and the 8-byte SWAR filter for the
 * bytes a JSON string must treat specially. */
#ifndef YEP_JSON_SWAR_H
#define YEP_JSON_SWAR_H

#include <ruby.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* The hot paths are fused single functions (the value dispatch, the
 * clean-string and short-integer fast paths, the key cache and the push
 * on the load side; the escape scan on the write side) and everything
 * that can wait is out of line: the profile of the first cut showed a
 * fifth of the large lane in call overhead and in a library memcpy for
 * an 8-byte load. */
#if defined(_MSC_VER) && !defined(__clang__)
#define JR_INLINE __forceinline
#define JR_NOINLINE __declspec(noinline)
#include <intrin.h> /* _BitScanForward64 (the windows DLLs build with MSVC) */
#elif defined(__GNUC__) || defined(__clang__)
#define JR_INLINE inline __attribute__((__always_inline__))
#define JR_NOINLINE __attribute__((__noinline__))
#else
#define JR_INLINE inline
#define JR_NOINLINE
#endif
#if defined(__GNUC__) || defined(__clang__)
#define JR_UNLIKELY(x) (__builtin_expect(!!(x), 0))
#define JR_LIKELY(x) (__builtin_expect(!!(x), 1))
#else
#define JR_UNLIKELY(x) (x)
#define JR_LIKELY(x) (x)
#endif

static JR_INLINE unsigned jr_ctz64(uint64_t x) {
#if defined(_MSC_VER) && !defined(__clang__)
    unsigned long r = 0;
    _BitScanForward64(&r, x);
    return (unsigned)r;
#elif defined(__GNUC__) || defined(__clang__)
    return (unsigned)__builtin_ctzll(x);
#else
    unsigned n = 0;
    while ((x & 1u) == 0) {
        x >>= 1;
        n++;
    }
    return n;
#endif
}

/* Endian-neutral SWAR: the loads normalize to little-endian word order
 * (the byte at p[k] lands in bits 8k..8k+7 of the word) on EVERY target
 * — byte-swapped on the big-endian ones (s390x). The filters and lane
 * macros then mean the same thing everywhere, and YEP_LANE(m) is the
 * LOWEST-index flagged byte. (The old big-endian branch decoded the ctz
 * to the LAST flagged byte, so the scanner closed a string on a later
 * quote and JSON.load rejected valid input — the s390x-linux-musl
 * report: not strict JSON at byte 10 of a teptris violation array.) */
static JR_INLINE uint64_t jr_load_le64(const void* p) {
    uint64_t w;
    memcpy(&w, p, 8);
#if defined(__BYTE_ORDER__) && (__BYTE_ORDER__ == __ORDER_BIG_ENDIAN__)
#if defined(__GNUC__) || defined(__clang__)
    w = __builtin_bswap64(w);
#elif defined(_MSC_VER)
    w = _byteswap_uint64(w);
#else
    w = ((w & 0x00000000000000FFull) << 56) | ((w & 0x000000000000FF00ull) << 40) |
        ((w & 0x0000000000FF0000ull) << 24) | ((w & 0x00000000FF000000ull) << 8) |
        ((w & 0x000000FF00000000ull) >> 8) | ((w & 0x0000FF0000000000ull) >> 24) |
        ((w & 0x00FF000000000000ull) >> 40) | ((w & 0xFF00000000000000ull) >> 56);
#endif
#endif
    return w;
}

static JR_INLINE uint32_t jr_load_le32(const void* p) {
    uint32_t w;
    memcpy(&w, p, 4);
#if defined(__BYTE_ORDER__) && (__BYTE_ORDER__ == __ORDER_BIG_ENDIAN__)
#if defined(__GNUC__) || defined(__clang__)
    w = __builtin_bswap32(w);
#elif defined(_MSC_VER)
    w = _byteswap_ulong(w);
#else
    w = ((w & 0x000000FFu) << 24) | ((w & 0x0000FF00u) << 8) | ((w & 0x00FF0000u) >> 8) |
        ((w & 0xFF000000u) >> 24);
#endif
#endif
    return w;
}

/* The little-endian constant the normalized 4-byte load compares against
 * (the literal words true/false/null). */
#define YEP_U32(a, b, c, d) \
    ((uint32_t)(a) | ((uint32_t)(b) << 8) | ((uint32_t)(c) << 16) | ((uint32_t)(d) << 24))
#define YEP_LANE(m) ((unsigned)jr_ctz64(m) >> 3)

/* SWAR filters for one 8-byte word: a lane's high bit is set when the
 * byte is '"', '\' or below 0x20. Filters only — a flagged byte is
 * judged by the byte-level code at the hit (false positives are fine,
 * false negatives are not, and these expressions have none). */
#define YEP_HASZERO(w) ((((w) - 0x0101010101010101ull) & ~(w)) & 0x8080808080808080ull)
#define YEP_BELOW20(w) ((((w) - 0x2020202020202020ull) & ~(w)) & 0x8080808080808080ull)
#define YEP_STR_MASK(w) \
    (YEP_HASZERO((w) ^ 0x2222222222222222ull) | YEP_HASZERO((w) ^ 0x5C5C5C5C5C5C5C5Cull) | YEP_BELOW20(w))

/* The 4-byte siblings: the tail lanes of a short string are one 4-byte
 * load per end instead of a byte walk (json_dump.c's clean check,
 * json_ruby.c's string scan). */
#define YEP_HASZERO32(w) ((((w) - 0x01010101u) & ~(w)) & 0x80808080u)
#define YEP_BELOW20_32(w) ((((w) - 0x20202020u) & ~(w)) & 0x80808080u)
#define YEP_STR_MASK32(w) \
    (YEP_HASZERO32((w) ^ 0x22222222u) | YEP_HASZERO32((w) ^ 0x5C5C5C5Cu) | YEP_BELOW20_32(w))
#define YEP_LANE32(m) ((unsigned)jr_ctz64(m) >> 3)

#endif /* YEP_JSON_SWAR_H */
