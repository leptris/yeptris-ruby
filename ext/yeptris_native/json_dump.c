
/* json_dump.c — fused Ruby VALUE → JSON bytes (yeptris-ruby#445): the
 * dump-side mirror of json_ruby.c's materializer.
 *
 * One C walk of the host tree writes the compact JSON.generate shape
 * into a malloc'd byte buffer and the caller receives ONE Ruby String
 * — no intermediate document, no Marshal bytes, no per-node FFI
 * crossings (the routes JSON.dump rode before: Marshal.dump alone
 * measured 5x the stdlib's whole generate on the 1000-record users
 * document).
 *
 * Byte parity with the engine's JSON writer is by construction where
 * it can be: floats ride yep_d2s_json — the engine's OWN printer,
 * compiled in from the vendored emit/float/fpconv.c (the json-gem
 * byte shape, yeptris#651) — and strings escape with the writer's
 * minimal set (quote, backslash, the two-char controls, \u00xx for
 * the rest; 0x7F and non-ASCII pass through raw). A string in
 * another TEXT encoding is transcoded to UTF-8 first — the output is
 * UTF-8 (yeptris-ruby#455: the walk used to write RSTRING_PTR without
 * consulting the encoding, so a UTF-16 string came out as its bytes).
 * The behavioral contract is the per-node place_obj route's
 * (lib/yeptris/json.rb): Date/Time print iso8601, Symbols their name,
 * non-String keys to_s, NaN/Infinity as the quoted words the JSON
 * writer gives a non-number plain scalar, anything else is a
 * DumpError naming the class. */
#include <ruby.h>
#include <ruby/version.h>
#include <ruby/encoding.h>
#include <ruby/intern.h>
#include <math.h>
#include <string.h>
#include <stdlib.h>
#include "json_swar.h" /* the 8-byte escape filter, shared with the materializer */

#ifndef YEP_NO_D2S_JSON
#include <emit/float/api.h> /* yep_d2s_json */
/* The engine's printer compiled INTO this TU: yep_d2s_json lives in
 * emit/float/fpconv.c and is not exported from the shared library, so
 * the extconf points -I at the vendored tree's emit/float directory and
 * the SAME code the engine's writer runs lands here — float bytes are
 * identical to the writer's by construction (a unity include rather
 * than a second mkmf source: mkmf maps a source outside srcdir to an
 * object path outside the build dir, which a read-only gem tree has
 * nowhere to put). */
#include "fpconv.c"
#endif

/* The depth guard: a cyclic host would otherwise walk the C stack to
 * its end. Matches the load side's bound (YEP_JR_MAX in json_ruby.c):
 * a document deeper than the parser accepts cannot round-trip. */
#define YEP_JB_MAX_DEPTH 1000

enum { YEP_JB_OK = 0, YEP_JB_UNSUPPORTED = 1, YEP_JB_TOO_DEEP = 2, YEP_JB_NO_MEMORY = 3,
       YEP_JB_BAD_ENCODING = 4 };

/* Where the document is written: the first YEP_JB_STACK bytes on the C
 * stack — a small document never allocates a buffer — and past that the
 * RESULT String's own buffer, grown x4. The malloc'd block this replaces
 * was copied at every doubling and once more into the result (a tenth of
 * the medium lane each), and its free paged the kernel back (another
 * sixth); a String is the collector's to reclaim if an exception unwinds
 * the walk, so there is nothing for an ensure to release. */
#define YEP_JB_STACK 1024

typedef struct {
    char sbuf[YEP_JB_STACK];
    VALUE out;        /* Qnil while the document fits sbuf; then the buffer — the result itself */
    char* ptr;
    size_t len;
    size_t capa;
    VALUE root;
    long depth;
    int err;
    VALUE err_cls;     /* classes are permanent objects: safe outside GC scope */
    VALUE err_enc;     /* the encoding name (a String, marked through the jb on the C stack) */
    VALUE err_reason;  /* the transcoder's message (same) */
} jb;

static void jb_value_slow(jb* b, VALUE v);

