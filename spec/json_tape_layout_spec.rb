# frozen_string_literal: true

# yeptris-ruby#445 — the FFI JsonTape layout vs the engine's
# yeptris_json_tape (tape.h).
#
# yeptris_parse_json_tape does `memset(tape, 0, sizeof(*tape))` and
# tape_carve writes every trailing field: an FFI layout that is one
# field short is a heap overflow on EVERY tape parse (the gem's own
# ffi.rb comment names the class: "a silent heap overflow that only
# some allocators catch; the 0.6.9.1 windows crash"). 0.6.104.0 shipped
# exactly that — two bytes short of the v0.6.104 struct (the
# _long_key_known/_long_key pair, engine 8ed8ec20).
#
# The engine exposes no struct-size accessor, so two independent pins:
#
# 1. the HEADER pin — when the engine's tape.h is reachable (the CI
#    checkout's libyeptris-src, YEPTRIS_SRC, a platform gem's vendored
#    tree, the sibling dev checkout), the expected sizeof is computed
#    from the declared fields and must equal FFI::Struct.size;
# 2. the SLACK pin — runtime, header-free: the tape struct is carved
#    with sentinel bytes past the FFI layout; a parse that writes into
#    them means the engine's struct outgrew the layout, whatever the
#    header said. Runs on both routes (strict and lenient).

require "spec_helper"

def yeptris_tape_header
  roots = [
    ENV["YEPTRIS_SRC"],
    # the CI spec job's checkout (ci.yml: path: libyeptris-src)
    File.expand_path("../libyeptris-src/src", __dir__),
    # the platform gem's vendored tree (vendor/libyeptris/src)
    (Gem.loaded_specs["yeptris"]&.gem_dir && File.join(Gem.loaded_specs["yeptris"].gem_dir, "vendor", "libyeptris", "src")),
    # the sibling dev checkout (the spec_helper's own fallback shape)
    File.expand_path("../../yeptris/src", __dir__),
  ]
  roots.compact.map { |r| File.join(r, "include", "yeptris", "tape.h") }.find { |h| File.file?(h) }
end

# The natural-alignment layout of yeptris_json_tape's declared fields
# (every field is a scalar: size == alignment).
def yeptris_c_sizeof_tape(header)
  text = File.read(header, encoding: "UTF-8").gsub(%r{/\*.*?\*/}m, "")
  body = text[/typedef\s+struct\s+yeptris_json_tape\s*\{(.*?)\}\s*yeptris_json_tape\s*;/m, 1]
  raise "tape.h: yeptris_json_tape body not found" unless body

  sizes = { "size_t" => 8, "int64_t" => 8, "uint64_t" => 8, "int" => 4, "uint32_t" => 4,
            "int32_t" => 4, "unsigned char" => 1, "uint8_t" => 1, "char" => 1 }
  offset = 0
  align = 1
  fields = 0
  body.scan(/^\s*([^;]+?)\s+([A-Za-z_]\w*)\s*;/) do |type, _name|
    type = type.strip
    size = type.end_with?("*") ? 8 : sizes[type]
    raise "tape.h: unmapped field type #{type.inspect}" unless size

    offset += (size - (offset % size)) % size
    offset += size
    align = size if size > align
    fields += 1
  end
  raise "tape.h: no fields parsed" unless fields.positive?

  offset + (align - (offset % align)) % align
end

RSpec.describe "the FFI JsonTape layout (yeptris-ruby#445)" do
  let(:ffi_size) { ::Yeptris::FFI::JsonTape.size }

  it "mirrors sizeof(yeptris_json_tape) from the engine header" do
    header = yeptris_tape_header
    skip "engine tape.h not reachable (set YEPTRIS_SRC)" unless header

    expect(ffi_size).to eq(yeptris_c_sizeof_tape(header)),
                        "#{header}: the FFI JsonTape layout drifted from the engine struct"
  end

  it "carries the v0.6.104 trailing fields in order" do
    names = ::Yeptris::FFI::JsonTape.members.map(&:to_s)
    expect(names.last(2)).to eq(%w[_long_key_known _long_key])
    # sizeof: 8+8+8+8+8+4+4+8+8+8+8+1+1 = 80, padded to the 8-byte alignment
    expect(ffi_size).to eq(88)
  end

  def slack_after_parse(route, json)
    slack = 64
    buf = ::FFI::MemoryPointer.new(:uchar, ::Yeptris::FFI::JsonTape.size + slack)
    sentinel = "\xAA".b * (::Yeptris::FFI::JsonTape.size + slack)
    buf.put_bytes(0, sentinel)
    tape = ::Yeptris::FFI::JsonTape.new(buf)
    rc = route.call(json, json.bytesize, tape)
    expect(rc).to eq(::Yeptris::FFI::OK)
    ::Yeptris::FFI.yeptris_tape_free(tape)
    buf.get_bytes(::Yeptris::FFI::JsonTape.size, slack)
  end

  it "writes nothing past the FFI layout on the strict route" do
    json = '{"users":[{"id":1,"name":"x","profile":{"age":2,"preferences":{"theme":"light"}}}]}'
    expect(slack_after_parse(::Yeptris::FFI.method(:yeptris_parse_json_tape), json)).to eq("\xAA".b * 64)
  end

  it "writes nothing past the FFI layout on the lenient route" do
    json = "[1,2.5e3,true,null,\"s\",{\"k\":[1]}]"
    expect(slack_after_parse(::Yeptris::FFI.method(:yeptris_parse_json_tape_lenient), json)).to eq("\xAA".b * 64)
  end

  it "reads the trailing verdict fields the lenient walk settles" do
    # the lenient route settles the long-simple-key verdict DURING the
    # walk (engine 8ed8ec20): known=1 once a map key is seen, long=0
    # when the key fits (a >1024-byte key rejects there: "simple key
    # exceeds 1024 characters"). The fields must exist and be
    # reachable — with the pre-#445 layout they were two bytes of
    # somebody else's heap.
    short = '{"k":1}'
    tape = ::Yeptris::FFI::JsonTape.new
    expect(::Yeptris::FFI.yeptris_parse_json_tape_lenient(short, short.bytesize, tape)).to eq(::Yeptris::FFI::OK)
    begin
      expect(tape[:_long_key_known]).to eq(1)
      expect(tape[:_long_key]).to eq(0)
    ensure
      ::Yeptris::FFI.yeptris_tape_free(tape)
    end

    # the strict route accepts any key length and never settles it
    long_key = '{"' + ("k" * 1100) + '":1}'
    tape = ::Yeptris::FFI::JsonTape.new
    expect(::Yeptris::FFI.yeptris_parse_json_tape(long_key, long_key.bytesize, tape)).to eq(::Yeptris::FFI::OK)
    begin
      expect(tape[:_long_key_known]).to eq(0)
      expect(tape[:_long_key]).to eq(0)
    ensure
      ::Yeptris::FFI.yeptris_tape_free(tape)
    end
  end
end
