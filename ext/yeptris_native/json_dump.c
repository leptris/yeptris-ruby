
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
 * the rest; 0x7F and non-ASCII pass through raw). The behavioral
 * contract is the per-node place_obj route's (lib/yeptris/json.rb):
 * Date/Time print iso8601, Symbols their name, non-String keys to_s,
 * NaN/Infinity as the quoted words the JSON writer gives a non-number
 * plain scalar, anything else is a DumpError naming the class. */
#include <ruby.h>
#include <ruby/version.h>
#include <ruby/encoding.h>
#include <ruby/intern.h>
#include <math.h>
#include <string.h>
#include <stdlib.h>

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

enum { YEP_JB_OK = 0, YEP_JB_UNSUPPORTED = 1, YEP_JB_TOO_DEEP = 2, YEP_JB_NO_MEMORY = 3 };

typedef struct {
    char* ptr;
    size_t len;
    size_t capa;
    VALUE root;
    long depth;
    int err;
    VALUE err_cls; /* classes are permanent objects: safe outside GC scope */
} jb;

static void jb_value(jb* b, VALUE v);

static int jb_reserve(jb* b, size_t extra) {
    size_t need = b->len + extra;
    if (need <= b->capa) {
        return 1;
    }
    size_t capa = b->capa ? b->capa : 256;
    while (capa < need) {
        capa *= 2;
    }
    char* p = realloc(b->ptr, capa);
    if (p == NULL) {
        b->err = YEP_JB_NO_MEMORY;
        return 0;
    }
    b->ptr = p;
    b->capa = capa;
    return 1;
}

/* Bytes known to fit the reserved capacity. */
#define JB_PUT(b, s, n)                                  \
    do {                                                 \
        memcpy((b)->ptr + (b)->len, (s), (size_t)(n));   \
        (b)->len += (size_t)(n);                         \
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

static void jb_string(jb* b, VALUE s) {
    const char* p = RSTRING_PTR(s);
    long n = RSTRING_LEN(s);
    /* n + 2 covers an escape-free string whole; an escape writes more
     * bytes than it consumes (\u00xx: six for one), so every write after
     * the first escape is checked — an unchecked run then overran the
     * buffer (leptris/yeptris#1844) */
    if (!jb_reserve(b, (size_t)n + 2)) {
        return;
    }
    b->ptr[b->len++] = '"';
    long i = 0, start = 0;
    while (i < n) {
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
            if (!jb_reserve(b, 6)) return;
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
    if (!jb_reserve(b, (size_t)(n - start) + 1)) return;
    JB_PUT(b, p + start, n - start);
    b->ptr[b->len++] = '"';
}

static void jb_int(jb* b, VALUE v) {
    if (FIXNUM_P(v)) {
        long x = FIX2LONG(v);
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
    if (!jb_reserve(b, 1)) {
        return ST_STOP;
    }
    if (!a->first) {
        b->ptr[b->len++] = ',';
    }
    a->first = 0;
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

static void jb_value(jb* b, VALUE v) {
    if (b->err) {
        return;
    }
    if (RB_TYPE_P(v, T_STRING)) {
        jb_string(b, v);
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
    if (RB_INTEGER_TYPE_P(v)) {
        jb_int(b, v);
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
    /* Date / Time: iso8601, double-quoted (the place_obj contract).
     * The classes resolve lazily — the face must not depend on
     * `date`/`time` being loaded before the first such value. */
    if (yep_jb_date_class == Qnil) {
        yep_jb_date_class = rb_const_defined(rb_cObject, rb_intern("Date"))
                                ? rb_path2class("Date") : Qfalse;
        yep_jb_time_class = rb_const_defined(rb_cObject, rb_intern("Time")) ? rb_path2class("Time") : Qfalse;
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

static VALUE yep_jb_dump_ensure(VALUE arg) {
    jb* b = (jb*)arg;
    if (b->err || b->ptr == NULL) {
        free(b->ptr);
        b->ptr = NULL;
    }
    return Qnil;
}

VALUE yep_rb_dump_json(VALUE obj) {
    jb b;
    memset(&b, 0, sizeof(b));
    b.root = obj;
    if (yep_jb_iso8601 == 0) {
        yep_jb_iso8601 = rb_intern("iso8601");
    }
    /* rb_ensure: an exception inside the walk (Date#iso8601 without
     * `time` loaded, a key whose to_s raises) must not leak the buffer */
    rb_ensure(yep_jb_dump_body, (VALUE)&b, yep_jb_dump_ensure, (VALUE)&b);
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
    VALUE s = rb_utf8_str_new(b.ptr == NULL ? "" : b.ptr, b.ptr == NULL ? 0 : (long)b.len);
    free(b.ptr);
    return s;
}