static JR_NOINLINE int jb_grow(jb* b, size_t need) {
    if (b->out == Qnil) {
        size_t capa = 4096;
        while (capa < need) {
            capa *= 4;
        }
        b->out = rb_utf8_str_new(0, 0);
        rb_str_resize(b->out, (long)capa); /* raises NoMemoryError when the room is not there */
        char* np = RSTRING_PTR(b->out);
        memcpy(np, b->sbuf, b->len);
        b->ptr = np;
        b->capa = capa; /* the String's length IS capa until the final set_len */
        return 1;
    }
    size_t capa = b->capa * 4;
    if (capa < need) {
        capa = need;
    }
    if (capa > (size_t)LONG_MAX) {
        b->err = YEP_JB_NO_MEMORY;
        return 0;
    }
    rb_str_resize(b->out, (long)capa);
    b->ptr = RSTRING_PTR(b->out); /* the buffer can have moved */
    b->capa = capa;
    return 1;
}

static JR_INLINE int jb_reserve(jb* b, size_t extra) {
    size_t need = b->len + extra;
    if (JR_UNLIKELY(need > b->capa)) {
        return jb_grow(b, need);
    }
    return 1;
}

/* Bytes known to fit the reserved capacity. A run of up to 16 bytes is
 * two overlapping loads and stores: a library memcpy for a short
 * payload was a call per string (the materializer's tag-load lesson,
 * again — most JSON strings are shorter than its prologue is worth). */
static JR_INLINE void jb_put_run(char* d, const char* s, long n) {
    if (n > 32) {
        memcpy(d, s, (size_t)n);
    } else if (n > 16) {
        /* two overlapping 16-byte moves (constant-size copies the
         * compiler emits as load/store pairs — emails and timestamps
         * are 17-20 bytes and used to call libc memcpy) */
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
        for (long k = 0; k < n; k++) {
            d[k] = s[k];
        }
    }
}

#define JB_PUT(b, s, n)                                    \
    do {                                                   \
        jb_put_run((b)->ptr + (b)->len, (s), (long)(n));   \
        (b)->len += (size_t)(n);                           \
    } while (0)

#define JB_PUT_CHECK(b, s, n)                            \
    do {                                                 \
        if (!jb_reserve((b), (size_t)(n))) return;       \
        JB_PUT(b, s, n);                                 \
    } while (0)

static const char yep_jb_hex[] = "0123456789abcdef";

/* 1 where a byte needs escaping: quote, backslash, the C0 controls.
 * Designated initializers rather than a positional 256-entry row —
 * the row form is how the backslash landed one slot off (#445's first
 * differential caught it: a bare \ in the output). */
static const unsigned char yep_jb_esc[256] = {
    [0x00] = 1, [0x01] = 1, [0x02] = 1, [0x03] = 1, [0x04] = 1, [0x05] = 1, [0x06] = 1, [0x07] = 1,
    [0x08] = 1, [0x09] = 1, [0x0A] = 1, [0x0B] = 1, [0x0C] = 1, [0x0D] = 1, [0x0E] = 1, [0x0F] = 1,
    [0x10] = 1, [0x11] = 1, [0x12] = 1, [0x13] = 1, [0x14] = 1, [0x15] = 1, [0x16] = 1, [0x17] = 1,
    [0x18] = 1, [0x19] = 1, [0x1A] = 1, [0x1B] = 1, [0x1C] = 1, [0x1D] = 1, [0x1E] = 1, [0x1F] = 1,
    ['"'] = 1,
    ['\\'] = 1,
};
/* (the table is verified at load: native_self_check dumps "\"\\\\" and
 * compares the bytes — a C array element is not an integral constant
 * expression, so _Static_assert cannot pin it) */

/* ---- string encodings (yeptris-ruby#455) ------------------------------
 * The output is UTF-8, and a string's DECLARED encoding is honored:
 *  - UTF-8, US-ASCII and ASCII-8BIT are TRUSTED (Marshal's own
 *    nameless three): their bytes are written as they are, unvalidated.
 *    The hot path pays ONE index compare; the binary pass-through the
 *    parity corpus pins ("\xFF\xFE".b) stays.
 *  - Any other encoding is text. ASCII-only bytes already ARE the text
 *    (every ASCII-compatible encoding agrees on them); the rest is
 *    transcoded to UTF-8 — UTF-16/32, ISO-8859-*, Shift_JIS, CP1252…
 *  - A transcode failure (a string broken in its own encoding, a dummy
 *    encoding, an unconvertible byte) is a DumpError naming the
 *    encoding — never a silent byte-wise write.
 * lib/yeptris/json.rb's dump_text answers the same rule for the FFI
 * routes; spec/json_dump_encodings_spec.rb pins the bytes on both. */
