# frozen_string_literal: true

# yeptris-ruby#514 — the stack-built CBOR load sink (Native.cbor_load):
# the decoder's callbacks stage every value and build each container
# post-order from its members' run (the JSON materializer's shape,
# #473). The objects are the previous sink's, verbatim: the differential
# suite compares against the FFI DOM route (decode + Node#to_ruby),
# with the one documented divergence the old sink carried (INT64_MIN
# renders as text).

require "spec_helper"

RSpec.describe "Yeptris::CBOR.load (the native face, yeptris-ruby#514)",
              if: defined?(::Yeptris::Native) && ::Yeptris::Native.respond_to?(:cbor_load) do
  def ffi_load(bytes)
    had_native = defined?(::Yeptris::Native)
    native_const = ::Yeptris::Native if had_native
    ::Yeptris.send(:remove_const, :Native) if had_native
    ::Yeptris::CBOR.load(bytes)
  ensure
    ::Yeptris.const_set(:Native, native_const) if had_native
  end

  def round_trip_value(v)
    data = ::Yeptris::CBOR.dump(v)
    got = ::Yeptris::CBOR.load(data)
    expect(got).to eq(v)
    expect(ffi_load(data)).to eq(v)
    got
  end

  it "loads the JSON data model identically to the FFI DOM route" do
    values = [
      nil, true, false, 0, -1, 2**31, 2**40, -2**40, 2**63 - 1, 2.5, -0.0, "", "text",
      "é日本語", [], {}, [[[]]],
      { "a" => [1, 2.5, nil, true, "x"], "b" => { "nested" => -3 } },
      { "k1" => "v1", "k2" => [1, 2, 3, 4], "k3" => { "deep" => { "x" => [true, false] } } },
    ]
    values.each do |v|
      got = ::Yeptris::Native.cbor_load(::Yeptris::CBOR.dump(v), false)
      expect(got).to eq(v)
      expect(got).to eq(ffi_load(::Yeptris::CBOR.dump(v)))
    end
  end

  it "keeps the map key shapes (interned frozen keys, insertion order)" do
    data = ::Yeptris::CBOR.dump({ "b" => 1, "a" => 2, "c" => 3 }, canonical: false)
    h = ::Yeptris::Native.cbor_load(data, false)
    expect(h.keys).to eq(%w[b a c])
    expect(h.keys).to all(be_frozen)
    # equal keys share one VALUE per parse (the key cache; the fstring)
    other = ::Yeptris::Native.cbor_load(::Yeptris::CBOR.dump({ "a" => 9 }), false)
    expect(other.keys.first).to equal(h.keys[1])
  end

  it "loads wide containers (the value-stack spill)" do
    wide = (1..5000).to_a
    expect(::Yeptris::Native.cbor_load(::Yeptris::CBOR.dump(wide), false)).to eq(wide)
    wide_map = (1..3000).to_h { |i| ["key#{i}", i] }
    expect(::Yeptris::Native.cbor_load(::Yeptris::CBOR.dump(wide_map), false)).to eq(wide_map)
    nested = (1..40).reduce([]) { |acc, _| [acc] }
    expect(::Yeptris::Native.cbor_load(::Yeptris::CBOR.dump(nested), false)).to eq(nested)
  end

  it "loads indefinite-length items and byte strings like the DOM route" do
    ["\x9f\x01\x02\xff".b, "\xbf\x61\x61\x01\xff".b, "\x42\xff\xfe".b,
     "\x5f\x41\x01\x41\x02\xff".b, "\x7f\x61a\x61b\xff".b].each do |bytes|
      expect(::Yeptris::Native.cbor_load(bytes, false)).to eq(ffi_load(bytes))
    end
  end

  it "keeps the documented INT64_MIN text divergence" do
    bytes = [0x3b, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff].pack("C*")
    expect(::Yeptris::Native.cbor_load(bytes, false)).to eq("-9223372036854775808")
    expect(ffi_load(bytes)).to eq(-(2**63)) # the DOM route answers the Integer
  end

  it "round-trips the container-heavy record corpus through dump and load" do
    rows = (1..300).map do |i|
      { "id" => i, "name" => "User #{i}", "active" => i.even?, "score" => i * 1.5,
        "tags" => %w[a b c], "meta" => { "deep" => { "x" => [i, nil, true] } } }
    end
    round_trip_value({ "users" => rows })
  end

  it "rejects malformed input with the ParseError class" do
    ["\xa1".b, "\x1b".b, "".b, "\xa2\x01".b].each do |bad|
      expect { ::Yeptris::Native.cbor_load(bad, false) }
        .to raise_error(::Yeptris::ParseError)
    end
  end

  it "keeps the strict flag (non-minimal arguments refused)" do
    bytes = "\x18\x01".b # int 1 in the 1-byte argument form (non-minimal)
    expect(::Yeptris::CBOR.load(bytes)).to eq(1)
    expect { ::Yeptris::CBOR.load(bytes, strict: true) }
      .to raise_error(::Yeptris::ParseError)
  end
end
