
/* json_ruby.c — fused RFC 8259 → Ruby VALUE (TODO.restructure/22). */
#include <ruby.h>
/* rb_hash_new_capa is Ruby 3.2+; older Rubies grow dynamically (the
 * FFI fallback stays correct on every minor either way).
 * <ruby/version.h> is REQUIRED (yeptris-ruby#445): <ruby.h> alone does
 * not define RUBY_API_VERSION_MAJOR (verified with cc -E on 3.4 and
 * 4.0 — the compiler said so at every build: "'RUBY_API_VERSION_MAJOR'
 * is not defined, evaluates to 0"), so the branch always took
 * rb_hash_new() and the exact-capacity allocation never ran. */
#include <ruby/version.h>
#if RUBY_API_VERSION_MAJOR > 3 || (RUBY_API_VERSION_MAJOR == 3 && RUBY_API_VERSION_MINOR >= 2)
#define HASH_NEW_CAPA(n) rb_hash_new_capa(n)
#else
#define HASH_NEW_CAPA(n) rb_hash_new()
#endif

#include <ruby/encoding.h>
#include <ruby/intern.h>
#include <stdlib.h>
#include <string.h>
#include "parse/scalars.h"
#include <yeptris/visit.h>
#include <yeptris/tape.h> /* the columnar face's bulk reads (#445) */
#include "scan/json.h"

#define YEP_JR_MAX 1000
#define YEP_KC 1024

typedef struct {
    uint64_t h;
    uint32_t len;
    VALUE v;
} kcent;

typedef struct {
    const char* p;
    size_t len;
    size_t i;
    char* scratch;
    size_t scratch_cap;
    int depth;
    int err;
    rb_encoding* enc;
    int strict_dup; /* json gem >= 3: duplicate keys raise (issue #37) */
    VALUE dup_key;
    kcent kc[YEP_KC];
} jr;

static VALUE jr_value(jr* j);
static VALUE jr_object_body(jr* j, VALUE h_pre);
static int jr_dup_after_bulk(jr* j, VALUE h, size_t landed, size_t pn, const VALUE* pv);
static VALUE jr_find_dup(size_t pn, const VALUE* pv);

static void jr_ws(jr* j) {
    while (j->i < j->len) {
        unsigned char c = (unsigned char)j->p[j->i];
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r') j->i++;
        else break;
    }
}

/* Token-cache knob (TODO.restructure/37): off = fresh strings
 * everywhere (JSON.parse's shape: every key pays its own aset
 * hashing); on = interned keys/tokens (shared frozen VALUEs
 * memoize their hash). The CI referee A/Bs the net sign per arch. */
enum { YEP_CACHE_ON = 0, YEP_CACHE_OFF = 1 };
static int yep_cache_mode = YEP_CACHE_ON;

/* Allocation-shape knob (TODO.restructure/39): pre = capa(8) up
 * front (forces heap buffers even for tiny arrays); natural =
 * rb_ary_new() so 3-element arrays stay EMBEDDED in the RVALUE, and
 * bulk-path hashes get exact capacity from the counted pairs. */
enum { YEP_SHAPE_PRE = 0, YEP_SHAPE_NATURAL = 1 };
/* Default per arch (the #310 arm64 referee matrix, 24 cells over the
 * json-users-shaped corpus): NATURAL — rb_ary_new() keeps 3-element
 * arrays embedded in the RVALUE instead of forcing heap buffers, and
 * it won EVERY cell (1.00-1.04x vs pre's 1.10-1.22x vs JSON.parse).
 * x86 keeps PRE until its referee says otherwise (the GATE judges the
 * per-arch default on CI). */
#if defined(__aarch64__) || defined(__arm__) || defined(__ARMEL__) || defined(_M_ARM64)
#define YEP_SHAPE_DEFAULT YEP_SHAPE_NATURAL
#else
#define YEP_SHAPE_DEFAULT YEP_SHAPE_PRE
#endif
static int yep_shape_mode = YEP_SHAPE_DEFAULT;