static int yep_jb_enc_utf8 = -1;
static int yep_jb_enc_usascii;
static int yep_jb_enc_binary;

static void yep_jb_init_encodings(void) {
    yep_jb_enc_utf8 = rb_utf8_encindex();
    yep_jb_enc_usascii = rb_usascii_encindex();
    yep_jb_enc_binary = rb_ascii8bit_encindex();
}

/* String#encode(str, UTF-8) with the default (raising) converter flags:
 * InvalidByteSequenceError / UndefinedConversionError /
 * ConverterNotFoundError, each carrying the reason. */
static VALUE yep_jb_encode_body(VALUE str) {
    return rb_str_encode(str, rb_enc_from_encoding(rb_utf8_encoding()), 0, Qnil);
}

static ID yep_jb_message;

/* The UTF-8 twin of a text string in another encoding, or Qnil with
 * the error recorded (the raise happens after the walk, like every
 * other dump error — rb_ensure owns the buffer). The exported string
 * is a C-stack local: the conservative GC sees it through the walk. */
static VALUE yep_jb_to_utf8(jb* b, VALUE str) {
    int state = 0;
    VALUE out = rb_protect(yep_jb_encode_body, str, &state);
    if (state) {
        VALUE exc = rb_errinfo();
        rb_set_errinfo(Qnil);
        b->err = YEP_JB_BAD_ENCODING;
        b->err_enc = rb_str_new_cstr(rb_enc_name(rb_enc_get(str)));
        b->err_reason = rb_funcall(exc, yep_jb_message, 0);
        return Qnil;
    }
    return out;
}

/* 1 when no byte of p[0..n-1] needs escaping. Short strings (nearly
 * every key and value in a record-shaped document) are one or two
 * overlapping word tests, never a byte loop: n >= 8 checks the head 8
 * and the last 8; 4..7 checks the first 4 and the last 4; below 4 the
 * table judges at most three bytes. A flagged (or false-positive lane)
 * sends the caller to the exact byte-wise walk. */
static JR_INLINE int jb_scan_clean(const char* p, long n) {
    if (n >= 8) {
        long i = 0;
        while (n - i > 8) {
            uint64_t w;
            memcpy(&w, p + i, 8);
            if (YEP_STR_MASK(w) != 0) {
                return 0;
            }
            i += 8;
        }
        uint64_t w;
        memcpy(&w, p + n - 8, 8);
        return YEP_STR_MASK(w) == 0;
    }
    if (n >= 4) {
        uint32_t a, z;
        memcpy(&a, p, 4);
        memcpy(&z, p + n - 4, 4);
        return (YEP_STR_MASK32(a) | YEP_STR_MASK32(z)) == 0;
    }
    for (long k = 0; k < n; k++) {
        if (yep_jb_esc[(unsigned char)p[k]]) {
            return 0;
        }
    }
    return 1;
}

/* The exact byte-wise walk: another encoding that needs transcoding, or
 * a string with an escape. Escapes expand (\u00xx: six bytes for one),
 * so every write after the first escape is checked; the opening quote is
 * already written by the caller's reserve (n + 2 covers an escape-free
 * string whole — an unchecked run once overran the buffer,
 * leptris/yeptris#1844). */
