# frozen_string_literal: true

require "yeptris"

module Yeptris
  # The JMESPath query face (jmespath.h; engine 0.6.126+, yeptris#1945).
  #
  # `Yeptris::JMESPath.search(expression, data)` compiles the
  # expression once and evaluates it in one C pass — over the strict-
  # JSON parse's lazy tape (no DOM materialization) or the parsed DOM
  # — returning plain Ruby objects (Hash / Array / String / Integer /
  # Float / true / false / nil: JSON's six kinds).
  #
  # +data+ is either
  # * a String of data TEXT: strict JSON first (the engine's lazy-tape
  #   route), otherwise YAML (the DOM route, YAML 1.2 core typing,
  #   first document of the stream). An empty YAML stream is nil; a
  #   text neither format parses raises Yeptris::ParseError (when the
  #   text is not valid JSON it is the YAML parse's diagnostic).
  # * a Ruby object: dumped through `Yeptris::JSON.dump` — the JSON
  #   data model (symbol keys and Date/Time become strings, non-finite
  #   floats dump as the quoted words "NaN"/"Infinity"/"-Infinity") —
  #   and evaluated on the tape route. Objects JSON.dump refuses raise
  #   Yeptris::JSON::DumpError.
  #
  # Engine errors raise the matching Yeptris::JMESPath::Error subclass:
  # compile-time {SyntaxError}, {UnknownFunctionError} and
  # {InvalidArityError}; evaluation-time {InvalidTypeError} and
  # {InvalidValueError}. Every error carries #status (the engine status
  # code), #line and #col (1-based; compile diagnostics point at the
  # expression column).
  module JMESPath
    class Error < Yeptris::Error
      attr_reader :status, :line, :col

      def initialize(message, status: nil, line: 0, col: 0)
        super(message)
        @status = status
        @line = line
        @col = col
      end
    end

    # A lexical or syntax error at compile (YEPTRIS_ERROR_JMESPATH_SYNTAX).
    class SyntaxError < Error; end

    # A function name outside the built-in table
    # (YEPTRIS_ERROR_JMESPATH_UNKNOWN_FUNCTION).
    class UnknownFunctionError < Error; end

    # A wrong argument count for a built-in (YEPTRIS_ERROR_JMESPATH_ARITY).
    class InvalidArityError < Error; end

    # A function argument's type disagrees with its signature
    # (YEPTRIS_ERROR_JMESPATH_TYPE).
    class InvalidTypeError < Error; end

    # A semantically invalid value — a slice step of zero
    # (YEPTRIS_ERROR_JMESPATH_VALUE).
    class InvalidValueError < Error; end

    # error.h's status code -> the error class it raises (the five
    # JMESPath classes; every other status — ARG, MEMORY, DEPTH —
    # raises the base Error).
    ERROR_CLASSES = {
      ::Yeptris::FFI::ERROR_JMESPATH_SYNTAX => SyntaxError,
      ::Yeptris::FFI::ERROR_JMESPATH_UNKNOWN_FUNCTION => UnknownFunctionError,
      ::Yeptris::FFI::ERROR_JMESPATH_ARITY => InvalidArityError,
      ::Yeptris::FFI::ERROR_JMESPATH_TYPE => InvalidTypeError,
      ::Yeptris::FFI::ERROR_JMESPATH_VALUE => InvalidValueError,
    }.freeze
    private_constant :ERROR_CLASSES

    module_function

    # Whether the loaded libyeptris carries the JMESPath face (engines
    # before 0.6.126 do not).
    def available?
      defined?(::Yeptris::FFI::JMESPATH) && ::Yeptris::FFI::JMESPATH
    end

    # Evaluates the JMESPath +expression+ over +data+ and returns the
    # result as Ruby objects (see the module docs for the two data
    # routes).
    def search(expression, data)
      raise Error, "libyeptris has no JMESPath support" unless available?

      expr = expression.to_s
      status = ::FFI::MemoryPointer.new(:int)
      compiled = ::Yeptris::FFI.yeptris_jmespath_compile(expr, expr.bytesize, status)
      raise_engine_error(status.read_int) if compiled.null?

      begin
        doc = parse_data(data)
        begin
          evaluate(compiled, doc)
        ensure
          doc.free
        end
      ensure
        ::Yeptris::FFI.yeptris_jmespath_free(compiled)
      end
    end

    # String text: strict JSON first (the lazy-tape route), YAML
    # otherwise; any other Ruby object rides the JSON dump route.
    def parse_data(data)
      return parse_source(data) if String === data

      parse_source(::Yeptris::JSON.dump(data))
    end

    def parse_source(source)
      ::Yeptris::Document.parse_json(source)
    rescue ::Yeptris::ParseError
      doc = ::Yeptris::Document.parse(source) # YAML 1.2 core; raises ParseError
      return doc if doc

      # the YAML stream has no document (YAML.load answers nil there):
      # evaluate the null data
      ::Yeptris::Document.parse_json(::Yeptris::JSON.dump(nil))
    end

    # One C pass over the document (a strict-JSON parse evaluates on
    # its lazy tape without materializing). The result BORROWS the
    # document — materialize and free it before the document goes.
    def evaluate(compiled, doc)
      out = ::FFI::MemoryPointer.new(:pointer)
      rc = ::Yeptris::FFI.yeptris_document_jmespath_eval(doc.c_ptr, compiled, out)
      raise_engine_error(rc) unless rc == ::Yeptris::FFI::OK

      result = out.read_pointer
      begin
        materialize_result(result)
      ensure
        ::Yeptris::FFI.yeptris_jmes_result_free(result)
      end
    end

    def raise_engine_error(status)
      detail, line, col = ::Yeptris::FFI.last_error_parts
      message = line.positive? ? "#{detail} at line #{line}, column #{col}" : detail
      klass = ERROR_CLASSES.fetch(status, Error)
      raise klass.new(message, status: status, line: line, col: col)
    end

    # ---- result materialization ----------------------------------------
    # An explicit frame stack, no Ruby recursion: the engine's eval
    # depth guard admits 4096 nested values. Every JmesValue field read
    # goes by the frozen FFI::JMES_VALUE_OFFSET offsets — never
    # Struct#[] (the #456 Ractor law).
    def materialize_result(result)
      root = ::Yeptris::FFI.yeptris_jmes_result_root(result)
      if root == ::Yeptris::FFI::JMES_NONE
        raise Error, "jmespath: the result has no root value"
      end

      view = ::Yeptris::FFI::JmesValue.new
      mem = view.to_ptr
      off = ::Yeptris::FFI::JMES_VALUE_OFFSET
      key_p = ::FFI::MemoryPointer.new(:pointer)
      key_len_p = ::FFI::MemoryPointer.new(:size_t)
      val_h_p = ::FFI::MemoryPointer.new(:uint32)

      frames = [] # open containers: { type:, handle:, count:, index:, value:, key: }
      handle = root
      loop do
        rc = ::Yeptris::FFI.yeptris_jmes_value(result, handle, view)
        unless rc == ::Yeptris::FFI::OK
          raise Error, "jmespath: reading a result value failed (status #{rc})"
        end

        kind = mem.get_uint8(off[:kind])
        case kind
        when ::Yeptris::FFI::JMES_NULL
          value = nil
        when ::Yeptris::FFI::JMES_BOOL
          value = mem.get_uint8(off[:b]) == 1
        when ::Yeptris::FFI::JMES_NUMBER
          value =
            if mem.get_uint8(off[:is_int]) == 1
              mem.get_int64(off[:i64])
            else
              mem.get_double(off[:f64])
            end
        when ::Yeptris::FFI::JMES_STRING
          value = result_string(mem, off)
        when ::Yeptris::FFI::JMES_ARRAY
          n = ::Yeptris::FFI.read_c_size_t(mem, off[:count])
          if n.positive?
            frames << { type: :array, handle: handle, count: n, index: 1, value: [] }
            handle = array_child(result, handle, 0)
            next
          end
          value = []
        when ::Yeptris::FFI::JMES_OBJECT
          n = ::Yeptris::FFI.read_c_size_t(mem, off[:count])
          if n.positive?
            key, child = object_member(result, handle, 0, key_p, key_len_p, val_h_p)
            frames << { type: :object, handle: handle, count: n, index: 1, value: {}, key: key }
            handle = child
            next
          end
          value = {}
        else
          raise Error, "jmespath: unknown result kind #{kind}"
        end

        # Deliver the completed value into the open containers; when a
        # container still has children, the next child becomes the
        # handle to visit.
        while (frame = frames.last)
          if frame[:type] == :array
            frame[:value] << value
          else
            frame[:value][frame[:key]] = value
          end
          if frame[:index] < frame[:count]
            idx = frame[:index]
            frame[:index] = idx + 1
            if frame[:type] == :array
              handle = array_child(result, frame[:handle], idx)
            else
              key, handle = object_member(result, frame[:handle], idx, key_p, key_len_p, val_h_p)
              frame[:key] = key
            end
            break
          end
          frames.pop
          value = frame[:value]
        end
        return value if frames.empty?
      end
    end

    def result_string(mem, off)
      len = ::Yeptris::FFI.read_c_size_t(mem, off[:str_len])
      return String.new(encoding: Encoding::UTF_8) if len.zero?

      mem.get_pointer(off[:str]).read_bytes(len).force_encoding(Encoding::UTF_8)
    end

    def array_child(result, handle, index)
      child = ::Yeptris::FFI.yeptris_jmes_array_at(result, handle, index)
      if child == ::Yeptris::FFI::JMES_NONE
        raise Error, "jmespath: result array element #{index} is missing"
      end

      child
    end

    def object_member(result, handle, index, key_p, key_len_p, val_h_p)
      rc = ::Yeptris::FFI.yeptris_jmes_object_at(
        result, handle, index, key_p, key_len_p, val_h_p
      )
      raise Error, "jmespath: result object member #{index} is missing" unless rc == 1

      len = ::Yeptris::FFI.read_c_size_t(key_len_p)
      key =
        if len.zero?
          String.new(encoding: Encoding::UTF_8)
        else
          key_p.read_pointer.read_bytes(len).force_encoding(Encoding::UTF_8)
        end
      [key, val_h_p.read_uint32]
    end
  end
end
