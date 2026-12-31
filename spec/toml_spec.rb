# frozen_string_literal: true

# The TOML 1.0.0 surface (yeptris-ruby#538; toml.h, engine 0.6.126+):
# `Yeptris::TOML.load` parses a TOML document into Ruby objects over
# the shared DOM. Skipped cleanly when the loaded engine lacks the
# face (YEPTRIS_WITH_TOML off, or an engine older than 0.6.126).

require "spec_helper"
require "stringio"

RSpec.describe Yeptris::TOML, if: Yeptris::TOML.available? do
  it "loads the TOML value kinds into Ruby objects" do
    src = <<~'TOML'
      title = "yeptris"
      count = 42
      ratio = 1.5
      enabled = true
      disabled = false
      literal = 'C:\Users\raw'
      escaped = "tab\there \"quoted\""
    TOML
    expect(described_class.load(src)).to eq(
      "title" => "yeptris",
      "count" => 42,
      "ratio" => 1.5,
      "enabled" => true,
      "disabled" => false,
      "literal" => "C:\\Users\\raw",
      "escaped" => "tab\there \"quoted\""
    )
  end

  it "normalizes integers and floats (bases, underscores, non-finite words)" do
    src = <<~TOML
      hex = 0xDEADBEEF
      oct = 0o755
      bin = 0b1010
      underscores = 1_000_000
      neg = -17
      float = 6.626e-34
      inf = inf
      ninf = -inf
      nan = nan
    TOML
    v = described_class.load(src)
    expect(v["hex"]).to eq(0xDEADBEEF)
    expect(v["oct"]).to eq(0o755)
    expect(v["bin"]).to eq(0b1010)
    expect(v["underscores"]).to eq(1_000_000)
    expect(v["neg"]).to eq(-17)
    expect(v["float"]).to eq(6.626e-34)
    expect(v["inf"]).to eq(Float::INFINITY)
    expect(v["ninf"]).to eq(-Float::INFINITY)
    expect(v["nan"]).to be_nan
  end

  it "decodes multiline strings (fence newline trimmed)" do
    src = "a = \"\"\"\nline1\nline2\"\"\"\nb = '''\nline1\nline2'''\n"
    expect(described_class.load(src)).to eq("a" => "line1\nline2", "b" => "line1\nline2")
  end

  it "loads tables, dotted keys, arrays, inline tables and arrays of tables" do
    src = <<~TOML
      [server]
      host = "localhost"
      ports = [8080, 8443]
      [server.tls]
      enabled = true
      inline = { a = 1, b = "two" }
      dotted.key = "v"
      [[users]]
      name = "alice"
      [[users]]
      name = "bob"
    TOML
    expect(described_class.load(src)).to eq(
      "server" => {
        "host" => "localhost",
        "ports" => [8080, 8443],
        "tls" => {
          "enabled" => true,
          "inline" => { "a" => 1, "b" => "two" },
          "dotted" => { "key" => "v" }
        }
      },
      "users" => [{ "name" => "alice" }, { "name" => "bob" }]
    )
  end

  it "keeps the four TOML date/time kinds as verbatim Strings" do
    src = <<~TOML
      odt = 1979-05-27T07:32:00Z
      odt_offset = 1979-05-27 07:32:00-07:00
      ldt = 1979-05-27T07:32:00
      ld = 1979-05-27
      lt = 07:32:00
      arr = [1979-05-27, 07:32:00]
    TOML
    v = described_class.load(src)
    expect(v).to eq(
      "odt" => "1979-05-27T07:32:00Z",
      "odt_offset" => "1979-05-27 07:32:00-07:00",
      "ldt" => "1979-05-27T07:32:00",
      "ld" => "1979-05-27",
      "lt" => "07:32:00",
      "arr" => ["1979-05-27", "07:32:00"]
    )
    expect(v.values_at("odt", "odt_offset", "ldt", "ld", "lt")).to all(be_a(String))
  end

  it "names the date/time kind in the engine DOM tag text" do
    src = "ld = 1979-05-27\nlt = 07:32:00\nldt = 1979-05-27T07:32:00\nodt = 1979-05-27T07:32:00Z\n"
    status = ::FFI::MemoryPointer.new(:int)
    ptr = Yeptris::FFI.yeptris_toml_parse(src, src.bytesize, 0, status)
    expect(status.read_int).to eq(Yeptris::FFI::OK)
    doc = Yeptris::Document.wrap_schema(ptr, :core_12, src)
    begin
      root = doc.root
      expect(root["ld"].tag).to eq("toml:local-date")
      expect(root["lt"].tag).to eq("toml:local-time")
      expect(root["ldt"].tag).to eq("toml:local-datetime")
      expect(root["odt"].tag).to eq("toml:offset-datetime")
      expect(root["odt"].tag_id).to eq(:timestamp)
      expect(root["odt"].value).to eq("1979-05-27T07:32:00Z")
    ensure
      doc.free
    end
  end

  it "keeps a quoted << key literal (no YAML merge semantics)" do
    expect(described_class.load("\"<<\" = { x = 1 }\n")).to eq("<<" => { "x" => 1 })
  end

  it "loads an empty document as an empty Hash" do
    expect(described_class.load("")).to eq({})
  end

  it "accepts an IO-like source (the shared input coercion)" do
    expect(described_class.load(StringIO.new("a = 1\n"))).to eq("a" => 1)
  end

  describe "errors" do
    it "raises Yeptris::TOML::Error (a Yeptris::Error) with the engine's line:col" do
      expect(Yeptris::TOML::Error.ancestors).to include(Yeptris::Error)

      expect { described_class.load("a = 1\nb = +01\n") }
        .to raise_error(Yeptris::TOML::Error) do |err|
          expect(err.status).to eq(Yeptris::FFI::ERROR_PARSE)
          expect(err.line).to eq(2)
          expect(err.col).to eq(5)
          expect(err.message).to include("invalid integer")
          expect(err.message).to include("at line 2, column 5")
        end
    end

    it "reports malformed tables and keys with their position" do
      cases = {
        "a = [1, 2\n" => ["unterminated array", 2, 1],
        "not toml" => ["expected '=' after key", 1, 5],
        "[a]\n[a]\n" => ["table already defined", 2, 4],
        "a = 1\na = 2\n" => ["duplicate key", 2, 5],
        "a = 1979-02-29\n" => ["invalid date day", 1, 5],
        "a.b = 1\n[a]\n" => ["table already defined", 2, 4]
      }
      cases.each do |src, (detail, line, col)|
        expect { described_class.load(src) }.to raise_error(Yeptris::TOML::Error) do |err|
          expect(err.message).to include(detail)
          expect(err.line).to eq(line)
          expect(err.col).to eq(col)
          expect(err.message).to include("at line #{line}, column #{col}")
        end
      end
    end

    it "carries the encoding failure's status and position" do
      expect { described_class.load("a = \"\xff\"\n") }
        .to raise_error(Yeptris::TOML::Error) do |err|
          expect(err.status).to eq(Yeptris::FFI::ERROR_ENCODING)
          expect(err.line).to eq(1)
          expect(err.col).to eq(6)
          expect(err.message).to include("invalid UTF-8")
        end
    end
  end

  it "frees the document on success and error paths (GC churn)" do
    100.times { described_class.load("a = [1, { b = \"x\" }]\n") }
    50.times do
      described_class.load("a = [1\n")
    rescue Yeptris::TOML::Error
      nil
    end
    GC.start
    expect(described_class.load("ok = true\n")).to eq("ok" => true)
  end

  it "exposes the capability probe" do
    expect(described_class.available?).to be(true)
    expect(Yeptris::FFI::TOML).to be(true)
  end
end
