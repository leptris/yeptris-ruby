# frozen_string_literal: true

module Yeptris
  # The gem's version lives in its own file (lib/yeptris/version.rb) —
  # the canonical home the org release workflow's bump job edits. It
  # loads lazily through the autoload entry (the internal-require law:
  # the parent namespace's file owns the autoload entries).
  autoload :VERSION, "yeptris/version"

  # Informational notices are OPT-IN (yeptris-ruby#217): consumers
  # embed yeptris inside CLIs that assert clean stderr, and a
  # successful fallback is not a warning. YEPTRIS_DEBUG=1 turns the
  # notices on. The memo is set on the main Ractor only: a non-main
  # Ractor may not write a module ivar (Ractor::IsolationError), so it
  # computes the (Ractor-safe) ENV read fresh.
  def self.debug?
    return @debug unless @debug.nil?
    v = ENV["YEPTRIS_DEBUG"]
    result = !v.nil? && !v.empty? && v != "0"
    @debug = result if main_ractor?
    result
  end
  # The error hierarchy lives in THIS file (the parent namespace's
  # own file): nested constants do not trigger a parent-constant
  # autoload, and the law forbids internal requires — defining the
  # hierarchy here makes it eager by construction.

  # The base error for everything this library raises deliberately.
  class Error < StandardError; end

  # The input is not valid YAML (or valid for the requested mode).
  # message carries the C parser's line/column detail.
  class ParseError < Error; end

  # A handle was used after its document was freed. Raised, never a
  # segfault: the Document is the sole C-memory owner and every Node
  # checks liveness through it.
  class FreedError < Error; end

  # Building a document from a Ruby object graph hit something the
  # builder refuses (cycles, unsupported objects).
  class DumpError < Error; end

  # The engine's builder keeps a UTF-8 gate at the system boundary
  # (yeptris#1886, engine 0.6.112): a scalar value, a mapping key or a
  # bulk-builder slice carrying ill-formed bytes — an overlong form, a
  # lone continuation byte, a truncated sequence, a surrogate, a code
  # point above U+10FFFF, a raw FE/FF — answers ERROR_ENCODING with the
  # document untouched. A DumpError subclass, so every `rescue
  # DumpError` around a dump keeps catching it (the raw status leaked
  # as one before). The name SHADOWS ::EncodingError inside this
  # namespace: write the core class qualified (lib/yeptris/json.rb's
  # dump_text rescues ::EncodingError for a transcode failure).
  class EncodingError < DumpError; end

  # The builder's refusal, messaged ONCE for every face that raises a
  # document from Ruby strings (the YAML bulk builder, the JSON dump
  # walk): the engine's reason carries a byte offset into the builder's
  # ENTRY BLOB — a coordinate no caller can map back to a value — so the
  # message carries the requirement and the fix, and the calling face's
  # own locator names the offending string when it found one.
  # @api private
  def self.builder_encoding_message(offender = nil)
    subject = ""
    if offender
      preview = offender.byteslice(0, 32).inspect
      preview = "#{preview}..." if offender.bytesize > 32
      subject = "#{preview} in #{offender.encoding.name}: "
    end
    "#{subject}#{FFI.last_error_message} (the builder requires valid UTF-8 in " \
    "every scalar value and key, yeptris#1886; encode the string to UTF-8 first)"
  end

  # Input coercion — the ONE place the input boundary is typed
  # (no respond_to? duck-probing): IO-like objects read, Strings
  # pass through, anything else must be stringable and is.
  def self.read_input(source)
    case source
    when String then source
    when IO, StringIO then source.read
    else source.to_s
    end
  end

  # The per-minor native materializer's feature name (the org
  # native-layer contract, leptris-ruby#671 clause 2): DOT-FREE
  # yeptris/yeptris_native_<major>_<minor> — gem-namespaced so the
  # init symbol is unique. MRI derives the init symbol from the
  # feature basename cut at the first dot (yeptris_native_3_4.so
  # resolves Init_yeptris_native_3_4; the old native_3_4.so resolved
  # Init_native_3_4 — the same symbol leptris's and teptris's bundles
  # export, and Ruby's RTLD_GLOBAL dlopen let the first-loaded gem's
  # init win on glibc: serialbench 2026-12-27). The naming SSOT is
  # NativeLayout (the packaging script and CI gates consume the same
  # mapping).
  def self.native_bundle_feature
    NativeLayout.bundle_feature
  end

  # Whether the caller runs on the main Ractor. The one predicate for
  # every Ractor-boundary policy (GC finalizers, the native fast
  # paths), so no face re-derives it.
  # @api private
  def self.main_ractor?
    !defined?(::Ractor) || ::Ractor.current.equal?(::Ractor.main)
  end

  # The GC-backstop finalizer registry (yeptris-ruby#460). MRI's
  # PROCESS-WIDE ObjectSpace finalizer table desynchronizes when
  # define_finalizer/undefine_finalizer run concurrently from
  # non-main Ractors: a later GC aborts with "FL_FINALIZE flag is
  # set, but finalizers are not found" (ruby 3.4.13 CI abort on the
  # #460 tape/build Ractor pins; reproduced by parallel Ractors
  # churning handle create/free). Every C handle below therefore
  # registers and retires its backstop ONLY on the main Ractor. A
  # handle created inside a Ractor is caller-owned: #free is required
  # (the class docs already say so); without it the C block leaks
  # instead of taking the VM down.
  # @api private
  def self.define_gc_finalizer(obj, finalizer)
    ObjectSpace.define_finalizer(obj, finalizer) if main_ractor?
  end

  # @api private
  def self.undefine_gc_finalizer(obj)
    ObjectSpace.undefine_finalizer(obj) if main_ractor?
  end

  autoload :Document, "yeptris/document"
  autoload :Node, "yeptris/node"
  autoload :YAML, "yeptris/yaml"
  autoload :JSON, "yeptris/json"
  autoload :Materializer, "yeptris/materializer"
  autoload :ValueML, "yeptris/valueml"
  autoload :Psych, "yeptris/psych"
  autoload :Schema, "yeptris/schema"
  autoload :Validation, "yeptris/validation"
  autoload :CBOR, "yeptris/cbor"
  autoload :TOML, "yeptris/toml"
  autoload :JMESPath, "yeptris/jmespath"
  autoload :Plan, "yeptris/plan"
  autoload :Events, "yeptris/events"
  autoload :Typed, "yeptris/typed"
  autoload :NativeLayout, "yeptris/native_layout"
  autoload :Supported, "yeptris/supported"