static JR_NOINLINE void jb_string_slow(jb* b, VALUE s) {
    /* RB_ENCODING_GET (rb_enc_get_index's public inline alias): a flag
     * read for every standard encoding — no call into libruby on the
     * hot path, where the first compare answers "UTF-8" and the walk
     * continues exactly as before */
    int idx = RB_ENCODING_GET(s);
    if (idx != yep_jb_enc_utf8 && idx != yep_jb_enc_usascii && idx != yep_jb_enc_binary &&
        rb_enc_str_coderange(s) != ENC_CODERANGE_7BIT) {
        s = yep_jb_to_utf8(b, s);
        if (b->err) {
            return;
        }
    }
    const char* p = RSTRING_PTR(s);
    long n = RSTRING_LEN(s);
    /* p is read across jb_reserve's allocations (the walk grows the
     * result String on demand), and s may be a temporary the caller no
     * longer holds (jb_key's rb_obj_as_string / rb_sym2str): without
     * the guard the compiler is free to drop s after p is taken, and a
     * GC during the reserve could then reclaim or (under compaction)
     * move the object whose bytes p points at. */
    if (!jb_reserve(b, (size_t)n + 2)) {
        RB_GC_GUARD(s);
        return;
    }
    b->ptr[b->len++] = '"';
    long i = 0, start = 0;
    while (i < n) {
        /* the same 8-byte filter the materializer's string scan runs:
         * an escape-free stretch skips eight bytes per iteration, and a
         * flagged byte is judged by the table below (the filter's false
         * positives land there and advance by one) */
        if (n - i >= 8) {
            uint64_t w;
            memcpy(&w, p + i, 8);
            uint64_t m = YEP_STR_MASK(w);
            if (m == 0) {
                i += 8;
                continue;
            }
            i += (long)YEP_LANE(m);
        }
        unsigned char c = (unsigned char)p[i];
        if (!yep_jb_esc[c]) {
            i++;
            continue;
        }
        JB_PUT_CHECK(b, p + start, i - start);
        switch (c) {
        case '"':
            JB_PUT_CHECK(b, "\\\"", 2);
            break;
        case '\\':
            JB_PUT_CHECK(b, "\\\\", 2);
            break;
        case '\b':
            JB_PUT_CHECK(b, "\\b", 2);
            break;
        case '\f':
            JB_PUT_CHECK(b, "\\f", 2);
            break;
        case '\n':
            JB_PUT_CHECK(b, "\\n", 2);
            break;
        case '\r':
            JB_PUT_CHECK(b, "\\r", 2);
            break;
        case '\t':
            JB_PUT_CHECK(b, "\\t", 2);
            break;
        default: /* \u00xx, lowercase hex (the writer's shape) */
            if (!jb_reserve(b, 6)) {
                RB_GC_GUARD(s);
                return;
            }
            b->ptr[b->len] = '\\';
            b->ptr[b->len + 1] = 'u';
            b->ptr[b->len + 2] = '0';
            b->ptr[b->len + 3] = '0';
            b->ptr[b->len + 4] = yep_jb_hex[c >> 4];
            b->ptr[b->len + 5] = yep_jb_hex[c & 15];
            b->len += 6;
            break;
        }
        i++;
        start = i;
    }
    /* the last run, with room for the closing quote */
    if (!jb_reserve(b, (size_t)(n - start) + 1)) {
        RB_GC_GUARD(s);
        return;
    }
    JB_PUT(b, p + start, n - start);
    b->ptr[b->len++] = '"';
    RB_GC_GUARD(s);
}

/* The escape-free fast path (almost every string): one scan, then the
 * two quotes and the payload in ONE reserve. Anything with an escape or
 * another encoding goes to the exact walk above. */
static JR_INLINE void jb_string(jb* b, VALUE s) {
    int idx = RB_ENCODING_GET(s);
    if (JR_UNLIKELY(idx != yep_jb_enc_utf8 && idx != yep_jb_enc_usascii && idx != yep_jb_enc_binary)) {
        if (rb_enc_str_coderange(s) != ENC_CODERANGE_7BIT) {
            jb_string_slow(b, s);
            return;
        }
    }
    const char* p = RSTRING_PTR(s);
    long n = RSTRING_LEN(s);
    if (JR_LIKELY(jb_scan_clean(p, n))) {
        if (JR_UNLIKELY(!jb_reserve(b, (size_t)n + 2))) {
            RB_GC_GUARD(s);
            return;
        }
        char* d = b->ptr + b->len;
        d[0] = '"';
        jb_put_run(d + 1, p, n);
        d[n + 1] = '"';
        b->len += (size_t)n + 2;
        RB_GC_GUARD(s);
        return;
    }
    jb_string_slow(b, s);
}

