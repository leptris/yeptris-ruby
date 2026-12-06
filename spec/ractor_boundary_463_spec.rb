# frozen_string_literal: true

require "spec_helper"

# The #463 Ractor boundary contract, pinned on every boot: the residual
# faces #460's report named read their C structs by FROZEN layout
# offsets — never Struct#[]/#[]=, whose per-layout field cache (a
# 256-row slot table on the class-level layout, written unsynchronized
# by every Ractor sharing the class) hands a torn reader another
# field's StructField. See the offset constants in lib/yeptris/ffi.rb
# and the parallel-Ractor volume pins in ractor_spec.rb.
RSpec.describe "Ractor boundary (#463)" do
  it "freezes the CEvent offsets the events face reads" do
    off = ::Yeptris::FFI::C_EVENT_OFFSET
    expect(off).to be_frozen
    expect(off.keys).to contain_exactly(
      *%i[type style flow explicit_marker implicit
          value value_len anchor anchor_len tag tag_len
          line col end_line end_col]
    )
    off.each do |member, at|
      expect(at).to eq(::Yeptris::FFI::CEvent.offset_of(member))
    end
    # the layout ends with end_col: no hidden trailing member
    expect(::Yeptris::FFI::CEvent.size).to eq(off[:end_col] + 4)
  end

  it "freezes the DescNode / SchemaColumn offsets the schema lane writes and reads" do
    doff = ::Yeptris::FFI::DESC_NODE_OFFSET
    expect(doff).to be_frozen
    expect(doff.keys).to contain_exactly(
      *%i[wire_name kind type_tag flags child_index child_count reserved]
    )
    doff.each do |member, at|
      expect(at).to eq(::Yeptris::FFI::DescNode.offset_of(member))
    end
    expect(::Yeptris::FFI::DescNode.size).to eq(doff[:reserved] + 4)

    coff = ::Yeptris::FFI::SCHEMA_COLUMN_OFFSET
    expect(coff).to be_frozen
    expect(coff.keys).to contain_exactly(:data, :capacity, :count)
    coff.each do |member, at|
      expect(at).to eq(::Yeptris::FFI::SchemaColumn.offset_of(member))
    end
    expect(::Yeptris::FFI::SchemaColumn.size).to eq(coff[:count] + 4)
  end

  it "freezes the PlanStr offsets both DOM-leg readers walk" do
    off = ::Yeptris::FFI::PLAN_STR_OFFSET
    expect(off).to be_frozen
    expect(off.keys).to contain_exactly(:p, :len)
    expect(off[:p]).to eq(::Yeptris::FFI::PlanStr.offset_of(:p))
    expect(off[:len]).to eq(::Yeptris::FFI::PlanStr.offset_of(:len))
    # (pointer, size_t): the len offset IS the pointer width (ILP32 too)
    expect(off[:len]).to eq(::FFI.type_size(:pointer))
    expect(::Yeptris::FFI::PlanStr.size)
      .to eq(::FFI.type_size(:pointer) + ::FFI.type_size(:size_t))
  end

  it "freezes the CDiagnostic offsets the validation drain reads" do
    off = ::Yeptris::FFI::C_DIAGNOSTIC_OFFSET
    expect(off).to be_frozen
    expect(off.keys).to contain_exactly(:code, :line, :col, :offset, :path, :detail)
    off.each do |member, at|
      expect(at).to eq(::Yeptris::FFI::CDiagnostic.offset_of(member))
    end
    # four uint32 facts, then the two bounded NUL-terminated texts
    expect(off).to eq(code: 0, line: 4, col: 8, offset: 12, path: 16, detail: 272)
    expect(::Yeptris::FFI::CDiagnostic.size).to eq(16 + 256 + 128)
  end

  # The contract's teeth: the faces make NO Struct#[]/#[]= call at all
  # (the call sites are the same code on every Ractor, so the main
  # Ractor proves it). A counting prepend on FFI::Struct runs in a
  # CHILD process — the suite's own FFI traffic stays untouched — and
  # every face is driven once through its public surface: the three
  # event consumption models, the schema descriptor (writes AND
  # reads), both PlanStr consumers, the two validation entry points,
  # and the three stream-status readers.
  it "drives the #463 faces without one Struct#[] call" do
    prog = <<~'RUBY'
      require "ffi"
      $struct_calls = []
      ::FFI::Struct.prepend(Module.new do
        def [](name, *rest)
          $struct_calls << [:read, self.class.name, name]
          super
        end

        def []=(name, *rest)
          $struct_calls << [:write, self.class.name, name]
          super
        end
      end)
      require "yeptris"

      src = "--- &a !!int 42\n--- [x, {y: z}]\n--- w\n"
      puller = Yeptris::Events.pull(src)
      puller.to_a
      puller.close
      batcher = Yeptris::Events.pull(src)
      loop { break if batcher.next_batch(3).empty? }
      batcher.status
      batcher.close
      iter = Yeptris::Events.iterparse(src)
      iter.to_a
      iter.close

      rows = "- id: 1\n  name: one\n- id: 2\n  name: two\n"
      desc = [{ kind: :sequence, child_index: 1, child_count: 1 },
              { kind: :mapping, child_index: 2, child_count: 2 },
              { wire_name: "id", kind: :scalar, type: :int },
              { wire_name: "name", kind: :scalar, type: :str }]
      Yeptris::Schema.load(rows, schema: :compat_11, desc: desc)
      Yeptris::Schema.load_records(rows, schema: :compat_11, desc: desc)

      plan = Yeptris::Plan.compile('{"kind":"seq","children":[
        {"name":"id","kind":"int"},{"name":"name","kind":"str"}]}')
      doc = Yeptris::Document.parse(rows, schema: :compat_11)
      result = doc.plan_walk(plan)
      [result.ints(0), result.strs(1)]
      result.free
      doc.free
      plan.free
      Yeptris::YAML::Descriptor.build(
        kind: :seq,
        children: [{ name: "id", kind: :int }, { name: "name", kind: :str }]
      ).walk(rows).to_a

      schema = '{"type":"object","properties":{"id":{"type":"integer"}}}'
      Yeptris::Validation.validate_schema('{"id":"no"}', schema)
      Yeptris::Validation.validate_family("a: 1\na: 2\n")

      bad = "--- a\n--- [unclosed\n--- c\n"
      cursor = Yeptris::Events.pull(bad)
      cursor.next
      cursor.status
      cursor.close
      Yeptris::YAML.each_document(bad) { |_doc, _err| }

      unless $struct_calls.empty?
        warn "Struct#[] calls remain on the #463 faces: #{$struct_calls.inspect}"
        exit 1
      end
    RUBY
    lib = File.expand_path("../lib", __dir__)
    lib_path = ENV["YEPTRIS_LIB_PATH"] ||
               Dir[File.expand_path("../lib/yeptris/vendor/*/libyeptris.*", __dir__)].first
    env = { "YEPTRIS_LIB_PATH" => lib_path.to_s }
    expect(system(env, RbConfig.ruby, "-I", lib, "-e", prog)).to be(true)
  end
end
