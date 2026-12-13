# frozen_string_literal: true

require "spec_helper"
require "date"
require "time"
require "json"

# yeptris-ruby#455 — the dump writes UTF-8 and honors a string's DECLARED
# encoding on every route. Before: the native walk and the marshal route
# wrote RSTRING_PTR byte-wise (a UTF-16 string came out as "a\0", a
# Latin-1 one as invalid UTF-8 labelled UTF-8) and the per-node walk raised
# Encoding::CompatibilityError — where JSON.generate transcodes (UTF-16,
# ISO-8859-1, Shift_JIS, Windows-1252…) or raises GeneratorError.
#
# The contract, one rule in C (json_dump.c jb_string) and in Ruby
# (lib/yeptris/json.rb dump_text), pinned here on every route the leg can
# reach: native (the bundle), marshal (Marshal bytes -> the engine), the
# per-node builder (compact, and always behind pretty).
#
# - UTF-8, US-ASCII and ASCII-8BIT are TRUSTED: their bytes are written
#   as they are, unvalidated (the hot path pays one encoding compare).
# - Any other encoding is text: ASCII-only bytes already are the text;
#   the rest is transcoded to UTF-8.
# - A transcode failure (broken in its own encoding, a dummy encoding, an
#   unconvertible byte) is a DumpError naming the encoding — never a
#   silent byte-wise write.
#
# The trusted three passing through where JSON.generate raises
# GeneratorError (a non-ASCII binary string, a broken UTF-8 string) is
# the gem's documented divergence, pinned below.
#
# yeptris#1886 (engine 0.6.112) narrows that divergence to the routes
# that WRITE bytes: the engine's builder now validates UTF-8 at the
# system boundary, so a route that raises a document (the per-node
# walk, and always behind pretty) answers EncodingError for bytes that
# are not UTF-8 — the document is never built, so no unreadable stream
# can leave the gem on those routes. The native walk and the marshal
# reader build no document and keep the pass-through.
RSpec.describe "Yeptris::JSON.dump string encodings (yeptris-ruby#455)" do
  def without_native
    had = ::Yeptris.const_defined?(:Native, false)
    nat = ::Yeptris.const_get(:Native, false) if had
    ::Yeptris.send(:remove_const, :Native) if had
    yield
  ensure
    ::Yeptris.const_set(:Native, nat) if had
  end

  def without_marshal_face
    had = ::Yeptris::FFI.const_defined?(:MARSHAL_JSON, false)
    nat = ::Yeptris::FFI.const_get(:MARSHAL_JSON, false) if had
    ::Yeptris::FFI.send(:remove_const, :MARSHAL_JSON) if had
    ::Yeptris::FFI.const_set(:MARSHAL_JSON, false)
    yield
  ensure
    ::Yeptris::FFI.send(:remove_const, :MARSHAL_JSON)
    ::Yeptris::FFI.const_set(:MARSHAL_JSON, nat) if had
  end

  def capable?(name)
    ::Yeptris::FFI.const_defined?(name, false) && ::Yeptris::FFI.const_get(name, false)
  end

  # route name => the dump call. Route forcing rides the parity specs'
  # own idiom (remove the capability const around the call).
  def routes
    @routes ||= begin
      r = {}
      r["native"] = ->(obj) { ::Yeptris::JSON.dump(obj) } if ::Yeptris::JSON::NATIVE_DUMP
      r["marshal"] = ->(obj) { without_native { ::Yeptris::JSON.dump(obj) } } if capable?(:MARSHAL_JSON)
      if capable?(:JSON_EX)
        r["per-node"] = ->(obj) { without_native { without_marshal_face { ::Yeptris::JSON.dump(obj) } } }
      end
      r["pretty"] = ->(obj) { ::Yeptris::JSON.dump(obj, pretty: true) } if capable?(:JSON_PRETTY)
      r.freeze
    end
  end

  def compact_routes
    routes.reject { |name, _| name == "pretty" }
  end

  # The routes that CROSS the engine's builder (yeptris#1886's UTF-8
  # gate) and the routes that write bytes without building a document.
  def builder_routes
    @builder_routes ||= routes.slice("per-node", "pretty").freeze
  end

  def byte_routes
    @byte_routes ||= routes.reject { |name, _| builder_routes.key?(name) }.freeze
  end

  # label => [the string, the UTF-8 text it must come out as]
  TRANSCODED = {
    "UTF-16LE (the issue's repro)" => ["a".encode("UTF-16LE"), "a"],
    "UTF-16LE é" => ["héllo".encode("UTF-16LE"), "héllo"],
    "UTF-16BE é" => ["héllo".encode("UTF-16BE"), "héllo"],
    "UTF-32LE é" => ["héllo".encode("UTF-32LE"), "héllo"],
    "UTF-32BE 日本語" => ["日本語".encode("UTF-32BE"), "日本語"],
    "ISO-8859-1 é" => ["é".encode("ISO-8859-1"), "é"],
    "Windows-1252 €" => ["€".encode("Windows-1252"), "€"],
    "Shift_JIS 日本" => ["日本".encode("Shift_JIS"), "日本"],
    "EUC-JP 日本" => ["日本".encode("EUC-JP"), "日本"],
    "ISO-8859-1, ASCII-only (the bytes already are the text)" => ["plain 42".encode("ISO-8859-1"), "plain 42"],
    "UTF-16LE, ASCII-only (the bytes are NOT the text: 61 00)" => ["ab".encode("UTF-16LE"), "ab"],
  }.freeze

  # label => [the string, its bytes as the output must carry them]
  TRUSTED = {
    "UTF-8" => ["é日本語", "é日本語"],
    "US-ASCII" => ["abc".encode("US-ASCII"), "abc"],
    "ASCII-8BIT, ASCII-only" => ["abc".b, "abc"],
    "ASCII-8BIT holding UTF-8 bytes" => ["é".b, "é"],
  }.freeze

  # label => [the string, its bytes as the BYTE-WRITING routes carry them]
  ILL_FORMED = {
    "ASCII-8BIT holding bytes that are not UTF-8 (the corpus's pass-through)" => ["\xFF\xFE".b, "\xFF\xFE"],
    "UTF-8, broken (never validated on the walk)" => [(+"abc\xFFdef").force_encoding("UTF-8"), "abc\xFFdef"],
    "US-ASCII, broken (same)" => [(+"\xE9").force_encoding("US-ASCII"), "\xE9"],
  }.freeze

  # label => [the string, the encoding name the DumpError carries, its JSON.generate refusal]
  REJECTED = {
    "Shift_JIS, broken (an incomplete multibyte sequence)" => [(+"\x81").force_encoding("Shift_JIS"), "Shift_JIS"],
    "UTF-16LE, broken (an odd byte count)" => [(+"a").force_encoding("UTF-16LE"), "UTF-16LE"],
    "UTF-7 (a dummy encoding: no converter)" => [(+"abc").force_encoding("UTF-7"), "UTF-7"],
    "Windows-1252 holding an undefined byte (0x81)" => [(+"\x81").force_encoding("Windows-1252"), "Windows-1252"],
  }.freeze

  it "has at least one route to pin" do
    expect(routes).not_to be_empty
  end

  describe "a string in another text encoding is transcoded to UTF-8" do
    TRANSCODED.each do |label, (str, text)|
      it "#{label} — on every route" do
        host = { "message" => str, "nested" => [str, { "in" => str }] }
        routes.each do |route, dump|
          out = dump.call(host)
          expected = route == "pretty" ? JSON.pretty_generate(host) : JSON.generate(host)
          expect(out).to eq(expected), route
          expect(out.encoding).to eq(Encoding::UTF_8), route
          expect(out).to include(text), route
          expect(out).not_to end_with("\n"), route
          expect(::Yeptris::JSON.load(out)).to eq("message" => text, "nested" => [text, { "in" => text }]), route
        end
      end
    end

    it "the issue's repro answers {\"message\":\"a\"} — not the bytes 61 00" do
      compact_routes.each do |route, dump|
        expect(dump.call({ message: "a".encode("UTF-16LE") })).to eq('{"message":"a"}'), route
      end
    end

    it "transcodes keys alongside values, and leaves the core types alone" do
      host = { "a".encode("UTF-16LE") => ["k".encode("UTF-16LE"), :sym, 1, 2.5, nil, true,
                                          Time.utc(2024, 1, 2, 3, 4, 5), Date.new(2024, 1, 2)] }
      compact_routes.each do |route, dump|
        expect(dump.call(host)).to eq('{"a":["k","sym",1,2.5,null,true,"2024-01-02T03:04:05Z","2024-01-02"]}'), route
      end
    end
  end

  describe "a string in a trusted encoding is written as its bytes (unchanged)" do
    TRUSTED.each do |label, (str, bytes)|
      it "#{label} — on every route" do
        host = { "k" => [str] }
        routes.each do |route, dump|
          out = dump.call(host)
          expected = route == "pretty" ? "{\n  \"k\": [\n    \"#{bytes}\"\n  ]\n}" : "{\"k\":[\"#{bytes}\"]}"
          expect(out.b).to eq(expected.b), route
          expect(out.encoding).to eq(Encoding::UTF_8), route
        end
      end
    end

    it "is the documented divergence from JSON.generate for the byte strings it refuses" do
      ["\xFF\xFE".b, (+"abc\xFFdef").force_encoding("UTF-8")].each do |str|
        expect { JSON.generate("k" => str) }.to raise_error(JSON::GeneratorError)
        expect { ::Yeptris::JSON.dump({ "k" => str }) }.not_to raise_error
      end
    end
  end

  # yeptris#1886 (engine 0.6.112): the engine's builder validates UTF-8
  # at the system boundary — a scalar value, a mapping key or a bulk
  # slice carrying ill-formed bytes answers ERROR_ENCODING with the
  # document untouched and the reason (a byte offset into the entry
  # blob) on the error channel. The builder routes therefore refuse the
  # byte pass-through the three cells above used to pin; the byte-writing
  # routes build no document and keep it (the divergence JSON.generate
  # refuses). The gem names the offending string the offset cannot.
  describe "a trusted-encoding string whose bytes are ill-formed UTF-8 is refused by the builder" do
    ILL_FORMED.each do |label, (str, bytes)|
      it "#{label} — EncodingError on the builder routes, bytes on the byte-writing ones" do
        # never a vacuous pass on a leg without the builder routes
        expect(builder_routes).not_to be_empty
        host = { "k" => [str] }
        builder_routes.each do |route, dump|
          raised = nil
          begin
            dump.call(host)
          rescue ::Yeptris::JSON::Error => e
            raised = e
          end
          expect(raised).to be_a(::Yeptris::JSON::EncodingError), route
          # a DumpError: the class the builder routes raised before the
          # engine gated the boundary, so no existing rescue breaks
          expect(raised).to be_a(::Yeptris::JSON::DumpError), route
          # the engine's own reason, byte offset and all
          expect(raised.message).to match(/ill-formed UTF-8 at byte \d+/), route
          # the string the offset cannot name, and the fix
          expect(raised.message).to include("#{str.inspect} in #{str.encoding.name}"), route
          expect(raised.message).to include("requires valid UTF-8"), route
          expect(raised.message).to include("encode the string to UTF-8 first"), route
        end
        byte_routes.each do |route, dump|
          expect(dump.call(host).b).to eq("{\"k\":[\"#{bytes}\"]}".b), route
        end
      end
    end

    it "names an ill-formed KEY — the first offender in the walk's own order" do
      raised = nil
      begin
        without_native do
          without_marshal_face { ::Yeptris::JSON.dump({ "\xFF".b => ["\xE9".b] }) }
        end
      rescue ::Yeptris::JSON::EncodingError => e
        raised = e
      end
      expect(raised.message).to include('"\\xFF" in ASCII-8BIT')
    end
  end

  describe "a string that cannot be transcoded is a DumpError naming the encoding" do
    REJECTED.each do |label, (str, enc_name)|
      it "#{label} — on every route" do
        routes.each do |route, dump|
          expect { dump.call({ "k" => [str] }) }
            .to raise_error(::Yeptris::JSON::DumpError, /cannot dump a String in #{Regexp.escape(enc_name)}/), route
        end
        # JSON.generate refuses the same input, with its own class
        expect { JSON.generate("k" => str) }.to raise_error(JSON::GeneratorError)
      end
    end

    it "carries the transcoder's reason and the fix, under the gem's Error" do
      str = (+"\x81").force_encoding("Shift_JIS")
      routes.each do |route, dump|
        raised = nil
        begin
          dump.call({ "k" => str })
        rescue ::Yeptris::JSON::DumpError => e
          raised = e
        end
        expect(raised.message).to eq('cannot dump a String in Shift_JIS: incomplete "\x81" on Shift_JIS ' \
                                     "(JSON.dump writes UTF-8; encode the string to UTF-8 first)"), route
        expect(raised).to be_a(::Yeptris::JSON::Error), route
      end
    end
  end

  describe "the Ruby-side rule (dump_text)" do
    it "returns the same object for the trusted encodings and ASCII-only text" do
      ["é", "abc".encode("US-ASCII"), "\xFF".b, "plain".encode("ISO-8859-1")].each do |str|
        expect(::Yeptris::JSON.dump_text(str)).to equal(str)
      end
    end

    it "returns the UTF-8 twin for text in another encoding" do
      out = ::Yeptris::JSON.dump_text("日本".encode("Shift_JIS"))
      expect(out).to eq("日本")
      expect(out.encoding).to eq(Encoding::UTF_8)
    end
  end

  describe "the marshal route hands named-encoding strings to the per-node walk" do
    # The engine's marshal reader DISCARDS Marshal's encoding wrapper and
    # writes the bytes, so the route answers nil for a tree carrying one
    # (the caller falls through to the per-node walk, which transcodes).
    # The detector is the wrapper's own key record — the `:encoding`
    # symbol, written in full the first time it appears in a stream.
    before { skip "marshal dump face unavailable" unless routes.key?("marshal") }

    it "keeps the route for UTF-8, US-ASCII and ASCII-8BIT strings" do
      expect(::Yeptris::JSON.send(:marshal_json_dump, { "k" => "é" })).to eq('{"k":"é"}')
      expect(::Yeptris::JSON.send(:marshal_json_dump, { "k" => "abc".encode("US-ASCII") })).to eq('{"k":"abc"}')
      expect(::Yeptris::JSON.send(:marshal_json_dump, { "k" => "\xFF\xFE".b })).to eq("{\"k\":\"\xFF\xFE\"}")
      expect(::Yeptris::JSON.send(:marshal_json_dump, { "k" => (+"\xF0").force_encoding("UTF-8") })).to eq("{\"k\":\"\xF0\"}")
    end

    it "answers nil for a string in a named encoding, wherever it sits" do
      ["a".encode("UTF-16LE"), "é".encode("ISO-8859-1"), "abc".encode("Shift_JIS")].each do |str|
        expect(::Yeptris::JSON.send(:marshal_json_dump, str)).to be_nil
        expect(::Yeptris::JSON.send(:marshal_json_dump, { str => 1 })).to be_nil
        expect(::Yeptris::JSON.send(:marshal_json_dump, { "deep" => [{ "in" => [str] }] })).to be_nil
      end
    end

    it "is not tripped by the STRING 'encoding', only by the symbol record" do
      expect(::Yeptris::JSON.send(:marshal_json_dump, { "encoding" => "UTF-8" })).to eq('{"encoding":"UTF-8"}')
      expect(::Yeptris::JSON.send(:marshal_json_dump, { "text" => "the :encoding ivar" })).to eq('{"text":"the :encoding ivar"}')
      # a user's :encoding SYMBOL takes the slow route and dumps identically
      expect(::Yeptris::JSON.send(:marshal_json_dump, { encoding: "UTF-8" })).to be_nil
      expect(without_native { ::Yeptris::JSON.dump({ encoding: "UTF-8" }) }).to eq('{"encoding":"UTF-8"}')
    end
  end

  describe "no trailing newline on the per-node route for non-ASCII text" do
    # The strip counted CHARACTERS (`out[0, bytesize - 1]`), so a document
    # with multibyte text kept the writer's newline on the per-node route
    # while the native route stripped it — byte parity broke on exactly
    # the strings #455 routes there.
    it "matches JSON.generate byte for byte" do
      skip "needs yeptris_serialize_json_ex" unless routes.key?("per-node")
      host = { "k" => "é日本語", "list" => ["é"] }
      out = routes["per-node"].call(host)
      expect(out).to eq(JSON.generate(host))
      expect(out).not_to end_with("\n")
    end

    it "pretty output ends with the closing brace" do
      skip "needs yeptris_serialize_json_pretty" unless routes.key?("pretty")
      expect(routes["pretty"].call({ "k" => "é" })).to eq("{\n  \"k\": \"é\"\n}")
    end
  end
end
