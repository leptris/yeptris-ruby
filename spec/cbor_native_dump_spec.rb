# frozen_string_literal: true

# yeptris-ruby#514 — the native CBOR dump face (Native.dump_cbor): ONE C
# walk of the host tree writing the engine's CBOR item bytes (the JSON
# dump face's mirror, #445). The contract is the FFI routes': every
# fixture dumps byte-identically to the routes that run without the
# bundle (marshal -> yeptris_cbor_from_marshal, then the YAMLTree
# document walk), and every shape the walk declines answers exactly what
# the ladder answered before (same bytes, same error class, same
# message).

require "spec_helper"
require "date"
require "set"
require "time"

RSpec.describe "Yeptris::CBOR.dump (the native face, yeptris-ruby#514)",
              if: ::Yeptris::CBOR::NATIVE_DUMP do
  # Force the FFI routes for the reference bytes: the parity spec's own
  # pattern (remove the Native const around the example).
  def dump_via_ffi_routes(obj, canonical)
    had_native = defined?(::Yeptris::Native)
    native_const = ::Yeptris::Native if had_native
    ::Yeptris.send(:remove_const, :Native) if had_native
    ::Yeptris::CBOR.dump(obj, canonical: canonical)
  ensure
    ::Yeptris.const_set(:Native, native_const) if had_native
  end

  def both_routes(obj, canonical)
    native = begin
      [:ok, ::Yeptris::CBOR.dump(obj, canonical: canonical)]
    rescue StandardError => e
      [:err, e.class, e.message]
    end
    ref = begin
      [:ok, dump_via_ffi_routes(obj, canonical)]
    rescue StandardError => e
      [:err, e.class, e.message]
    end
    [native, ref]
  end

  CORPUS = [
    nil, true, false, 0, -1, 23, 24, 255, 256, 65_535, 65_536, 2**31, 2**40, 2**63 - 1,
    -2**63, -(2**40), 2**64 - 1, 2**63,
    0.0, -0.0, 0.5, 1.5, -1.5, 3.14159265358979, 1e300, 5e-324, 65_504.0, 1e-7, 100_000.0,
    1e19, 1.0 / 3.0, 16_777_217.0, 3.4028234663852886e38,
    "", "plain", "é日本語🎉", "a\x00b", "a\nb\tc", "", "x" * 300,
    # the reserved diagnostic words (the encoder's ledger)
    "undefined", "simple(32)", "simple(255)", "simple(10)", "simple(7)", "simple(24)",
    "simple(256)", "2001-12-14", "0x1F", "1e0", "42", "true", "~", "null",
    "abc".b, "abc".encode("US-ASCII"),
    [], {}, [[]], [{}], [{ "a" => [] }], [[[[[[{ "x" => [[1]] }]]]]]],
    { "a" => 1, "b" => [true, nil, "x"], "c" => { "d" => [] }, "q" => "42" },
    { "b" => 1, "a" => 2, "aa" => 3, "A" => 4, "" => 5, "ab" => 6, "a " => 8, "aé" => 9 },
    { :sym => :"quoted sym", "s" => [:x, :y], :"" => :"a b" },
    { 1 => 2, 1.5 => nil, "42" => 1, "yes" => 2, "" => 3 },
    { "undefined" => 1, "simple(32)" => 2, "a" => 3 },
    { ":a" => 1, :a => 2, "a" => 3 },
    { "shared" => ["dup", "dup"] },
    [2**64, -(2**64), 2**70], # bignums beyond int64: float re-render by the walk
    { "users" => (1..80).map { |i|
      { "id" => i, "name" => "User #{i}", "active" => i.even?, "score" => i * 1.5,
        "tags" => %w[a b c], "meta" => { "deep" => { "x" => i } } }
    } },
  ].freeze

  it "exists as the probe the dump route keys on" do
    expect(::Yeptris::Native).to respond_to(:dump_cbor)
    expect(::Yeptris::CBOR::NATIVE_DUMP).to be(true)
  end

  it "is byte-identical to the FFI routes on the corpus, both key orders" do
    CORPUS.each do |obj|
      [true, false].each do |canon|
        native, ref = both_routes(obj, canon)
        expect(native).to eq(ref), "#{obj.inspect[0, 60]} canonical=#{canon}"
      end
    end
  end

  it "is byte-identical on the canonical fixtures (round-tripped from JSON)" do
    require "json"
    require "cbor"
    rng = Random.new(7)
    corpus = { "users" => (1..200).map { |i|
      { "id" => i, "name" => "User #{i} #{rng.rand(999)}", "email" => "u#{i}@example.test",
        "created_at" => "2026-01-01T00:00:#{format('%02d', i % 60)}Z",
        "profile" => { "age" => 20 + i % 50, "city" => %w[a b c d][i % 4],
                       "preferences" => { "theme" => %w[light dark][i % 2],
                                          "notifications" => i.odd? } },
        "tags" => %w[alpha beta gamma], "meta" => { "deep" => { "x" => i * 1.5 } } }
    } }
    [true, false].each do |canon|
      expect(::Yeptris::CBOR.dump(corpus, canonical: canon))
        .to eq(dump_via_ffi_routes(corpus, canon))
    end
    # the dump round-trips through the native load
    expect(::Yeptris::CBOR.load(::Yeptris::CBOR.dump(corpus))).to eq(corpus)
    # and the cbor gem decodes the same bytes
    expect(::CBOR.decode(::Yeptris::CBOR.dump(corpus))).to eq(corpus)
  end

  it "keeps the canonical key order independent of insertion order" do
    a = { "b" => 1, "a" => 2, "cc" => 3, "c" => 4, 10 => 5, "" => 6 }
    b = { "" => 6, 10 => 5, "c" => 4, "cc" => 3, "a" => 2, "b" => 1 }
    expect(::Yeptris::CBOR.dump(a)).to eq(::Yeptris::CBOR.dump(b))
    expect(::Yeptris::CBOR.dump(a)).to eq(dump_via_ffi_routes(a, true))
    # non-canonical keeps insertion order (the two differ)
    expect(::Yeptris::CBOR.dump(a, canonical: false))
      .to eq(dump_via_ffi_routes(a, false))
    expect(::Yeptris::CBOR.dump(a, canonical: false))
      .not_to eq(::Yeptris::CBOR.dump(b, canonical: false))
  end

  # The canonical key records live in the walk's shared scratch array.
  # A nested canonical map appends its own records, which REALLOCs that
  # array while the outer map is still iterating its pairs — the outer
  # loop must re-read its slots from the live array. A slice cached
  # across the recursion dangled once the nested map grew the array past
  # its 16-record capacity (14+ entries under a 3-key outer map): the
  # outer pairs then emitted freed memory — "b" => 1 and "c" => 2 came
  # out as two false items and the engine's own decoder refused the bytes.
  it "keeps the outer map's records live across a nested canonical map that grows the scratch" do
    [13, 14, 15, 20, 40, 100].each do |ni|
      inner = (1..ni).to_h { |i| ["k#{i}", i] }
      outer = { "a" => inner, "b" => 1, "c" => 2 }
      native, ref = both_routes(outer, true)
      expect(native).to eq(ref), "nested=#{ni}"
      expect(::Yeptris::CBOR.load(::Yeptris::CBOR.dump(outer))).to eq(outer)
    end
    # the record-shaped corpus: a rows list whose maps each push records
    rows = { "rows" => (1..30).map { |i| { "id" => i, "name" => "n#{i}", "ok" => i.even? } },
             "total" => 30, "page" => 1 }
    expect(::Yeptris::CBOR.dump(rows)).to eq(dump_via_ffi_routes(rows, true))
    expect(::Yeptris::CBOR.load(::Yeptris::CBOR.dump(rows))).to eq(rows)
  end

  # The declined shapes: the ladder owns them, and its answer (bytes or
  # error) is unchanged by the native face being loaded.
  DECLINED = [
    Float::NAN, [Float::INFINITY], [-Float::INFINITY],
    "\xff".b, ["\xff".b], "\xff".dup.force_encoding("UTF-8"),
    "abc".encode("UTF-16LE"), "é".encode("ISO-8859-1"),
    { nil => 1 }, { true => 1 }, { false => 1 }, { 2**64 => 1 },
    [Date.new(2024, 1, 2)], [Time.utc(2024, 1, 2)], [Set[1]], [Object.new],
    [Struct.new(:a).new(1)], [Rational(1, 2)], [1..3],
    (a = [1]; [a, a]), (h = { "a" => 1 }; [h, h]), (c = []; c << c; c),
    { true => "t", false => "f", "a" => 1 },
  ].freeze

  it "declines the edge shapes to the ladder with the same answers" do
    DECLINED.each do |obj|
      [true, false].each do |canon|
        native, ref = both_routes(obj, canon)
        expect(native).to eq(ref), "#{obj.inspect[0, 60]} canonical=#{canon}"
      end
    end
  end

  it "answers nil from the raw face for a declined shape" do
    expect(::Yeptris::Native.dump_cbor(Float::NAN, true)).to be_nil
    expect(::Yeptris::Native.dump_cbor({ nil => 1 }, true)).to be_nil
    expect { ::Yeptris::CBOR.dump(Float::NAN) }
      .to raise_error(::Yeptris::CBOR::UnencodableError)
  end

  it "keeps the cheap shapes on the native face (no ladder fall-through)" do
    # a map whose keys/values are all inside the model must be answered
    # by the walk itself (not nil -> not the marshal/tree ladder)
    probe = { "a" => [1, 2.5, "x", true, nil], 7 => "seven", :s => :"t", 1.5 => 0 }
    expect(::Yeptris::Native.dump_cbor(probe, true)).to be_a(String)
    expect(::Yeptris::Native.dump_cbor(probe, false)).to be_a(String)
    expect(::Yeptris::Native.dump_cbor("undefined", true)).to eq("\xF7".b)
  end

  it "stays inside a generous wave-noise bound on the 5k-row dump" do
    big = { "rows" => (1..5000).map { |i| { "i" => i, "s" => "row #{i}" } } }
    ::Yeptris::CBOR.dump(big) # warm
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    ::Yeptris::CBOR.dump(big)
    t1 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    # the pre-#514 routes ran 17-141 ms here; the native walk ~3-8 ms
    expect((t1 - t0) * 1000).to be < 100
  end
end
