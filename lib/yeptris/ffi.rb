# frozen_string_literal: true

require "ffi"

module Yeptris
  # Every public C declaration, attached exactly once (the leptris-ruby
  # seam discipline: status checking and owned-pointer reading live in
  # check_status / read_owned_string, never hand-rolled at call sites).
  module FFI
    extend ::FFI::Library

    # ---- native-memory read formats (the host-endianness boundary) ----
    #
    # C arrays and structs read straight out of an FFI pointer are in
    # the HOST's byte order. The little-endian directives (V = uint32
    # LE, q< = int64 LE, E = double LE) misread every field on a
    # big-endian host (s390x): the YAML value columns read as empty
    # spans and JSON tape/plan columns as garbage. The NATIVE
    # directives follow the host's byte order and keep fixed widths on
    # every platform (unlike l/L, whose width follows the C long):
    # I = 32-bit unsigned, q = 64-bit signed, d = IEEE-754 double.
    NATIVE_U32 = "I"
    NATIVE_I64 = "q"
    NATIVE_F64 = "d"
    # events.h YeptrisEventRecord: 4 flag bytes + 10 uint32 fields (44 B)
    EVENT_RECORD_UNPACK = "C4I10"
    # emit.h YeptrisBuildEntry: op, style, reserved(uint16), off, len
    BUILD_ENTRY_UNPACK = "CCx2II"
    # values.h YeptrisValue (LP64): 4 kind bytes, off/len (uint32),
    # 4 pad bytes, payload (int64 / double bits)
    VALUE_UNPACK = "C4I2x4q"

    # The per-OS vendor directory of the platform gem (the org
    # native-layer contract, leptris-ruby#671 clause 1.2): engine
    # binaries under lib/yeptris/vendor/<platform>/. Returns [] on
    # gems without the vendor tree (the source gem) and on windows
    # (the DLL is gem-local flat, candidate clause 1.3). The mapping
    # itself lives in NativeLayout — the SSOT the packaging script and
    # the CI gates consume too.
    def self.vendor_platforms_for(ruby_platform)
      NativeLayout.vendor_platforms_for(ruby_platform)
    end

    def self.vendor_dirs
      NativeLayout.vendor_platforms_for(RUBY_PLATFORM)
        .map { |d| File.expand_path("../yeptris/vendor/#{d}", __dir__) }
        .select { |dir| File.directory?(dir) }
    end

    # THE libyeptris candidate list, in order — the org native-layer
    # contract clause 1. Single source of truth: every face that
    # loads the library resolves through this list, and the native
    # materializer bundle rides the image it picked. Two
    # differently-pathed copies load as two images with split
    # per-document state — never resolve through a second list.
    def self.lib_candidates
      [
        ENV["YEPTRIS_LIB_PATH"],
        *vendor_dirs.flat_map { |d|
          %w[libyeptris.dylib libyeptris.so libyeptris.dll]
            .map { |n| File.join(d, n) }
        },
        # the flat lib/ layout (contract clause 1.3). The Windows
        # spellings are BOTH here because the shipped name is per leg
        # (yeptris-ruby#528): the engine must ship under its IMPORT
        # name — mingw ld records the DLL's internal export name in
        # the bundle's import table, and the loader resolves an import
        # by LOADED-MODULE BASE NAME first (then the search path: the
        # ruby.exe dir, system dirs, cwd, PATH — never the gem's lib/).
        # The mingw32 leg (Ruby <= 3.0, x64-mingw32) links
        # libyeptris.dll (gcc keeps the lib prefix, the extconf links
        # the DLL directly); the ucrt/MSVC legs record yeptris.dll.
        # Only one of the two ever ships in a gem; the extra candidate
        # is a no-op existence probe.
        File.expand_path("../libyeptris.dylib", __dir__),
        File.expand_path("../libyeptris.so", __dir__),
        File.expand_path("../libyeptris.dll", __dir__),
        File.expand_path("../yeptris.dll", __dir__),
        "/usr/local/lib/libyeptris.dylib",
        "/usr/local/lib/libyeptris.so",
        "yeptris",
      ].compact
    end

    begin
      ffi_lib lib_candidates
    rescue LoadError => e
      # the named-remedy law (contract clause 1): never a bare
      # LoadError — name the installed variant and the command that
      # fixes it
      raise LoadError, <<~MSG
        yeptris: cannot load the libyeptris library.

        You may have installed the ruby-platform variant of this gem
        (#{begin
          Gem.loaded_specs["yeptris"]&.full_name
        rescue StandardError
          "unknown"
        end}), which does not vendor the native library. Fix one of:

          gem install yeptris --platform <your platform>  # the vendored variant
          bundle update yeptris                           # force platform gems
          YEPTRIS_LIB_PATH=/path/to/libyeptris.so         # an explicit library

        Original error: #{e.message}
      MSG
    end

    class << self
      # #138's class, hit again by the oiml-cs report: a stale
      # libyeptris on the machine (the Windows base-name dedupe makes
      # a system copy win) lacks newer symbols, and a raising attach
      # aborts this file mid-evaluation — every constant after it
      # never defines, so the next autoload dies with
      # 'uninitialized constant Yeptris::FFI::NODE_SCALAR'. Attaches
      # now record the miss and define a raising stub of the same
      # name: the load completes, optional surfaces fail with a clear
      # message at USE, and the ESSENTIAL self-check at the bottom of
      # this file raises the friendly load error for truly old
      # engines.
      def attach_function(name, args, ret, opts = {})
        super
      rescue ::FFI::NotFoundError, ::FFI::TypeError
        define_singleton_method(name) do |*_a, **_kw|
          raise ::FFI::NotFoundError,
                "yeptris: #{name} is unavailable — the loaded " \
                "libyeptris is older than this gem. Update the engine " \
                "library (or clear the stale copy shadowing it)."
        end
        (@missing ||= []) << name
        nil
      end
    end


    typedef :pointer, :yeptris_document
    typedef :pointer, :yeptris_stream_iter
    typedef :pointer, :yeptris_node
    typedef :pointer, :yeptris_status_out
    typedef :int, :yeptris_status

    # YeptrisParseOptions (parse.h): schema, max_depth, strict,
    # tab_policy, recover. ABI-frozen field order.
    class ParseOptions < ::FFI::Struct
      layout :schema, :int,
             :max_depth, :int,
             :strict, :int,
             :tab_policy, :int,
             :recover, :int
    end

    # yeptris_emit_options (emit.h): versioned by size.
    class EmitOptions < ::FFI::Struct
      layout :size, :uint32,
             :canonical, :int,
             :best_width, :int,
             :explicit_doc_start, :int
    end

    # Option structs, Ractor boundary (yeptris-ruby#460, the #456 law):
    # ffi's Struct#[]/#[]= ride a per-layout field cache written
    # UNSYNCHRONIZED (ext/ffi_c/Struct.c struct_field: fieldName store,
    # then field store; slots (symbol bits >> 8) & 0xff). Parallel
    # Ractors that build ParseOptions/EmitOptions share the class-level
    # layouts, so every field access here is a cache write. These
    # offsets freeze once at require (main Ractor; StructLayout#[]
    # is a plain hash lookup and never writes the cache) and the
    # builders write through them with put_int32/put_uint32 — the
    # load/serialize lanes never touch the cache.
    PARSE_OPTIONS_OFFSET = ParseOptions.members.to_h do |member|
      [member, ParseOptions.offset_of(member)]
    end.freeze
    EMIT_OPTIONS_OFFSET = EmitOptions.members.to_h do |member|
      [member, EmitOptions.offset_of(member)]
    end.freeze

    attach_function :yeptris_version, [], :string

    attach_function :yeptris_last_error, [:pointer, :pointer], :string

    attach_function :yeptris_parse, %i[pointer size_t yeptris_status_out], :yeptris_document
    attach_function :yeptris_parse_ex,
                    %i[pointer size_t pointer yeptris_status_out], :yeptris_document
    attach_function :yeptris_parse_json, %i[pointer size_t yeptris_status_out], :yeptris_document

    # The tolerant per-document stream iterator (engine #921): frames
    # documents scanner-accurately, reports failures per document (the
    # failed run's line/col ARE that document's own), resyncs to the
    # next line-start marker. On an engine older than the iterator the
    # attach stubs above raise the stale-engine message at USE
    # (each_document's caller sees it directly — no separate gate
    # constant, the @missing law covers it).
    attach_function :yeptris_stream_iter_new, %i[pointer size_t pointer], :yeptris_stream_iter
    attach_function :yeptris_stream_iter_next,
                    %i[yeptris_stream_iter pointer pointer], :yeptris_status
    attach_function :yeptris_stream_iter_status,
                    %i[yeptris_stream_iter pointer pointer], :yeptris_status
    attach_function :yeptris_stream_iter_free, [:yeptris_stream_iter], :void
    # the capability probe (evaluated AFTER the attaches above — the
    # CBOR.available? pattern): specs and hosts gate on it; at USE a
    # stale engine still raises the stub's message
    STREAM_ITER = !(@missing ||= []).include?(:yeptris_stream_iter_new)

    # The JSON tape (TODO.restructure/85; the JSON surface's load
    # engine — issue #81): ONE call, three bulk columns, spans borrow
    # the caller's string (no arena copy, no second validating parse).
    # v2 records: numbers are spans at parse; yeptris_tape_convert
    # materializes them in one bulk call.
    # v3 (libyeptris 0.6.9): the interleaved records (recs) are the
    # primary storage on the lenient route; the strict route keeps the
    # columns eager. The layout MUST mirror yeptris_json_tape — a stale
    # layout makes C write past the FFI buffer (a silent heap overflow
    # that only some allocators catch; the 0.6.9.1 windows crash).
    # v0.6.104 (engine 8ed8ec20, #739): the trailing long-simple-key
    # verdict pair — yeptris_parse_json_tape memsets sizeof(*tape) and
    # tape_carve zeroes both fields on EVERY route, so a layout without
    # them is two bytes short and every tape parse wrote two bytes past
    # the FFI allocation (yeptris-ruby#445; spec/json_tape_layout_spec.rb
    # pins the size against the engine header and watches the slack).
    class JsonTape < ::FFI::Struct
      layout :count, :size_t, :kinds, :pointer, :offs, :pointer,
             :lens, :pointer, :recs, :pointer, :_cols_ready, :int,
             :_rec_primary, :int, :int_min, :int64, :_src, :pointer,
             :_srclen, :size_t, :_block, :pointer,
             :_long_key_known, :uchar, :_long_key, :uchar
    end

    # Tape face, Ractor boundary (yeptris-ruby#460): the same law as
    # VALUE_COLUMNS_OFFSET below. JSON::Tape and JSON::Tape::Columns
    # read this struct from whatever Ractor parses (the tape handle is
    # per-Ractor; the class-level layout is shared), and JSON's
    # tape_engine walk reads it too. ffi's per-layout field cache tears
    # under parallel Ractors — a boot where two used field names share
    # a slot (observed: kinds/offs/lens/int_min together on a ruby
    # 3.3.12 process image) hands a :pointer query another field's
    # StructField, and the face reads a non-Pointer: the #456 family's
    # read_bytes-on-Integer, byteslice-nil / force_encoding-nil and
    # wrong-column family. These offsets freeze once here (main
    # Ractor) and every read goes by explicit offset; get_pointer
    # wraps a fresh FFI::Pointer per read, and the size_t count/int64
    # int_min come from the same memory-op shapes the struct cache
    # dispatched to.
    JSON_TAPE_OFFSET = JsonTape.members.to_h do |member|
      [member, JsonTape.offset_of(member)]
    end.freeze

    attach_function :yeptris_parse_json_tape, %i[pointer size_t pointer], :int
    attach_function :yeptris_parse_json_tape_lenient, %i[pointer size_t pointer], :int
    # the columns-lazy law (tape.h): when the interleaved records are
    # the primary storage (the lenient route), consumers reading the
    # column pointers directly must materialize them once first
    attach_function :yeptris_tape_columns, [:pointer], :int
    attach_function :yeptris_tape_free, [:pointer], :void
    attach_function :yeptris_tape_convert, %i[pointer size_t size_t pointer pointer], :size_t

    # the compiled plan walk (#293 / TODO.restructure/87): compile a
    # strict-JSON spec once, apply it to a parsed tape in one C pass,
    # read the typed COLUMNAR result
    attach_function :yeptris_plan_compile, %i[pointer size_t pointer], :pointer
    attach_function :yeptris_plan_free, [:pointer], :void
    attach_function :yeptris_plan_column_count, [:pointer], :size_t
    attach_function :yeptris_tape_plan_walk, %i[pointer pointer pointer], :pointer
    attach_function :yeptris_plan_result_free, [:pointer], :void
    attach_function :yeptris_plan_result_rows, [:pointer], :size_t
    attach_function :yeptris_plan_result_kind, %i[pointer size_t], :int
    attach_function :yeptris_plan_result_ints, %i[pointer size_t], :pointer
    attach_function :yeptris_plan_result_floats, %i[pointer size_t], :pointer
    attach_function :yeptris_plan_result_str_offs, %i[pointer size_t], :pointer
    attach_function :yeptris_plan_result_str_lens, %i[pointer size_t], :pointer
    attach_function :yeptris_plan_result_nulls, %i[pointer size_t], :pointer

    # the DOM (YAML) leg of the plan walk (#293 slice three): same
    # compiled plan over a parsed document; str columns expose
    # (ptr,len) views into the document's regions
    attach_function :yeptris_document_plan_walk, %i[yeptris_document pointer pointer], :pointer
    attach_function :yeptris_plan_result_strs, %i[pointer size_t], :pointer

    # yeptris_plan_str (plan.h): one string view
    class PlanStr < ::FFI::Struct
      layout :p, :pointer, :len, :size_t
    end

    # Plan-str face, Ractor boundary (yeptris-ruby#463, the #456 law):
    # the DOM leg's str columns are (p,len) views read PER ROW —
    # JSON::Descriptor::PlanResult.read_dom and Plan::PlanColumns
    # #read_str_column both walked them through Struct#[] on this
    # class-level layout, so parallel Ractors sharing it tear the
    # per-layout field cache (a torn :p query can receive :len's
    # size_t StructField: read_bytes on an Integer). The offsets freeze
    # once here (main Ractor; StructLayout#[] is a plain rb_hash_aref)
    # and every row read goes get_pointer(p) + read_c_size_t(len).
    PLAN_STR_OFFSET = PlanStr.members.to_h do |member|
      [member, PlanStr.offset_of(member)]
    end.freeze

    attach_function :yeptris_document_free, [:yeptris_document], :void
    attach_function :yeptris_document_count, [:yeptris_document], :size_t
    attach_function :yeptris_document_root, [:yeptris_document, :size_t], :yeptris_node

    # construction (TODO.impl/11 phase 3)
    attach_function :yeptris_document_new, [], :yeptris_document
    attach_function :yeptris_document_new_schema, [:int], :yeptris_document
    attach_function :yeptris_document_set_root,
                    %i[yeptris_document yeptris_node], :int
    attach_function :yeptris_node_new_mapping, [:yeptris_document], :yeptris_node
    attach_function :yeptris_node_new_sequence, [:yeptris_document], :yeptris_node
    attach_function :yeptris_node_new_scalar,
                    %i[yeptris_document pointer size_t int], :yeptris_node
    attach_function :yeptris_node_map_add,
                    %i[yeptris_node pointer size_t yeptris_node], :int
    attach_function :yeptris_node_map_add_node,
                    %i[yeptris_node yeptris_node yeptris_node], :int
    attach_function :yeptris_node_map_set,
                    %i[yeptris_node pointer size_t yeptris_node], :int
    attach_function :yeptris_node_map_del, %i[yeptris_node pointer size_t], :int
    attach_function :yeptris_node_seq_add, %i[yeptris_node yeptris_node], :int
    attach_function :yeptris_node_seq_del, %i[yeptris_node size_t], :int
    attach_function :yeptris_node_set_anchor, %i[yeptris_node pointer size_t], :int
    attach_function :yeptris_node_set_tag, %i[yeptris_node pointer size_t], :int
    attach_function :yeptris_node_new_alias,
                    %i[yeptris_document yeptris_node pointer size_t], :yeptris_node

    attach_function :yeptris_node_kind, [:yeptris_node], :int
    attach_function :yeptris_node_id, [:yeptris_node], :uint32
    attach_function :yeptris_node_value, %i[yeptris_node pointer], :pointer
    attach_function :yeptris_node_style, [:yeptris_node], :int
    attach_function :yeptris_node_tag, %i[yeptris_node pointer], :pointer
    attach_function :yeptris_node_anchor, %i[yeptris_node pointer], :pointer
    attach_function :yeptris_node_alias_target, [:yeptris_node], :yeptris_node
    attach_function :yeptris_node_tag_id, [:yeptris_node], :int
    attach_function :yeptris_node_int, %i[yeptris_node pointer], :yeptris_status
    attach_function :yeptris_node_float, %i[yeptris_node pointer], :yeptris_status
    attach_function :yeptris_node_bool, %i[yeptris_node pointer], :yeptris_status
    attach_function :yeptris_node_seq_count, [:yeptris_node], :size_t
    attach_function :yeptris_node_seq_at, %i[yeptris_node size_t], :yeptris_node
    attach_function :yeptris_node_children,
                    %i[yeptris_node pointer size_t], :size_t
    attach_function :yeptris_node_map_count, [:yeptris_node], :size_t
    attach_function :yeptris_node_map_get, %i[yeptris_node pointer size_t], :yeptris_node
    attach_function :yeptris_node_map_at,
                    %i[yeptris_node size_t pointer pointer], :int

    attach_function :yeptris_tag_uri, [:int], :string

    # recorder (TODO.impl/12): bulk records + string arena, one drain
    attach_function :yeptris_recorder_new, [], :pointer
    attach_function :yeptris_recorder_new_ex, [:int], :pointer
    attach_function :yeptris_recorder_feed,
                    %i[pointer pointer size_t int], :int
    attach_function :yeptris_recorder_records, %i[pointer pointer], :pointer
    attach_function :yeptris_recorder_arena, %i[pointer pointer], :pointer
    # the last feed's verdict with its 1-based error position
    # (events.h; yeptris-ruby#523) — the Puller#status mirror for the
    # chunk-feed face
    attach_function :yeptris_recorder_status, %i[pointer pointer pointer], :int
    attach_function :yeptris_recorder_free, [:pointer], :void

    # push parse (events.h): whole-buffer push, one callback per event,
    # strings valid only during the callback (Events.push copies at
    # hand-out). A nonzero callback return aborts the walk.
    callback :yeptris_event_fn, %i[pointer pointer], :int
    attach_function :yeptris_push_parse,
                    %i[pointer size_t yeptris_event_fn pointer], :int

    # the chunk-feed face's availability (yeptris-ruby#523; the
    # @missing convention: evaluated after the attaches above). At USE
    # a stale engine still raises the attach stub's message.
    FEED = !(@missing ||= []).include?(:yeptris_recorder_feed) &&
           !(@missing ||= []).include?(:yeptris_recorder_status)
    PUSH = !(@missing ||= []).include?(:yeptris_push_parse)

    # value stream (TODO.impl/15 phase F): one drain of pre-converted
    # typed values — the materialization fast path
    attach_function :yeptris_value_drain,
                    %i[pointer size_t int pointer pointer pointer pointer], :int
    attach_function :yeptris_value_free, %i[pointer pointer], :void

    # Columnar drain (libyeptris > 0.1.1): the same stream as parallel
    # typed buffers, one carved allocation. Feature-detected — the
    # record API is the fallback on older libraries.
    COLUMNS = begin
      attach_function :yeptris_value_drain_columns, %i[pointer size_t int pointer], :int
      attach_function :yeptris_value_free_columns, [:pointer], :void
      true
    rescue ::FFI::NotFoundError
      false
    end

    class ValueColumns < ::FFI::Struct
      layout :count, :size_t, :arena_len, :size_t,
             :payloads, :pointer, :offs, :pointer, :lens, :pointer,
             :kinds, :pointer, :tags, :pointer, :is_keys, :pointer,
             :bools, :pointer, :arena, :pointer
    end

    # Columnar drain, Ractor boundary (yeptris-ruby#456): ffi's Struct#[]
    # rides a per-layout field cache — a 256-row slot table ON the layout
    # object, written UNSYNCHRONIZED on every lookup (ext/ffi_c/Struct.c
    # struct_field: fieldName store, then field store). Slots are indexed
    # by (symbol bits >> 8) & 0xff, so a layout's field names collide per
    # process (birthday over 256 rows; which pair collides depends on the
    # process's symbol-interning order), and parallel Ractors sharing the
    # class-level layout tear a colliding slot: a reader that matches the
    # torn fieldName receives the OTHER field's StructField — on
    # ValueColumns a :pointer query can receive :count's size_t field,
    # the read_bytes-on-Integer NoMethodError of #456 (seen once: run
    # 47607340219, job Spec on macos-15-intel). The law: NO
    # Struct#[]/#[]= in Ractor-reachable faces. These offsets freeze once
    # here (main Ractor, plain rb_hash_aref lookups — StructLayout#[]
    # never touches the cache), and ValueML.load_all_columns reads every
    # field by explicit offset: get_pointer(offset) wraps the raw address
    # in a fresh FFI::Pointer on EVERY read (a NULL column routes to the
    # NULL singleton, as before), so nothing mutable is shared and no
    # bare Integer can reach read_bytes. Same shape per read as
    # Struct#[] (which also allocates its Pointer per read); the bulk
    # one-call-per-column reads the benchmarks price are untouched.
    VALUE_COLUMNS_OFFSET = ValueColumns.members.to_h do |member|
      [member, ValueColumns.offset_of(member)]
    end.freeze

    # Marshal 4.8 emission (TODO.restructure/21): the C side converts
    # value records directly into Ruby's wire format; the binding
    # materializes the whole graph with one core-C Marshal.load call
    # instead of walking per-value records in pure Ruby. Same feature-
    # detect discipline as the columnar drain (older libraries fall
    # back to the record walk).
    MARSHAL_ALL_DOCS = 0
    MARSHAL_FIRST_DOC = 1
    attach_function :yeptris_marshal,
                    %i[pointer size_t int int pointer pointer], :int
    attach_function :yeptris_marshal_node,
                    %i[yeptris_node pointer pointer], :int
    attach_function :yeptris_marshal_node_ex,
                    %i[yeptris_node uint32 pointer pointer], :int
    attach_function :yeptris_marshal_free, [:pointer], :void
    # yeptris-ruby#322: the dump face (engine 0.6.45+; the attachment
    # helper records the miss into @missing on older libraries —
    # MARSHAL_JSON goes false and the dump keeps the per-node walk)
    attach_function :yeptris_json_from_marshal,
                    %i[pointer size_t int pointer pointer], :int
    # The bulk child drain (#168's quadratic): O(n) iteration for
    # #each/#each_pair. Engines without it fall back to the per-index
    # walk (correct, quadratic).
    CHILDREN_DRAIN = !(@missing ||= []).include?(:yeptris_node_children)
    MARSHAL = !(@missing ||= []).include?(:yeptris_marshal_node)
    # the strict-dup marshal entry (engine 0.6.34+, yeptris-ruby#278):
    # gates the JSON fallback's C route in STRICT mode
    MARSHAL_STRICT_DUP = !(@missing ||= []).include?(:yeptris_marshal_node_ex)
    # the dump face (yeptris-ruby#322, engine 0.6.45+): Ruby
    # Marshal.dump bytes -> JSON text in one C call
    MARSHAL_JSON = !(@missing ||= []).include?(:yeptris_json_from_marshal)
    # engine flag value (yeptris.h: YEPTRIS_MARSHAL_STRICT_DUP_KEYS 1u);
    # defined whether or not the entry exists, because the JSON fallback
    # references it on lanes without a Ruby-version-matched native ext
    # (windows) and a NameError there fails every parse (lutaml-jsonschema
    # CI, x64-mingw-ucrt 0.6.34.2)
    MARSHAL_STRICT_DUP_KEYS = 1

    # bulk build (TODO.impl/15 phase D): one call raises a document
    BUILD_SCALAR = 1
    BUILD_SEQ = 2
    BUILD_MAP = 3
    BUILD_END = 4
    BUILD_TAG = 5

    # the ABI-pinned shape; the bulk builder packs these bytes
    # directly (12 per entry). Ractor boundary (yeptris-ruby#460): the
    # dump lane never constructs or dereferences this struct — it
    # packs 12-byte entries into ONE String and hands that to
    # yeptris_document_build by reference, so no field-cache lookup
    # exists on the lane. The offsets freeze once at require under the
    # same #456 law anyway, so any future entry-struct consumer reads
    # by explicit offset, never Struct#[] (the layout IS armed: op/len
    # share a cache slot on some ruby builds).
    class BuildEntry < ::FFI::Struct
      layout op: :uint8, style: :uint8, reserved: :uint16, off: :uint32, len: :uint32
    end
    BUILD_ENTRY_OFFSET = BuildEntry.members.to_h do |member|
      [member, BuildEntry.offset_of(member)]
    end.freeze
    attach_function :yeptris_document_build,
                    %i[yeptris_document pointer size_t pointer size_t], :int
    # the bulk build's probe (the MARSHAL/MARSHAL_JSON pattern, engine
    # 0.6.45+): YAMLTree's node-free dump lane (#857) gates on it — an
    # engine older than the bulk build keeps the per-node walk
    BULK_BUILD = !(@missing ||= []).include?(:yeptris_document_build)

    attach_function :yeptris_serialize, %i[yeptris_document pointer], :pointer
    attach_function :yeptris_serialize_ex,
                    %i[yeptris_document pointer pointer], :pointer
    attach_function :yeptris_serialize_json, %i[yeptris_document pointer], :pointer

    # compact JSON generation (JSON.generate's shape); absent on
    # libraries before v0.2.5 — the JSON surface feature-detects
    JSON_EX = begin
      attach_function :yeptris_serialize_json_ex, %i[yeptris_document pointer int], :pointer
      true
    rescue ::FFI::NotFoundError
      false
    end

    # pretty JSON generation (JSON.pretty_generate's shape); the JSON
    # surface feature-detects via the @missing convention below (the
    # deferred stub records the miss at attach, so a begin/rescue
    # never fires)
    attach_function :yeptris_serialize_json_pretty,
                    %i[yeptris_document pointer pointer size_t], :pointer
    JSON_PRETTY = !(@missing ||= []).include?(:yeptris_serialize_json_pretty)

    # CBOR (RFC 8949, TODO.cbor): absent on libraries before the
    # codec's release — the CBOR module feature-detects
    attach_function :yeptris_cbor_decode, %i[pointer size_t uint32 yeptris_status_out],
                    :yeptris_document
    callback :cbor_item_cb, %i[pointer yeptris_document size_t], :int
    attach_function :yeptris_cbor_decode_sequence,
                    %i[pointer size_t uint32 cbor_item_cb pointer yeptris_status_out], :size_t
    attach_function :yeptris_cbor_encode, %i[yeptris_document uint32 pointer], :pointer
    attach_function :yeptris_cbor_encode_sequence,
                    %i[pointer size_t uint32 pointer], :pointer
    CBOR_EX = !(@missing ||= []).include?(:yeptris_cbor_decode)
    # yeptris-ruby#322: Marshal.dump bytes -> one CBOR item in one C
    # call (engine 0.6.49+); MARSHAL_CBOR goes false on older libraries
    # and CBOR.dump keeps the YAMLTree walk
    attach_function :yeptris_cbor_from_marshal,
                    %i[pointer size_t uint32 pointer pointer], :int
    MARSHAL_CBOR = !(@missing ||= []).include?(:yeptris_cbor_from_marshal)

    # Owned char* results (serialize*): one reader, freed exactly once.
    # The release goes through yeptris_free (libyeptris's own
    # allocator-matching free) because ffi's :free attach has no
    # Windows process-symbol fallback — libyeptris.dll doesn't export
    # libc free, so resolving :free against it fails on Windows.
    # A raised attach ABORTS this file mid-evaluation — everything
    # after it (NODE_SCALAR and the kind constants below) never
    # defines, and a lazily autoloaded node.rb then dies with
    # 'uninitialized constant' (#138). Every fallback attaches too.
    YEPTRIS_FREE = begin
      attach_function :yeptris_free, [:pointer], :void
      :direct
    rescue ::FFI::NotFoundError
      begin
        # libyeptris < v0.6.6: POSIX resolves :free through the
        # process symbol table, so the libc attach still works there.
        attach_function :yeptris_free, :free, [:pointer], :void
        :libc
      rescue ::FFI::NotFoundError
        # no owned-buffer release on this lib+platform combination;
        # Owned.string leaks instead of killing the whole file
        :none
      end
    end

    # C out-params are size_t — native width (8 everywhere we ship
    # except ILP32 armv7, where it is 4). The ffi gem (1.17.4) has no
    # read_size_t, so dispatch on the measured type size: read_uint64
    # on a 4-byte :size_t buffer ran out of bounds on arm-linux (the
    # 0.6.18.1 armv7 smoke, valueml.rb:118). `off` reaches INTO a
    # struct (the #456 boundary reads use it for ValueColumns members).
    SIZE_T_WIDTH = ::FFI.type_size(:size_t)

    def self.read_c_size_t(ptr, off = 0)
      SIZE_T_WIDTH == 8 ? ptr.get_uint64(off) : ptr.get_uint32(off)
    end

    module Owned
      module_function

      # Reads a NUL-terminated malloc'd C string into an Encoding
      # UTF_8 String, then frees the buffer. len_out (nullable) is a
      # MemoryPointer carrying the byte length from the producing call.
      def string(ptr, len_out = nil)
        return nil if ptr.null?

        len = len_out && Yeptris::FFI.read_c_size_t(len_out)
        s = if len && len > 0
              ptr.read_bytes(len).force_encoding(Encoding::UTF_8)
            else
              ptr.read_string.force_encoding(Encoding::UTF_8)
            end
        ::Yeptris::FFI.yeptris_free(ptr) if ::Yeptris::FFI::YEPTRIS_FREE != :none
        s
      end
    end

    module_function

    # Non-OK status -> ParseError carrying the C error channel's
    # message with line/column. NULL-document failures route through
    # here too (parse detail lives on the same channel).
    def check_status(status, action)
      return if status.zero?

      raise Yeptris::ParseError, "#{action} failed: #{last_error_message}"
    end

    def last_error_message
      detail, l, c = last_error_parts
      l.positive? ? "#{detail} at line #{l}, column #{c}" : detail
    end

    # The error channel's parts: the message and the 1-based line/col
    # (0/0 when the engine carries no position). One reader for every
    # face that also wants the numbers (TOML's Error#line/#col, the
    # JMESPath error classes).
    def last_error_parts
      line = ::FFI::MemoryPointer.new(:uint32)
      col = ::FFI::MemoryPointer.new(:uint32)
      msg = yeptris_last_error(line, col)
      [msg.to_s, line.read_uint32, col.read_uint32]
    end

    # Pinned enum values (test_abi): the constants the binding relies
    # on without a C header at runtime.
    NODE_SCALAR = 0
    NODE_SEQUENCE = 1
    NODE_MAPPING = 2
    NODE_ALIAS = 3

    STYLE_PLAIN = 1
    STYLE_SINGLE_QUOTED = 2
    STYLE_DOUBLE_QUOTED = 3
    STYLE_LITERAL = 4
    STYLE_FOLDED = 5

    TAG_STR = 0
    TAG_INT = 1
    TAG_FLOAT = 2
    TAG_BOOL = 3
    TAG_NULL = 4
    TAG_TIMESTAMP = 5
    TAG_BINARY = 8

    # the schema-descriptor API (issue #238; TODO.restructure/83)
    DESC_ABI = 1
    SCHEMA_ERROR = 9

    class DescNode < ::FFI::Struct
        layout :wire_name, :pointer, :kind, :uint8, :type_tag, :uint8,
               :flags, :uint16, :child_index, :uint32, :child_count, :uint32,
               :reserved, :uint32
      end

    class SchemaColumn < ::FFI::Struct
        layout :data, :pointer, :capacity, :uint32, :count, :uint32
    end

    # Schema-descriptor structs, Ractor boundary (yeptris-ruby#463, the
    # #456 law): Schema.run WRITES every descriptor node and every
    # column header, and Schema.drain reads count/data back — all
    # through Struct#[]=/#[] on these two class-level layouts, so a
    # Ractor materializing a descriptor writes ffi's unsynchronized
    # per-layout field cache (ext/ffi_c/Struct.c struct_field: the
    # fieldName store, then the field store; slots (symbol bits >> 8) &
    # 0xff) while any other Ractor reads it. The offsets freeze once
    # here (main Ractor) and the lane writes put_pointer/put_uint8/
    # put_uint16/put_uint32, reads get_uint32/get_pointer — the C
    # column data itself is per-call memory, nothing mutable is shared.
    DESC_NODE_OFFSET = DescNode.members.to_h do |member|
      [member, DescNode.offset_of(member)]
    end.freeze
    SCHEMA_COLUMN_OFFSET = SchemaColumn.members.to_h do |member|
      [member, SchemaColumn.offset_of(member)]
    end.freeze

    attach_function :yeptris_schema_load,
                    %i[pointer size_t int pointer uint32 uint32 pointer], :int

    SCHEMA_12_CORE = 0
    SCHEMA_11_COMPAT = 1
    # resolve.h's third kind (spec 10.2): plain scalars must match a
    # JSON production; the validate face's schema-family walk rides it.
    SCHEMA_12_JSON = 2

    OK = 0
    ERROR_PARSE = 1
    ERROR_MEMORY = 2
    ERROR_DEPTH = 3
    ERROR_ENCODING = 4
    ERROR_IO = 5
    ERROR_ARG = 6
    ERROR_UNSUPPORTED = 7
    ERROR_INTERNAL = 8

    # ---- the validation face (validate.h; #882, engine 0.6.59+) ----
    # Whole reports: one call produces a report the caller drains
    # (count/at) and frees once. SCHEMA_ERROR (9, defined above) means
    # the walk completed and the instance is INVALID — drain the
    # report. Absent on older libraries: the attachment helper records
    # the miss and VALIDATION gates the Ruby face with the friendly
    # error at use.

    typedef :pointer, :yeptris_schema
    typedef :pointer, :yeptris_validate_report

    # yeptris_diagnostic (validate.h): ABI-frozen — four uint32 facts
    # then two bounded NUL-terminated texts. 16 + 256 + 128 bytes.
    class CDiagnostic < ::FFI::Struct
      layout :code, :uint32,
             :line, :uint32,
             :col, :uint32,
             :offset, :uint32,
             :path, [:char, 256],
             :detail, [:char, 128]
    end

    # The diagnostic drain, Ractor boundary (yeptris-ruby#463, the #456
    # law): Validation.drain_report reads every diagnostic's four uint32
    # facts per report row — Struct#[] on this class-level layout, so a
    # Ractor validating in parallel writes the per-layout field cache
    # another Ractor's drain reads (the torn-StructField family). The
    # offsets freeze once here (main Ractor) and the drain reads
    # get_uint32 at them; the two texts ride get_string at their offsets
    # (the NUL-bounded char arrays, ABI-frozen).
    C_DIAGNOSTIC_OFFSET = CDiagnostic.members.to_h do |member|
      [member, CDiagnostic.offset_of(member)]
    end.freeze

    # The schema-family walk: parse + validate fused (tag consistency,
    # canonical-form key uniqueness; the JSON family's string-key +
    # JSON-production rules under SCHEMA_12_JSON).
    attach_function :yeptris_validate, %i[pointer size_t int pointer], :int
    # An already-parsed document (or stream) against the family walk.
    attach_function :yeptris_validate_document, %i[yeptris_document int pointer], :int
    # JSON Schema draft 2020-12 subset, one-shot (schema bytes parsed
    # per call).
    attach_function :yeptris_json_schema_validate,
                    %i[pointer size_t pointer size_t pointer], :int
    # The compiled-schema economy (#885 item 3): parse once, validate
    # many. NULL from compile = failure (yeptris_last_error carries why).
    attach_function :yeptris_schema_compile, %i[pointer size_t], :yeptris_schema
    attach_function :yeptris_schema_validate,
                    %i[yeptris_schema pointer size_t pointer], :int
    attach_function :yeptris_schema_free, [:yeptris_schema], :void
    attach_function :yeptris_validate_report_count,
                    [:yeptris_validate_report], :size_t
    attach_function :yeptris_validate_report_at,
                    %i[yeptris_validate_report size_t], :pointer
    attach_function :yeptris_validate_report_free,
                    [:yeptris_validate_report], :void

    # The diag codes (validate.h's YeptrisDiagCode, appending-only;
    # pinned values — the engine's test_abi pins the head).
    DIAG_NONE = 0
    DIAG_TAG_MISMATCH = 1
    DIAG_KEY_NOT_STRING = 2
    DIAG_NON_JSON_TYPE = 3
    DIAG_DUPLICATE_KEY = 4
    DIAG_TYPE = 5
    DIAG_REQUIRED = 6
    DIAG_ENUM = 7
    DIAG_CONST = 8
    DIAG_PATTERN = 9
    DIAG_MINIMUM = 10
    DIAG_MAXIMUM = 11
    DIAG_EXCLUSIVE_MINIMUM = 12
    DIAG_EXCLUSIVE_MAXIMUM = 13
    DIAG_MIN_LENGTH = 14
    DIAG_MAX_LENGTH = 15
    DIAG_MIN_ITEMS = 16
    DIAG_MAX_ITEMS = 17
    DIAG_UNIQUE_ITEMS = 18
    DIAG_ADDITIONAL_PROPERTY = 19
    DIAG_ANY_OF = 20
    DIAG_ONE_OF = 21
    DIAG_NOT = 22
    DIAG_REF = 23
    DIAG_FALSE_SCHEMA = 24
    DIAG_DEPTH = 25
    DIAG_LIMIT = 26
    DIAG_MULTIPLE_OF = 27
    DIAG_MIN_PROPERTIES = 28
    DIAG_MAX_PROPERTIES = 29
    DIAG_CONTAINS = 30
    DIAG_MIN_CONTAINS = 31
    DIAG_MAX_CONTAINS = 32
    DIAG_DEPENDENT_REQUIRED = 33

    # The face's availability (engine 0.6.59+); the Validation module
    # raises the friendly error at use when the loaded library predates
    # the attachments (the stubs above would raise NotFoundError raw).
    VALIDATION = !(@missing ||= []).include?(:yeptris_validate) &&
                 !(@missing ||= []).include?(:yeptris_schema_compile) &&
                 !(@missing ||= []).include?(:yeptris_validate_report_at)

    # ---- the streaming faces (events.h; #411, the pull cursor and
    # the document-at-a-time iterparse) ----
    # One event with string fields into the owning model's storage:
    # the puller's arena, valid until the next pull call — the Ruby
    # face copies at hand-out, nothing borrowed crosses.
    # ABI-frozen field order (events.h's YeptrisEvent); the C enum is
    # an int on every ABI we ship.
    class CEvent < ::FFI::Struct
      layout :type, :int, :style, :int, :flow, :int, :explicit_marker, :int,
             :implicit, :int,
             :value, :pointer, :value_len, :size_t,
             :anchor, :pointer, :anchor_len, :size_t,
             :tag, :pointer, :tag_len, :size_t,
             :line, :uint32, :col, :uint32, :end_line, :uint32, :end_col, :uint32
    end

    # The event face, Ractor boundary (yeptris-ruby#463, the #456 law):
    # Events::Event#initialize reads all fifteen members of EVERY event
    # a puller or iterparse hands out — the highest-call-count Struct#[]
    # face in the gem, on this class-level layout. A Ractor streaming
    # events in parallel with any other writes ffi's unsynchronized
    # per-layout field cache (ext/ffi_c/Struct.c struct_field: the
    # fieldName store, then the field store), and a torn slot hands the
    # reader another field's StructField — a size_t where a pointer was
    # asked (read_bytes on an Integer, the #456 signature) or a span
    # length belonging to another field (out-of-arena byteslice). The
    # offsets freeze once here (main Ractor; StructLayout#[] is a plain
    # rb_hash_aref) and the face reads the raw event pointer:
    # get_int/get_uint32 for the codes and marks, get_pointer for the
    # three spans (a NULL span routes to the NULL singleton, as before)
    # and read_c_size_t for their lengths.
    C_EVENT_OFFSET = CEvent.members.to_h do |member|
      [member, CEvent.offset_of(member)]
    end.freeze

    typedef :pointer, :yeptris_pull
    typedef :pointer, :yeptris_iterparse

    attach_function :yeptris_pull_new, %i[pointer size_t], :yeptris_pull
    attach_function :yeptris_pull_next, [:yeptris_pull], :pointer
    # the bulk cursor (the FFI shape): up to max events per call
    attach_function :yeptris_pull_next_batch, %i[yeptris_pull pointer size_t], :size_t
    attach_function :yeptris_pull_status, %i[yeptris_pull pointer pointer], :int
    attach_function :yeptris_pull_free, [:yeptris_pull], :void

    attach_function :yeptris_iterparse_new, %i[pointer size_t], :yeptris_iterparse
    attach_function :yeptris_iterparse_next, %i[yeptris_iterparse pointer], :pointer
    attach_function :yeptris_iterparse_status, %i[yeptris_iterparse pointer pointer], :int
    attach_function :yeptris_iterparse_free, [:yeptris_iterparse], :void

    EVENTS = !(@missing ||= []).include?(:yeptris_pull_new) &&
             !(@missing ||= []).include?(:yeptris_iterparse_new)

    # ---- the TOML parse face (toml.h; engine 0.6.126+, #1950) ----
    # One call parses a TOML 1.0.0 document into the shared DOM: opts
    # is reserved and must be 0; NULL + *status on failure with the
    # 1-based line:col on the error channel. Absent on older engines —
    # the attach stub records the miss and the TOML face's capability
    # probe gates with the friendly error at use.
    attach_function :yeptris_toml_parse, %i[pointer size_t uint32 pointer], :yeptris_document
    TOML = !(@missing ||= []).include?(:yeptris_toml_parse)

    # ---- the JMESPath query face (jmespath.h; engine 0.6.126+, #1945) ----
    # One compiled expression (the flat IR) evaluated in one C pass
    # over a parsed document — a strict-JSON parse's lazy tape (no
    # materialization) or the YAML/JSON DOM. A result is an immutable
    # handle-indexed value tree (0 = root); the binding walks it by the
    # frozen JmesValue offsets below, never Struct#[] (the #456 law).
    typedef :pointer, :yeptris_jmespath
    typedef :pointer, :yeptris_jmes_result
    attach_function :yeptris_jmespath_compile, %i[pointer size_t pointer], :yeptris_jmespath
    attach_function :yeptris_jmespath_free, [:yeptris_jmespath], :void
    attach_function :yeptris_document_jmespath_eval,
                    %i[yeptris_document yeptris_jmespath pointer], :yeptris_status
    attach_function :yeptris_jmes_result_free, [:yeptris_jmes_result], :void
    attach_function :yeptris_jmes_result_root, [:yeptris_jmes_result], :uint32
    attach_function :yeptris_jmes_value,
                    %i[yeptris_jmes_result uint32 pointer], :yeptris_status
    attach_function :yeptris_jmes_array_at, %i[yeptris_jmes_result uint32 size_t], :uint32
    attach_function :yeptris_jmes_object_at,
                    %i[yeptris_jmes_result uint32 size_t pointer pointer pointer], :int

    # error.h's appended JMESPATH status codes (ABI-pinned values;
    # jmespath.h's compile classes 12-14, eval classes 15-16)
    ERROR_JMESPATH_SYNTAX = 12
    ERROR_JMESPATH_UNKNOWN_FUNCTION = 13
    ERROR_JMESPATH_ARITY = 14
    ERROR_JMESPATH_TYPE = 15
    ERROR_JMESPATH_VALUE = 16

    # yeptris_jmes_value (jmespath.h): ABI-frozen field order.
    class JmesValue < ::FFI::Struct
      layout :kind, :uint8, :b, :uint8, :is_int, :uint8, :reserved, :uint8,
             :i64, :int64, :f64, :double,
             :str, :pointer, :str_len, :size_t, :count, :size_t
    end

    # The value-view drain, Ractor boundary (the #456 law): the result
    # materializer reads every field by these frozen offsets (get_uint8
    # / get_int64 / get_double / get_pointer + read_c_size_t), never
    # Struct#[] — ffi's per-layout field cache is written unsynchronized
    # by every reader of a shared layout, and parallel Ractors tear a
    # colliding slot.
    JMES_VALUE_OFFSET = JmesValue.members.to_h do |member|
      [member, JmesValue.offset_of(member)]
    end.freeze

    # YeptrisJmesKind (jmespath.h; appending-only, pinned by test_abi)
    JMES_NULL = 0
    JMES_BOOL = 1
    JMES_NUMBER = 2
    JMES_STRING = 3
    JMES_ARRAY = 4
    JMES_OBJECT = 5
    JMES_NONE = 0xFFFFFFFF

    JMESPATH = !(@missing ||= []).include?(:yeptris_jmespath_compile) &&
               !(@missing ||= []).include?(:yeptris_jmespath_free) &&
               !(@missing ||= []).include?(:yeptris_document_jmespath_eval) &&
               !(@missing ||= []).include?(:yeptris_jmes_result_free) &&
               !(@missing ||= []).include?(:yeptris_jmes_result_root) &&
               !(@missing ||= []).include?(:yeptris_jmes_value) &&
               !(@missing ||= []).include?(:yeptris_jmes_array_at) &&
               !(@missing ||= []).include?(:yeptris_jmes_object_at)


    # The load-time essentials (the read path + the ownership
    # contract): absent on engines far older than the optional
    # surfaces — raise the friendly error once every constant has
    # fully defined, so no partial-module state leaks into autoloads
    # (the #138 class, closed at the root).
    ESSENTIAL = %i[
      yeptris_version yeptris_last_error yeptris_parse yeptris_parse_ex
      yeptris_parse_json yeptris_document_free yeptris_document_count
      yeptris_document_root yeptris_node_kind yeptris_node_value
      yeptris_node_tag_id yeptris_node_style yeptris_document_new
      yeptris_document_set_root yeptris_serialize yeptris_serialize_ex
    ].freeze
    missing_core = ESSENTIAL & (@missing ||= [])
    raise ::FFI::NotFoundError,
          "yeptris: the loaded libyeptris is older than this gem " \
          "requires (missing: #{missing_core.join(', ')}). Update the " \
          "engine library, or clear the stale copy shadowing it." \
          unless missing_core.empty?

  end
end