static void jb_int(jb* b, VALUE v) {
    if (FIXNUM_P(v)) {
        long x = FIX2LONG(v);
        if (JR_LIKELY(x >= 0 && x < 100)) {
            /* the common small id/count: one or two digits, no loop */
            if (JR_UNLIKELY(!jb_reserve(b, 2))) {
                return;
            }
            if (x < 10) {
                b->ptr[b->len++] = (char)('0' + x);
                return;
            }
            b->ptr[b->len++] = (char)('0' + x / 10);
            b->ptr[b->len++] = (char)('0' + x % 10);
            return;
        }
        char tmp[24];
        int n = 0;
        /* negate in unsigned: LONG_MIN has no positive long */
        unsigned long u = x < 0 ? (0UL - (unsigned long)x) : (unsigned long)x;
        do {
            tmp[n++] = (char)('0' + (char)(u % 10));
            u /= 10;
        } while (u);
        if (!jb_reserve(b, (size_t)n + 1)) {
            return;
        }
        if (x < 0) {
            b->ptr[b->len++] = '-';
        }
        while (n) {
            b->ptr[b->len++] = tmp[--n];
        }
        return;
    }
    VALUE s = rb_obj_as_string(v); /* Bignum#to_s: base 10 */
    JB_PUT_CHECK(b, RSTRING_PTR(s), RSTRING_LEN(s));
}

/* The value dispatch: strings and integers — the scalars of a
 * record-shaped document — inline; containers and the rest go to the
 * out-of-line walker (jb_value_slow). */
static JR_INLINE void jb_value(jb* b, VALUE v) {
    if (b->err) {
        return;
    }
    if (RB_TYPE_P(v, T_STRING)) {
        jb_string(b, v);
        return;
    }
    if (RB_INTEGER_TYPE_P(v)) {
        jb_int(b, v);
        return;
    }
    jb_value_slow(b, v);
}

static void jb_float(jb* b, VALUE v) {
    double d = RFLOAT_VALUE(v);
    /* The writer's plain-scalar shape for the non-numbers: today's
     * JSON.dump answers "NaN" / "Infinity" / "-Infinity" (quoted — a
     * plain scalar that is not a JSON number is quoted on emission). */
    if (isnan(d)) {
        JB_PUT_CHECK(b, "\"NaN\"", 5);
        return;
    }
    if (isinf(d)) {
        if (d < 0) {
            JB_PUT_CHECK(b, "\"-Infinity\"", 11);
        } else {
            JB_PUT_CHECK(b, "\"Infinity\"", 10);
        }
        return;
    }
#ifdef YEP_NO_D2S_JSON
    /* no vendored printer: Ruby's Float#to_s shape (not byte-parity;
     * the build without emit/float/fpconv.c does not register the face) */
    VALUE s = rb_obj_as_string(v);
    JB_PUT_CHECK(b, RSTRING_PTR(s), RSTRING_LEN(s));
#else
    char tmp[32];
    int n = yep_d2s_json(d, tmp);
    JB_PUT_CHECK(b, tmp, n);
#endif
}

static VALUE yep_jb_date_class = Qnil;
static VALUE yep_jb_time_class = Qnil;
static ID yep_jb_iso8601;
static int yep_jb_globals_registered = 0;

/* Called from Init (main Ractor, before any dump or Ractor runs): the
 * cached Date/Time classes are reachable from constants, so a
 * compacting GC (GC.compact / GC.auto_compact) moves them and rewrites
 * the constants — an unregistered C copy would go stale and answer
 * with whatever object now occupies the old slot (yeptris-ruby#544: a
 * String reached TypedData_Make_Struct's klass argument after
 * GC.compact). Registering the addresses marks and pins the objects
 * (rb_gc_mark_maybe), keeping the copies valid. */
void yep_rb_init_dump(void) {
    if (!yep_jb_globals_registered) {
        rb_gc_register_address(&yep_jb_date_class);
        rb_gc_register_address(&yep_jb_time_class);
        yep_jb_globals_registered = 1;
    }
}

static void jb_key(jb* b, VALUE k) {
    if (RB_TYPE_P(k, T_STRING)) {
        jb_string(b, k);
    } else if (RB_SYMBOL_P(k)) {
        jb_string(b, rb_sym2str(k));
    } else {
        jb_string(b, rb_obj_as_string(k));
    }
}

static void jb_container_value(jb* b, VALUE v);

typedef struct {
    jb* b;
    int first;
} jb_hash_arg;

