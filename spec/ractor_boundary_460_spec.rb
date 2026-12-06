# frozen_string_literal: true

require "spec_helper"

# The #460 Ractor boundary contract, pinned on every boot: the faces
# #456's follow-up named read their C structs by FROZEN layout offsets
# — never Struct#[]/#[]=, whose per-layout field cache (a 256-row slot
# table on the class-level layout) is written unsynchronized by every
# Ractor sharing the class; a torn slot hands a reader another field's
# StructField (the read_bytes-on-Integer / byteslice-nil / wrong-column
# family of #456/#460). See the offset constants in lib/yeptris/ffi.rb
# and the parallel-Ractor volume pins in ractor_spec.rb.
RSpec.describe "Ractor boundary (#460)" do
  it "freezes the JsonTape offsets for the Ractor-safe reads" do
    off = ::Yeptris::FFI::JSON_TAPE_OFFSET
    expect(off).to be_frozen
    expect(off.keys).to contain_exactly(
      *%i[count kinds offs lens recs _cols_ready _rec_primary int_min
          _src _srclen _block _long_key_known _long_key]
    )
    off.each do |member, at|
      expect(at).to eq(::Yeptris::FFI::JsonTape.offset_of(member))
    end
  end

  it "freezes the BuildEntry offsets (the ABI-fixed 12-byte entry shape)" do
    off = ::Yeptris::FFI::BUILD_ENTRY_OFFSET
    expect(off).to be_frozen
    expect(off).to eq(op: 0, style: 1, reserved: 2, off: 4, len: 8)
    expect(::Yeptris::FFI::BuildEntry.size).to eq(12)
  end

  it "freezes the ParseOptions / EmitOptions offsets the load and dump lanes write through" do
    poff = ::Yeptris::FFI::PARSE_OPTIONS_OFFSET
    expect(poff).to be_frozen
    expect(poff.keys).to contain_exactly(:schema, :max_depth, :strict, :tab_policy, :recover)
    poff.each { |member, at| expect(at).to eq(::Yeptris::FFI::ParseOptions.offset_of(member)) }

    eoff = ::Yeptris::FFI::EMIT_OPTIONS_OFFSET
    expect(eoff).to be_frozen
    expect(eoff.keys).to contain_exactly(:size, :canonical, :best_width, :explicit_doc_start)
    eoff.each { |member, at| expect(at).to eq(::Yeptris::FFI::EmitOptions.offset_of(member)) }
  end
end
