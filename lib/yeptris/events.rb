# frozen_string_literal: true

require "yeptris"

module Yeptris
  # The streaming faces (engine events.h; yeptris-ruby#411, the rs
  # `pub mod event` / ts `events()` parity surface). Two consumption
  # models over the one engine event stream:
  #
  # * {Puller} — the StAX-style cursor: one event per #next, zero
  #   tree, memory bounded by the puller's own arena. The bulk
  #   #next_batch rides yeptris_pull_next_batch (fewer crossings).
  # * {Iterparse} — document-at-a-time over multi-document streams:
  #   one document's events per #next, the STREAM_START/STREAM_END
  #   pair framing the stream exactly once (in the first and last
  #   slices), the DOCUMENT_* pair framing every slice.
  # * {Recorder} — incremental chunk feeding (yeptris-ruby#523): feed
  #   arbitrary byte chunks as they arrive; the documents a chunk
  #   completes drain as plain {Event}s, and #finish closes the
  #   trailing document. Errors carry the engine's 1-based line:col.
  # * {.push} — the push face over yeptris_push_parse: one engine run
  #   yields every event to a block (yeptris-ruby#523).
  #
  # Every {Event} carries plain Ruby values — value/anchor/tag are
  # COPIED out of the puller's arena at hand-out (the C strings are
  # valid only until the next call; nothing borrowed ever crosses to
  # the caller).
  module Events
    # events.h's YeptrisEventType — ABI-pinned order.
    EVENT_TYPES = {
      1 => :stream_start, 2 => :stream_end,
      3 => :document_start, 4 => :document_end,
      5 => :sequence_start, 6 => :sequence_end,
      7 => :mapping_start, 8 => :mapping_end,
      9 => :scalar, 10 => :alias,
    }.freeze
    private_constant :EVENT_TYPES

    # dom.h's scalar styles (the FFI STYLE_* codes); 0 = no style.
    STYLES = {
      ::Yeptris::FFI::STYLE_PLAIN => :plain,
      ::Yeptris::FFI::STYLE_SINGLE_QUOTED => :single_quoted,
      ::Yeptris::FFI::STYLE_DOUBLE_QUOTED => :double_quoted,
      ::Yeptris::FFI::STYLE_LITERAL => :literal,
      ::Yeptris::FFI::STYLE_FOLDED => :folded,
    }.freeze
    private_constant :STYLES

    # One engine event, plain Ruby values only.
    class Event
      attr_reader :kind, :style, :value, :anchor, :tag,
                  :line, :col, :end_line, :end_col
      # Collection/document/scalar facts (events.h's flag bits).
      attr_reader :flow, :explicit_marker, :implicit

      # @api private — minted by the puller/iterparse from the C event
      # at +ev_ptr+ (the raw address the engine handed back), or by
      # the Recorder from one fixed-size record (see {Recorder}) as
      # +record+ — the twelve plain fields in record order. The string
      # fields copy here (the arena borrow ends at this call).
      #
      # Ractor boundary (#463, the #456 law): every member is read by
      # the FROZEN FFI::C_EVENT_OFFSET offsets — never Struct#[], whose
      # per-layout field cache tears under parallel Ractors (a torn slot
      # hands this read another field's StructField). get_pointer wraps
      # a fresh FFI::Pointer per span, so no bare Integer can reach
      # #copy_span's read_bytes.
      def initialize(ev_ptr = nil, record = nil)
        if record
          @kind, @style, @value, @anchor, @tag,
            @line, @col, @end_line, @end_col,
            @flow, @explicit_marker, @implicit = record
          return
        end
        off = ::Yeptris::FFI::C_EVENT_OFFSET
        type = ev_ptr.get_int(off[:type])
        @kind = EVENT_TYPES.fetch(type, type)
        @style = STYLES[ev_ptr.get_int(off[:style])]
        @value = copy_span(ev_ptr.get_pointer(off[:value]),
                           ::Yeptris::FFI.read_c_size_t(ev_ptr, off[:value_len]))
        @anchor = copy_span(ev_ptr.get_pointer(off[:anchor]),
                            ::Yeptris::FFI.read_c_size_t(ev_ptr, off[:anchor_len]))
        @tag = copy_span(ev_ptr.get_pointer(off[:tag]),
                         ::Yeptris::FFI.read_c_size_t(ev_ptr, off[:tag_len]))
        @line = ev_ptr.get_uint32(off[:line])
        @col = ev_ptr.get_uint32(off[:col])
        @end_line = ev_ptr.get_uint32(off[:end_line])
        @end_col = ev_ptr.get_uint32(off[:end_col])
        @flow = ev_ptr.get_int(off[:flow]) != 0
        @explicit_marker = ev_ptr.get_int(off[:explicit_marker]) != 0
        @implicit = ev_ptr.get_int(off[:implicit]) != 0
      end

      # Collection events: flow style (`[a, b]` / `{a: b}`).
      alias flow? flow

      # Document events: the --- / ... markers were seen.
      alias explicit_marker? explicit_marker

      # Scalars: plain and untagged.
      alias implicit? implicit

      def inspect
        facts = [@kind]
        facts << @value.inspect if @value
        facts << "@#{anchor}" if anchor
        facts << "line #{line}, col #{col}"
        "#<#{self.class.name} #{facts.join(' ')}>"
      end

      private

      def copy_span(ptr, len)
        return nil if ptr.null? || len.zero?

        ptr.read_bytes(len).force_encoding(Encoding::UTF_8)
      end
    end

    # Shared close/free discipline: one release, idempotent, use after
    # close raises.
    module Handle
      def close
        return if @closed

        @closed = true
        yield_free
        nil
      end

      def freed?
        @closed
      end

      def ensure_alive!
        return unless @closed

        raise ::Yeptris::FreedError,
              "#{self.class.name.split('::').last} was closed"
      end

      private

      def with_handle!
        ensure_alive!
        @c_ptr
      end
    end
    private_constant :Handle

    # Raised by {Recorder#feed} on a parse failure: a
    # {Yeptris::ParseError} subclass carrying the engine's 1-based
    # +line+/+col+, the verdict status, and the events the failing
    # feed recorded before the failure point (events.h: drain what
    # this feed recorded).
    class FeedError < ::Yeptris::ParseError
      attr_reader :status, :line, :col, :events

      def initialize(message, status:, line:, col:, events: [])
        super(message)
        @status = status
        @line = line
        @col = col
        @events = events
      end
    end

    # Incremental chunk-feed parsing (yeptris-ruby#523): the engine's
    # resumable recorder. Feed byte chunks as they arrive; the events
    # of every document the chunk completes drain as plain {Event}s
    # from the #feed call that closed it, and #finish closes the
    # trailing document and the stream.
    #
    #     rec = Yeptris::Events::Recorder.new
    #     io.each_chunk { |chunk| rec.feed(chunk).each { |ev| ... } }
    #     rec.finish.each { |ev| ... }
    #     rec.close
    #
    # The engine resets the record array and arena at every feed
    # entry; the Recorder copies each record's strings into the
    # returned {Event}s, so nothing borrowed outlives the call. Any
    # split of the same bytes yields the identical concatenated event
    # sequence (the engine steps on document boundaries; pinned by
    # spec/events_feed_spec.rb).
    #
    # A parse failure raises {Yeptris::ParseError} carrying the
    # engine's 1-based line and column (and terminates the stream:
    # a failed feed marks it finished).
    #
    # OWNERSHIP (the #460 finalizer law): the handle is a plain
    # FFI::Pointer plus the main-Ractor-only GC backstop; built inside
    # a child Ractor it is caller-owned — #close is required there.
    class Recorder
      # YeptrisEventRecord (events.h) — ABI-pinned: 4 flag bytes then
      # ten uint32 fields (line col end_line end_col, value/anchor/tag
      # off+len). 44 bytes; the bindings mirror the layout.
      RECORD_SIZE = 44
      RECORD_UNPACK = ::Yeptris::FFI::EVENT_RECORD_UNPACK

      # YEPTRIS_EF_* flag bits.
      EF_FLOW = 1
      EF_EXPLICIT = 2
      EF_IMPLICIT = 4

      Freed = Struct.new(:flag)

      # Pointer-only finalizer (the Document/Plan law): no Ruby
      # objects, no wrapper — a finalizer closing over the wrapper
      # races its sweep.
      def self.finalize(ptr, freed)
        proc do
          next if freed.flag

          freed.flag = true
          ::Yeptris::FFI.yeptris_recorder_free(ptr)
        end
      end

      # schema: :compat_11 (Psych/libyaml implicit typing — the
      # YAML.load default) or :core_12.
      def initialize(schema: :compat_11)
        unless schema == :compat_11 || schema == :core_12
          raise ArgumentError,
                "schema must be :compat_11 or :core_12, got #{schema.inspect}"
        end
        ptr = ::Yeptris::FFI.yeptris_recorder_new_ex(
          schema == :compat_11 ? ::Yeptris::FFI::SCHEMA_11_COMPAT : ::Yeptris::FFI::SCHEMA_12_CORE
        )
        raise ::Yeptris::Error, "yeptris_recorder_new_ex failed" if ptr.null?

        @c_ptr = ptr
        @freed = Freed.new(false)
        @finished = false
        Yeptris.define_gc_finalizer(self, self.class.finalize(ptr, @freed))
      end

      # Feeds one chunk. Returns the {Event}s of every document this
      # chunk completed (empty when no document boundary was reached).
      # final: true closes the stream (the #finish spelling). A parse
      # failure raises Yeptris::ParseError with the engine's 1-based
      # line and column.
      def feed(chunk, final: false)
        ensure_alive!
        raise ArgumentError, "recorder stream is already finished" if @finished

        chunk = chunk.to_s
        st = ::Yeptris::FFI.yeptris_recorder_feed(
          @c_ptr, chunk, chunk.bytesize, final ? 1 : 0
        )
        @finished = true if final || st != ::Yeptris::FFI::OK
        events = drain
        return events if st == ::Yeptris::FFI::OK

        raise_record_error(st, events)
      end

      # Closes the trailing document and returns its events. Idempotent
      # once the stream has finished (a repeated #finish answers []).
      def finish
        ensure_alive!
        return [] if @finished

        feed("", final: true)
      end

      # The last feed's verdict with its 1-based error position:
      # {status:} is 0 (OK) while the stream is healthy; non-zero with
      # {line:}/{col:} naming the failure (0,0 when it carries none).
      def status
        ensure_alive!
        line = ::FFI::MemoryPointer.new(:uint32)
        col = ::FFI::MemoryPointer.new(:uint32)
        st = ::Yeptris::FFI.yeptris_recorder_status(@c_ptr, line, col)
        { status: st, line: line.read_uint32, col: col.read_uint32 }
      end

      # Releases the C recorder. Idempotent.
      def close
        return if @freed.flag

        @freed.flag = true
        # retire the backstop BEFORE the C free — it captures the same
        # pointer (the Document law)
        Yeptris.undefine_gc_finalizer(self)
        ::Yeptris::FFI.yeptris_recorder_free(@c_ptr)
        nil
      end
      alias free close

      def freed?
        @freed.flag
      end

      private

      def ensure_alive!
        return unless @freed.flag

        raise ::Yeptris::FreedError, "Recorder was closed"
      end

      # Drains the records + arena of the feed that just ran. Both are
      # valid only until the next feed (events.h) — the strings copy
      # into the Event here.
      def drain
        count_p = ::FFI::MemoryPointer.new(:size_t)
        recs = ::Yeptris::FFI.yeptris_recorder_records(@c_ptr, count_p)
        n = ::Yeptris::FFI.read_c_size_t(count_p)
        return [] if n.zero? || recs.null?

        arena_len_p = ::FFI::MemoryPointer.new(:size_t)
        arena_ptr = ::Yeptris::FFI.yeptris_recorder_arena(@c_ptr, arena_len_p)
        alen = ::Yeptris::FFI.read_c_size_t(arena_len_p)
        arena = arena_ptr.null? || alen.zero? ? +"".b : arena_ptr.read_bytes(alen)
        flat = recs.read_bytes(n * RECORD_SIZE).unpack(RECORD_UNPACK * n)
        events = Array.new(n)
        i = 0
        j = 0
        while i < n
          type = flat[j]
          flags = flat[j + 2]
          events[i] = Event.new(nil, [
            EVENT_TYPES.fetch(type, type),
            STYLES[flat[j + 1]],
            slice(arena, flat[j + 8], flat[j + 9]),
            slice(arena, flat[j + 10], flat[j + 11]),
            slice(arena, flat[j + 12], flat[j + 13]),
            flat[j + 4], flat[j + 5], flat[j + 6], flat[j + 7],
            (flags & EF_FLOW) != 0,
            (flags & EF_EXPLICIT) != 0,
            (flags & EF_IMPLICIT) != 0,
          ])
          i += 1
          j += 14
        end
        events
      end

      def slice(arena, off, len)
        return nil if len.zero?

        arena.byteslice(off, len).force_encoding(Encoding::UTF_8)
      end

      def raise_record_error(st, events)
        line = ::FFI::MemoryPointer.new(:uint32)
        col = ::FFI::MemoryPointer.new(:uint32)
        ::Yeptris::FFI.yeptris_recorder_status(@c_ptr, line, col)
        l = line.read_uint32
        c = col.read_uint32
        reason = case st
                 when ::Yeptris::FFI::ERROR_ENCODING then "invalid encoding"
                 when ::Yeptris::FFI::ERROR_MEMORY then "out of memory"
                 else "parse error"
                 end
        where = l.positive? ? " at line #{l}, column #{c}" : ""
        raise FeedError.new("recorder feed failed: #{reason}#{where}",
                            status: st, line: l, col: c, events: events)
      end
    end

    # The StAX-style pull cursor. The engine parses the whole input at
    # .pull (the run completes into the cursor's arena), then hands
    # events out one (or one batch) at a time; a parse failure is
    # reported through #status with the 1-based position.
    class Puller
      include Enumerable
      include Handle

      # @api private — built by .pull
      def initialize(c_ptr)
        @c_ptr = c_ptr
        @closed = false
      end

      # The next event, or nil at stream end / on error (distinguish
      # with #status — the pull.c contract).
      def next
        p = with_handle!
        raw = ::Yeptris::FFI.yeptris_pull_next(p)
        return nil if raw.null?

        Event.new(raw)
      end

      # Up to +max+ events per call (yeptris_pull_next_batch): one
      # crossing per batch instead of one per event.
      def next_batch(max)
        p = with_handle!
        return [] if max <= 0

        buf = ::FFI::MemoryPointer.new(::Yeptris::FFI::CEvent, max)
        n = ::Yeptris::FFI.yeptris_pull_next_batch(p, buf, max)
        stride = ::Yeptris::FFI::CEvent.size
        Array.new(n) { |i| Event.new(buf + i * stride) }
      end

      # The last call's verdict with its 1-based error position:
      # {status:} is 0 (OK) while events flow; non-zero with
      # {line:}/{col:} naming the failure (or 0,0 when the failure
      # carries no position).
      def status
        p = with_handle!
        line = ::FFI::MemoryPointer.new(:uint32)
        col = ::FFI::MemoryPointer.new(:uint32)
        st = ::Yeptris::FFI.yeptris_pull_status(p, line, col)
        { status: st, line: line.read_uint32, col: col.read_uint32 }
      end

      # Yields every event until the stream ends.
      def each
        return enum_for(:each) unless block_given?

        loop do
          ev = self.next
          break if ev.nil?

          yield ev
        end
        nil
      end

      private

      def yield_free
        ::Yeptris::FFI.yeptris_pull_free(@c_ptr)
      end
    end

    # Document-at-a-time iteration over multi-document streams: one
    # document's events per #next (an Array), memory bounded by the
    # largest document. Enumerable over the document slices.
    class Iterparse
      include Enumerable
      include Handle

      # @api private — built by .iterparse
      def initialize(c_ptr)
        @c_ptr = c_ptr
        @closed = false
      end

      # The next document's events (Array of Event), or nil when the
      # stream is exhausted. Raises Yeptris::ParseError when the
      # engine reports a parse failure (the position rides the
      # message).
      def next
        p = with_handle!
        count = ::FFI::MemoryPointer.new(:size_t)
        raw = ::Yeptris::FFI.yeptris_iterparse_next(p, count)
        if raw.null?
          st = status
          raise ::Yeptris::ParseError,
                "iterparse failed: status #{st[:status]} at line " \
                "#{st[:line]}, column #{st[:col]}" unless st[:status].zero?

          return nil # the legal end of stream
        end

        n = ::Yeptris::FFI.read_c_size_t(count)
        stride = ::Yeptris::FFI::CEvent.size
        Array.new(n) { |i| Event.new(raw + i * stride) }
      end

      # Yields each slice (Enumerable over slices — the raw engine
      # stream, the STREAM_START/STREAM_END frames included).
      def each
        return enum_for(:each) unless block_given?

        loop do
          slice = self.next
          break if slice.nil?

          yield slice
        end
        nil
      end

      # Yields each DOCUMENT's event Array — the stream framing slices
      # (STREAM_START's opener and the lone STREAM_END) are skipped,
      # so this yields exactly one entry per document.
      def each_document
        return enum_for(:each_document) unless block_given?

        each do |slice|
          yield slice if slice.map(&:kind).include?(:document_start)
        end
        nil
      end

      def status
        p = with_handle!
        line = ::FFI::MemoryPointer.new(:uint32)
        col = ::FFI::MemoryPointer.new(:uint32)
        st = ::Yeptris::FFI.yeptris_iterparse_status(p, line, col)
        { status: st, line: line.read_uint32, col: col.read_uint32 }
      end

      private

      def yield_free
        ::Yeptris::FFI.yeptris_iterparse_free(@c_ptr)
      end
    end

    module_function

    # A pull cursor over +input+ (String or IO). The engine parses
    # eagerly; a syntactically invalid stream still yields a cursor —
    # its #next answers nil immediately and #status carries the
    # failure position.
    def pull(input)
      src = ::Yeptris.read_input(input).to_s
      p = ::Yeptris::FFI.yeptris_pull_new(src, src.bytesize)
      raise ::Yeptris::Error, "yeptris: pull cursor allocation failed" if p.null?

      Puller.new(p)
    end

    # A document-at-a-time iterator over +input+ (String or IO).
    def iterparse(input)
      src = ::Yeptris.read_input(input).to_s
      it = ::Yeptris::FFI.yeptris_iterparse_new(src, src.bytesize)
      raise ::Yeptris::Error, "yeptris: iterparse allocation failed" if it.null?

      Iterparse.new(it)
    end

    # Push-style over yeptris_push_parse (yeptris-ruby#523): one
    # engine run over the whole +input+; every event is yielded to the
    # block as it is produced. Strings are copied at hand-out, so
    # events outlive the run. Returns the number of events yielded.
    #
    # Returning :stop from the block ends the walk early (the parse
    # aborts cleanly, no error — the C callback's abort arm). Any
    # exception raised in the block aborts the engine walk the same
    # way and is re-raised here: an exception must not cross the C
    # callback boundary (the CBOR.load_sequence law).
    def push(input, &block)
      return enum_for(:push, input) unless block

      src = ::Yeptris.read_input(input).to_s
      yielded = 0
      pending = nil
      stopped = false
      cb = ::FFI::Function.new(:int, %i[pointer pointer]) do |_ctx, ev_ptr|
        begin
          ev = Event.new(ev_ptr)
          yielded += 1
          if block.call(ev) == :stop
            stopped = true
            1
          else
            0
          end
        rescue ::Exception => e # rubocop:disable Lint/RescueException
          pending = e
          1
        end
      end
      st = ::Yeptris::FFI.yeptris_push_parse(src, src.bytesize, cb, nil)
      raise pending if pending

      return yielded if stopped || st == ::Yeptris::FFI::OK

      raise ::Yeptris::ParseError,
            "push parse failed: #{::Yeptris::FFI.last_error_message}"
    end

    # The streaming faces' availability (engine with events.h's C
    # entries); at USE a stale engine still raises the attach stub's
    # message.
    def available?
      ::Yeptris::FFI::EVENTS
    end

    # The chunk-feed face's availability (the recorder feed/status
    # pair; yeptris-ruby#523).
    def recorder_available?
      ::Yeptris::FFI::FEED
    end

    # The push face's availability (yeptris_push_parse; #523).
    def push_available?
      ::Yeptris::FFI::PUSH
    end
  end
end
