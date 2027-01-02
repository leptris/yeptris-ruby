# frozen_string_literal: true

require "yeptris"

module Yeptris
  module JSON
    # The public columnar tape face (engine tape.h; yeptris-ruby#411):
    # ONE fused strict parse per document, records exposed as typed
    # columns — no Ruby tree materializes. {Yeptris::JSON.load} rides
    # this engine internally; the face hands the columnar data to the
    # caller (the simdjson-class shape the C users and the rs/ts
    # siblings share).
    #
    #     tape = Yeptris::JSON::Tape.parse('{"a":[1,2],"b":"x"}')
    #     tape.kinds   # => [:map_open, :str, :seq_open, :int, :int, :close, :str, :close]
    #     tape.value(i) # => the record's scalar (nil for structure)
    #
    # The spans borrow the caller's bytes: the tape retains the source
    # string (the borrow law), and #value/#kinds answer plain Ruby.
    # #free releases the engine's block; a tape left to GC still
    # frees (the Document finalizer pattern).
    class Tape
      # Shared between the instance and its GC finalizer (Procs close
      # over variables by reference — the Document pattern).
      Freed = Struct.new(:flag)

      # tape.h's record kinds (the kinds column), ABI-pinned.
      RECORD_KINDS = {
        0 => :doc, 1 => :null, 2 => :true, 3 => :false,
        4 => :int, 5 => :float, 6 => :str,
        7 => :seq_open, 8 => :map_open, 9 => :close,
        10 => :num, # the lenient route's deferred number
      }.freeze
      private_constant :RECORD_KINDS

      SPAN_KINDS = %i[int float str num].freeze
      private_constant :SPAN_KINDS

      # Raised when a deferred (lenient) number span fails the
      # convert pass, or an INT span exceeds int64.
      class Error < ::Yeptris::JSON::Error; end

      # Parses strict JSON (or, with +lenient:+, the deferred-number
      # route whose structural checks run at parse and the NUMBER
      # grammar defers to materialize). Raises
      # {Yeptris::JSON::ParseError} with the engine's detail.
      def self.parse(json, lenient: false)
        src = ::Yeptris.read_input(json).to_s
        tape = ::Yeptris::FFI::JsonTape.new
        rc = lenient ? ::Yeptris::FFI.yeptris_parse_json_tape_lenient(src, src.bytesize, tape)
                     : ::Yeptris::FFI.yeptris_parse_json_tape(src, src.bytesize, tape)
        raise ::Yeptris::JSON::ParseError,
              ::Yeptris::FFI.last_error_message unless rc == ::Yeptris::FFI::OK

        # the columns-lazy law (tape.h): the lenient route stores the
        # interleaved records as primary; consumers reading the
        # column pointers materialize them once first
        unless ::Yeptris::FFI.yeptris_tape_columns(tape.to_ptr).zero?
          ::Yeptris::FFI.yeptris_tape_free(tape.to_ptr)
          raise Error, "yeptris: tape column materialization failed"
        end

        new(src, tape, Freed.new(false))
      end

      # @api private — minted by .parse
      def initialize(src, tape, freed)
        # the spans borrow the source: retain it or every later span
        # read points at collected memory (the Document @source law)
        @source = src
        @tape = tape
        @c_ptr = tape
        @freed = freed
        # Ractor boundary (#460): the tape struct's field reads go by
        # the FROZEN layout offsets (FFI::JSON_TAPE_OFFSET), never
        # Struct#[] — ffi's per-layout field cache is written
        # unsynchronized by every Ractor sharing the class-level
        # layout; a boot whose tape-field symbols collide hands a
        # :pointer query another field's StructField (read_bytes on an
        # Integer, force_encoding on nil, wrong-column bytes). The
        # memory pointer and the frozen hash are immutable; nothing
        # mutable crosses a Ractor boundary.
        @mem = tape.to_ptr
        @off = ::Yeptris::FFI::JSON_TAPE_OFFSET
        # #460: main-Ractor-only backstop (MRI's finalizer table
        # desyncs under parallel-Ractor define/undefine: the tape pin
        # aborted ruby 3.4.13 with "FL_FINALIZE flag is set, but
        # finalizers are not found"). A tape created inside a Ractor
        # is caller-owned — #free is required.
        Yeptris.define_gc_finalizer(self, self.class.finalize(tape.to_ptr, freed))
      end

      def self.finalize(ptr, freed)
        proc do
          next if freed.flag

          freed.flag = true
          ::Yeptris::FFI.yeptris_tape_free(ptr)
        end
      end

      # The record count (one record per token; the :doc boundary
      # record leads).
      def count
        ensure_alive!
        ::Yeptris::FFI.read_c_size_t(@mem, @off[:count])
      end
      alias size count

      # yeptris#1931 (the Ractor memo audit): every memo ivar below
      # and in Columns — @kinds, @offs, @lens, the convert caches — is
      # per-OBJECT state of this tape, and the tape belongs to the
      # Ractor that parsed it: a worker Ractor's first read writes its
      # own object's ivar, never a class or module ivar. The laziness
      # is the columns-lazy law (tape.h): nothing is materialized
      # until a consumer asks for the column. The class-level rule is
      # enforced by spec/ractor_ivar_guard_spec.rb.
      # Every record's kind, as symbols (tape.h's record kinds).
      def kinds
        ensure_alive!
        @kinds ||= @mem.get_pointer(@off[:kinds]).read_bytes(count).unpack("C*")
                                 .map { |k| RECORD_KINDS.fetch(k, k) }
      end

      # The record's source span as [offset, length] into the parsed
      # bytes (INT/FLOAT/STR/NUM records; nil for the others —
      # container records carry LINKS in the offset, read those with
      # #match).
      def span(i)
        ensure_alive!
        return nil unless SPAN_KINDS.include?(kinds[i])

        [offs[i], lens[i]]
      end

      # The record's scalar value materialized: nil / true / false,
      # Integer, Float, decoded String. Structure records (:doc,
      # opens, :close) answer nil. NUM records that fail the convert
      # pass and int64-overflowing INT spans raise {Error}.
      def value(i)
        ensure_alive!
        case kinds[i]
        when :null then nil
        when :true then true
        when :false then false
        when :int, :float, :num then number(i)
        when :str then ::Yeptris::JSON.decode_span(@source, offs[i], lens[i])
        else nil # :doc and the container structure
        end
      end

      # The container link: SEQ_OPEN/MAP_OPEN answer the index of the
      # matching CLOSE; CLOSE answers its matching OPEN. nil elsewhere.
      def match(i)
        ensure_alive!
        k = kinds[i]
        return nil unless %i[seq_open map_open close].include?(k)

        offs[i]
      end

      def free
        return if @freed.flag

        @freed.flag = true
        Yeptris.undefine_gc_finalizer(self)
        ::Yeptris::FFI.yeptris_tape_free(@tape.to_ptr)
        nil
      end

      def freed?
        @freed.flag
      end

      # Applies a compiled {Yeptris::Plan} to this tape in one C pass
      # (the tape leg of the plan walk): typed columns, no per-record
      # host dispatch.
      def plan_walk(plan)
        ::Yeptris::Plan.walk_tape(self, plan)
      end

      # The bulk column face (yeptris-ruby#445 — the js/rust lanes'
      # `columns()` shape): ONE read per column. The same Columns
      # object is returned on every call (the reads memoize).
      def columns
        ensure_alive!
        @columns ||= Columns.new(self)
      end

      # @api private — the raw FFI struct (Plan's tape-leg reader)
      attr_reader :c_ptr

      # @api private — the retained source (Plan's tape-leg reader
      # decodes string columns from it)
      attr_reader :source

      # The bulk columns of a live tape (reached through {Tape#columns}).
      # The *bytes readers are the zero-copy shape — one bulk read each,
      # native (host-order) u32 for offs/lens — and the typed Arrays build on
      # them. With the native materializer loaded the typed columns
      # materialize in ONE C call each (the strings decode in C); without
      # it the same reads happen here (identical results, slower).
      #
      #     cols = Yeptris::JSON::Tape.parse(json).columns
      #     cols.count   # => the record count (record 0 is :doc)
      #     cols.kinds   # => the kinds column as the record kind codes
      #     cols.offs    # => the offsets column (spans; container links)
      #     cols.lens    # => the lengths column
      #     cols.ints    # => every :int record's Integer, in record order
      #     cols.floats  # => every :float record's Float, in record order
      #     cols.strs    # => every :str record's decoded String, in record order
      #
      # ints/floats cover the strict route's :int/:float records; the
      # lenient route's deferred :num records classify per record
      # through {Tape#value} and are not part of these columns.
      class Columns
        # Set when the bundle carries the C-side column reads.
        NATIVE = (::Yeptris::Native.const_defined?(:TAPE_COLUMNS, false) rescue false)

        # @api private — minted by Tape#columns
        def initialize(tape)
          @tape = tape
          @c = tape.c_ptr
          # Ractor boundary (#460): frozen-offset reads only — see
          # Tape#initialize; @count comes from the same contract.
          @mem = @c.to_ptr
          @off = ::Yeptris::FFI::JSON_TAPE_OFFSET
          @source = tape.source
          @count = tape.count
        end

        # The record count.
        def count
          ensure_alive!
          @count
        end
        alias size count

        # The kinds column's bytes (one per record) — ONE bulk read,
        # zero-copy: a BINARY String of +count+ bytes.
        def kinds_bytes
          ensure_alive!
          @kinds_bytes ||= @mem.get_pointer(@off[:kinds]).read_bytes(@count)
        end

        # The offsets column's bytes — ONE bulk read: +count+ native u32.
        def offs_bytes
          ensure_alive!
          @offs_bytes ||= @mem.get_pointer(@off[:offs]).read_bytes(@count * 4)
        end

        # The lengths column's bytes — ONE bulk read: +count+ native u32.
        def lens_bytes
          ensure_alive!
          @lens_bytes ||= @mem.get_pointer(@off[:lens]).read_bytes(@count * 4)
        end

        # The kinds column as the record kind codes (Integer; 0 = :doc
        # … 9 = :close — Tape::RECORD_KINDS' keys).
        def kinds
          @kinds ||= kinds_bytes.unpack("C*")
        end

        # The offsets column (span starts; container links).
        def offs
          @offs ||= offs_bytes.unpack("#{::Yeptris::FFI::NATIVE_U32}*")
        end

        # The lengths column (span lengths).
        def lens
          @lens ||= lens_bytes.unpack("#{::Yeptris::FFI::NATIVE_U32}*")
        end

        # Every :int record's Integer, in record order (exact Bignums —
        # spans beyond int64 rebuild from their text, JSON.parse parity).
        def ints
          @ints ||= begin
            ensure_alive!
            if native_fast_path?
              ::Yeptris::Native.tape_ints(@c.to_ptr.address)
            else
              ruby_numbers
              @ints
            end
          end
        end

        # Every :float record's Float, in record order.
        def floats
          @floats ||= begin
            ensure_alive!
            if native_fast_path?
              ::Yeptris::Native.tape_floats(@c.to_ptr.address)
            else
              ruby_numbers
              @floats
            end
          end
        end

        # Every :str record's decoded String, in record order (escapes
        # decoded, UTF-8) — keys and values alike, as the tape records
        # them; the kinds column tells which records are keys.
        def strs
          @strs ||= begin
            ensure_alive!
            if native_fast_path?
              ::Yeptris::Native.tape_strings(@c.to_ptr.address)
            else
              decode = ::Yeptris::JSON.method(:decode_span)
              ks = kinds
              os = offs
              ls = lens
              out = []
              ks.each_index { |i| out << decode.call(@source, os[i], ls[i]) if ks[i] == 6 }
              out
            end
          end
        end

        private

        # The native materializer declares itself Ractor-safe
        # (rb_ext_ractor_safe in its Init, yeptris-ruby Ractor
        # campaign), so the bulk reads serve non-main Ractors too —
        # the pure-FFI path below stays the fallback when the native
        # bundle is absent (the capability const above).
        def native_fast_path?
          NATIVE
        end

        def ensure_alive!
          return unless @tape.freed?

          raise Error, "the tape was freed"
        end

        # ONE bulk convert pass, two bulk reads: the numbers of both
        # kinds (the tape engine's own shape — JSON.walk_tape).
        def ruby_numbers
          n = @count
          ivp = ::FFI::MemoryPointer.new(:int64, n, true)
          dvp = ::FFI::MemoryPointer.new(:double, n, true)
          ::Yeptris::FFI.yeptris_tape_convert(@c, 0, n, ivp, dvp)
          iv = ivp.read_bytes(n * 8).unpack("#{::Yeptris::FFI::NATIVE_I64}*")
          fv = dvp.read_bytes(n * 8).unpack("#{::Yeptris::FFI::NATIVE_F64}*")
          exact = !@mem.get_int64(@off[:int_min]).zero?
          ints = []
          floats = []
          kinds.each_with_index do |k, i|
            case k
            when 4
              ints << (exact ? Integer(@source.byteslice(offs[i], lens[i]), 10) : iv[i])
            when 5
              floats << fv[i]
            end
          end
          @ints = ints
          @floats = floats
          nil
        end
      end

      private

      def ensure_alive!
        return unless @freed.flag

        raise Error, "the tape was freed"
      end

      def offs
        @offs ||= @mem.get_pointer(@off[:offs]).read_bytes(count * 4)
                   .unpack("#{::Yeptris::FFI::NATIVE_U32}*")
      end

      def lens
        @lens ||= @mem.get_pointer(@off[:lens]).read_bytes(count * 4)
                   .unpack("#{::Yeptris::FFI::NATIVE_U32}*")
      end

      # One bulk convert pass over the number spans (the engine's
      # materialize step — v2: parse records spans only). The strict
      # route's spans are grammar-validated at parse, so the bulk
      # call cannot fail; the lenient NUM records convert per record
      # with the deferred verdict.
      def bulk_convert!
        return if @ivals

        n = count
        ivp = ::FFI::MemoryPointer.new(:int64, n, true)
        dvp = ::FFI::MemoryPointer.new(:double, n, true)
        rc = ::Yeptris::FFI.yeptris_tape_convert(@tape.to_ptr, 0, n, ivp, dvp)
        # convert answers the NUMBER records converted (not the token
        # count) — SIZE_MAX would mean a span that does not re-scan
        expected = kinds.count { |k| k == :int || k == :float || k == :num }
        raise Error, "yeptris: strict tape convert failed (#{rc})" if rc != expected

        @ivals = ivp.read_bytes(n * 8).unpack("#{::Yeptris::FFI::NATIVE_I64}*")
        @dvals = dvp.read_bytes(n * 8).unpack("#{::Yeptris::FFI::NATIVE_F64}*")
        # any integer text beyond int64: exact Bignum rebuilds from
        # the spans (the JSON.load parity contract, int_min is the
        # engine's materialize-time discovery)
        @exact_ints = @mem.get_int64(@off[:int_min]) != 0
      end

      def number(i)
        case kinds[i]
        when :int
          bulk_convert!
          @exact_ints ? Integer(@source.byteslice(offs[i], lens[i]), 10) : @ivals[i]
        when :float
          bulk_convert!
          @dvals[i]
        else # :num — the lenient route's deferred classification
          convert_record!(i)
        end
      end

      # Per-record convert for a deferred NUM span: the engine scans,
      # validates, and classifies (shape 0 = integer, else float).
      def convert_record!(i)
        ivals = ::FFI::MemoryPointer.new(:int64)
        dvals = ::FFI::MemoryPointer.new(:double)
        converted = ::Yeptris::FFI.yeptris_tape_convert(
          @tape.to_ptr, i, i + 1, ivals, dvals
        )
        if converted != 1
          raise Error,
                "the number span at record #{i} " \
                "(#{@source.byteslice(offs[i], lens[i]).inspect}) is not a " \
                "valid number — the lenient route's deferred verdict"
        end

        text = @source.byteslice(offs[i], lens[i])
        if text.include?(".") || text.include?("e") || text.include?("E")
          dvals.read_double
        else
          ivals.read_int64
        end
      end
    end
  end
end
