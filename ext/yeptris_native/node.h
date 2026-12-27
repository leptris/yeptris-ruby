/* node.h — the direct-ABI traversal face (yeptris-ruby#522).
 *
 * Yeptris::NativeNode: a TypedData wrapper over the borrowed YeptrisNode
 * handle whose reads are direct yeptris_node_* calls — no FFI crossing
 * per node (the ~100-130 ns/call the FFI ladder pays). The class is a
 * SUBCLASS of the Ruby Yeptris::Node, so every Ruby-level behavior
 * (to_ruby, marshal_fast, the construction mutators) is inherited
 * verbatim and the two routes agree by construction.
 *
 * The class is defined by a RUBY call (Yeptris::Native.init_native_node
 * from node.rb), not by Init_native: the bundle loads before node.rb's
 * autoload, so Init cannot see the superclass. yep_rb_init_node only
 * registers that entry (and the NODE capability const, the #336 co-init
 * law's probe) — the Init function's one hook line. */
#ifndef YEP_RB_NODE_H
#define YEP_RB_NODE_H

#include <ruby.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Registers Yeptris::Native.init_native_node (+ the NODE capability
 * const) on Yeptris::Native. Idempotent: a second copy of this bundle
 * (the leptris bridge vendors it, yeptris-ruby#336) re-registers the
 * same method and skips the existing const. */
void yep_rb_init_node(VALUE m_native);

#ifdef __cplusplus
}
#endif

#endif /* YEP_RB_NODE_H */