end

# NOTE (the #318 poisoned-process class): the Psych error-name aliases
# live BELOW the ffi require — reading Psych here would trigger the
# psych autoload BEFORE the native library resolves, and a mid-load
# ffi failure under a drop-in rebind left ::Psych rebound against a
# half-initialized FFI module (every to_yaml in the process died).
# With this order an ffi failure is a clean, loud require failure.

# Eager native-library resolution (leptris-ruby lesson): fail at
# require time, not at first parse. The ffi require MUST come after
# the autoload registrations — ffi.rb opens module Yeptris, and
# requiring it first would shadow the manifest (leptris-ruby#53).
begin
  require "yeptris/ffi"
rescue LoadError => e
  raise LoadError, <<~MSG
    Yeptris could not load the native libyeptris library.
    Set YEPTRIS_LIB_PATH to a libyeptris.{so,dylib,dll}, or use the
    platform gem that vendors it.
    (Underlying error: #{e.message})
  MSG
end


# The safe_load error names, aliased at the top level so consumers
# writing rescues need no nesting knowledge (issue #73's naming
# note): Yeptris::DisallowedClass is Yeptris::Psych::DisallowedClass.
# LAZY (const_missing): a standalone require "yeptris/psych" loads
# yeptris.rb MID-psych — an eager alias here would re-enter the
# half-loaded psych.rb through the autoload and NameError. At first
# touch psych is complete in every load order.
module Yeptris
  def self.const_missing(name)
    case name
    when :DisallowedClass, :AliasesError
      const_set(name, Psych.const_get(name))
    else
      super
    end
  end
end

# Optional C-API materializer (TODO.restructure/22): fused visit →
# Ruby objects via the Ruby C API. Feature-detected — LoadError leaves
# the FFI ladder (Marshal → columns → records) as the sole path.
#
# The org native-layer contract (leptris-ruby#671 clause 2): ONE
# compiled bundle per Ruby minor, DOT-FREE, flat at
# lib/yeptris/yeptris_native_<major>_<minor>.so (.bundle on darwin,
# one DLL per minor on windows — a PE DLL must bind its build Ruby's
# runtime, the #207/#227 lesson). MRI derives the init symbol from
# the feature basename cut at the first dot: yeptris_native_3_4.so
# resolves Init_yeptris_native_3_4. The gem-name prefix is
# load-bearing: the old native_3_4.so resolved Init_native_3_4, the
# same symbol leptris's and teptris's bundles export, and Ruby opens
# extensions RTLD_LAZY|RTLD_GLOBAL (dln.c), so on glibc the
# first-loaded gem's init ran for yeptris's require and
# Yeptris::Native stayed undefined (serialbench 2026-12-27; the old
# native-<minor>.so name also asked for the untypeable
# "Init_native-3" — #157).
#
# NO unversioned fallback, ever: a bundle built by any other minor is
# a wrong-ABI load (the compiled-in RString layout changed in 3.2 —
# the 3.1 segfault class; Ruby 3.0 ran a 3.3-built ext and the JSON
# parse failed). An absent variant raises, and this top-level require
# falls back to the FFI ladder with a warning (opt-in display per the
# #217 informational-notices law — consumers assert clean stderr).
begin
  require Yeptris.native_bundle_feature
rescue LoadError => e
  if Yeptris.debug? # the require chain is top-level (self = main)
    warn "yeptris: no precompiled native materializer for Ruby " \
         "#{RUBY_VERSION[/\A\d+\.\d+/]} on this platform " \
         "(#{e.message}); the FFI ladder carries the load"
  end
end