static uint64_t jr_hash(const char* sp, long sl) {
    /* 8-byte-prefix key (the leptris nametab trick): one safe load
     * of min(8, len) bytes + a multiply mix. Replaced byte-wise FNV
     * (~15-20ns per token on the cached path, ~15k tokens per
     * reference-corpus parse - the x86 materialization cost the
     * decomposition isolated, TODO.restructure/37/38). */
    uint64_t k = 0;
    uint64_t take = (uint64_t)sl < 8 ? (uint64_t)sl : 8;
    memcpy(&k, sp, (size_t)take);
    k ^= (uint64_t)sl * 0x9E3779B97F4A7C15ull;
    k *= 0xC2B2AE3D27D4EB4Full;
    k ^= k >> 29;
    return k;
}

static VALUE jr_cached(jr* j, const char* sp, long sl) {
    uint64_t h = jr_hash(sp, sl);
    uint32_t slot = (uint32_t)(h & (YEP_KC - 1));
    kcent* e = &j->kc[slot];
    if (e->v != 0 && e->h == h && e->len == (uint32_t)sl &&
        (long)RSTRING_LEN(e->v) == sl &&
        memcmp(RSTRING_PTR(e->v), sp, (size_t)sl) == 0) {
        return e->v;
    }
    VALUE s = rb_enc_str_new(sp, sl, j->enc);
    rb_str_freeze(s);
    e->h = h;
    e->len = (uint32_t)sl;
    e->v = s;
    return s;
}

static VALUE jr_str(jr* j, int as_key) {
    size_t start = j->i, close = 0;
    int has_esc = 0;
    if (!yep_json_string(j->p, j->len, &j->i, &close, &has_esc)) { j->err = -2; return Qnil; }
    const char* sp; long sl;
    if (has_esc) {
        uint32_t span = (uint32_t)(close - start - 1);
        if (span + 1 > j->scratch_cap) {
            size_t cap = j->scratch_cap ? j->scratch_cap : 64;
            while (cap < span + 1) cap *= 2;
            char* ns = realloc(j->scratch, cap);
            if (!ns) { j->err = -1; return Qnil; }
            j->scratch = ns; j->scratch_cap = cap;
        }
        sl = (long)yep_finish_double_into(j->p, (uint32_t)(start + 1), (uint32_t)close, j->scratch, span);
        sp = j->scratch;
    } else {
        sp = j->p + start + 1;
        sl = (long)(close - start - 1);
    }
    if (yep_cache_mode == YEP_CACHE_ON && (as_key || sl <= 24)) return jr_cached(j, sp, sl);
    return rb_enc_str_new(sp, sl, j->enc);
}

static VALUE jr_num(jr* j) {
    size_t start = j->i;
    int shape = 0;
    int64_t iv = 0;
    double dv = 0.0;
    /* the fused kernel (scan/json.h): ONE grammar walk, values out */
    if (!yep_json_number_scan(j->p, j->len, &j->i, &shape, &iv, &dv)) {
        j->err = -2;
        return Qnil;
    }
    if (shape == 0) {
        return LL2NUM(iv);
    }
    if (shape == 1) {
        return DBL2NUM(dv);
    }
    /* integer text beyond int64: exact Bignum from the validated
     * span (JSON.parse's behavior). Absurd lengths degrade to the
     * approximate double. */
    size_t n = j->i - start;
    if (n < 512) {
        char buf[512];
        memcpy(buf, j->p + start, n);
        buf[n] = '\0';
        return rb_cstr_to_inum(buf, 10, TRUE);
    }
    return DBL2NUM(dv);
}

/* Insert strategy (TODO.restructure/34): bulk lands all pairs in one
 * rb_hash_bulk_insert (skips per-pair dispatch) but costs +1.4k
 * intermediate allocations on the reference corpus — the CI referee
 * rules per platform. aset = the per-pair rb_hash_aset loop. */
enum { YEP_INS_BULK = 0, YEP_INS_ASET = 1 };
static int yep_ins_mode = YEP_INS_BULK;

static VALUE jr_object(jr* j) {
    j->i++; j->depth++;
    if (yep_shape_mode == YEP_SHAPE_PRE) {
        VALUE h = HASH_NEW_CAPA(8);
        jr_ws(j);
        if (j->i < j->len && j->p[j->i] == '}') { j->i++; j->depth--; return h; }
        return jr_object_body(j, h);
    }
    jr_ws(j);
    if (j->i < j->len && j->p[j->i] == '}') { j->i++; j->depth--; return rb_hash_new(); }
    return jr_object_body(j, Qundef); /* created post-loop with exact capa */

    /* NOTREACHED */
}

