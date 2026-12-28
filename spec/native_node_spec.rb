# frozen_string_literal: true

require "spec_helper"

# yeptris-ruby#522: the direct-ABI traversal face (Yeptris::NativeNode).
# When the compiled bundle defines it, Document#wrap_node mints a
# NativeNode (a Yeptris::Node SUBCLASS whose reads are direct C calls);
# the FFI Yeptris::Node stays the fallback. These specs pin the parity
# of every read across the two routes — the FFI wrapper built over the
# SAME C node answers identically — plus the NativeNode contracts
# (identity, liveness, the inherited Ruby-level behavior).
RSpec.describe "Yeptris::NativeNode (the direct-ABI traversal face)" do
  # node.rb's tail defines NativeNode, so the autoload must fire before
  # the probe (Yeptris::Node is the reference that loads it).
  native_route = lambda do
    Yeptris::Node
    Yeptris.const_defined?(:NativeNode, false)
  end

  before do
    skip "the compiled native bundle is absent (FFI route only)" unless native_route.call
  end

  let(:yaml) do
    <<~YAML
      name: yeptris
      count: 42
      ratio: 2.5
      active: true
      missing: ~
      tags:
        - yaml
        - c11
      quoted: "two words"
      block: |
        line one
        line two
      nested:
        inner: value
        deep:
          - 1
          - two
      anchored: &a
        x: 1
      alias: *a
      date: 2026-09-02
      tagged: !!binary R0lGODlh
    YAML
  end

  # The old route over the SAME C node: Yeptris::Node.new(c_ptr, document)
  # is the exact wrapper the FFI route builds when the bundle is absent.
  # Its own reads are the FFI calls; its children come back through
  # Document#wrap_node (the active route's mint), so the differential
  # below compares every read of both routes over the same tree.
  def ffi_of(node)
    Yeptris::Node.new(node.c_ptr, node.document)
  end

  def readings(node)
    r = {
      kind: node.kind, scalar: node.scalar?, sequence: node.sequence?,
      mapping: node.mapping?, alias: node.alias?, value: node.value,
      style: node.style, tag: node.tag, anchor: node.anchor,
      tag_id: node.tag_id, node_id: node.node_id, size: node.size,
      seq_count: node.seq_count, map_count: node.map_count,
    }
    if node.mapping?
      r[:pairs] = node.each_pair.map { |k, v| [k.value, v.kind] }
      r[:keys] = node.keys.map(&:value)
      r[:inner] = node["inner"]&.value
      r[:missing_key] = node["no-such-key"]
      r[:key_p] = node.key?("inner")
    end
    r[:items] = node.each.map(&:value) if node.sequence?
    t = node.alias_target
    r[:target] = t&.node_id
    r
  end

  def walk(node, out = [])
    out << node
    case node.kind
    when :mapping then node.each_pair { |k, v| walk(k, out); walk(v, out) }
    when :sequence then node.each { |c| walk(c, out) }
    when :alias
      t = node.alias_target
      walk(t, out) if t
    end
    out
  end

  it "mints NativeNode wrappers through Document#root / #wrap_node" do
    doc = Yeptris::Document.parse(yaml)
    expect(doc.root).to be_a(Yeptris::NativeNode)
    expect(doc.root).to be_a(Yeptris::Node) # the subclass keeps every consumer check
    expect(doc.root["tags"].seq_at(0)).to be_a(Yeptris::NativeNode)
    expect(doc.root.each_pair.first.first).to be_a(Yeptris::NativeNode)
    expect(doc.root["nested"]["inner"]).to be_a(Yeptris::NativeNode)
  ensure
    doc&.free
  end

  it "answers the same reads as the FFI Node on every node of the tree" do
    doc = Yeptris::Document.parse(yaml)
    nodes = walk(doc.root)
    expect(nodes.size).to be > 10
    nodes.each do |n|
      expect(readings(n)).to eq(readings(ffi_of(n)))
    end
  ensure
    doc&.free
  end

  it "matches the FFI route on typed scalar reads and their refusals" do
    doc = Yeptris::Document.parse(yaml)
    root = doc.root
    %w[count ratio active missing tags name].each do |key|
      native = root[key]
      ffi = ffi_of(native)
      expect(native.to_i).to eq(ffi.to_i) if key == "count"
      expect(native.to_f).to eq(ffi.to_f) if key == "ratio"
      if %w[active].include?(key)
        expect(native.to_bool).to eq(ffi.to_bool)
      end
      # a tag mismatch raises the same error class/message on both routes
      err_n = begin; native.to_i; rescue Yeptris::ParseError => e; [e.class, e.message]; end
      err_f = begin; ffi.to_i; rescue Yeptris::ParseError => e; [e.class, e.message]; end
      expect(err_n).to eq(err_f)
    end
  ensure
    doc&.free
  end

  it "raises the same structural errors as the FFI route" do
    doc = Yeptris::Document.parse(yaml)
    root = doc.root
    scalar = root["name"]
    seq = root["tags"]
    expect { scalar.each { |_| } }.to raise_error(Yeptris::Error, "#each is for sequences")
    expect { seq.each_pair { |_, _| } }.to raise_error(Yeptris::Error, "#each_pair is for mappings")
    expect { scalar["name"] }.to raise_error(Yeptris::Error, "#[] is for mappings")
    expect { scalar.key?("name") }.to raise_error(Yeptris::Error, "#[] is for mappings")
    # enum without a block
    expect(seq.each).to be_a(Enumerator)
    expect(seq.each_pair).to be_a(Enumerator)
    expect(seq.each.map(&:value)).to eq(%w[yaml c11])
  ensure
    doc&.free
  end

  it "preserves wrapper identity (aliases, repeats, each re-walks)" do
    doc = Yeptris::Document.parse(yaml)
    expect(doc.root["tags"]).to equal(doc.root["tags"])
    expect(doc.root["alias"].alias_target).to equal(doc.root["anchored"])
    first = doc.root["tags"].each.to_a
    second = doc.root["tags"].each.to_a
    expect(second.first).to equal(first.first)
  ensure
    doc&.free
  end

  it "raises FreedError after the document is freed (never a segfault)" do
    doc = Yeptris::Document.parse(yaml)
    node = doc.root
    child = node["nested"]
    doc.free
    expect { node.kind }.to raise_error(Yeptris::FreedError, "document is freed")
    expect { node.value }.to raise_error(Yeptris::FreedError)
    expect { node["name"] }.to raise_error(Yeptris::FreedError)
    expect { child["inner"] }.to raise_error(Yeptris::FreedError)
    expect { node.each { |_| } }.to raise_error(Yeptris::FreedError)
    expect { node.seq_at(0) }.to raise_error(Yeptris::FreedError)
    expect { node.to_i }.to raise_error(Yeptris::FreedError)
  end

  it "runs the inherited Ruby-level faces over the native reads" do
    doc = Yeptris::Document.parse(yaml, schema: :compat_11)
    obj = doc.to_ruby
    expect(obj["nested"]).to eq("inner" => "value", "deep" => [1, "two"])
    expect(obj["alias"]).to equal(obj["anchored"])
    expect(doc.root.to_ruby["name"]).to eq("yeptris")
    # construction mutators ride the lazily-minted c_ptr bridge
    built = Yeptris::Document.create
    map = built.new_mapping
    built.set_root(map)
    map.map_add("k", built.new_scalar("v"))
    expect(map["k"]).to be_a(Yeptris::NativeNode)
    expect(built.serialize).to eq("k: v\n")
  ensure
    doc&.free
    built&.free
  end

  it "keeps the document alive under a live node (marked through the wrapper)" do
    doc = Yeptris::Document.parse("a: [1, 2, 3]\n")
    node = doc.root["a"]
    doc = nil
    GC.start
    10.times { GC.start }
    expect(node.map(&:value)).to eq(%w[1 2 3])
  ensure
    node&.document&.free
  end

  it "walks a large generated document identically on both routes" do
    big = (1..200).map { |i| "- id: #{i}\n  name: row-#{i}\n  tags: [a, b]\n" }.join
    doc = Yeptris::Document.parse(big)
    nodes = walk(doc.root)
    expect(nodes.size).to be > 1000
    # every node's reads equal the FFI wrapper's
    nodes.each { |n| expect(readings(n)).to eq(readings(ffi_of(n))) }
  ensure
    doc&.free
  end
end
