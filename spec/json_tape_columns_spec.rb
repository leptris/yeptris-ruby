# frozen_string_literal: true

# yeptris-ruby#445 — the columnar face's bulk reads (Tape#columns): ONE
# read per column. The typed columns must equal what the per-record
# face (Tape#value) answers for the records of that kind, on both
# paths — the native bundle's one-C-call reads and the pure-FFI reads
# the gem keeps for lanes without it — and the raw bytes must be the
# engine's columns verbatim.
require "spec_helper"

RSpec.describe "Yeptris::JSON::Tape#columns (yeptris-ruby#445)" do
  # tape.h's record kinds (the kinds column), ABI-pinned
  KIND_CODES = { doc: 0, null: 1, true: 2, false: 3, int: 4, float: 5, str: 6,
                 seq_open: 7, map_open: 8, close: 9 }.freeze

  USERS = '[{"users":[{"id":1,"name":"User 1","tags":["a","b"],"profile":{"age":21,"theme":"light"}},' \
          '{"id":2,"name":"User 2","tags":[],"profile":{"age":22,"theme":"light"}}]}]'.freeze
  SCALARS = '[null,true,false,0,-0,42,-9223372036854775808,9223372036854775807,9223372036854775808,' \
            '12345678901234567890123,1.5,-0.25,1e3,2.5e-8,0.1,1e23,"hello","",' \
            '"with \\u0041\\n\\t\\"\\\\\\/ escape","unicode: café ☕ 𝄞","\\ud83d\\ude00","\\u0000"]'.freeze
  NESTING = '{"a":[1,[2,[3,{"b":[4,{"c":"d"}]}]]],"e":{"f":{}},"g":"h"}'.freeze
  DOCS = {
    "users" => USERS, "scalars" => SCALARS, "nesting" => NESTING, "empty object" => "{}",
    "empty array" => "[]", "root string" => '"solo"', "root int" => "7",
    "whitespace" => " \n\t{ \"a\" : [ 1 , 2.5E2 , \"x\" ] } \r\n",
    "many pairs" => "{" + (0..2000).map { |i| %("k#{i}":#{i}) }.join(",") + "}",
  }.freeze

  def per_record(tape, kind)
    ks = tape.kinds
    ks.each_index.filter_map { |i| tape.value(i) if ks[i] == kind }
  end

  def expect_columns_match(src)
    tape = Yeptris::JSON::Tape.parse(src)
    begin
      cols = tape.columns
      expect(cols.count).to eq(tape.count)
      expect(cols.kinds).to eq(tape.kinds.map { |k| KIND_CODES.fetch(k) })
      # spans (off/len) and container links (off) are pinned per kind;
      # the literals' raw offsets are the engine's own (not part of
      # the contract) and are not asserted
      tape.kinds.each_index do |i|
        if (span = tape.span(i))
          expect(cols.offs[i]).to eq(span.first)
          expect(cols.lens[i]).to eq(span.last)
        elsif %i[seq_open map_open close].include?(tape.kinds[i])
          expect(cols.offs[i]).to eq(tape.match(i))
          expect(cols.lens[i]).to eq(0)
        end
      end
      expect(cols.ints).to eq(per_record(tape, :int))
      expect(cols.floats).to eq(per_record(tape, :float))
      expect(cols.strs).to eq(per_record(tape, :str))
      expect(cols.strs.map(&:encoding).uniq).to eq([Encoding::UTF_8]) unless cols.strs.empty?
      # the raw bytes ARE the columns: one bulk read each
      expect(cols.kinds_bytes.bytesize).to eq(tape.count)
      expect(cols.kinds_bytes.unpack("C*")).to eq(cols.kinds)
      expect(cols.offs_bytes.bytesize).to eq(tape.count * 4)
      expect(cols.offs_bytes.unpack("#{Yeptris::FFI::NATIVE_U32}*")).to eq(cols.offs)
      expect(cols.lens_bytes.unpack("#{Yeptris::FFI::NATIVE_U32}*")).to eq(cols.lens)
      cols
    ensure
      tape.free
    end
  end

  it "reads the raw columns as the engine laid them out (native u32 offs/lens)" do
    src = '{"b":"xy"}'
    tape = Yeptris::JSON::Tape.parse(src)
    cols = tape.columns
    # DOC, MAP_OPEN, STR(b), STR(xy), CLOSE — the spans index the bytes
    expect(cols.kinds).to eq([0, 8, 6, 6, 9])
    expect(cols.offs).to eq([0, 4, 2, 6, 1])
    expect(cols.lens).to eq([0, 0, 1, 2, 0])
    expect(cols.strs).to eq(%w[b xy])
    expect(cols.ints).to eq([])
    expect(cols.floats).to eq([])
    expect(src.byteslice(cols.offs[3], cols.lens[3])).to eq("xy")
    tape.free
    expect { cols.count }.to raise_error(Yeptris::JSON::Tape::Error, /freed/)
  end

  it "answers the same Columns object on every call (the reads memoize)" do
    tape = Yeptris::JSON::Tape.parse(USERS)
    expect(tape.columns).to equal(tape.columns)
    tape.free
  end

  DOCS.each do |name, src|
    it "matches the per-record face on #{name} (#{src[0, 30].inspect})" do
      expect_columns_match(src)
    end

    it "matches the per-record face on #{name} through the pure-FFI reads" do
      stub_const("Yeptris::JSON::Tape::Columns::NATIVE", false)
      expect_columns_match(src)
    end
  end

  it "keeps exact Bignums, the float shapes and every escape form in the typed columns" do
    tape = Yeptris::JSON::Tape.parse(SCALARS)
    cols = tape.columns
    expect(cols.ints).to eq([0, 0, 42, -9_223_372_036_854_775_808, 9_223_372_036_854_775_807,
                             9_223_372_036_854_775_808, 12_345_678_901_234_567_890_123])
    expect(cols.floats).to eq([1.5, -0.25, 1000.0, 2.5e-8, 0.1, 9.999999999999999e22])
    expect(cols.strs).to eq(["hello", "", "with A\n\t\"\\/ escape", "unicode: café ☕ 𝄞", "😀", "\u0000"])
    tape.free
  end

  it "shares one String object for repeated short strings on the native path (the token cache)" do
    skip "native column reads not loaded" unless Yeptris::JSON::Tape::Columns::NATIVE
    tape = Yeptris::JSON::Tape.parse(USERS)
    strs = tape.columns.strs
    lights = strs.select { |s| s == "light" }
    expect(lights.size).to eq(2)
    expect(lights.map(&:object_id).uniq.size).to eq(1)
    tape.free
  end

  it "exposes the capability the binding probes" do
    native_face = defined?(::Yeptris::Native) && ::Yeptris::Native.const_defined?(:TAPE_COLUMNS, false)
    expect(Yeptris::JSON::Tape::Columns::NATIVE).to eq(native_face ? true : false)
  end

  # yeptris-ruby#525: the native tape_* helpers own malloc/realloc
  # scratch (the ivals/dvals convert buffer and the escape-decode
  # scratch) and hand its lifetime to rb_ensure so a raise out of an
  # allocation cannot leak it. These two pins exercise the paths the
  # helpers take around that scratch: the escape scratch's realloc
  # growth across increasingly long escaped strings, and a GC-live
  # read window (GC.stress allocates at every step — the staged
  # strings and the result Array must stay rooted across the ensure
  # frame).
  it "grows the escape scratch across long escaped strings (native + FFI agree)" do
    src = '["short","' + ('a\\n' * 120) + '","' + ('\\u0041' * 80) + '","' +
          ('\\t' * 200) + '"]'
    want = ["short", "a\n" * 120, "A" * 80, "\t" * 200]
    tape = Yeptris::JSON::Tape.parse(src)
    begin
      expect(tape.columns.strs).to eq(want)
    ensure
      tape.free
    end
  end

  it "keeps the typed columns intact when the GC runs during the native reads (GC.stress)" do
    tape = Yeptris::JSON::Tape.parse(SCALARS)
    cols = tape.columns
    prev = GC.stress
    begin
      GC.stress = true
      expect(cols.ints.first(3)).to eq([0, 0, 42])
      expect(cols.floats).to eq([1.5, -0.25, 1000.0, 2.5e-8, 0.1, 9.999999999999999e22])
      expect(cols.strs).to eq(["hello", "", "with A\n\t\"\\/ escape", "unicode: café ☕ 𝄞", "😀", "\u0000"])
    ensure
      GC.stress = prev
      tape.free
    end
  end
end