static VALUE jr_object_body(jr* j, VALUE h_pre) {
    /* The pairs staging buffer MUST live in GC-scanned memory: pairs
     * beyond the current one exist only there once the key/val locals
     * are reused, so a malloc'd buffer makes them invisible to the
     * collector — it can free them mid-parse and recycle their slots,
     * and rb_hash_bulk_insert then inserts garbage (yeptris-ruby#279:
     * the arm64-darwin SIGSEGV whose fault address was document text).
     * The stack array IS scanned, so the bulk fast path is bounded at
     * 31 pairs; beyond that the buffered pairs flush with one
     * bulk_insert and the rest of the object rides rb_hash_aset. */
    VALUE pairs[64];
    VALUE* pv = pairs;
    size_t pcap = 64, pn = 0, heap_cap = 0;
    size_t landed = 0; /* pairs already placed in h_pre (flushes, aset) */
    int aset_rest = 0;
    for (;;) {
        jr_ws(j);
        if (j->i >= j->len || j->p[j->i] != '"') { j->err = -2; goto out; }
        VALUE key = jr_str(j, 1);
        if (j->err) goto out;
        jr_ws(j);
        if (j->i >= j->len || j->p[j->i] != ':') { j->err = -2; goto out; }
        j->i++;
        VALUE val = jr_value(j);
        if (j->err) goto out;
        if (yep_ins_mode != YEP_INS_ASET && !aset_rest && pn + 2 <= pcap) {
            pv[pn++] = key;
            pv[pn++] = val;
        } else {
            if (!aset_rest && yep_ins_mode != YEP_INS_ASET) {
                /* buffer full: flush what is staged (no heap staging —
                 * see the #279 note above); THIS pair and the rest of
                 * the object ride aset — no continue here, the
                 * delimiter scan below must still run */
                VALUE h = (h_pre == Qundef) ? (h_pre = HASH_NEW_CAPA((long)(pn / 2) + 8)) : h_pre;
                rb_hash_bulk_insert((long)pn, (const VALUE*)pv, h);
                if (jr_dup_after_bulk(j, h, landed, pn, pv)) goto out;
                landed += pn / 2;
                pn = 0;
                aset_rest = 1;
            }
            VALUE h = h_pre == Qundef ? (h_pre = HASH_NEW_CAPA(8)) : h_pre;
            if (j->strict_dup && !NIL_P(rb_hash_aref(h, key))) {
                j->err = -3;
                j->dup_key = key;
                goto out;
            }
            rb_hash_aset(h, key, val);
            landed++;
        }
        jr_ws(j);
        if (j->i >= j->len) { j->err = -2; goto out; }
        if (j->p[j->i] == ',') { j->i++; continue; }
        if (j->p[j->i] == '}') { j->i++; break; }
        j->err = -2; goto out;
    }
    if (pn > 0) {
        VALUE h = (h_pre == Qundef) ? (h_pre = HASH_NEW_CAPA((long)(pn / 2))) : h_pre;
        rb_hash_bulk_insert((long)pn, (const VALUE*)pv, h);
        if (jr_dup_after_bulk(j, h, landed, pn, pv)) goto out;
    }
    if (pv != pairs) { free(pv); }
    j->depth--;
    return h_pre;
out:
    if (pv != pairs) { free(pv); (void)heap_cap; }
    if (j->err) return Qnil;
    j->depth--;
    return h_pre;
}

/* The strict-dup verdict on a bulk-inserted batch (yeptris-ruby#445):
 * rb_hash_bulk_insert is last-wins, so a duplicate key collapses
 * entries — one rb_hash_num_entries compare against the pairs that
 * landed settles it in O(1), the shape of json 3.1.0's own parser
 * (json_decode_object). This replaces the per-pair rb_hash_aref the
 * strict route paid on EVERY pair: 0.19 ms of the 0.80 ms users-doc
 * parse (json >= 3 resolves strict by default). The offending key is
 * located only on the error path. Returns nonzero when j->err is set. */
static int jr_dup_after_bulk(jr* j, VALUE h, size_t landed, size_t pn, const VALUE* pv) {
    if (!j->strict_dup || (size_t)RHASH_SIZE(h) == landed + pn / 2) {
        return 0;
    }
    j->err = -3;
    j->dup_key = jr_find_dup(pn, pv);
    return 1;
}