static int jb_hash_i(VALUE key, VALUE val, VALUE arg) {
    jb_hash_arg* a = (jb_hash_arg*)arg;
    jb* b = a->b;
    if (b->err) {
        return ST_STOP;
    }
    int first = a->first;
    a->first = 0;
    if (JR_LIKELY(RB_TYPE_P(key, T_STRING))) {
        /* the common string key: ["," ] "key" ":" in ONE reserve, the
         * escape-free scan inline (jb_string's fast path, plus the
         * separator and the colon folded in) */
        VALUE s = key;
        int idx = RB_ENCODING_GET(s);
        if (JR_LIKELY(idx == yep_jb_enc_utf8 || idx == yep_jb_enc_usascii || idx == yep_jb_enc_binary ||
                      rb_enc_str_coderange(s) == ENC_CODERANGE_7BIT)) {
            const char* p = RSTRING_PTR(s);
            long n = RSTRING_LEN(s);
            if (JR_LIKELY(jb_scan_clean(p, n))) {
                size_t need = (size_t)n + 3 + (first ? 0 : 1);
                if (JR_UNLIKELY(!jb_reserve(b, need))) {
                    RB_GC_GUARD(s);
                    return ST_STOP;
                }
                char* d = b->ptr + b->len;
                size_t o = 0;
                if (!first) {
                    d[o++] = ',';
                }
                d[o++] = '"';
                jb_put_run(d + o, p, n);
                o += (size_t)n;
                d[o++] = '"';
                d[o++] = ':';
                b->len += o;
                RB_GC_GUARD(s);
                jb_value(b, val);
                return b->err ? ST_STOP : ST_CONTINUE;
            }
        }
    }
    if (!jb_reserve(b, 1)) {
        return ST_STOP;
    }
    if (!first) {
        b->ptr[b->len++] = ',';
    }
    jb_key(b, key);
    if (b->err) {
        return ST_STOP;
    }
    if (!jb_reserve(b, 1)) {
        return ST_STOP;
    }
    b->ptr[b->len++] = ':';
    jb_value(b, val);
    return b->err ? ST_STOP : ST_CONTINUE;
}

/* Hash/Array bodies (depth already counted by the caller). */
static void jb_container_value(jb* b, VALUE v) {
    if (RB_TYPE_P(v, T_HASH)) {
        if (RHASH_SIZE(v) == 0) {
            JB_PUT_CHECK(b, "{}", 2);
            return;
        }
        JB_PUT_CHECK(b, "{", 1);
        jb_hash_arg arg;
        arg.b = b;
        arg.first = 1;
        rb_hash_foreach(v, jb_hash_i, (VALUE)&arg);
        if (b->err) {
            return;
        }
        JB_PUT_CHECK(b, "}", 1);
        return;
    }
    long n = RARRAY_LEN(v);
    if (n == 0) {
        JB_PUT_CHECK(b, "[]", 2);
        return;
    }
    JB_PUT_CHECK(b, "[", 1);
    for (long i = 0; i < n; i++) {
        if (i > 0) {
            JB_PUT_CHECK(b, ",", 1);
        }
        jb_value(b, RARRAY_AREF(v, i));
        if (b->err) {
            return;
        }
    }
    JB_PUT_CHECK(b, "]", 1);
}

