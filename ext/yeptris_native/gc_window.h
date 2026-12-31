/* gc_window.h — the native faces' shared GC-pause window and the GC
 * strategy knob (json_ruby.c, TODO.restructure/34; declared here so
 * every face that reads the caller's bytes across unbounded
 * allocations rides the SAME window — two faces pausing independently
 * lose updates on MRI's one process-wide flag). */
#ifndef YEP_NATIVE_GC_WINDOW_H
#define YEP_NATIVE_GC_WINDOW_H

/* The parse-window strategies, in the knob's spelling (:disable, :none,
 * :start, :adaptive — Yeptris::Native.gc_mode). */
enum { YEP_GC_DISABLE = 0, YEP_GC_NONE = 1, YEP_GC_START = 2, YEP_GC_ADAPTIVE = 3 };

/* The configured strategy (the setter validates its range). */
extern int yep_rb_gc_mode(void);

/* Is compaction armed? Only a compacting GC moves the caller's String
 * (when it is embedded or shared); a GC-live window reads its bytes
 * directly only while this answers 0. */
extern int yep_rb_gc_compacting(void);

/* Enter/leave the shared window. Returns 1 when this call opened the
 * window (paused the GC); every enter takes exactly one leave — on the
 * raise path too (rb_ensure). The state lock is never held across
 * rb_gc_disable() (which runs gc_rest(): dfrees, the VM lock and a
 * Ractor barrier). */
extern int yep_rb_gc_pause_enter(void);
extern void yep_rb_gc_pause_leave(void);

/* 1 once the window's opener has the GC disabled (every joiner rides
 * that state); 0 when no window is open or its opener is still inside
 * rb_gc_disable(). A joiner that sees 0 runs the GC-live lane. */
extern int yep_rb_gc_window_open(void);

#endif /* YEP_NATIVE_GC_WINDOW_H */
