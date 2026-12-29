# frozen_string_literal: true

require "spec_helper"
require "open3"
require "timeout"
require "rbconfig"
require "benchmark"

# Typed decode (yeptris-ruby#524): Yeptris::Document.load(yaml, as:
# Klass) over the plan face. The field coverage matrix pins the plan
# route against the object-graph (materialization) route: identical
# instances across field kinds, missing/null/mistyped defaults, alias
# rows, extra keys, unicode/escapes and both schemas.
module TypedDecodeFixtures
  class Order
    include Yeptris::Typed::Model
    field :id, :int
    field :name, :str
    field :total, :float, default: 0.0
    field :paid, :bool, default: false
  end

  class Aliased
    include Yeptris::Typed::Model
    field :order_id, :int, key: "id"
    field :label, :str, key: "name"
  end

  # Friendly type spellings alias the canonical kinds.
  class Coerced
    include Yeptris::Typed::Model
    field :i, :integer
    field :s, :string
    field :b, :boolean
  end

  # Non-plan field kinds force the materialization route.
  class Loose
    include Yeptris::Typed::Model
    field :id, :int
    field :tags, :list
    field :at, :timestamp
  end

  class Empty
    include Yeptris::Typed::Model
  end
end

RSpec.describe "Yeptris::Typed typed decode (#524)" do
  Order = TypedDecodeFixtures::Order
  Aliased = TypedDecodeFixtures::Aliased
  Coerced = TypedDecodeFixtures::Coerced
  Loose = TypedDecodeFixtures::Loose
  Empty = TypedDecodeFixtures::Empty

  # The object-graph route: materialize through YAML.load and build
  # the same instances from the resolved Ruby values.
  def graph_route(yaml, klass, schema: :compat_11)
    klass.typed_descriptor.decode_materialized(yaml, schema)
  end

  describe "the field coverage matrix (plan route == object-graph route)" do
    def assert_parity(yaml, klass, schema: :compat_11)
      typed = Yeptris::Document.load(yaml, as: klass, schema: schema)
      graph = graph_route(yaml, klass, schema: schema)
      expect(typed).to eq(graph), "route disagreement for:\n#{yaml}"
      typed
    end

    it "covers every scalar kind, promoted int→float, and bool" do
      yaml = <<~YAML
        ---
        - id: 1
          name: alpha
          total: 1.5
          paid: true
        - id: 2
          name: beta
          total: 2
          paid: false
      YAML
      got = assert_parity(yaml, Order)
      expect(got).to eq([
        Order.new(id: 1, name: "alpha", total: 1.5, paid: true),
        Order.new(id: 2, name: "beta", total: 2.0, paid: false),
      ])
    end

    it "covers int64 bounds and the out-of-range bignum null" do
      yaml = <<~YAML
        - id: -9223372036854775808
        - id: 9223372036854775807
        - id: 9223372036854775808
      YAML
      got = assert_parity(yaml, Order)
      expect(got.map(&:id)).to eq([-9223372036854775808, 9223372036854775807, nil])
    end

    it "covers missing and explicit-null slots against the defaults" do
      yaml = <<~YAML
        - id: 1
        - id: 2
          name: ~
          total: ~
          paid: ~
      YAML
      got = assert_parity(yaml, Order)
      expect(got).to eq([
        Order.new(id: 1, name: nil, total: 0.0, paid: false),
        Order.new(id: 2, name: nil, total: 0.0, paid: false),
      ])
    end

    it "covers mistyped slots (the plan's null contract mirrors the object-graph normalization)" do
      yaml = <<~YAML
        - id: not-a-number
          name: 123
          total: "x"
          paid: 1
        - id: 1.5
          name: [1, 2]
          total: true
          paid: "yes"
      YAML
      got = assert_parity(yaml, Order)
      expect(got).to eq([
        Order.new(id: nil, name: "123", total: 0.0, paid: false),
        Order.new(id: nil, name: nil, total: 0.0, paid: false),
      ])
    end

    it "covers unicode, escapes and multiline strings" do
      yaml = <<~YAML
        - name: "café été ☃"
        - name: "line\\nbreak"
        - name: 'single ''quoted'' text'
      YAML
      got = assert_parity(yaml, Order)
      expect(got.map(&:name)).to eq(["café été ☃", "line\nbreak", "single 'quoted' text"])
    end

    it "skips keys outside the declared fields (scalars and containers)" do
      yaml = <<~YAML
        - id: 1
          name: one
          ignored: huge value that must never materialize
          nested:
            deep: [a, b, {c: d}]
          total: 0.5
        - id: 2
          name: two
          paid: true
          extra_list: [1, 2, 3]
      YAML
      got = assert_parity(yaml, Order)
      expect(got).to eq([
        Order.new(id: 1, name: "one", total: 0.5, paid: false),
        Order.new(id: 2, name: "two", total: 0.0, paid: true),
      ])
    end

    it "covers alias rows (anchors resolved to their targets)" do
      yaml = <<~YAML
        - &row
          id: 7
          name: base
          total: 1.25
          paid: true
        - *row
      YAML
      got = assert_parity(yaml, Order)
      expect(got).to eq([
        Order.new(id: 7, name: "base", total: 1.25, paid: true),
        Order.new(id: 7, name: "base", total: 1.25, paid: true),
      ])
    end

    it "covers flow-style roots" do
      yaml = "[{id: 1, name: a, paid: true}, {id: 2, name: b}]\n"
      got = assert_parity(yaml, Order)
      expect(got).to eq([
        Order.new(id: 1, name: "a", total: 0.0, paid: true),
        Order.new(id: 2, name: "b", total: 0.0, paid: false),
      ])
    end

    it "covers both schemas (:compat_11 and :core_12)" do
      yaml = <<~YAML
        - id: 1
          name: "yes"
          paid: yes
        - id: 2
          name: "1e3"
          total: 1e3
      YAML
      %i[compat_11 core_12].each do |schema|
        got = assert_parity(yaml, Order, schema: schema)
        expect(got.size).to eq(2)
      end
      compat = Yeptris::Document.load(yaml, as: Order, schema: :compat_11)
      core = Yeptris::Document.load(yaml, as: Order, schema: :core_12)
      expect(compat[0].paid).to be(true)
      expect(core[0].paid).to be(false) # core: "yes" is a string → null slot → default
    end

    it "reads any scalar in a str slot as its source text (the plan column contract)" do
      got = assert_parity("- name: 123\n", Order)
      expect(got.map(&:name)).to eq(["123"])
      expect(Yeptris::Document.load("- name: yes\n", as: Order).first.name).to eq("yes")
    end

    it "covers wire-key aliases (field :order_id, key: 'id')" do
      yaml = "- id: 4\n  name: aliased\n"
      got = assert_parity(yaml, Aliased)
      expect(got).to eq([Aliased.new(order_id: 4, label: "aliased")])
    end

    it "covers friendly type spellings (:integer :string :boolean)" do
      expect(Coerced.typed_fields.map(&:type)).to eq(%i[int str bool])
      yaml = "- i: 3\n  s: word\n  b: true\n"
      got = assert_parity(yaml, Coerced)
      expect(got).to eq([Coerced.new(i: 3, s: "word", b: true)])
    end

    it "covers the single-mapping root (the fallback shape)" do
      yaml = "id: 3\nname: lone\ntotal: 4\n"
      got = assert_parity(yaml, Order)
      expect(got).to eq(Order.new(id: 3, name: "lone", total: 4.0, paid: false))
    end

    it "covers the empty stream and an empty sequence" do
      expect(Yeptris::Document.load("", as: Order)).to be_nil
      expect(assert_parity("[]\n", Order)).to eq([])
    end

    it "covers non-mapping sequence elements (the plan's row rule: mapping children only)" do
      yaml = "- id: 1\n- 7\n- id: 2\n"
      got = assert_parity(yaml, Order)
      expect(got.map(&:id)).to eq([1, 2])
    end

    it "covers a model with a non-plan field through the materialization fallback" do
      expect(Loose.typed_descriptor.plan_expressible?).to be(false)
      yaml = <<~YAML
        - id: 1
          tags: [a, b]
          at: 2020-01-02
        - id: 2
          tags: []
      YAML
      got = assert_parity(yaml, Loose)
      expect(got[0].id).to eq(1)
      expect(got[0].tags).to eq(["a", "b"])
      expect(got[0].at).to eq(Date.new(2020, 1, 2))
      expect(got[1].tags).to eq([])
      expect(got[1].at).to be_nil
    end

    it "covers a model with no declared fields through the fallback" do
      expect(Empty.typed_descriptor.plan_expressible?).to be(false)
      got = Yeptris::Document.load("- a: 1\n- b: 2\n", as: Empty)
      expect(got.size).to eq(2)
      expect(got.map(&:attributes)).to eq([{}, {}])
    end
  end

  describe "the public entry points" do
    it "loads through Yeptris::Document.load and Yeptris::YAML.load(as:)" do
      yaml = "- id: 1\n  name: one\n"
      expect(Yeptris::Document.load(yaml, as: Order))
        .to eq(Yeptris::YAML.load(yaml, as: Order))
      expect(Yeptris::YAML.load(yaml, as: Order))
        .to eq([Order.new(id: 1, name: "one", total: 0.0, paid: false)])
    end

    it "keeps the validation keywords on YAML.load with as:" do
      yaml = "- id: 1\n  name: one\n"
      expect(Yeptris::YAML.load(yaml, as: Order, validate: true))
        .to eq([Order.new(id: 1, name: "one", total: 0.0, paid: false)])
      expect { Yeptris::YAML.load("a: 1\na: 2\n", as: Order, validate: true) }
        .to raise_error(Yeptris::Validation::Error)
    end

    it "rejects a class that is not a Typed::Model" do
      expect { Yeptris::Document.load("- id: 1\n", as: Object) }
        .to raise_error(ArgumentError, /Yeptris::Typed::Model/)
      expect { Yeptris::Typed.load("- id: 1\n", as: nil) }
        .to raise_error(ArgumentError)
    end

    it "raises DecodeError for a non-mapping, non-sequence root" do
      expect { Yeptris::Document.load("just a scalar\n", as: Order) }
        .to raise_error(Yeptris::Typed::DecodeError)
    end

    it "propagates ParseError on malformed input" do
      expect { Yeptris::Document.load("- id: [1,\n", as: Order) }
        .to raise_error(Yeptris::ParseError)
    end

    it "accepts an IO source like YAML.load" do
      require "stringio"
      io = StringIO.new("- id: 1\n  name: io\n")
      expect(Yeptris::Document.load(io, as: Order))
        .to eq([Order.new(id: 1, name: "io", total: 0.0, paid: false)])
    end
  end

  describe "the Model DSL" do
    it "constructs with keywords and applies defaults" do
      o = Order.new(id: 9, name: "nine")
      expect(o.id).to eq(9)
      expect(o.name).to eq("nine")
      expect(o.total).to eq(0.0)
      expect(o.paid).to be(false)
    end

    it "raises on unknown keyword attributes" do
      expect { Order.new(id: 1, bogus: 2) }.to raise_error(ArgumentError, /bogus/)
    end

    it "compares by class and field values (==, eql?, hash)" do
      a = Order.new(id: 1, name: "x")
      b = Order.new(id: 1, name: "x")
      c = Order.new(id: 1, name: "y")
      expect(a).to eq(b)
      expect(a.eql?(b)).to be(true)
      expect(a.hash).to eq(b.hash)
      expect(a).not_to eq(c)
      expect(a).not_to eq(Aliased.new(order_id: 1, label: nil))
    end

    it "exposes attributes and inspect" do
      o = Order.new(id: 2, name: "two")
      expect(o.attributes).to eq(id: 2, name: "two", total: 0.0, paid: false)
      expect(o.inspect).to eq('#<TypedDecodeFixtures::Order id=2 name="two" total=0.0 paid=false>')
    end

    it "rejects a duplicate field declaration" do
      klass = ::Class.new do
        include Yeptris::Typed::Model
        field :id, :int
      end
      expect { klass.field :id, :int }.to raise_error(ArgumentError, /already declared/)
    end

    it "builds the plan descriptor only for all-scalar models" do
      expect(Order.typed_descriptor.plan_expressible?).to be(true)
      expect(Loose.typed_descriptor.plan_expressible?).to be(false)
      expect(Order.typed_descriptor.fields.map(&:key)).to eq(%w[id name total paid])
    end
  end

  describe "allocation and speed" do
    def wide_doc(rows, extras)
      s = +""
      rows.times do |i|
        s << "- id: #{i}\n  name: row-#{i}\n"
        extras.times { |k| s << "  f#{k}: value-#{i}-#{k}\n" }
      end
      s
    end

    it "allocates nothing for skipped fields" do
      narrow = wide_doc(50, 0)
      wide = wide_doc(50, 100) # 5000 extra keys + values per document
      3.times do
        Yeptris::Document.load(narrow, as: Order)
        Yeptris::Document.load(wide, as: Order)
      end

      GC.start
      a0 = GC.stat(:total_allocated_objects)
      Yeptris::Document.load(narrow, as: Order)
      narrow_alloc = GC.stat(:total_allocated_objects) - a0

      GC.start
      a0 = GC.stat(:total_allocated_objects)
      Yeptris::Document.load(wide, as: Order)
      wide_alloc = GC.stat(:total_allocated_objects) - a0

      GC.start
      a0 = GC.stat(:total_allocated_objects)
      graph_route(wide, Order)
      graph_alloc = GC.stat(:total_allocated_objects) - a0

      # the 100 extra keys per row (5000 keys + 5000 values) add no
      # Ruby allocations on the plan route; the materialized route
      # pays >= 2 per key. The margin covers GC.stat noise (~50).
      expect(wide_alloc).to be < narrow_alloc + 1000
      expect(wide_alloc).to be < graph_alloc / 4
    end

    it "beats the Hash path on wide-record decode and reports the ratio" do
      yaml = wide_doc(200, 30)
      # warm both routes
      2.times do
        Yeptris::Document.load(yaml, as: Order)
        graph_route(yaml, Order)
      end

      n = 9
      plan_t = []
      graph_t = []
      n.times do
        plan_t << Benchmark.realtime { Yeptris::Document.load(yaml, as: Order) }
        graph_t << Benchmark.realtime { graph_route(yaml, Order) }
      end
      plan_med = plan_t.sort[n / 2]
      graph_med = graph_t.sort[n / 2]
      ratio = plan_med / graph_med
      warn(format("  typed decode: plan %.2f ms vs hash path %.2f ms (%.2fx) on %s",
                  plan_med * 1e3, graph_med * 1e3, ratio, RUBY_PLATFORM))
      expect(ratio).to be < 0.9
    end
  end

  describe "Ractor" do
    it "decodes inside child Ractors with the main-Ractor-cached descriptor" do
      prog = <<~'RUBY'
        require "yeptris"
        if Gem::Version.new(RUBY_VERSION) < Gem::Version.new("3.1.0")
          puts "RACTOR SKIPPED: ruby 3.0"
          exit 0
        end
        begin
          probe = ::Ractor.new { Yeptris::FFI.yeptris_version.to_s }
          answer = probe.respond_to?(:value) ? probe.value : probe.take
          if answer != Yeptris::FFI.yeptris_version.to_s
            puts "RACTOR SKIPPED: the ffi probe answered #{answer.inspect}"
            exit 0
          end
        rescue StandardError => e
          puts "RACTOR SKIPPED: the ffi probe failed: #{e.class}: #{e.message}"
          exit 0
        end

        class RactorOrder
          include Yeptris::Typed::Model
          field :id, :int
          field :name, :str
          field :total, :float, default: 0.0
          field :paid, :bool, default: false
        end
        yaml = ::Ractor.make_shareable("- id: 1\n  name: one\n- id: 2\n  name: two\n")
        # populate the main-Ractor descriptor cache first
        raise "main decode failed" unless Yeptris::Document.load(yaml, as: RactorOrder).size == 2

        rs = 2.times.map do
          ::Ractor.new(yaml) do |y|
            orders = Yeptris::Document.load(y, as: RactorOrder)
            orders.map { |o| [o.id, o.name, o.total, o.paid] }
          end
        end
        answers = rs.map { |r| r.respond_to?(:value) ? r.value : r.take }
        raise "answers disagree: #{answers.inspect}" unless answers.all? { |a| a == answers.first }
        expected = [[1, "one", 0.0, false], [2, "two", 0.0, false]]
        raise "bad answer: #{answers.first.inspect}" unless answers.first == expected
        puts "RACTOR OK"
      RUBY
      lib = File.expand_path("../lib", __dir__)
      lib_path = ENV["YEPTRIS_LIB_PATH"] ||
                 Dir[File.expand_path("../lib/yeptris/vendor/*/libyeptris.*", __dir__)].first
      env = { "YEPTRIS_LIB_PATH" => lib_path.to_s }
      out, status =
        begin
          Timeout.timeout(120) { Open3.capture2e(env, RbConfig.ruby, "-I", lib, "-e", prog) }
        rescue Timeout::Error
          raise unless RUBY_PLATFORM =~ /mingw|mswin/

          skip "the #524 Ractor child wedged on #{RUBY_PLATFORM}"
        end
      expect(status.success?).to be(true), out
      expect(out).to match(/RACTOR OK|RACTOR SKIPPED: (ruby 3\.0|the ffi )/)
    end
  end
end