/* The first key that repeats in a bulk batch (error path only). */
static VALUE jr_find_dup(size_t pn, const VALUE* pv) {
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

static VALUE jr_array(jr* j) {
    j->i++; j->depth++;
    VALUE a = (yep_shape_mode == YEP_SHAPE_NATURAL) ? rb_ary_new() : rb_ary_new_capa(8);
    jr_ws(j);
    if (j->i < j->len && j->p[j->i] == ']') { j->i++; j->depth--; return a; }
    for (;;) {
        VALUE v = jr_value(j);
        if (j->err) return Qnil;
        rb_ary_push(a, v);
        jr_ws(j);
        if (j->i >= j->len) { j->err = -2; return Qnil; }
        if (j->p[j->i] == ',') { j->i++; continue; }
        if (j->p[j->i] == ']') { j->i++; j->depth--; return a; }
        j->err = -2; return Qnil;
    }
}

static VALUE jr_value(jr* j) {
    if (j->depth >= YEP_JR_MAX) { j->err = -2; return Qnil; }
    jr_ws(j);
    if (j->i >= j->len) { j->err = -2; return Qnil; }
    char c = j->p[j->i];
    if (c == '{') return jr_object(j);
    if (c == '[') return jr_array(j);
    if (c == '"') return jr_str(j, 0);
    if (c == 't') {
        if (!yep_json_literal(j->p, j->len, &j->i, "true")) { j->err = -2; return Qnil; }
        return Qtrue;
    }
    if (c == 'f') {
        if (!yep_json_literal(j->p, j->len, &j->i, "false")) { j->err = -2; return Qnil; }
        return Qfalse;
    }
    if (c == 'n') {
        if (!yep_json_literal(j->p, j->len, &j->i, "null")) { j->err = -2; return Qnil; }
        return Qnil;
    }
    if (c == '-' || (c >= '0' && c <= '9')) return jr_num(j);
    j->err = -2; return Qnil;
}

/* GC strategy for the parse window (TODO.restructure/34): JSON.parse
 * pays minor GCs mid-parse and recycles slots continuously; a blanket
 * disable defers every collection — fresh pages each iteration, which
 * is cheap idle and expensive exactly under memory contention (the
 * loaded-box regression). The strategy is a runtime choice so the CI
 * referee can A/B without rebuilds:
 *   disable (default) — pause GC for the window
 *   none               — never pause
 *   start              — pause, then one gc_start before returning
 *                        (pay the minor GC in-window, like JSON.parse)
 */
enum { YEP_GC_DISABLE = 0, YEP_GC_NONE = 1, YEP_GC_START = 2 };
/* Default per arch (TODO.restructure/35, two CI rounds of evidence):
 * - aarch64/darwin: NONE — +0 heap pages, the stdlib's own GC cadence
 *   (0.745x mean, h2h 91% on mac runners; disable was 0.899x/48%).
 * - x86_64: DISABLE — fresh CI VMs have free pages and cheaper
 *   page faults than minor GCs (0.911-0.922x vs none's 1.06-1.20x).
 * The mechanism cuts both ways under load: disable's +478 pages/50
 * iters is exactly what a LOADED x86 box punishes — set
 * YEPTRIS_NATIVE_GC=none there (documented in README). */
#if defined(__aarch64__) || defined(__arm__) || defined(__ARMEL__) || defined(_M_ARM64)
#define YEP_GC_DEFAULT YEP_GC_NONE
#else
#define YEP_GC_DEFAULT YEP_GC_DISABLE
#endif
static int yep_gc_mode = YEP_GC_DEFAULT;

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
    if (mode >= YEP_GC_DISABLE && mode <= YEP_GC_START) {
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

VALUE yep_rb_parse_json(const char* p, size_t len, int strict_dup) {
    jr j;
    memset(&j, 0, sizeof(j));
    /* The parse holds j.p across unbounded allocations, and the GC
     * strategy knobs leave collection ENABLED during the window
     * (arm64's default is none). A compaction moving the source
     * string would dangle every j->p read after the move
     * (yeptris-ruby#279's heap-layout-dependent SIGSEGV class), so
     * the parse runs on a private copy: one memcpy of the input,
     * then no Ruby object backs the cursor. */
    char* own = malloc(len ? len : 1);
    if (own == NULL) rb_raise(rb_eNoMemError, "yeptris native json");
    memcpy(own, p, len);
    j.p = own; j.len = len; j.enc = rb_utf8_encoding();
    j.strict_dup = strict_dup;
    VALUE already = Qtrue;
    if (yep_gc_mode != YEP_GC_NONE) already = rb_gc_disable();
    VALUE v = jr_value(&j);
    jr_ws(&j);
    if (j.i != len && j.err == 0) j.err = -2;
    free(j.scratch);
    free(own);
    if (already == Qfalse) rb_gc_enable();
    if (yep_gc_mode == YEP_GC_START && j.err == 0) rb_gc_start();
    if (j.err == -1) rb_raise(rb_eNoMemError, "yeptris native json");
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
    return v;
}

/* ---- the columnar face's bulk reads (yeptris-ruby#445) ---------------
 * ONE call per typed column: the C side walks the kinds column and
 * materializes only the records of that kind, so a column read costs
 * the materialization of its own values — the Ruby-side walk paid a
 * per-record decode_span (9 ms on the users document for 15k strings;
 * these land the same strings in ~0.3 ms). Spans borrow the source
 * (the tape's own contract): the tape and its source must be alive,
 * which Tape#columns guarantees from the Ruby side. The string shapes
 * are json_ruby.c's: the token cache for short strings, UTF-8, escapes
 * through yep_finish_double_into. */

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
        free(iv);
        free(dv);
        rb_raise(rb_path2class("Yeptris::JSON::Tape::Error"), "yeptris: tape convert failed");
    }
}

