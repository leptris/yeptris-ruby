# frozen_string_literal: true

require "date"
require "time"

module Yeptris
  # Recorder-driven Ruby materialization (TODO.impl/15 phase B).
  #
  # One bulk drain: the record array and string arena are read in two
  # calls, then a pure-Ruby stack machine walks fixed-layout records —
  # the FFI tax is O(chunks), never O(events). The DOM-walk
  # materializer (Node#to_ruby) stays for node-based use; this is the
  # Yeptris::YAML fast path.
  class Materializer
    RECORD_SIZE = 44 # YeptrisEventRecord layout (events.h, ABI-pinned;
                     # #179 added end_line/end_col in the 0.6.19 window)
    FIELDS = 14      # unpacked values per record
    RECORD_UNPACK = ::Yeptris::FFI::EVENT_RECORD_UNPACK # type/style/flags/tag_id, line..tag_len

    STREAM_START = 1
    STREAM_END = 2
    DOCUMENT_START = 3
    DOCUMENT_END = 4
    SEQUENCE_START = 5
    SEQUENCE_END = 6
    MAPPING_START = 7
    MAPPING_END = 8
    SCALAR = 9
    ALIAS = 10

    EF_IMPLICIT = 1 << 2
    STYLE_PLAIN = 1

    # YeptrisTagId values (resolve.h; FFI mirrors them)
    TAG_STR = Yeptris::FFI::TAG_STR
    TAG_INT = Yeptris::FFI::TAG_INT
    TAG_FLOAT = Yeptris::FFI::TAG_FLOAT
    TAG_BOOL = Yeptris::FFI::TAG_BOOL
    TAG_NULL = Yeptris::FFI::TAG_NULL
    TAG_TIMESTAMP = Yeptris::FFI::TAG_TIMESTAMP
  TAG_BINARY = Yeptris::FFI::TAG_BINARY
    TAG_MERGE = 9 # YEPTRIS_TAG_MERGE (resolve.h): a plain '<<' key

    INF_WORDS = {
      ".inf" => Float::INFINITY, ".Inf" => Float::INFINITY, ".INF" => Float::INFINITY,
      "+.inf" => Float::INFINITY, "+.Inf" => Float::INFINITY, "+.INF" => Float::INFINITY,
      "-.inf" => -Float::INFINITY, "-.Inf" => -Float::INFINITY, "-.INF" => -Float::INFINITY,
      ".nan" => Float::NAN, ".NaN" => Float::NAN, ".NAN" => Float::NAN,
    }.freeze
    SEXAGESIMAL_INT = /\A[-+]?[1-9][0-9_]*(:[0-5]?[0-9])+\z/
    SEXAGESIMAL_FLOAT = /\A[-+]?[0-9][0-9_]*(:[0-5]?[0-9])+:[0-5]?[0-9]\.[0-9_]*\z/

    # Psych's quoted-symbol capture (scalar_scanner tokenize, the /^:/
    # arm): /^:(["'])(.*)\1/ — a QUOTED symbol literal names the
    # UNQUOTED string; the quotes are the scanner's, not the name's
    # (#1304 — the plain-text strip rode every face as :"\"x y\"").
    # Escapes do not decode: the literal is a plain scalar, so the
    # inner text is captured byte for byte. Greedy .* + the backref —
    # psych's own spelling, no end anchor.
    QUOTED_SYMBOL = /\A:(["'])(.*)\1/

    class << self
      # The scalar→Symbol name law, ONE place: the quoted literal form
      # (:"x y" / :'q z') strips the quoting before resolution; the
      # bare form strips only the leading colon. Every materialization
      # face rides this — the record walk (scan_by_tag), the columns
      # walk (str_to_value) and the DOM walk (symbolize). The callers
      # keep the ":":  guard (plain-colon-only, :: stays a String).
      def resolve_symbol(text)
        m = QUOTED_SYMBOL.match(text)
        return m[2].sub(/\A:/, "").to_sym if m

        text[1..].to_sym
      end
      # First document of the stream, or nil when the stream is empty.
      def load(yaml, schema: :compat_11)
        docs = load_stream(yaml, schema: schema)
        docs.empty? ? nil : docs.first
      end

      # Every document in the stream, in order.
      def load_stream(yaml, schema: :compat_11)
        new(schema: schema).materialize(yaml)
      end

      # The shared drain seam: one parse, records + arena read once,
      # ONE unpack into a flat Integer array (12 fields per record:
      # type style flags tag_id line col v_off v_len a_off a_len
      # t_off t_len). Both consumers ride it — the stack machine
      # (materialize) and the Psych::Parser dispatch loop.
      def drain(yaml, schema: :compat_11)
        rec = Yeptris::FFI.yeptris_recorder_new_ex(
          schema == :compat_11 ? Yeptris::FFI::SCHEMA_11_COMPAT : Yeptris::FFI::SCHEMA_12_CORE
        )
        begin
          status = Yeptris::FFI.yeptris_recorder_feed(rec, yaml, yaml.bytesize, 1)
          if status != Yeptris::FFI::OK
            raise Yeptris::ParseError,
                  "parse failed: #{Yeptris::FFI.last_error_message}"
          end
          count_p = ::FFI::MemoryPointer.new(:size_t)
          records = Yeptris::FFI.yeptris_recorder_records(rec, count_p)
          count = Yeptris::FFI.read_c_size_t(count_p)
          arena_len = ::FFI::MemoryPointer.new(:size_t)
          arena_ptr = Yeptris::FFI.yeptris_recorder_arena(rec, arena_len)
          arena_len_v = Yeptris::FFI.read_c_size_t(arena_len)
          arena = arena_ptr.null? || arena_len_v.zero? ? +"" : arena_ptr.read_bytes(arena_len_v)
          flat = records.read_bytes(count * RECORD_SIZE)
                     .unpack(RECORD_UNPACK * count)
          [flat, arena]
        ensure
          Yeptris::FFI.yeptris_recorder_free(rec)
        end
      end

      # The Ruby value of a scalar per schema — the ScalarScanner rule
      # set, spec-verified against Psych case by case. Only implicit
      # PLAIN scalars scan; quoting is the escape hatch.
      # The record's tag_id IS the resolver's verdict (the typing
      # SSOT): conversion by tag, Kernel#Integer/Float for the bytes —
      # no host-side grammar. Two Psych-quirk overrides where Psych's
      # scanner disagrees with the 1.1 resolver: single-char y/Y/n/N
      # are STRINGS in Psych (libyaml says bool), and values the
      # resolver tagged INT but Kernel rejects (mixed forms) fall back
      # through sexagesimal to String.
      PSYCH_TRUE = %w[y yes true on].freeze

      # '<<' merge: existing keys win; sequences merge in order.
      # Shared by the record walk and the value-stream walk.
      def merge_into(map, obj)
        case obj
        when Hash
          obj.each { |k, v| map[k] = v unless map.key?(k) }
        when Array
          obj.each { |e| merge_into(map, e) if e.is_a?(Hash) }
        end
      end

      def parse_timestamp(v)
        # stdlib scalar_scanner: date-only strings parse with
        # strptime('%F', Date::GREGORIAN) — the PROLEPTIC calendar —
        # not Date.parse's default ITALY reform (a 1582 cycle fails
        # the ported test_julian_date otherwise)
        return ::Date.strptime(v, "%F", ::Date::GREGORIAN) unless v.match?(/[Tt ]\d/)

        # stdlib scalar_scanner's parse_time, verbatim arithmetic:
        # Time.xmlschema REJECTS the short offsets psych accepts
        # ("2001-12-14 21:59:43 -5" — psych's zone is [-+]\d+(:\d\d)?),
        # so a tagged timestamp must not ride xmlschema's zone
        # grammar; the offset is applied by hand exactly as psych
        # does, and a NAIVE timestamp (no zone, no Z) is read as a
        # UTC instant in the local zone (klass.at in psych — one
        # wall-clock hour off from reading it as local time; pinned
        # by spec against Psych.unsafe_load across tz shapes)
        date, time = v.split(/[Tt]|\s+/, 2)
        (yy, m, dd) = date.match(/^(-?\d{4})-(\d{1,2})-(\d{1,2})/).captures.map(&:to_i)
        md = time.match(/(\d+:\d+:\d+)(?:\.(\d*))?\s*(Z|[-+]\d+(:\d\d)?)?/)
        (hh, mm, ss) = md[1].split(":").map(&:to_i)
        us = (md[2] ? Rational("0.#{md[2]}") : 0) * 1_000_000

        t = ::Time.utc(yy, m, dd, hh, mm, ss, us)
        return t if md[3] == "Z"
        return t.getlocal unless md[3]

        tz = md[3].match(/^([+-]?\d{1,2}):?(\d{1,2})?$/)[1..].compact.map { |d| Integer(d, 10) }
        offset = tz.first * 3600
        offset += (offset.negative? ? -1 : 1) * ((tz[1] || 0) * 60)
        ::Time.new(yy, m, dd, hh, mm, ss + Rational(us, 1_000_000), offset)
      rescue ArgumentError, NoMethodError
        v
      end

      def scan_by_tag(value, tag_id, implicit)
        case tag_id
        when TAG_STR
          return value unless implicit

          value.start_with?(":") && !value.start_with?("::") &&
            value.length > 1 ? resolve_symbol(value) : value
        when TAG_NULL then nil
        when TAG_BOOL
          return value if value.length == 1 # Psych: "y"/"n" stay Strings

          PSYCH_TRUE.include?(value.downcase)
        when TAG_INT
          int_or_string(value)
        when TAG_FLOAT
          float_or_string(value)
        when TAG_TIMESTAMP
          parse_timestamp(value)
        when TAG_BINARY
          value.unpack1("m") # psych to_ruby: !binary -> decode64, ASCII-8BIT (#168)
        else
          value
        end
      end

      def int_or_string(value)
        Integer(value.tr("_", ""))
      rescue ArgumentError
        # the resolver said INT but Kernel disagrees (mixed form):
        # sexagesimal or back to String
        return sexagesimal(value) if SEXAGESIMAL_INT.match?(value) ||
                                     SEXAGESIMAL_FLOAT.match?(value)

        value
      end

      def float_or_string(value)
        return INF_WORDS[value] if INF_WORDS.key?(value)
        return value unless value.include?(".")

        # Psych's FLOAT: the exponent carries a mandatory sign —
        # "1e3" and "1.5e3" are Strings (resolver quirk override)
        return value if /[eE][^+-]/.match?(value)

        Float(value.tr("_", ""))
      rescue ArgumentError
        return sexagesimal(value) if SEXAGESIMAL_FLOAT.match?(value)

        value
      end

      private

      # Psych's scanner IS Kernel#Integer on the plain digits: Ruby
      # reads leading-zero strings as octal, rejects "018", takes
      # 0x/0b/bases — verified case by case against Psych.
      def sexagesimal(v)
        is_float = v.include?(".")
        total = 0
        v.split(":").each_with_index do |n, e|
          total += (is_float ? n.to_f : n.to_i) * (60**(e - 2).abs)
        end
        total
      end


    end

    def initialize(schema: :compat_11)
      @schema = schema
    end

    def materialize(yaml)
      yaml = Yeptris.read_input(yaml)
      yaml = yaml.to_s
      flat, arena = Materializer.drain(yaml, schema: @schema)
      walk(flat, arena)
    end

    # The compositional seam for hosts that need the records BEFORE the
    # build (the #862 facade gate: one drain feeds the permission check
    # AND the materialization — no per-node FFI, no second parse).
    # Arguments are exactly what Materializer.drain returns.
    def materialize_records(flat, arena)
      walk(flat, arena)
    end

    private

    # The stack machine: containers on a stack, a pending-key slot per
    # open mapping, anchors by name (first definition wins; an alias
    # yields the SAME Ruby object — identity preserved). Merge keys
    # (<<) resolve inline: existing keys win, sequences merge in
    # order — Psych load-time semantics.
    #
    # flat: one Integer per unpack field, 14 per record (RECORD_UNPACK
    # = C4I10): 0 type, 1 style, 2 flags, 3 tag_id, 4 line, 5 col,
    # 6 end_line, 7 end_col (#179), 8 value_off, 9 value_len,
    # 10 anchor_off, 11 anchor_len, 12 tag_off, 13 tag_len.
    def walk(flat, arena)
      docs = []
      stack = []
      anchors = {}
      pending_key = []
      pending_key_merge = []
      # per open container: the map to merge into when this container
      # closes (inline `<<:` values), nil otherwise
      merge_target = []

      # the arena is UTF-8 by construction (validated at parse), so
      # forcing its encoding ONCE makes every slice UTF-8 for free —
      # no per-scalar force_encoding. The record offsets are BYTES:
      # slice with byteslice, never String#[] — on a UTF-8 String that
      # counts characters and drifts after the first multibyte char
      # (#1359)
      arena.force_encoding(Encoding::UTF_8)
      # (each_slice DESTRUCTURING measured SLOWER than plain indexing
      # here: it allocates a 12-slot Array per record. Index away.)
      i = 0
      n = flat.length
      while i < n
        type = flat[i]
        case type
        when SCALAR
          # a plain, resolver-tagged '<<' (TAG_MERGE) merges; a
          # QUOTED '<<' is a literal key — Psych merges on the tag,
          # not the text
          tag_id = flat[i + 3]
          v = Materializer.scan_by_tag(
            arena.byteslice(flat[i + 8], flat[i + 9]), tag_id, (flat[i + 2] & EF_IMPLICIT) != 0
          )
          # !ruby/symbol (#258): the tag TEXT (not the resolver tag_id)
          # decides — psych deserializes the scalar to a Symbol, the
          # same arm the DOM walk carries (Node#scalar_to_ruby)
          tl = flat[i + 13]
          if tl != 0
            t = arena.byteslice(flat[i + 12], tl)
            v = v.to_sym if t == "!ruby/symbol" || t == "tag:ruby.yaml.org,2002:symbol"
          end
          l = flat[i + 11]
          anchors[arena.byteslice(flat[i + 10], l)] = v if l != 0
          # place(): the scalar fast path inlined — the overwhelming
          # majority of events land here
          if stack.empty?
            docs[-1] = v
          else
            parent = stack.last
            if parent.is_a?(Hash)
              if (key = pending_key[-1]).nil?
                pending_key[-1] = v
                pending_key_merge[-1] = flat[i + 3] == TAG_MERGE
              else
                pending_key[-1] = nil
                if pending_key_merge[-1]
                  Materializer.merge_into(parent, v)
                else
                  parent[key] = v
                end
              end
            else
              parent.push(v)
            end
          end
        when MAPPING_START
          h = {}
          l = flat[i + 11]
          anchors[arena.byteslice(flat[i + 10], l)] = h if l != 0
          merge_target.push(place(docs, stack, pending_key, pending_key_merge, h))
          stack.push(h)
          pending_key.push(nil)
          pending_key_merge.push(nil)
        when SEQUENCE_START
          a = []
          l = flat[i + 11]
          anchors[arena.byteslice(flat[i + 10], l)] = a if l != 0
          merge_target.push(place(docs, stack, pending_key, pending_key_merge, a))
          stack.push(a)
          pending_key.push(nil)
          pending_key_merge.push(nil)
        when ALIAS
          name = arena.byteslice(flat[i + 8], flat[i + 9])
          # the engine DOM parse's spelling, with the record's own
          # location — the ONE undefined-anchor phrase every face
          # raises (the facade's AnchorNotDefined lift matches on it)
          raise Yeptris::ParseError,
                "alias references an undefined anchor at line #{flat[i + 4]}, " \
                "column #{flat[i + 5]}: #{name.inspect}" unless anchors.key?(name)

          place(docs, stack, pending_key, pending_key_merge, anchors[name])
        when MAPPING_END, SEQUENCE_END
          done = stack.pop
          pending_key.pop
          pending_key_merge.pop
          target = merge_target.pop
          Materializer.merge_into(target, done) if target
        when DOCUMENT_START
          # anchors are per-document (the engine memo law; PyYAML's
          # composer resets per document): a later document's alias
          # must not resolve into an earlier one's name
          anchors.clear
          docs.push(nil)
        end
        i += FIELDS
      end
      docs
    end

    # Attaches obj: as the current document's root when nothing is
    # open, as a sequence entry, or as the pending mapping key/value.
    # Returns the merge TARGET when obj is a container placed under a
    # "<<" key — the caller defers the merge to the container's END
    # (an inline map's contents arrive after its start event); scalar
    # and alias merges apply immediately.
    def place(docs, stack, pending_key, pending_key_merge, obj)
      if stack.empty?
        docs[-1] = obj
        return nil
      end
      parent = stack.last
      if parent.is_a?(Hash)
        if pending_key.last.nil?
          pending_key[-1] = obj
          pending_key_merge[-1] = false
          return nil
        end
        key = pending_key.last
        pending_key[-1] = nil
        if pending_key_merge[-1]
          Materializer.merge_into(parent, obj)
          parent
        else
          parent[key] = obj
          nil
        end
      else # Array
        parent.push(obj)
        nil
      end
    end

  end
end
