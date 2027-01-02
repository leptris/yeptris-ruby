# frozen_string_literal: true

# Host-endianness of the FFI reads (s390x / big-endian hosts): every
# record, column and build-entry read borrows C memory in the HOST's
# byte order. The little-endian directives (V = uint32 LE, q< = int64
# LE, E = double LE) misread every field on a big-endian host — the
# s390x gem smoke saw the YAML value columns' spans as garbage. The
# native directives (I / q / d) follow the host and keep fixed widths.
require "spec_helper"

RSpec.describe "the FFI reads use host byte order (big-endian hosts)" do
  let(:ffi) { Yeptris::FFI }

  it "pins the native directives and their fixed widths" do
    expect(ffi::NATIVE_U32).to eq("I")
    expect(ffi::NATIVE_I64).to eq("q")
    expect(ffi::NATIVE_F64).to eq("d")
    expect([0].pack(ffi::NATIVE_U32).bytesize).to eq(4)
    expect([0].pack(ffi::NATIVE_I64).bytesize).to eq(8)
    expect([0.0].pack(ffi::NATIVE_F64).bytesize).to eq(8)
  end

  it "pins the ABI record/value/build-entry sizes with the native formats" do
    expect(Array.new(14, 0).pack(ffi::EVENT_RECORD_UNPACK).bytesize).to eq(44)
    expect(Array.new(4, 0).pack(ffi::BUILD_ENTRY_UNPACK).bytesize).to eq(12)
    # LP64 YeptrisValue: 4 kind bytes, off/len, pad4, payload
    expect(Array.new(7, 0).pack(ffi::VALUE_UNPACK).bytesize).to eq(24)
  end

  it "reinterprets float payload bits with the native pair (host-endian-neutral)" do
    bits = [1.5].pack(ffi::NATIVE_F64).unpack1(ffi::NATIVE_I64)
    expect([bits].pack(ffi::NATIVE_I64).unpack1(ffi::NATIVE_F64)).to eq(1.5)
  end

  it "keeps little-endian/big-endian directives out of the lib's FFI pack/unpack" do
    lib = File.expand_path("../lib", __dir__)
    offenders = Dir["#{lib}/**/*.rb"].flat_map do |file|
      File.readlines(file).each_with_index.filter_map do |line, i|
        next if line.lstrip.start_with?("#")

        # interpolated templates draw their directives from the NATIVE_*
        # constants (their values are pinned above); a literal directive
        # must be native too
        templates = line.scan(/\.(?:un)?pack\d*\(\s*"([^"]+)"/).flatten
                 .reject { |t| t.include?('#{') }
        next if templates.none? { |t| t =~ /[VvNn]|q[<>]|Q[<>]|E|G|[<>]/ }

        "#{file}:#{i + 1}: #{line.strip}"
      end
    end
    expect(offenders).to be_empty
  end
end