VALUE yep_rb_tape_ints(yeptris_json_tape* t, const char* p) {
    size_t n = t->count;
    VALUE ary = rb_ary_new_capa((long)jr_tape_count_kind(t, YEP_T_INT));
    if (n == 0) {
        return ary;
    }
    int64_t* iv = (int64_t*)jr_tape_scratch(n);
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
            rb_ary_push(ary, LL2NUM(iv[i]));
            continue;
        }
        size_t len = t->lens[i];
        if (len < sizeof(buf)) {
            memcpy(buf, p + t->offs[i], len);
            buf[len] = '\0';
            rb_ary_push(ary, rb_cstr_to_inum(buf, 10, TRUE));
        } else {
            /* absurd lengths degrade to the approximate double */
            rb_ary_push(ary, DBL2NUM((double)iv[i]));
        }
    }
    free(iv);
    return ary;
}

VALUE yep_rb_tape_floats(yeptris_json_tape* t) {
    size_t n = t->count;
    VALUE ary = rb_ary_new_capa((long)jr_tape_count_kind(t, YEP_T_FLOAT));
    if (n == 0) {
        return ary;
    }
    double* dv = (double*)jr_tape_scratch(n);
    jr_tape_convert(t, NULL, dv);
    for (size_t i = 0; i < n; i++) {
        if (t->kinds[i] == YEP_T_FLOAT) {
            rb_ary_push(ary, DBL2NUM(dv[i]));
        }
    }
    free(dv);
    return ary;
}

VALUE yep_rb_tape_strings(yeptris_json_tape* t, const char* p) {
    size_t cnt = jr_tape_count_kind(t, YEP_T_STR);
    VALUE ary = rb_ary_new_capa((long)cnt);
    if (cnt == 0) {
        return ary;
    }
    jr j;
    memset(&j, 0, sizeof(j));
    j.enc = rb_utf8_encoding();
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
            if ((size_t)len + 1 > j.scratch_cap) {
                size_t cap = j.scratch_cap ? j.scratch_cap : 64;
                while (cap < (size_t)len + 1) cap *= 2;
                char* ns = realloc(j.scratch, cap);
                if (ns == NULL) {
                    free(j.scratch);
                    rb_raise(rb_eNoMemError, "yeptris native tape column");
                }
                j.scratch = ns;
                j.scratch_cap = cap;
            }
            sl = (long)yep_finish_double_into(p, off, off + len, j.scratch, len);
            sp = j.scratch;
        } else {
            sp = p + off;
            sl = (long)len;
        }
        if (yep_cache_mode == YEP_CACHE_ON && sl <= 24) {
            rb_ary_push(ary, jr_cached(&j, sp, sl));
        } else {
            rb_ary_push(ary, rb_enc_str_new(sp, sl, j.enc));
        }
    }
    free(j.scratch);
    return ary;
}
