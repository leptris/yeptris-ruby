# frozen_string_literal: true

require "yeptris"

module Yeptris
  # The STRICT JSON surface (TODO.restructure/31).
  #
  # `Yeptris::JSON.load` targets EXACT `JSON.parse` semantics — that
  # is its parity target, spec-pinned (spec/json_parity_spec.rb).
  # It is deliberately separate from Yeptris::YAML: the YAML surface
  # keeps the Psych contract for every input (JSON-shaped included),
  # so the two never drift into each other's semantics.
  #
  # Engines, fastest first (all exact — the parity spec runs against
  # whichever is loaded):
  # 1. the native materializer (fused C scan → VALUE; opt-in build)
  # 2. the marshal engine (#278): strict-JSON parse + Marshal 4.8
  #    emission + ONE core Marshal.load — all C, no per-value Ruby
  #    (engine 0.6.34+; the strict flag follows the resolved json gem)
  # 3. the record drain + strict conversion walk (always available)
  module JSON
    class Error < ::Yeptris::Error; end
    class ParseError < Error; end

    autoload :Descriptor, "yeptris/json/descriptor"
    autoload :Tape, "yeptris/json/tape"

    # json gem 3.0 made duplicate keys an error by DEFAULT; 2.x is
    # last-wins. The parity target is the RESOLVED json gem's own
    # behavior — strictness follows it (issue #37, found by canon's
    # CI where json 3.0.0 resolved while the dev box had 2.x).
    require "json"
    require "date" # place_obj's `when Date` — psych loads it elsewhere, JSON.dump must not depend on that
    STRICT_DUPLICATE_KEYS = Gem::Version.new(::JSON::VERSION) >= Gem::Version.new("3")

    module_function

    # allow_duplicate_key: opts out of the resolved json gem's strict
    # duplicate-key contract (json >= 3 rejects by default) — last value
    # wins, exactly the historical JSON.parse contract. System-boundary
    # parsers need it: third-party feeds (Crossref book records keyed by
    # ISBN, NIST's pubs export keyed by "&nbsp", the UN search API's blank
    # keys) genuinely carry duplicates, and rejecting them breaks the fetch
    # rather than flagging the data (relaton/relaton#413, the ask in
    # yeptris-ruby#335). Default stays the json-gem-parity strictness.
    #
    # strict_duplicate_keys: opts INTO the refusal regardless of the
    # resolved json gem — for contracts that require it in their own
    # right (RFC 8785 JCS / I-JSON refuses duplicate names, whatever
    # JSON.parse does: moxml/canon#389, the ask in yeptris-ruby#500).
    # allow_duplicate_key wins when both are given.
    def load(source, allow_duplicate_key: false, strict_duplicate_keys: false)
      # The native face takes the String itself, so a String source pays
      # nothing for the input coercion or the strictness computation
      # below — on the 142-byte lane that pair was a sixth of the whole
      # load (yeptris-ruby#473). The native module is still probed per
      # call, by the call itself: `defined?(::Yeptris::Native)` cost 45 ns
      # a call, and specs force the FFI routes by removing the const
      # (json_parity_spec).
      if String === source
        begin
          strict = !allow_duplicate_key && (strict_duplicate_keys || STRICT_DUPLICATE_KEYS)
          return ::Yeptris::Native.load_json(source, strict)
        rescue ::Yeptris::ParseError => e
          raise ParseError, e.message
        rescue NameError => e
          # only the module's own absence falls through to the ladder
          # below; every other NameError stays the caller's
          raise if e.name != :Native
        end
      end
      strict = (STRICT_DUPLICATE_KEYS || strict_duplicate_keys) && !allow_duplicate_key
      source = ::Yeptris.read_input(source)
      source = source.to_s
      if defined?(::Yeptris::Native)
        begin
          return ::Yeptris::Native.load_json(source, strict)
        rescue ::Yeptris::ParseError => e
          raise ParseError, e.message
        end
      end
      # yeptris-ruby#278: with no Ruby-version-matched native build the
      # pure-Ruby walk measured 0.11x vs JSON.parse on real documents —
      # the marshal engine keeps the fallback C-side end to end.
      # STRICT_DUPLICATE_KEYS rides the flags: json >= 3's default
      # contract raises on duplicates. The flags were hardcoded to 0
      # here, so every lane without the native ext (windows-latest has
      # none) answered last-wins under json >= 3 — found by canon's
      # dependent CI, whose parity pin now names the lane.
      return marshal_engine(
        source, strict ? ::Yeptris::FFI::MARSHAL_STRICT_DUP_KEYS : 0
      ) if ::Yeptris::FFI::MARSHAL_STRICT_DUP
      tape_engine(source, strict)
    end

    # The marshal engine (#278): yeptris_parse_json gates the strict
    # grammar, yeptris_marshal_node_ex writes the Ruby Marshal 4.8
    # stream (STRICT_DUP_KEYS raising on json 3's default contract),
    # and ONE core Marshal.load materializes the graph. Returns nil
    # when the engine cannot serve the route (caller keeps walking);
    # every parse/dup failure raises ParseError.
    def marshal_engine(source, flags)
      begin
        gate = ::Yeptris::Document.parse_json(source)
      rescue ::Yeptris::ParseError => e
        raise ParseError, e.message
      end
      begin
        out_p = ::FFI::MemoryPointer.new(:pointer)
        olen_p = ::FFI::MemoryPointer.new(:size_t)
        st = ::Yeptris::FFI.yeptris_marshal_node_ex(
          ::Yeptris::FFI.yeptris_document_root(gate.c_ptr, 0), flags, out_p, olen_p
        )
        if st != ::Yeptris::FFI::OK
          raise ParseError, ::Yeptris::FFI.last_error_message if st == ::Yeptris::FFI::ERROR_PARSE

          return nil # UNSUPPORTED: merge keys et al. cannot occur in JSON
        end
        buf = out_p.read_pointer
        data = buf.read_bytes(::Yeptris::FFI.read_c_size_t(olen_p))
        data.force_encoding(Encoding::ASCII_8BIT)
        ::Yeptris::FFI.yeptris_marshal_free(buf)
        Marshal.load(data)
      ensure
        gate.free
      end
    end

    # The tape engine (issue #81): ONE call validates and materializes
    # the record stream; the walk reads four bulk columns and slices
    # strings straight out of the caller's source — no gate document,
    # no recorder transform, no arena copy (the drain path paid all
    # three, which is where medium/large throughput went).
    T_DOC = 0
    T_NULL = 1
    T_TRUE = 2
    T_FALSE = 3
    T_INT = 4
    T_FLOAT = 5
    T_STR = 6
    T_SEQ_OPEN = 7
    T_MAP_OPEN = 8
    T_CLOSE = 9

    # The tape keeps RAW string spans (escapes untouched — the C
    # contract); the walk decodes them here. The hot path (no
    # backslash) returns the slice untouched.
    SIMPLE_ESCAPES = {
      '"' => '"'.b, "\\" => "\\".b, "/" => "/".b, "b" => "\b".b, "f" => "\f".b,
      "n" => "\n".b, "r" => "\r".b, "t" => "\t".b
    }.freeze

    def decode_span(src, off, len)
      s = src.byteslice(off, len)
      s.force_encoding(Encoding::UTF_8)
      return s unless s.include?("\\")

      b = s.b
      out = String.new(encoding: Encoding::BINARY)
      i = 0
      n = b.bytesize
      while i < n
        c = b.getbyte(i)
        if c != 0x5C || i + 1 >= n
          out << c
          i += 1
          next
        end
        e = b.getbyte(i + 1)
        if e != 0x75 # simple escape
          ch = e.chr
          out << (SIMPLE_ESCAPES[ch] || ch)
          i += 2
          next
        end
        cp = b.byteslice(i + 2, 4).to_i(16)
        if cp >= 0xD800 && cp <= 0xDBFF && i + 12 <= n &&
           b.getbyte(i + 6) == 0x5C && b.getbyte(i + 7) == 0x75
          lo = b.byteslice(i + 8, 4).to_i(16)
          if lo >= 0xDC00 && lo <= 0xDFFF
            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
            i += 12
          else
            i += 6
          end
        else
          i += 6
        end
        out << [cp].pack("U").b
      end
      out.force_encoding(Encoding::UTF_8)
    end

    def tape_engine(source, strict_dup = STRICT_DUPLICATE_KEYS)
      tape = ::Yeptris::FFI::JsonTape.new
      rc = ::Yeptris::FFI.yeptris_parse_json_tape(source, source.bytesize, tape)
      raise ParseError, ::Yeptris::FFI.last_error_message if rc != ::Yeptris::FFI::OK

      begin
        walk_tape(source, tape, strict_dup)
      ensure
        ::Yeptris::FFI.yeptris_tape_free(tape)
      end
    end

    def walk_tape(src, tape, strict_dup)
      # Ractor boundary (#460): frozen-offset reads only — never
      # Struct#[], whose per-layout field cache tears under parallel
      # Ractors (see FFI::JSON_TAPE_OFFSET). get_pointer wraps a fresh
      # FFI::Pointer per read; the count/int_min memory-op shapes are
      # the ones Struct#[] dispatched to.
      mem = tape.to_ptr
      off = ::Yeptris::FFI::JSON_TAPE_OFFSET
      n = ::Yeptris::FFI.read_c_size_t(mem, off[:count])
      kinds = mem.get_pointer(off[:kinds]).read_bytes(n).unpack("C*")
      offs = mem.get_pointer(off[:offs]).read_bytes(n * 4).unpack("#{::Yeptris::FFI::NATIVE_U32}*")
      lens = mem.get_pointer(off[:lens]).read_bytes(n * 4).unpack("#{::Yeptris::FFI::NATIVE_U32}*")
      # v2: parse records number spans only — ONE bulk convert call
      # materializes them (per-number FFI calls would sink the ladder)
      ivp = ::FFI::MemoryPointer.new(:int64, n, true)
      dvp = ::FFI::MemoryPointer.new(:double, n, true)
      ::Yeptris::FFI.yeptris_tape_convert(tape, 0, n, ivp, dvp)
      vals_i = ivp.read_bytes(n * 8).unpack("#{::Yeptris::FFI::NATIVE_I64}*")
      vals_f = dvp.read_bytes(n * 8).unpack("#{::Yeptris::FFI::NATIVE_F64}*")
      # any integer text beyond int64: every INT rebuilds from its span
      # (exact Bignum; JSON.parse parity) — int_min is set by the
      # convert call above
      exact_ints = !mem.get_int64(off[:int_min]).zero?
      utf8 = src.encoding == Encoding::UTF_8

      docs = [nil] # record 0 (DOC) pre-consumed — the root's slot
      stack = []
      key_sets = strict_dup ? [{}] : nil
      pending_key = nil
      i = 1
      while i < n
        case kinds[i]
        when T_SEQ_OPEN
          place(docs, stack, pending_key) { [] }
          pending_key = nil
        when T_MAP_OPEN
          key_sets&.push({})
          place(docs, stack, pending_key) { {} }
          pending_key = nil
        when T_CLOSE
          # Key frames are pushed per MAP_OPEN — an ARRAY close must
          # not pop the enclosing map's frame (issue found by ea's CI:
          # {"a":[1],"b":[2],"c":[3]} exhausted the frames and the next
          # map key hit key_sets.last.key? on nil under strict mode).
          key_sets&.pop if stack.last.is_a?(Hash)
          stack.pop
        when T_STR
          # empty-string literals are frozen+shared since Ruby 3.4
          # (and `+""` binds after the method chain anyway), so the
          # fresh copy must come from the encoding call itself
          text = lens[i] == 0 ? String.new(encoding: Encoding::UTF_8) : decode_span(src, offs[i], lens[i])
          if pending_key.nil? && !stack.empty? && stack.last.is_a?(Hash)
            if key_sets && key_sets.last.key?(text)
              raise ParseError, %(duplicate key "#{text}" in JSON object)
            end
            key_sets&.last&.store(text, true)
            pending_key = text
          else
            place(docs, stack, pending_key) { text }
            pending_key = nil
          end
        when T_INT
          if exact_ints
            place(docs, stack, pending_key) { Integer(src.byteslice(offs[i], lens[i]), 10) }
          else
            v = vals_i[i]
            place(docs, stack, pending_key) { v }
          end
          pending_key = nil
        when T_FLOAT
          v = vals_f[i]
          place(docs, stack, pending_key) { v }
          pending_key = nil
        when T_TRUE, T_FALSE # v2: the kind IS the value
          place(docs, stack, pending_key) { kinds[i] == T_TRUE }
          pending_key = nil
        when T_NULL
          place(docs, stack, pending_key) { nil }
          pending_key = nil
        else
          raise Error, "internal: impossible tape record #{kinds[i]}"
        end
        i += 1
      end
      docs.empty? ? nil : docs.first
    end

    # The always-available engine: the strict-JSON validator gates
    # (parse_json raises on anything RFC 8259 rejects), then the
    # value records convert WITHOUT the Psych quirk table — floats
    # are always Floats, bools always bools ("1e3" is 1000.0 here
    # and a String on the YAML surface; each surface is its own
    # contract).
    def strict_fallback(source)
      begin
        gate = ::Yeptris::Document.parse_json(source)
      rescue ::Yeptris::ParseError => e
        raise ParseError, e.message
      end
      begin
        if ::Yeptris::FFI::MARSHAL_STRICT_DUP
          routed = marshal_engine(
            source, STRICT_DUPLICATE_KEYS ? ::Yeptris::FFI::MARSHAL_STRICT_DUP_KEYS : 0
          )
          return routed unless routed.nil?
        end
        cols = ::Yeptris::FFI::ValueColumns.new
        st = ::Yeptris::FFI.yeptris_value_drain_columns(
          source, source.bytesize, ::Yeptris::FFI::SCHEMA_12_CORE, cols
        )
        raise ParseError, ::Yeptris::FFI.last_error_message if st != ::Yeptris::FFI::OK

        begin
          walk_strict(cols, STRICT_DUPLICATE_KEYS)
        ensure
          ::Yeptris::FFI.yeptris_value_free_columns(cols)
        end
      ensure
        gate.free
      end
    end

    # Placement mechanics mirror ValueML.walk_columns; the CONVERSION
    # is the strict-JSON one (no ':sym' scan, no y/n quirk, no
    # dot-required floats). Anchors/aliases/timestamps cannot occur
    # in strict JSON — reaching them is an internal error.
    #
    # Ractor boundary (#460): ValueColumns reads go by the FROZEN
    # layout offsets (FFI::VALUE_COLUMNS_OFFSET), never Struct#[] —
    # this is the same lane #456 fixed in ValueML.load_all_columns;
    # its JSON twin carried the identical racy calls.
    def walk_strict(cols, strict_dup = STRICT_DUPLICATE_KEYS)
      mem = cols.to_ptr
      col_off = ::Yeptris::FFI::VALUE_COLUMNS_OFFSET
      n = ::Yeptris::FFI.read_c_size_t(mem, col_off[:count])
      kinds = mem.get_pointer(col_off[:kinds]).read_bytes(n).unpack("C*")
      ikeys = mem.get_pointer(col_off[:is_keys]).read_bytes(n).unpack("C*")
      bools = mem.get_pointer(col_off[:bools]).read_bytes(n).unpack("C*")
      offs = mem.get_pointer(col_off[:offs]).read_bytes(n * 4)
                .unpack("#{::Yeptris::FFI::NATIVE_U32}*")
      lens = mem.get_pointer(col_off[:lens]).read_bytes(n * 4)
                .unpack("#{::Yeptris::FFI::NATIVE_U32}*")
      pays = mem.get_pointer(col_off[:payloads]).read_bytes(n * 8)
                .unpack("#{::Yeptris::FFI::NATIVE_I64}*")
      arena_len = ::Yeptris::FFI.read_c_size_t(mem, col_off[:arena_len])
      arena = arena_len.zero? ? +"" : mem.get_pointer(col_off[:arena]).read_bytes(arena_len)
      arena.force_encoding(Encoding::UTF_8)

      docs = []
      stack = []
      key_sets = strict_dup ? [{}] : nil
      pending_key = nil
      i = 0
      while i < n
        case kinds[i]
        when ValueML::DOC
          docs.push(nil)
        when ValueML::SEQ_OPEN
          place(docs, stack, pending_key) { [] }
          pending_key = nil
        when ValueML::MAP_OPEN
          key_sets&.push({})
          place(docs, stack, pending_key) { {} }
          pending_key = nil
        when ValueML::CLOSE
          key_sets&.pop if stack.last.is_a?(Hash)
          stack.pop
        when ValueML::V_STR
          text = arena.byteslice(offs[i], lens[i])
          if ikeys[i] == 1 && !stack.empty? && stack.last.is_a?(Hash)
            if strict_dup && key_sets.last.key?(text)
              raise ParseError, %(duplicate key "#{text}" in JSON object)
            end
            key_sets&.last&.store(text, true)
            pending_key = text
          else
            # Records carry int64 payloads: an integer-beyond-int64
            # degrades to a PLAIN string (b==1). In strict JSON a
            # plain (unquoted) scalar can ONLY be a number — every
            # real string is quoted and arrives b==0 — so rebuild the
            # exact Integer (JSON.parse parity, Bignum included).
            if bools[i] == 1
              place(docs, stack, pending_key) { Integer(text, 10) }
            else
              place(docs, stack, pending_key) { text }
            end
            pending_key = nil
          end
        when ValueML::V_INT
          place(docs, stack, pending_key) { pays[i] }
          pending_key = nil
        when ValueML::V_FLOAT
          place(docs, stack, pending_key) do
            [pays[i]].pack(::Yeptris::FFI::NATIVE_I64).unpack1(::Yeptris::FFI::NATIVE_F64)
          end
          pending_key = nil
        when ValueML::V_BOOL
          place(docs, stack, pending_key) { bools[i] == 1 }
          pending_key = nil
        when ValueML::V_NULL
          place(docs, stack, pending_key) { nil }
          pending_key = nil
        else
          raise Error, "internal: impossible record #{kinds[i]} in strict JSON"
        end
        i += 1
      end
      docs.empty? ? nil : docs.first
    end

    # ---- generation (issue #81) ------------------------------------------
    #
    # `dump` targets JSON.generate semantics for the core types: the
    # object walk reuses YAML.dump's packed-entry bulk builder (one
    # FFI build call), then the strict-JSON writer serializes —
    # Strings ride DOUBLE_QUOTED (a "42" stays quoted; numbers, bools
    # and null stay plain), Symbols become their name.
    class DumpError < Error; end

    # The engine's builder refused the bytes this face handed it
    # (yeptris#1886, engine 0.6.112 — see ::Yeptris::EncodingError for
    # the gate). Under DumpError: the routes that cross the builder
    # (the per-node walk, and always behind pretty) leaked the status
    # code as a bare DumpError before, so an existing rescue keeps
    # working. The name shadows ::EncodingError — dump_text below
    # rescues the CORE class, qualified.
    class EncodingError < DumpError; end

    # yeptris-ruby#455 — the output is UTF-8, and a string's DECLARED
    # encoding is honored on every route (the native walk's rule in C,
    # dump_text here):
    # - UTF-8, US-ASCII and ASCII-8BIT are trusted: their bytes are
    #   written as they are, unvalidated here (the hot path pays one
    #   encoding compare; binary bytes pass through, the contract the
    #   parity corpus pins). THE BUILDER'S GATE STILL APPLIES: a route
    #   that raises a document (per-node, pretty) hands those bytes to
    #   yeptris_document_build, which refuses ill-formed UTF-8 with
    #   ERROR_ENCODING (yeptris#1886) — surfaced as EncodingError at
    #   `dump`'s build call. The byte-writing routes (the native C
    #   walk, the marshal reader) build no document and keep the
    #   pass-through.
    # - Any other encoding is text: ASCII-only bytes already are the
    #   text, the rest is transcoded to UTF-8.
    # - A transcode failure (a string broken in its own encoding, a
    #   dummy encoding, an unconvertible byte) is a DumpError naming
    #   the encoding — never a silent byte-wise write, which is what
    #   every route answered before (a UTF-16 string came out as its
    #   bytes). JSON.generate raises GeneratorError for the same
    #   inputs; the pass-through of the trusted three is the gem's
    #   documented divergence from it.
    TRUSTED_DUMP_ENCODINGS = [Encoding::UTF_8, Encoding::US_ASCII, Encoding::BINARY].freeze

    def dump_text(text)
      enc = text.encoding
      return text if TRUSTED_DUMP_ENCODINGS.include?(enc) || text.ascii_only?
      text.encode(Encoding::UTF_8)
    rescue ::EncodingError => e
      raise DumpError, "cannot dump a String in #{enc.name}: #{e.message} " \
                       "(JSON.dump writes UTF-8; encode the string to UTF-8 first)"
    end

    # yeptris-ruby#445: the native dump face — ONE C walk of the host
    # tree writes JSON.generate's compact shape straight into a byte
    # buffer (the load materializer's mirror; floats ride the engine's
    # own printer, compiled into the bundle). The capability const is
    # the probe: the leptris bridge's copy of the ext may define
    # Yeptris::Native first WITHOUT the face (the #336 co-init law),
    # and a tree without the printer builds with YEP_NO_D2S_JSON. The
    # module is still probed per call — by the call itself: specs force
    # the FFI routes by removing the const (json_native_dump_spec), and
    # `defined?` cost 45 ns a call, a third of the wrapper's whole
    # overhead on the 142-byte lane (yeptris-ruby#473).
    NATIVE_DUMP = (::Yeptris::Native.const_defined?(:DUMP_JSON, false) rescue false)

    def dump(obj, pretty: false, indent: "  ")
      unless pretty
        if NATIVE_DUMP
          begin
            return ::Yeptris::Native.dump_json(obj)
          rescue NameError => e
            # only the module's own absence falls through to the routes
            # below; every other NameError stays the caller's
            raise if e.name != :Native
          end
        end

        # yeptris-ruby#322: the marshal route — Marshal.dump walks the
        # host tree IN C (3.3 ms vs place_obj's 12.3 ms on the 200 KB
        # corpus) and the engine's marshal reader emits JSON from those
        # bytes in one call. The per-node place_obj walk remains for
        # pretty (the reader emits compact/spaced only), for engines
        # without the face, and for marshal-undumpable hosts.
        r = marshal_json_dump(obj)
        return r unless r.nil?
      end
      # The per-node builder lives in its own method: its `ensure` frame
      # (the document handle's release) was paid by every native dump
      # too — with the keyword defaults, a third of the wrapper's whole
      # overhead on the 142-byte lane (yeptris-ruby#473).
      dump_tree(obj, pretty, indent)
    end

    # The per-node builder route: pretty output, engines without the
    # compact faces, and marshal-undumpable hosts.
    def dump_tree(obj, pretty, indent)
      parts = String.new(encoding: Encoding::BINARY,
                         capacity: 12 * 16) # 12-byte entries, appended in place
      blob = String.new(encoding: Encoding::BINARY)
      off = [0]
      place_obj(obj, parts, blob, off)
      doc = ::Yeptris::Document.create
      # FFI passes String args BY REFERENCE — no MemoryPointer copies
      rc = doc.build_entries(parts, parts.bytesize / 12, blob, blob.bytesize)
      # yeptris#1886: the builder's UTF-8 gate — its reason carries a
      # byte offset into the entry blob, so the locator names the string
      if rc == ::Yeptris::FFI::ERROR_ENCODING
        raise EncodingError, ::Yeptris.builder_encoding_message(ill_formed_string(obj))
      end
      raise DumpError, "document_build failed: #{rc}" unless rc == ::Yeptris::FFI::OK
      out =
        if pretty
          unless ::Yeptris::FFI::JSON_PRETTY
            raise DumpError, "pretty JSON needs a libyeptris with yeptris_serialize_json_pretty"
          end
          doc.serialize_json_pretty(indent)
        elsif ::Yeptris::FFI::JSON_EX
          doc.serialize_json_compact
        else
          doc.serialize_json
        end
      # JSON.generate emits no trailing newline (the document writer does).
      # byteslice: `out[0, bytesize - 1]` counts CHARACTERS, so a document
      # with non-ASCII text kept its newline on this route while the
      # native route stripped it (byte parity broke on exactly the
      # strings yeptris-ruby#455 routes here)
      out.end_with?("\n") ? out.byteslice(0, out.bytesize - 1) : out
    ensure
      doc&.free
    end
    private_class_method :dump_tree

    # yeptris-ruby#322: Marshal.dump bytes -> JSON text in ONE C call
    # (yeptris_json_from_marshal, engine 0.6.45+). Returns nil when
    # the route is unavailable (no face, or the engine answered
    # UNSUPPORTED — objects, structs, wide bignums) and the caller
    # falls back to the per-node walk. Marshal-undumpable hosts raise
    # TypeError, which the caller's own contract surfaces anyway.
    #
    # yeptris-ruby#455: the marshal reader DISCARDS Marshal's encoding
    # wrapper and writes the string bytes, so a string in another text
    # encoding cannot ride this route — the tree goes to the per-node
    # walk (nil), whose dump_text transcodes. The detector is the
    # wrapper's own key: Marshal writes a string in a NAMED encoding as
    # `I` + the string + { `:encoding` => "NAME" } (marshal.c
    # encoding_name), and the `:encoding` symbol is written IN FULL the
    # first time it appears in a stream — a symlink can only reference
    # a symbol already written, and the table is per dump. So the
    # symbol's record in the bytes means some string or symbol rides a
    # named encoding; the trusted three (ASCII-8BIT, US-ASCII, UTF-8)
    # never carry it and never need it. A tree whose bytes merely
    # CONTAIN the record (a user's `:encoding` key) takes the slower
    # route and dumps identically.
    MARSHAL_ENCODING_WRAPPER = ":\x0Dencoding".b.freeze # TYPE_SYMBOL, length 8, "encoding"

    def marshal_json_dump(obj)
      return nil unless defined?(::Yeptris::FFI::MARSHAL_JSON) &&
                        ::Yeptris::FFI::MARSHAL_JSON
      m = Marshal.dump(obj)
      return nil if m.include?(MARSHAL_ENCODING_WRAPPER)
      out_p = ::FFI::MemoryPointer.new(:pointer)
      olen_p = ::FFI::MemoryPointer.new(:size_t)
      st = ::Yeptris::FFI.yeptris_json_from_marshal(
        m, m.bytesize, 1, out_p, olen_p
      )
      return nil if st == ::Yeptris::FFI::ERROR_UNSUPPORTED
      raise ParseError, ::Yeptris::FFI.last_error_message unless st == ::Yeptris::FFI::OK
      buf = out_p.read_pointer
      data = buf.read_bytes(::Yeptris::FFI.read_c_size_t(olen_p))
      ::Yeptris::FFI.yeptris_marshal_free(buf)
      data.force_encoding(Encoding::UTF_8)
      data
    end

    F = ::Yeptris::FFI
    MAP_E = [F::BUILD_MAP, 0, 0, 0].pack(F::BUILD_ENTRY_UNPACK).freeze
    SEQ_E = [F::BUILD_SEQ, 0, 0, 0].pack(F::BUILD_ENTRY_UNPACK).freeze
    END_E = [F::BUILD_END, 0, 0, 0].pack(F::BUILD_ENTRY_UNPACK).freeze
    DQ = F::STYLE_DOUBLE_QUOTED
    PL = F::STYLE_PLAIN
    SC_DQ = [F::BUILD_SCALAR, DQ].pack("CCx2").freeze
    SC_PL = [F::BUILD_SCALAR, PL].pack("CCx2").freeze

    def place_obj(obj, parts, blob, off)
      case obj
      when Hash
        parts << MAP_E
        obj.each do |k, v|
          key = k.is_a?(String) ? k : k.is_a?(Symbol) ? k.name : k.to_s
          scalar_json(key, SC_DQ, parts, blob, off)
          place_obj(v, parts, blob, off)
        end
        parts << END_E
      when Array
        parts << SEQ_E
        obj.each { |e| place_obj(e, parts, blob, off) }
        parts << END_E
      when String
        scalar_json(obj, SC_DQ, parts, blob, off)
      when Symbol
        scalar_json(obj.name, SC_DQ, parts, blob, off)
      when Integer, Float
        scalar_json(obj.to_s, SC_PL, parts, blob, off)
      when true
        scalar_json("true", SC_PL, parts, blob, off)
      when false
        scalar_json("false", SC_PL, parts, blob, off)
      when nil
        scalar_json("null", SC_PL, parts, blob, off)
      when Date, Time
        scalar_json(obj.iso8601, SC_DQ, parts, blob, off)
      else
        raise DumpError, "cannot dump #{obj.class}: unsupported object " \
                         "(JSON.generate calls to_json on custom types)"
      end
    end

    def scalar_json(text, prefix, parts, blob, off)
      text = dump_text(text) # yeptris-ruby#455: the blob is byte-packed; the text must be UTF-8
      parts << (prefix + [off[0], text.bytesize].pack("#{F::NATIVE_U32}#{F::NATIVE_U32}"))
      blob << text
      off[0] += text.bytesize
    end

    # The failure path's locator (yeptris#1886): the engine's gate
    # refuses BYTES and its reason carries an offset into the entry
    # blob, which no caller can map back to a value. Walks the host tree
    # in place_obj's own order — keys before values, containers before
    # their contents — and answers the first string the builder refused,
    # or nil when the walk finds none (the message then carries the
    # engine's reason alone). Runs only AFTER the C gate refused: the
    # hot path pays nothing, and the C call is never skipped.
    def ill_formed_string(obj, seen = {})
      case obj
      when String
        obj if ill_formed_utf8?(obj)
      when Hash, Array
        return nil if seen[obj.object_id]

        seen[obj.object_id] = true
        entries = obj.is_a?(Hash) ? obj.to_a : [nil].product(obj)
        entries.each do |key, value|
          hit = ill_formed_string(key, seen) || ill_formed_string(value, seen)
          return hit if hit
        end
        nil
      end
    end

    # The gate's own rule, as the builder judges it: the BYTES must be
    # UTF-8 whatever the string's declared encoding (a BINARY string is
    # valid Ruby — every byte sequence is — and is still refused when its
    # bytes are not UTF-8). dump_text first: the walk hands the builder
    # that string's bytes, so a text encoding it transcodes is never the
    # offender (one it cannot transcode raised DumpError before the
    # build, and this path is unreachable).
    def ill_formed_utf8?(text)
      bytes = dump_text(text)
      !bytes.ascii_only? && !bytes.dup.force_encoding(Encoding::UTF_8).valid_encoding?
    end

    def place(docs, stack, key)
      v = yield
      if stack.empty?
        docs[-1] = v
      elsif key
        stack.last[key] = v
      else
        stack.last.push(v)
      end
      stack.push(v) if v.is_a?(Array) || v.is_a?(Hash)
      v
    end
  end
end
