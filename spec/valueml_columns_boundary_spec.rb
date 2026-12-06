# frozen_string_literal: true

require "yeptris"

# The #456 Ractor boundary contract, pinned on every boot: the columns
# face reads ValueColumns by the FROZEN layout offsets — never
# Struct#[], whose per-layout field cache (a 256-row slot table on the
# class-level layout) is written unsynchronized by every Ractor sharing
# the class; a torn slot hands a reader another field's StructField
# (the read_bytes-on-Integer / corrupted-column family of #456). See
# FFI::VALUE_COLUMNS_OFFSET in lib/yeptris/ffi.rb and the parallel-
# Ractor volume pin in ractor_spec.rb.
RSpec.describe "ValueML columns Ractor boundary" do
  it "freezes the ValueColumns offsets for the Ractor-safe reads" do
    off = ::Yeptris::FFI::VALUE_COLUMNS_OFFSET
    expect(off).to be_frozen
    expect(off.keys).to contain_exactly(
      *%i[count arena_len payloads offs lens kinds tags is_keys bools arena]
    )
  end

  it "keeps the frozen offsets in step with the layout" do
    off = ::Yeptris::FFI::VALUE_COLUMNS_OFFSET
    off.each do |member, at|
      expect(at).to eq(::Yeptris::FFI::ValueColumns.offset_of(member))
    end
  end
end