static void jb_value_slow(jb* b, VALUE v) {
    if (b->err) {
        return;
    }
    /* strings and integers are handled inline by jb_value; the rest:
     * containers first, then the leaf kinds */
    if (RB_TYPE_P(v, T_HASH) || RB_TYPE_P(v, T_ARRAY)) {
        if (b->depth >= YEP_JB_MAX_DEPTH) {
            b->err = YEP_JB_TOO_DEEP;
            return;
        }
        b->depth++;
        jb_container_value(b, v);
        b->depth--;
        return;
    }
    if (v == Qnil) {
        JB_PUT_CHECK(b, "null", 4);
        return;
    }
    if (v == Qtrue) {
        JB_PUT_CHECK(b, "true", 4);
        return;
    }
    if (v == Qfalse) {
        JB_PUT_CHECK(b, "false", 5);
        return;
    }
    if (RB_FLOAT_TYPE_P(v)) {
        jb_float(b, v);
        return;
    }
    if (RB_SYMBOL_P(v)) {
        jb_string(b, rb_sym2str(v));
        return;
    }
    /* Date / Time: iso8601, double-quoted (the place_obj contract).
     * The classes resolve lazily — the face must not depend on
     * `date`/`time` being loaded before the first such value. The
     * pair publishes in a reader-safe order for parallel Ractors
     * (yeptris-ruby Ractor campaign): both classes resolve into
     * locals first; time_class is stored before date_class, whose
     * non-nil value is the "initialised" sentinel the condition
     * below tests — a reader never sees date_class set with
     * time_class still Qnil. */
    if (yep_jb_date_class == Qnil) {
        VALUE dc = rb_const_defined(rb_cObject, rb_intern("Date"))
                       ? rb_path2class("Date")
                       : Qfalse;
        VALUE tc = rb_const_defined(rb_cObject, rb_intern("Time"))
                       ? rb_path2class("Time")
                       : Qfalse;
        yep_jb_time_class = tc;
        yep_jb_date_class = dc;
    }
    if ((yep_jb_date_class != Qfalse && rb_obj_is_kind_of(v, yep_jb_date_class)) ||
        (yep_jb_time_class != Qfalse && rb_obj_is_kind_of(v, yep_jb_time_class))) {
        VALUE s = rb_funcall(v, yep_jb_iso8601, 0);
        StringValue(s);
        jb_string(b, s);
        return;
    }
    b->err = YEP_JB_UNSUPPORTED;
    b->err_cls = rb_obj_class(v);
}

static VALUE yep_jb_dump_body(VALUE arg) {
    jb* b = (jb*)arg;
    jb_value(b, b->root);
    return Qnil;
}

VALUE yep_rb_dump_json(VALUE obj) {
    jb b;
    b.out = Qnil;
    b.ptr = b.sbuf;
    b.len = 0;
    b.capa = sizeof(b.sbuf);
    b.root = obj;
    b.depth = 0;
    b.err = YEP_JB_OK;
    b.err_cls = Qnil;
    b.err_enc = Qnil;
    b.err_reason = Qnil;
    if (yep_jb_iso8601 == 0) {
        yep_jb_iso8601 = rb_intern("iso8601");
        yep_jb_message = rb_intern("message");
        yep_jb_init_encodings(); /* once per process: the per-string check is a bare compare */
    }
    /* no ensure: the only resource is the result String's own buffer,
     * which the collector reclaims if an exception unwinds the walk
     * (Date#iso8601 without `time` loaded, a key whose to_s raises) */
    yep_jb_dump_body((VALUE)&b);
    if (b.err == YEP_JB_NO_MEMORY) {
        rb_raise(rb_eNoMemError, "yeptris native json dump");
    }
    if (b.err == YEP_JB_TOO_DEEP) {
        rb_raise(rb_path2class("Yeptris::JSON::DumpError"),
                 "cannot dump a structure nested deeper than %d levels (circular reference?)",
                 YEP_JB_MAX_DEPTH);
    }
    if (b.err == YEP_JB_UNSUPPORTED) {
        rb_raise(rb_path2class("Yeptris::JSON::DumpError"),
                 "cannot dump %"PRIsVALUE": unsupported object "
                 "(JSON.generate calls to_json on custom types)",
                 rb_class_path(b.err_cls));
    }
    /* ASCII-only format: rb_raise's buffer starts binary, and a
     * non-ASCII literal here would meet the UTF-8 reason as a
     * CompatibilityError raised while raising */
    if (b.err == YEP_JB_BAD_ENCODING) {
        rb_raise(rb_path2class("Yeptris::JSON::DumpError"),
                 "cannot dump a String in %"PRIsVALUE": %"PRIsVALUE
                 " (JSON.dump writes UTF-8; encode the string to UTF-8 first)",
                 b.err_enc, b.err_reason);
    }
    if (b.out == Qnil) {
        /* the document fit the stack prologue: the result is its exact
         * copy (an embedded String for the small documents) */
        return rb_utf8_str_new(b.ptr, (long)b.len);
    }
    rb_str_set_len(b.out, (long)b.len);
    if (b.capa - b.len > 65536 && b.capa > b.len + b.len / 4) {
        /* the x4 growth overshot a large document: give the excess back
         * (an in-place shrink; never a copy of the document) */
        rb_str_resize(b.out, (long)b.len);
    }
    return b.out;
}
