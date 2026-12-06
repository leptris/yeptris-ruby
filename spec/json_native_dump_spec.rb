# frozen_string_literal: true

# yeptris-ruby#445 — the native dump face (Native.dump_json): ONE C walk
# of the host tree writing JSON.generate's compact shape into a byte
# buffer (the load materializer's mirror). The contract is the FFI
# routes': every fixture must dump byte-identically to the routes that
# run without the bundle (marshal -> yeptris_json_from_marshal, and the
# per-node place_obj walk), and the error surface stays the documented
# DumpError (never a C stack overflow on a cyclic host).

require "spec_helper"
require "date"
require "time"
require "json"

RSpec.describe "Yeptris::JSON.dump (the native face, yeptris-ruby#445)",
              if: ::Yeptris::JSON::NATIVE_DUMP do
  # Force the FFI routes for the reference bytes: the parity spec's
  # own pattern (remove the Native const around the example).
  def dump_via_ffi_routes(obj)
    had_native = defined?(::Yeptris::Native)
    native_const = ::Yeptris::Native if had_native
    ::Yeptris.send(:remove_const, :Native) if had_native
    ::Yeptris::JSON.dump(obj)
  ensure
    ::Yeptris.const_set(:Native, native_const) if had_native
  end

  CORPUS = [
    nil, true, false, 0, -1, 2**40, -(2**70), 3.5, -0.0, 1e-7, 1e16, 1e23, 0.1 + 0.2, 5e-324,
    "", "plain", "esc\"\\\n\t\x00\x1f\x7f/", "é日本語🎉", "\xFF\xFE".b, (0..0x1F).map(&:chr).join,
    # yeptris-ruby#455: a string in another text encoding is transcoded
    # on every route (the native walk consults the encoding index; the
    # FFI routes' dump_text answers the same rule) — the marshal route
    # hands the named-encoding entries to the per-node walk
    "a".encode("UTF-16LE"), "héllo".encode("UTF-16BE"), "日本".encode("Shift_JIS"),
    "é".encode("ISO-8859-1"), "plain".encode("Windows-1252"), "abc".encode("US-ASCII"),
    [], {}, [[]], [{ "a" => [] }], [[[[[[{ "x" => [[1]] }]]]]]],
    { "a" => 1, "b" => [true, nil, "x"], "c" => { "d" => [] }, "q" => "42" },
    { :sym => :"quoted sym", "s" => [:x, :y] },
    { 1 => 2, 1.5 => nil, true => false, nil => 0 },
    { "t" => Time.utc(2024, 1, 2, 3, 4, 5), "d" => Date.new(2024, 1, 2) },
    [Float::NAN, Float::INFINITY, -Float::INFINITY],
    (1..200).map { |i| { "id" => i, "name" => "User #{i}", "score" => i * 1.5, "tags" => %w[a b c],
                         "meta" => { "deep" => { "x" => [i, nil, true] } } } },
  ].freeze

  it "exists as the probe the dump route keys on" do
    expect(::Yeptris::Native).to respond_to(:dump_json) if defined?(::Yeptris::Native)
    expect(::Yeptris::JSON::NATIVE_DUMP).to be(true)
  end

  it "is byte-identical to the FFI routes on the corpus" do
    CORPUS.each do |obj|
      expect(::Yeptris::JSON.dump(obj)).to eq(dump_via_ffi_routes(obj)), obj.inspect[0, 60]
    end
  end

  it "matches JSON.generate where the gem defines parity (the json_dump_spec corpus)" do
    objs = [{}, [], "", "plain", "esc\"\\\n\t/", "42", "true", 0, -1, 9_223_372_036_854_775_807,
             -9_223_372_036_854_775_808, 3.5, -0.0, 1e-3, true, false, nil,
             { "a" => 1, "b" => [true, nil, "x"], "c" => { "d" => [] } }, [({ "k" => :sym }), nil, [[]]]]
    objs.each { |obj| expect(::Yeptris::JSON.dump(obj)).to eq(JSON.generate(obj)) }
  end

  it "round-trips through load" do
    obj = { "id" => 7, "name" => "alpha", "vals" => [1, 2.5, true, nil], "ok" => false }
    expect(::Yeptris::JSON.load(::Yeptris::JSON.dump(obj))).to eq(obj)
  end

  it "answers a UTF-8 string with no trailing newline" do
    out = ::Yeptris::JSON.dump({ "k" => "é" })
    expect(out.encoding).to eq(Encoding::UTF_8)
    expect(out).not_to end_with("\n")
  end

  it "rejects unsupported objects with the documented DumpError" do
    expect { ::Yeptris::JSON.dump(Object.new) }
      .to raise_error(::Yeptris::JSON::DumpError, /cannot dump Object: unsupported object/)
    expect { ::Yeptris::JSON.dump([1, { "a" => [proc {}] }]) }
      .to raise_error(::Yeptris::JSON::DumpError, /cannot dump Proc/)
  end

  it "answers DumpError on a cyclic host instead of walking the C stack" do
    cyc = {}
    cyc["self"] = cyc
    expect { ::Yeptris::JSON.dump(cyc) }
      .to raise_error(::Yeptris::JSON::DumpError, /nested deeper than/)
    ary = []
    ary << ary
    expect { ::Yeptris::JSON.dump(ary) }.to raise_error(::Yeptris::JSON::DumpError)
  end

  it "dumps an acyclic structure nested below the cap" do
    deep = 1
    999.times { deep = [deep] }
    out = ::Yeptris::JSON.dump(deep)
    expect(out.bytesize).to eq(999 + 1 + 999)
  end

  it "keeps pretty on the per-node route" do
    expect(::Yeptris::JSON.dump({ "a" => [1] }, pretty: true)).to eq("{\n  \"a\": [\n    1\n  ]\n}")
  end

  # The marshal route JSON.dump rode before this face answered these
  # with whatever Marshal.dump raised (a TypeError leaking from the
  # route's own plumbing) or, for anonymous subclasses of the core
  # types, refused them outright — none of which was the documented
  # contract (place_obj: DumpError "cannot dump X: unsupported object").
  # The native route answers the contract; each change is pinned here.
  describe "behavior changes from the marshal route (#445)" do
    it "Proc: DumpError, not Marshal's TypeError" do
      expect { ::Yeptris::JSON.dump({ "p" => proc {} }) }
        .to raise_error(::Yeptris::JSON::DumpError, /cannot dump Proc: unsupported object/)
    end

    it "IO: DumpError, not Marshal's TypeError" do
      expect { ::Yeptris::JSON.dump($stdout) }
        .to raise_error(::Yeptris::JSON::DumpError, /cannot dump IO: unsupported object/)
    end

    it "a cyclic host: DumpError at the depth cap, not SystemStackError" do
      cyc = {}
      cyc["self"] = cyc
      expect { ::Yeptris::JSON.dump(cyc) }
        .to raise_error(::Yeptris::JSON::DumpError, /nested deeper than 1000/)
    end

    it "anonymous subclasses of the core types dump as their core type (place_obj's contract)" do
      expect(::Yeptris::JSON.dump({ "k" => Class.new(String).new("sub") })).to eq('{"k":"sub"}')
      h = Class.new(Hash).new
      h["a"] = 1
      expect(::Yeptris::JSON.dump(h)).to eq('{"a":1}')
      expect(::Yeptris::JSON.dump(Class.new(Array).new([1, 2]))).to eq("[1,2]")
      # a NAMED subclass matches the FFI routes' bytes (the marshal route
      # refused only the anonymous ones — Marshal's rule, not the gem's)
      named = stub_const("YeptrisSpecNamedArray", Class.new(Array))
      expect(::Yeptris::JSON.dump(named.new([1, 2]))).to eq("[1,2]")
      expect(dump_via_ffi_routes(named.new([1, 2]))).to eq("[1,2]")
    end
  end

  # leptris/yeptris#1844: a string opened the buffer at n + 2 — one
  # output byte per input byte — but a \u00xx escape writes six for one,
  # and the run after an escape was written unchecked, so it overran the
  # buffer whenever the output crossed the capacity the opening reserve
  # had rounded up to. One control character at offset 434 with 40 bytes
  # after it crashed the VM on arm64-darwin, in every run.
  context "a string carrying an escape (leptris/yeptris#1844)" do
    it "dumps the crash shape" do
      message = ("x" * 434) + "\x0B" + ("y" * 40)
      host = { prog: "relaton-db", message: message, severity: "INFO" }
      expect(::Yeptris::JSON.dump(host)).to eq JSON.generate(host)
    end

    it "stays byte-identical to JSON.generate across the escape, its offset and the run after it" do
      [0x00, 0x01, 0x0B, 0x1B, 0x1F, 0x09, 0x0A, 0x22, 0x5C].each do |byte|
        (0..520).step(2) do |offset|
          [0, 1, 10, 40, 41, 100].each do |tail|
            message = ("x" * offset) + byte.chr(Encoding::UTF_8) + ("y" * tail)
            [{ prog: "relaton-db", message: message, severity: "INFO" }, [message],
             { "k\ty" => message }].each do |host|
              expect(::Yeptris::JSON.dump(host)).to eq JSON.generate(host)
            end
          end
        end
      end
    end
  end

  # yeptris-ruby#455: the walk wrote RSTRING_PTR without consulting the
  # encoding — a UTF-16 string came out as its bytes ("a\u0000" for 61 00),
  # a Latin-1 one as invalid UTF-8 labelled UTF-8. The walk now honors the
  # DECLARED encoding: the trusted three (UTF-8, US-ASCII, ASCII-8BIT) pass
  # their bytes through unvalidated, any other encoding is ASCII-only or
  # transcoded to UTF-8, and a transcode failure is the documented
  # DumpError. The corpus above pins byte parity with the FFI routes; the
  # cross-route pins live in spec/json_dump_encodings_spec.rb.
  context "a string in another encoding (yeptris-ruby#455)" do
    it "transcodes UTF-16LE to the UTF-8 text (the issue's repro)" do
      expect(::Yeptris::JSON.dump({ message: "a".encode("UTF-16LE") })).to eq('{"message":"a"}')
      expect(::Yeptris::JSON.dump({ "message" => "héllo".encode("UTF-16LE") })).to eq('{"message":"héllo"}')
      expect(::Yeptris::JSON.dump({ "message" => "日本".encode("Shift_JIS") })).to eq('{"message":"日本"}')
    end

    it "writes a UTF-8 string's bytes untouched (the hot path pays one encoding compare)" do
      expect(::Yeptris::JSON.dump("é日本語🎉 \x7F")).to eq(JSON.generate("é日本語🎉 \x7F"))
      expect(::Yeptris::JSON.dump({ "a" => (1..1000).map { |i| "row #{i} é" } }))
        .to eq(JSON.generate("a" => (1..1000).map { |i| "row #{i} é" }))
    end

    it "keeps the binary pass-through (the corpus's contract)" do
      binary = "\xFF\xFE".b
      expect(::Yeptris::JSON.dump(binary)).to eq(dump_via_ffi_routes(binary))
      expect(::Yeptris::JSON.dump(binary).b).to eq("\"#{binary}\"".b)
    end

    it "answers DumpError for a string that cannot be transcoded" do
      expect { ::Yeptris::JSON.dump({ "k" => (+"\x81").force_encoding("Shift_JIS") }) }
        .to raise_error(::Yeptris::JSON::DumpError, /cannot dump a String in Shift_JIS/)
      expect { ::Yeptris::JSON.dump({ "k" => (+"abc").force_encoding("UTF-7") }) }
        .to raise_error(::Yeptris::JSON::DumpError, /cannot dump a String in UTF-7/)
    end
  end
end
