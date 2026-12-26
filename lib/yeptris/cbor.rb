# frozen_string_literal: true

require "yeptris"
require "yeptris/psych" # the encode path builds through the psych YAMLTree

module Yeptris
  # CBOR (RFC 8949) over the same FFI document the rest of the
  # binding rides (TODO.cbor/04). Decode materializes through the
  # Psych-compatible path; encode builds the tree with YAMLTree and
  # hands the document to the C encoder — plain data only (aliases
  # and non-decimal tag text are unencodable by the C contract).
  #
  # Representation notes inherited from the decoder: integers beyond
  # int64 and bignums materialize as their shortest-double text, byte
  # strings as tag-chained text — CBOR's JSON-data-model mapping.
  module CBOR
    STRICT = (1 << 0) # decode: reject non-minimal arguments
    CANONICAL = (1 << 1) # encode: s4.2.1 core deterministic profile

    class Error < Yeptris::Error; end
    class UnencodableError < Error; end

    module_function

    def available?
      defined?(::Yeptris::FFI::CBOR_EX) && ::Yeptris::FFI::CBOR_EX
    end

    def load(data, strict: false)
      raise Error, "libyeptris has no CBOR support" unless available?

      # #157: the native materializer (decode + direct VALUE
      # construction in one C pass) when the extension is loaded;
      # the FFI ladder otherwise. The extension declares itself
      # Ractor-safe (rb_ext_ractor_safe), so Ractors ride it too.
      if defined?(::Yeptris::Native) && ::Yeptris::Native.respond_to?(:cbor_load)
        return ::Yeptris::Native.cbor_load(data, strict)
      end

      doc_ptr = ::Yeptris::FFI.yeptris_cbor_decode(data, data.bytesize, strict ? STRICT : 0, nil)
      raise ParseError, ::Yeptris::FFI.last_error_message if doc_ptr.null?

      # the wrapper's finalizer also frees — its idempotent #free is
      # the ONLY release path (a raw double free corrupts the heap)
      doc = ::Yeptris::Document.new(doc_ptr)
      doc.root.to_ruby
    ensure
      doc&.free
    end

    def load_sequence(data, strict: false)
      raise Error, "libyeptris has no CBOR support" unless available?

      items = []
      pending_error = nil
      receiver = ::FFI::Function.new(:int, %i[pointer pointer size_t]) do |_ctx, item, _index|
        # the callback owns the item; materialize then free in place
        # (through the wrapper — the finalizer frees too). A raise
        # inside an FFI callback leaves the return value undefined —
        # abort the C iteration cleanly (nonzero) and re-raise after
        begin
          doc = ::Yeptris::Document.new(item)
          items << doc.root&.to_ruby
          doc.free
          0
        rescue ::Exception => e # rubocop:disable Lint/RescueException
          pending_error = e
          1
        end
      end
      st = ::Yeptris::FFI.yeptris_cbor_decode_sequence(
        data, data.bytesize, strict ? STRICT : 0, receiver, nil, nil
      )
      raise pending_error if pending_error
      raise ParseError, ::Yeptris::FFI.last_error_message if st.zero? && !data.empty?

      items
    end

    # yeptris-ruby#514: the native dump face — ONE C walk of the host
    # tree writes the engine's CBOR item bytes (the JSON dump face's
    # mirror). The capability const is the probe (the #336 co-init law:
    # another gem's copy of the ext may define Native without the face).
    NATIVE_DUMP = (::Yeptris::Native.const_defined?(:DUMP_CBOR, false) rescue false)

    def dump(obj, canonical: true)
      if NATIVE_DUMP
        begin
          data = ::Yeptris::Native.dump_cbor(obj, canonical)
          # nil = the walk DECLINED this shape (an edge the per-node
          # route owns: NaN, invalid-bytes strings, shared containers,
          # objects outside the model) — the ladder below answers
          return data unless data.nil?
        rescue NameError => e
          # only the module's own absence falls through; every other
          # NameError stays the caller's (json.rb's load pattern)
          raise if e.name != :Native
        end
      end

      # yeptris-ruby#322: the marshal face answers in one C call when
      # the host has an exact spelling; nil routes to the tree walk
      data = marshal_cbor_dump(obj, canonical)
      return data if data

      docs = build_documents([obj])
      begin
        encode_one(docs[0], canonical)
      ensure
        docs.each(&:free)
      end
    end

    def dump_sequence(objects, canonical: true)
      docs = build_documents(objects)
      begin
        opts = canonical ? CANONICAL : 0
        arr = ::FFI::MemoryPointer.new(:pointer, docs.size)
        arr.write_array_of_pointer(docs.map(&:c_ptr))
        len_ptr = ::FFI::MemoryPointer.new(:size_t)
        take_buffer(
          ::Yeptris::FFI.yeptris_cbor_encode_sequence(arr, docs.size, opts, len_ptr),
          len_ptr
        )
      ensure
        docs.each(&:free)
      end
    end

    # -- internals ----------------------------------------------------

    def build_documents(objects)
      # ONE document per object: a visitor's tree is a single
      # document and push sets its root — reuse would overwrite
      # compat_11 types the documents' plain scalars through the
      # Psych-compatible resolver — the same law the tree builder's
      # plain-safety check rides, so a host String stays a CBOR text
      # string ("1e0" resolved as a float through core-12: #293).
      objects.map do |obj|
        visitor = ::Yeptris::Psych::Visitors::YAMLTree.new(schema: :compat_11)
        visitor.push(obj)
        visitor.document
      end
    end

    def encode_one(doc, canonical)
      opts = canonical ? CANONICAL : 0
      len_ptr = ::FFI::MemoryPointer.new(:size_t)
      take_buffer(::Yeptris::FFI.yeptris_cbor_encode(doc.c_ptr, opts, len_ptr), len_ptr)
    end

    # yeptris-ruby#322: Marshal.dump bytes -> one CBOR item in ONE C
    # call (yeptris_cbor_from_marshal, engine 0.6.49+). Returns nil
    # when the route is unavailable or the host's bytes have no exact
    # fast-path spelling (UNSUPPORTED), and the caller keeps the
    # YAMLTree walk, which is exact by construction. Marshal-undumpable
    # hosts raise TypeError; nil lets that walk own the DumpError
    # contract too.
    def marshal_cbor_dump(obj, canonical)
      return nil unless defined?(::Yeptris::FFI::MARSHAL_CBOR) &&
                        ::Yeptris::FFI::MARSHAL_CBOR
      m = Marshal.dump(obj)
      out_p = ::FFI::MemoryPointer.new(:pointer)
      olen_p = ::FFI::MemoryPointer.new(:size_t)
      st = ::Yeptris::FFI.yeptris_cbor_from_marshal(
        m, m.bytesize, canonical ? CANONICAL : 0, out_p, olen_p
      )
      return nil unless st == ::Yeptris::FFI::OK
      buf = out_p.read_pointer
      return nil if buf.null?

      data = buf.read_bytes(::Yeptris::FFI.read_c_size_t(olen_p))
      ::Yeptris::FFI.yeptris_marshal_free(buf)
      data.force_encoding(Encoding::BINARY)
    rescue ::TypeError
      nil
    end

    # The encode convenience contract: a malloc'd buffer plus its
    # byte length — binary data, freed through the library's own free.
    def take_buffer(ptr, len_ptr)
      raise UnencodableError, ::Yeptris::FFI.last_error_message if ptr.null?

      len = Yeptris::FFI.read_c_size_t(len_ptr)
      ptr.read_bytes(len).force_encoding(Encoding::BINARY)
    ensure
      ::Yeptris::FFI.yeptris_free(ptr) if ptr && !ptr.null?
    end
  end
end
