# frozen_string_literal: true

# The JMESPath query face (yeptris-ruby#538; jmespath.h, engine
# 0.6.126+): `Yeptris::JMESPath.search(expression, data)` over a JSON
# or YAML String, or a Ruby object through the JSON dump route.
# Skipped cleanly when the loaded engine lacks the face.

require "spec_helper"

RSpec.describe Yeptris::JMESPath, if: Yeptris::JMESPath.available? do
  let(:json) do
    '{"foo":{"bar":[1,2,3],"baz":"qux"},' \
      '"list":[{"a":1,"b":"x"},{"a":4,"b":"y"},{"a":10,"b":"z"}],' \
      '"n":-3,"f":1.5,"s":"héllo","t":true,"z":null}'
  end

  it "evaluates field paths, projections, filters and pipes over a JSON String" do
    expect(described_class.search("foo.bar", json)).to eq([1, 2, 3])
    expect(described_class.search("foo.bar[0]", json)).to eq(1)
    expect(described_class.search("foo.nope", json)).to be_nil
    expect(described_class.search("list[*].a", json)).to eq([1, 4, 10])
    expect(described_class.search("list[?a > `2`].b", json)).to eq(%w[y z])
    expect(described_class.search("list[*].a | [1]", json)).to eq(4)
    expect(described_class.search("list[*].{name: b, value: a}", json)).to eq(
      [{ "name" => "x", "value" => 1 },
       { "name" => "y", "value" => 4 },
       { "name" => "z", "value" => 10 }]
    )
    expect(described_class.search("sort_by(list, &a)[].b", json)).to eq(%w[x y z])
  end

  it "returns the JSON six kinds as Ruby objects with exact types" do
    expect(described_class.search("n", json)).to eq(-3)
    expect(described_class.search("n", json)).to be_a(Integer)
    expect(described_class.search("f", json)).to eq(1.5)
    expect(described_class.search("f", json)).to be_a(Float)
    expect(described_class.search("s", json)).to eq("héllo")
    expect(described_class.search("s", json).encoding).to eq(Encoding::UTF_8)
    expect(described_class.search("t", json)).to be(true)
    expect(described_class.search("z", json)).to be_nil
    expect(described_class.search("missing", json)).to be_nil
    expect(described_class.search("foo.bar", json)).to be_a(Array)
    expect(described_class.search("foo", json)).to be_a(Hash)
  end

  it "preserves object member order and loads empty containers" do
    expect(described_class.search("@", '{"b":1,"a":2}').keys).to eq(%w[b a])
    expect(described_class.search("e", '{"e":[],"o":{}}')).to eq([])
    expect(described_class.search("o", '{"e":[],"o":{}}')).to eq({})
  end

  it "evaluates over a YAML String (the DOM route)" do
    yaml = <<~YAML
      server:
        host: localhost
        ports:
          - 8080
          - 8443
      users:
        - name: alice
          admin: true
        - name: bob
          admin: false
    YAML
    expect(described_class.search("server.host", yaml)).to eq("localhost")
    expect(described_class.search("server.ports[1]", yaml)).to eq(8443)
    expect(described_class.search("users[?admin].name", yaml)).to eq(["alice"])
  end

  it "parses String data as strict JSON first, YAML otherwise" do
    # valid JSON: JSON typing (1e3 is a number)
    expect(described_class.search("@", "123")).to eq(123)
    expect(described_class.search("@", '"123"')).to eq("123")
    expect(described_class.search("@", "1e3")).to eq(1000.0)
    # not strict JSON: YAML (plain scalar, flow-with-comment)
    expect(described_class.search("@", "hello")).to eq("hello")
    expect(described_class.search("@", "a: 1\nb: [x, y]\n")).to eq("a" => 1, "b" => %w[x y])
    # the YAML leg uses the first document of a stream
    expect(described_class.search("@", "a: 1\n---\nb: 2\n")).to eq("a" => 1)
    # an empty YAML stream is nil (YAML.load's answer)
    expect(described_class.search("@", "")).to be_nil
    expect(described_class.search("a", "")).to be_nil
  end

  it "evaluates a Ruby object through the JSON dump route" do
    data = { "ids" => [1, 2, 3], "name" => "alpha", "ok" => true, "nil" => nil, "sub" => { "x" => 1.5 } }
    expect(described_class.search("ids", data)).to eq([1, 2, 3])
    expect(described_class.search("sub.x", data)).to eq(1.5)
    expect(described_class.search("@", data)).to eq(data)
    # symbol keys dump as strings (the JSON data model)
    expect(described_class.search("a", { a: [1, 2] })).to eq([1, 2])
    expect(described_class.search("@", [1, { "a" => [true, nil] }])).to eq([1, { "a" => [true, nil] }])
  end

  it "returns non-finite floats from a YAML document as Floats" do
    expect(described_class.search("a", "a: 1e400\n")).to be_a(Float)
    expect(described_class.search("a", "a: 1e400\n")).to eq(Float::INFINITY)
    expect(described_class.search("a", "a: -1e400\n")).to eq(-Float::INFINITY)
  end

  it "handles deeply nested results without Ruby recursion" do
    depth = 200
    src = ("[" * depth) + "1" + ("]" * depth)
    value = described_class.search("@", src)
    depth.times { value = value.first }
    expect(value).to eq(1)
  end

  describe "error classes" do
    it "mirrors the engine's five JMESPath classes" do
      expect(Yeptris::JMESPath::Error.ancestors).to include(Yeptris::Error)
      %i[SyntaxError UnknownFunctionError InvalidArityError InvalidTypeError
         InvalidValueError].each do |name|
        expect(described_class.const_get(name).ancestors).to include(Yeptris::JMESPath::Error)
      end
    end

    it "raises SyntaxError with the expression column" do
      expect { described_class.search("", "{}") }
        .to raise_error(Yeptris::JMESPath::SyntaxError) do |err|
          expect(err.status).to eq(Yeptris::FFI::ERROR_JMESPATH_SYNTAX)
          expect(err.line).to eq(1)
          expect(err.col).to eq(1)
          expect(err.message).to include("syntax error")
        end
      expect { described_class.search("foo.", "{}") }
        .to raise_error(Yeptris::JMESPath::SyntaxError) do |err|
          expect(err.line).to eq(1)
          expect(err.col).to eq(5)
          expect(err.message).to include("at line 1, column 5")
        end
      expect { described_class.search("foo[", "{}") }
        .to raise_error(Yeptris::JMESPath::SyntaxError)
    end

    it "raises UnknownFunctionError for a name outside the built-in table" do
      expect { described_class.search("unknown_function(`1`)", "{}") }
        .to raise_error(Yeptris::JMESPath::UnknownFunctionError) do |err|
          expect(err.status).to eq(Yeptris::FFI::ERROR_JMESPATH_UNKNOWN_FUNCTION)
          expect(err.message).to include("unknown_function")
        end
    end

    it "raises InvalidArityError for a wrong argument count" do
      expect { described_class.search("abs()", "{}") }
        .to raise_error(Yeptris::JMESPath::InvalidArityError) do |err|
          expect(err.status).to eq(Yeptris::FFI::ERROR_JMESPATH_ARITY)
          expect(err.message).to include("invalid-arity")
        end
      expect { described_class.search("abs(`1`, `2`)", "{}") }
        .to raise_error(Yeptris::JMESPath::InvalidArityError)
    end

    it "raises InvalidTypeError for a function argument type mismatch" do
      expect { described_class.search("abs(s)", json) }
        .to raise_error(Yeptris::JMESPath::InvalidTypeError) do |err|
          expect(err.status).to eq(Yeptris::FFI::ERROR_JMESPATH_TYPE)
          expect(err.line).to eq(0)
          expect(err.message).to include("invalid-type")
        end
      expect { described_class.search("length(n)", json) }
        .to raise_error(Yeptris::JMESPath::InvalidTypeError)
    end

    it "raises InvalidValueError for a zero slice step" do
      expect { described_class.search("foo.bar[8:2:0]", json) }
        .to raise_error(Yeptris::JMESPath::InvalidValueError) do |err|
          expect(err.status).to eq(Yeptris::FFI::ERROR_JMESPATH_VALUE)
          expect(err.message).to include("slice step cannot be zero")
        end
    end

    it "raises Yeptris::ParseError when the String data is neither JSON nor YAML" do
      expect { described_class.search("@", "a: [1\n") }
        .to raise_error(Yeptris::ParseError) do |err|
          expect(err.message).to include("parse failed")
          expect(err.message).to include("line 2")
        end
    end

    it "propagates JSON::DumpError for an object the dump route refuses" do
      expect { described_class.search("@", Object.new) }
        .to raise_error(Yeptris::JSON::DumpError)
    end
  end

  it "frees expressions, documents and results on every path (GC churn)" do
    100.times { described_class.search("list[*].a", json) }
    50.times do
      described_class.search("foo.", "{}")
    rescue Yeptris::JMESPath::SyntaxError
      nil
    end
    50.times do
      described_class.search("abs(s)", json)
    rescue Yeptris::JMESPath::InvalidTypeError
      nil
    end
    GC.start
    expect(described_class.search("n", json)).to eq(-3)
  end

  it "exposes the capability probe" do
    expect(described_class.available?).to be(true)
    expect(Yeptris::FFI::JMESPATH).to be(true)
  end

  # The result materializer reads YeptrisJmesValue by the frozen
  # FFI::JMES_VALUE_OFFSET offsets, so the FFI layout must mirror the
  # engine struct (jmespath.h). Pinned against the header when it is
  # reachable (the CI checkout, YEPTRIS_SRC, the sibling dev tree).
  it "mirrors sizeof(yeptris_jmes_value) and its field offsets from the header" do
    header = [
      ENV["YEPTRIS_SRC"],
      File.expand_path("../libyeptris-src/src", __dir__),
      (Gem.loaded_specs["yeptris"]&.gem_dir &&
        File.join(Gem.loaded_specs["yeptris"].gem_dir, "vendor", "libyeptris", "src")),
      File.expand_path("../../yeptris/src", __dir__)
    ].compact.map { |r| File.join(r, "include", "yeptris", "jmespath.h") }
     .find { |h| File.file?(h) }
    skip "engine jmespath.h not reachable (set YEPTRIS_SRC)" unless header

    text = File.read(header, encoding: "UTF-8").gsub(%r{/\*.*?\*/}m, "")
    body = text[/typedef\s+struct\s+yeptris_jmes_value\s*\{(.*?)\}\s*YeptrisJmesValue\s*;/m, 1]
    raise "jmespath.h: yeptris_jmes_value body not found" unless body

    sizes = { "uint8_t" => 1, "int64_t" => 8, "double" => 8, "size_t" => 8 }
    offsets = {}
    at = 0
    align = 1
    body.scan(/^\s*([^;]+?)\s+([A-Za-z_]\w*)\s*;/) do |type, name|
      type = type.strip
      size = type.end_with?("*") ? 8 : sizes[type]
      raise "jmespath.h: unmapped field type #{type.inspect}" unless size

      at += (size - (at % size)) % size
      offsets[name] = at
      at += size
      align = size if size > align
    end
    expect(offsets).not_to be_empty

    expect(Yeptris::FFI::JmesValue.size).to eq(at + (align - (at % align)) % align)
    expect(Yeptris::FFI::JMES_VALUE_OFFSET.transform_keys(&:to_s)).to eq(offsets)
  end
end
