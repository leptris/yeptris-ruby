# frozen_string_literal: true

require "yeptris"

module Yeptris
  # The TOML 1.0.0 surface (toml.h; engine 0.6.126+, yeptris#1950).
  #
  # `Yeptris::TOML.load(source)` parses a TOML document into plain Ruby
  # objects over the engine's DOM: Hash / Array / String / Integer /
  # Float / true / false. TOML has no null value. Keys are Strings, in
  # document order (arrays of tables are Arrays of Hashes, inline
  # tables Hashes).
  #
  # The four TOML date/time kinds — offset date-time, local date-time,
  # local date, local time — are NOT coerced to Time/Date: they come
  # back as the source-text Strings the engine stores them as. The
  # engine's DOM keeps the kind on the scalar's tag text
  # (`toml:offset-datetime`, `toml:local-datetime`, `toml:local-date`,
  # `toml:local-time`), so a caller needing the kind can parse the
  # string or read the tag off a `Yeptris::Document`; the value itself
  # is the verbatim TOML literal.
  #
  # Failures raise {Error} carrying the engine's message (which names
  # the 1-based line and column, e.g. "invalid integer at line 1,
  # column 5") plus the numeric #line, #col and #status.
  module TOML
    class Error < Yeptris::Error
      attr_reader :status, :line, :col

      def initialize(message, status: nil, line: 0, col: 0)
        super(message)
        @status = status
        @line = line
        @col = col
      end
    end

    module_function

    # Whether the loaded libyeptris was built with the TOML face
    # (YEPTRIS_WITH_TOML, on by default; absent on engines before
    # 0.6.126 and on TOML-less builds).
    def available?
      defined?(::Yeptris::FFI::TOML) && ::Yeptris::FFI::TOML
    end

    # Parses the TOML document in +source+ (a String, or an IO-like
    # object — the same input coercion as the YAML/JSON faces) into
    # Ruby objects: Hash / Array / String / Integer / Float / true /
    # false. Date/time literals stay verbatim Strings (see the module
    # docs).
    def load(source)
      raise Error, "libyeptris has no TOML support" unless available?

      source = Yeptris.read_input(source)
      source = source.to_s
      status = ::FFI::MemoryPointer.new(:int)
      doc_ptr = ::Yeptris::FFI.yeptris_toml_parse(source, source.bytesize, 0, status)
      raise_engine_error(status.read_int) if doc_ptr.null?

      # the DOM borrows the source bytes: the wrapper retains the
      # string for the document's lifetime (Document.parse's law)
      doc = ::Yeptris::Document.wrap_schema(doc_ptr, :core_12, source)
      begin
        root = doc.root
        root.nil? ? nil : materialize(root)
      ensure
        doc.free
      end
    end

    # DOM -> Ruby objects (the TOML contract, not the Psych/materialize
    # one): no implicit typing, no symbol/merge-key rules — TOML's typed
    # scalars already carry their tags, and the date/time kinds stay
    # their verbatim text.
    def materialize(node)
      case node.kind
      when :mapping
        out = {}
        node.each_pair { |k, v| out[k.value] = materialize(v) }
        out
      when :sequence
        node.map { |e| materialize(e) }
      else
        materialize_scalar(node)
      end
    end

    def materialize_scalar(node)
      case node.tag_id
      when :str then node.value
      when :int then node.to_i
      when :float then node.to_f
      when :bool then node.to_bool
      when :timestamp then node.value # toml:* date/time: source text verbatim
      when :null then nil
      else node.value
      end
    end

    # The engine's message already names the 1-based line:col (toml.h:
    # "yeptris_last_error() carries the message with a 1-based
    # line:col"); the numbers also ride #line/#col.
    def raise_engine_error(status)
      msg, line, col = ::Yeptris::FFI.last_error_parts
      raise Error.new(msg, status: status, line: line, col: col)
    end
  end
end
