# frozen_string_literal: true

module Yeptris
  # Value-stream materialization (TODO.impl/15 phase F): one drain of
  # PRE-CONVERTED typed values from the C side, then a minimal Ruby
  # walk — no per-scalar parsing (the number kernels already ran),
  # key/value pairing rides the entries' is_key bit, anchors arrive
  # as uniform entries decorating the value they bind. The Psych
  # quirks re-decide from tag_id + the raw bytes every entry carries.
  module ValueML
    DOC = 0
    V_NULL = 1
    V_BOOL = 2
    V_INT = 3
    V_FLOAT = 4
    V_STR = 5

  # Psych's integer shape (scalar_scanner): sign optional, no
  # leading zero, '_' / ',' separators only between digits. Beyond
  # int64 the C resolver leaves the scalar a string; Psych
  # materializes Integer (issue #31) — every walk rebuilds it.
  PSYCH_INT_SHAPE = /\A[-+]?(?:0|[1-9](?:[0-9]|,[0-9]|_[0-9])*)\z/.freeze

  # The typed-string conversion law, ONE place: a big-int-shaped
  # string rebuilds to Integer, an implicit-plain ':name' scans to a
  # Symbol (Psych's ScalarScanner; quoted ':x' stays a String).
  # Every str-column conversion rides this — the pair fast path
  # drifted once and handed bignums/symbol-keys through as Strings
  # (audit 2026-10-31). The Symbol arm rides Materializer.resolve_symbol
  # (#1304: the quoted literal form strips its quoting).
  def self.str_to_value(text, typed)
    return text unless typed

    if text.length > 18 && PSYCH_INT_SHAPE.match?(text)
      text.delete(",_").to_i
    elsif text.length > 1 && text.start_with?(":") && !text.start_with?("::")
      ::Yeptris::Materializer.resolve_symbol(text)
    else
      text
    end
  end

  # A quoted-symbol literal's byte fingerprint: the plain text of
  # `:"x y"` / `:'q z'` carries the colon DIRECTLY followed by a
  # quote. A source that contains it may name a quoted symbol, and
  # the C marshal builder names symbols from the raw scalar text —
  # it strips the leading colon but keeps the quotes (engine finding,
  # #1304). The binding refuses the marshal lane for such sources and
  # walks in Ruby, where the strip law lives; when the engine strip
  # lands, the lane reopens by relaxing this one predicate.
  QUOTED_SYMBOL_TEXT = /:(["'])/.freeze

  def self.marshal_lane_ok?(source)
    !QUOTED_SYMBOL_TEXT.match?(source)
  end

    V_TS = 6
    SEQ_OPEN = 7
    MAP_OPEN = 8
    CLOSE = 9
    ALIAS = 10
    ANCHOR = 11

    FIELDS = 7
    VALUE_SIZE = 24
    # kind, tag, is_key, b | off, len | pad4 | payload (INT/FLOAT bits).
    # NATIVE byte order (host memory, never little-endian — s390x).
    UNPACK = ::Yeptris::FFI::VALUE_UNPACK

    module_function

    def load_all(yaml, schema: :compat_11)
      yaml = Yeptris.read_input(yaml)
      yaml = yaml.to_s
      vals_p = ::FFI::MemoryPointer.new(:pointer)
      count_p = ::FFI::MemoryPointer.new(:size_t)
      arena_p = ::FFI::MemoryPointer.new(:pointer)
      alen_p = ::FFI::MemoryPointer.new(:size_t)
      st = FFI.yeptris_value_drain(
        yaml, yaml.bytesize,
        schema == :compat_11 ? FFI::SCHEMA_11_COMPAT : FFI::SCHEMA_12_CORE,
        vals_p, count_p, arena_p, alen_p
      )
      raise ParseError, FFI.last_error_message if st != FFI::OK

      vals = vals_p.read_pointer
      arena = arena_p.read_pointer
      begin
        count = Yeptris::FFI.read_c_size_t(count_p)
        flat = vals.read_bytes(count * VALUE_SIZE).unpack(UNPACK * count)
        arena_bytes = arena.read_bytes(Yeptris::FFI.read_c_size_t(alen_p))
        arena_bytes.force_encoding(Encoding::UTF_8)
        walk(flat, arena_bytes, schema == :compat_11)
      ensure
        FFI.yeptris_value_free(vals, arena)
      end
    end

    # Columnar path (libyeptris > 0.1.1): whole columns unpack in one
    # call each, and the walk indexes tight arrays (no 7-slot stride).
    # Semantics are IDENTICAL to the record walk — the two bodies are
    # maintained in lockstep; field-access shape is the only difference.
    #
    # Ractor boundary (#456): the reads go by the FROZEN layout offsets
    # (FFI::VALUE_COLUMNS_OFFSET), never Struct#[] — ffi's per-layout
    # field cache is written unsynchronized by every Ractor sharing the
    # class-level layout, and a torn slot handed a :pointer query the
    # :count size_t field (read_bytes on an Integer, run 47607340219).
    # get_pointer(offset) wraps a fresh FFI::Pointer per read, so the
    # read_bytes receiver is structurally a Pointer (a NULL column — the
    # zero-entry drain — routes to the NULL singleton, as before). No
    # mutable state crosses a Ractor boundary here: the only shared
    # objects are the immutable layout and the frozen offsets hash.
    def load_all_columns(yaml, schema: :compat_11)
      yaml = Yeptris.read_input(yaml)
      yaml = yaml.to_s
      cols = FFI::ValueColumns.new
      st = FFI.yeptris_value_drain_columns(
        yaml, yaml.bytesize,
        schema == :compat_11 ? FFI::SCHEMA_11_COMPAT : FFI::SCHEMA_12_CORE,
        cols
      )
      raise ParseError, FFI.last_error_message if st != FFI::OK

      begin
        mem = cols.to_ptr
        col_off = FFI::VALUE_COLUMNS_OFFSET
        n = FFI.read_c_size_t(mem)
        kinds = mem.get_pointer(col_off[:kinds]).read_bytes(n).unpack("C*")
        tags = mem.get_pointer(col_off[:tags]).read_bytes(n).unpack("C*")
        ikeys = mem.get_pointer(col_off[:is_keys]).read_bytes(n).unpack("C*")
        bools = mem.get_pointer(col_off[:bools]).read_bytes(n).unpack("C*")
        offs = mem.get_pointer(col_off[:offs]).read_bytes(n * 4)
                  .unpack("#{FFI::NATIVE_U32}*")
        lens = mem.get_pointer(col_off[:lens]).read_bytes(n * 4)
                  .unpack("#{FFI::NATIVE_U32}*")
        pays = mem.get_pointer(col_off[:payloads]).read_bytes(n * 8)
                  .unpack("#{FFI::NATIVE_I64}*")
        arena_bytes = mem.get_pointer(col_off[:arena]).read_bytes(
          FFI.read_c_size_t(mem, col_off[:arena_len])
        )
        arena_bytes.force_encoding(Encoding::UTF_8)
        walk_columns(kinds, tags, ikeys, bools, offs, lens, pays, arena_bytes,
                      schema == :compat_11)
      ensure
        FFI.yeptris_value_free_columns(cols)
      end
    end

    # The Marshal fast path (TODO.restructure/21): the C side emits
    # Ruby Marshal 4.8 bytes; one Marshal.load call (a core-C routine)
    # materializes the whole object graph. ~10x faster than walking
    # the columns in pure Ruby on JSON-shaped input; ~5x on YAML. Falls
    # back to load_all_columns on the constructs the format cannot
    # express (merge keys, timestamps — rare; the record walk handles
    # them). Feature-detected: older libyeptris returns the walk.
    def load_all_marshal(yaml, schema: :compat_11, mode: :first)
      yaml = Yeptris.read_input(yaml)
      yaml = yaml.to_s
      out_p = ::FFI::MemoryPointer.new(:pointer)
      olen_p = ::FFI::MemoryPointer.new(:size_t)
      mode_id = mode == :all ? FFI::MARSHAL_ALL_DOCS : FFI::MARSHAL_FIRST_DOC
      st = FFI.yeptris_marshal(
        yaml, yaml.bytesize,
        schema == :compat_11 ? FFI::SCHEMA_11_COMPAT : FFI::SCHEMA_12_CORE,
        mode_id, out_p, olen_p
      )
      return nil if st == FFI::ERROR_UNSUPPORTED
      raise ParseError, FFI.last_error_message if st != FFI::OK
      buf = out_p.read_pointer
      len = Yeptris::FFI.read_c_size_t(olen_p)
      bytes = buf.read_bytes(len)
      bytes.force_encoding(Encoding::ASCII_8BIT)
      ::Marshal.load(bytes)
    ensure
      FFI.yeptris_marshal_free(buf) if buf && !buf.null?
    end

    def load(yaml, schema: :compat_11)
      docs = load_all(yaml, schema: schema)
      docs.empty? ? nil : docs.first
    end

    # field offsets in the unpacked 7-tuple
    KIND = 0
    TAG = 1
    IS_KEY = 2
    B = 3
    OFF = 4
    LEN = 5
    P64 = 6

    def walk(flat, arena, compat = true)
      docs = []
      stack = []
      anchors = {}
      pending_key = []
      pending_key_tag = []
      pending_anchor = nil
      merge_target = []

      i = 0
      n = flat.length
      while i < n
        kind = flat[i + KIND]
        case kind
        when V_STR
          text = arena.byteslice(flat[i + OFF], flat[i + LEN])
          # implicit-plain ':name' scans to a Symbol (Psych's
          # ScalarScanner); quoted ':x' stays a String
          v = str_to_value(text, flat[i + B] == 1)
          if pending_anchor
            anchors[pending_anchor] = v
            pending_anchor = nil
          end
          slot(docs, stack, pending_key, pending_key_tag, v, merge_target, flat[i + IS_KEY], flat[i + TAG])
        when V_INT
          v = flat[i + P64]
          if pending_anchor
            anchors[pending_anchor] = v
            pending_anchor = nil
          end
          slot(docs, stack, pending_key, pending_key_tag, v, merge_target, flat[i + IS_KEY], flat[i + TAG])
        when V_FLOAT
          text = arena.byteslice(flat[i + OFF], flat[i + LEN])
          # Psych's float grammar requires the dot (or an inf/nan
          # word, or sexagesimal ':') — exponent-only forms are
          # Strings even when the compat tag says FLOAT
          v = if !compat || text.include?(".") || text.include?(":") || text.start_with?(".")
                [flat[i + P64]].pack(::Yeptris::FFI::NATIVE_I64).unpack1(::Yeptris::FFI::NATIVE_F64)
              else
                text
              end
          if pending_anchor
            anchors[pending_anchor] = v
            pending_anchor = nil
          end
          slot(docs, stack, pending_key, pending_key_tag, v, merge_target, flat[i + IS_KEY], flat[i + TAG])
        when V_BOOL
          text = arena.byteslice(flat[i + OFF], flat[i + LEN])
          # Psych quirk: single-char y/n stay Strings
          v = text.length == 1 ? text : flat[i + B] == 1
          if pending_anchor
            anchors[pending_anchor] = v
            pending_anchor = nil
          end
          slot(docs, stack, pending_key, pending_key_tag, v, merge_target, flat[i + IS_KEY], flat[i + TAG])
        when V_NULL
          # the pending anchor binds to the null (an anchored empty
          # scalar) — without this it would leak onto the next value
          if pending_anchor
            anchors[pending_anchor] = nil
            pending_anchor = nil
          end
          slot(docs, stack, pending_key, pending_key_tag, nil, merge_target, flat[i + IS_KEY], flat[i + TAG])
        when V_TS
          v = Materializer.parse_timestamp(arena.byteslice(flat[i + OFF], flat[i + LEN]))
          if pending_anchor
            anchors[pending_anchor] = v
            pending_anchor = nil
          end
          slot(docs, stack, pending_key, pending_key_tag, v, merge_target, flat[i + IS_KEY], flat[i + TAG])
        when MAP_OPEN
          h = {}
          if pending_anchor
            anchors[pending_anchor] = h
            pending_anchor = nil
          end
          merge_target.push(slot(docs, stack, pending_key, pending_key_tag, h, merge_target,
                                 flat[i + IS_KEY], flat[i + TAG]))
          stack.push(h)
          pending_key.push(nil)
          pending_key_tag.push(nil)
        when SEQ_OPEN
          a = []
          if pending_anchor
            anchors[pending_anchor] = a
            pending_anchor = nil
          end
          merge_target.push(slot(docs, stack, pending_key, pending_key_tag, a, merge_target,
                                 flat[i + IS_KEY], flat[i + TAG]))
          stack.push(a)
          pending_key.push(nil)
          pending_key_tag.push(nil)
        when CLOSE
          closed = stack.pop
          pending_key.pop
          pending_key_tag.pop
          target = merge_target.pop
          if target
            if closed.is_a?(Hash) || (closed.is_a?(Array) && closed.all? { |e| e.is_a?(Hash) })
              Materializer.merge_into(target, closed)
            else
              target["<<"] = closed # Psych keeps non-mergeable merge values literally
            end
          end
        when DOC
          docs.push(nil)
        when ALIAS
          v = anchors[arena.byteslice(flat[i + OFF], flat[i + LEN])]
          slot(docs, stack, pending_key, pending_key_tag, v, merge_target, flat[i + IS_KEY], flat[i + TAG])
        when ANCHOR
          pending_anchor = arena.byteslice(flat[i + OFF], flat[i + LEN])
        end
        i += FIELDS
      end
      docs
    end

    # The columnar twin of walk above (lockstep: same semantics, same
    # order; fields come from tight per-kind arrays, stride 1).
    def walk_columns(kinds, tags, ikeys, bools, offs, lens, pays, arena, compat = true)
      docs = []
      stack = []
      anchors = {}
      pending_key = []
      pending_key_tag = []
      pending_anchor = nil
      merge_target = []

      i = 0
      n = kinds.length
      while i < n
        # the dominant shape: a str:str pair inside one map — place
        # both directly, same conversions as the STR arm (the ':sym'
        # scan rides is_key's text; anchors/merges fall through)
        if kinds[i] == V_STR && ikeys[i] == 1 && i + 1 < n &&
           kinds[i + 1] == V_STR && ikeys[i + 1] == 0 &&
           pending_anchor.nil? && !stack.empty? && stack.last.is_a?(Hash)
          kt = arena.byteslice(offs[i], lens[i])
          if kt != "<<"
            key = str_to_value(kt, bools[i] == 1)
            vt = arena.byteslice(offs[i + 1], lens[i + 1])
            stack.last[key] = str_to_value(vt, bools[i + 1] == 1)
            i += 2
            next
          end
        end
        case kinds[i]
        when V_STR
          text = arena.byteslice(offs[i], lens[i])
          v = str_to_value(text, bools[i] == 1)
          if pending_anchor
            anchors[pending_anchor] = v
            pending_anchor = nil
          end
          # inline the dominant placement (Hash parent, value slot,
          # non-merge key): a slot() call per pair was measurable
          if !stack.empty?
            parent = stack.last
            if parent.is_a?(Hash) && ikeys[i] == 0 && (k = pending_key[-1]) && k != "<<"
              parent[k] = v
              pending_key[-1] = nil
            else
              slot(docs, stack, pending_key, pending_key_tag, v, merge_target, ikeys[i], tags[i])
            end
          else
            docs[-1] = v
          end
        when V_INT
          v = pays[i]
          if pending_anchor
            anchors[pending_anchor] = v
            pending_anchor = nil
          end
          if !stack.empty?
            parent = stack.last
            if parent.is_a?(Hash) && ikeys[i] == 0 && (k = pending_key[-1]) && k != "<<"
              parent[k] = v
              pending_key[-1] = nil
            else
              slot(docs, stack, pending_key, pending_key_tag, v, merge_target, ikeys[i], tags[i])
            end
          else
            docs[-1] = v
          end
        when V_FLOAT
          text = arena.byteslice(offs[i], lens[i])
          v = if !compat || text.include?(".") || text.include?(":") || text.start_with?(".")
                [pays[i]].pack(::Yeptris::FFI::NATIVE_I64).unpack1(::Yeptris::FFI::NATIVE_F64)
              else
                text
              end
          if pending_anchor
            anchors[pending_anchor] = v
            pending_anchor = nil
          end
          slot(docs, stack, pending_key, pending_key_tag, v, merge_target, ikeys[i], tags[i])
        when V_BOOL
          text = arena.byteslice(offs[i], lens[i])
          v = text.length == 1 ? text : bools[i] == 1
          if pending_anchor
            anchors[pending_anchor] = v
            pending_anchor = nil
          end
          slot(docs, stack, pending_key, pending_key_tag, v, merge_target, ikeys[i], tags[i])
        when V_NULL
          if pending_anchor
            anchors[pending_anchor] = nil
            pending_anchor = nil
          end
          slot(docs, stack, pending_key, pending_key_tag, nil, merge_target, ikeys[i], tags[i])
        when V_TS
          v = Materializer.parse_timestamp(arena.byteslice(offs[i], lens[i]))
          if pending_anchor
            anchors[pending_anchor] = v
            pending_anchor = nil
          end
          slot(docs, stack, pending_key, pending_key_tag, v, merge_target, ikeys[i], tags[i])
        when MAP_OPEN
          h = {}
          if pending_anchor
            anchors[pending_anchor] = h
            pending_anchor = nil
          end
          merge_target.push(slot(docs, stack, pending_key, pending_key_tag, h, merge_target,
                                 ikeys[i], tags[i]))
          stack.push(h)
          pending_key.push(nil)
          pending_key_tag.push(nil)
        when SEQ_OPEN
          a = []
          if pending_anchor
            anchors[pending_anchor] = a
            pending_anchor = nil
          end
          merge_target.push(slot(docs, stack, pending_key, pending_key_tag, a, merge_target,
                                 ikeys[i], tags[i]))
          stack.push(a)
          pending_key.push(nil)
          pending_key_tag.push(nil)
        when CLOSE
          closed = stack.pop
          pending_key.pop
          pending_key_tag.pop
          target = merge_target.pop
          if target
            if closed.is_a?(Hash) || (closed.is_a?(Array) && closed.all? { |e| e.is_a?(Hash) })
              Materializer.merge_into(target, closed)
            else
              target["<<"] = closed # Psych keeps non-mergeable merge values literally
            end
          end
        when DOC
          docs.push(nil)
        when ALIAS
          v = anchors[arena.byteslice(offs[i], lens[i])]
          slot(docs, stack, pending_key, pending_key_tag, v, merge_target, ikeys[i], tags[i])
        when ANCHOR
          pending_anchor = arena.byteslice(offs[i], lens[i])
        end
        i += 1
      end
      docs
    end

    # Places a completed value: document root, sequence entry, or a
    # map's key (is_key) / value (completing the pending pair).
    # Returns the merge TARGET when the value is a still-empty
    # container placed under a '<<' key — the open-site caller pushes
    # it so the matching CLOSE merges into it (an inline map's
    # contents arrive after its open); scalar merges apply now.
    def slot(docs, stack, pending_key, pending_key_tag, v, _merge_target, is_key, tag)
      if stack.empty?
        docs[-1] = v
        return nil
      end
      parent = stack.last
      if parent.is_a?(Array)
        parent.push(v)
        return nil
      end
      if is_key == 1
        pending_key[-1] = v
        pending_key_tag[-1] = tag
        return nil
      end
      key = pending_key[-1]
      pending_key[-1] = nil
      if key == "<<" && pending_key_tag[-1] == 9 # TAG_MERGE
        if (v.is_a?(Hash) || v.is_a?(Array)) && v.empty?
          parent # deferred: contents arrive after the open
        elsif v.is_a?(Hash) || (v.is_a?(Array) && v.all? { |e| e.is_a?(Hash) })
          Materializer.merge_into(parent, v)
          nil
        else
          parent["<<"] = v # Psych keeps non-mergeable merge values literally
          nil
        end
      else
        parent[key] = v
        nil
      end
    end
  end
end
