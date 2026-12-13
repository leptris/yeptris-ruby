# frozen_string_literal: true

require "spec_helper"
require "json"

# yeptris#1863: the dump face's marshal route printed WRONG numbers for
# a Ruby bignum of four 16-bit limbs past the int64 range instead of
# declining, and the same arm negated INT64_MIN (UB). Measured through
# this gem's public API with the native dump face removed, at engine
# 0.6.108 — no error raised:
#
#   Yeptris::JSON.dump({"id" => 2**63, "neg" => -(2**63) - 1})
#     # => {"id":-9223372036854775808,"neg":9223372036854775807}
#
# The FIX lives in the engine (yeptris#1864, v0.6.109): the reader
# answers YEPTRIS_ERROR_UNSUPPORTED past i64. That is the contract its
# marshal.h states — "bignums beyond i64 ... returns
# YEPTRIS_ERROR_UNSUPPORTED and the binding falls back to its per-node
# walk" — and lib/yeptris/json.rb marshal_json_dump returns the
# engine's text VERBATIM unless the engine answers UNSUPPORTED. A wrong
# answer is therefore invisible to the binding, which is why the
# cross-repo contract is pinned HERE and not only in the engine:
#
# - the route answers nil past the range, wherever the value sits;
# - the route keeps the int64 range, both ends included;
# - the public dump hands the wide values to the per-node walk, which
#   spells them from Integer#to_s.
#
# The gate is the ENGINE's version (yeptris_version), not the gem's:
# the FFI ladder loads whichever libyeptris is at hand
# (YEPTRIS_LIB_PATH, the vendor tree, a sibling build), and an older
# engine legitimately answers the old bytes.
RSpec.describe "Yeptris::JSON.dump marshal route: bignums past the int64 range (yeptris#1863)" do
  # the engine that carries the fix (yeptris#1864)
  FIXED_ENGINE = Gem::Version.new("0.6.109")

  # label => the value. 2**64 - 1 is the four-limb shape the old
  # reader got wrong; 2**64 (five limbs) it already declined.
  PAST_INT64 = {
    "2**63 (one past INT64_MAX)" => 2**63,
    "2**63 + 1" => 2**63 + 1,
    "-(2**63) - 1 (one below INT64_MIN)" => -(2**63) - 1,
    "2**64 - 1 (four 16-bit limbs, all set)" => 2**64 - 1,
    "2**64" => 2**64,
  }.freeze

  # label => [the value, the exact text the route must answer]
  INSIDE_INT64 = {
    "2**40" => [2**40, "1099511627776"],
    "2**62" => [2**62, "4611686018427387904"],
    "INT64_MAX (2**63 - 1)" => [2**63 - 1, "9223372036854775807"],
    "INT64_MIN (-(2**63)), the arm that negated it" => [-(2**63), "-9223372036854775808"],
  }.freeze

  # the parity specs' own idiom (json_parity_spec, json_dump_encodings_
  # spec): remove the capability const around the call, so the public
  # dump cannot take the native route.
  def without_native
    had = ::Yeptris.const_defined?(:Native, false)
    nat = ::Yeptris.const_get(:Native, false) if had
    ::Yeptris.send(:remove_const, :Native) if had
    yield
  ensure
    ::Yeptris.const_set(:Native, nat) if had
  end

  def capable?(name)
    ::Yeptris::FFI.const_defined?(name, false) && ::Yeptris::FFI.const_get(name, false)
  end

  def route(obj)
    ::Yeptris::JSON.send(:marshal_json_dump, obj)
  end

  before do
    skip "marshal dump face unavailable" unless capable?(:MARSHAL_JSON)
    skip "needs libyeptris >= #{FIXED_ENGINE} (the fix is yeptris#1864)" if
      Gem::Version.new(::Yeptris::FFI.yeptris_version) < FIXED_ENGINE
  end

  describe "a bignum past the int64 range declines the route" do
    PAST_INT64.each do |label, value|
      it "#{label} — bare, a hash value, and deep in a container" do
        expect(route(value)).to be_nil
        expect(route({ "id" => value })).to be_nil
        expect(route({ "deep" => [{ "in" => [value] }] })).to be_nil
      end
    end
  end

  describe "a bignum inside the int64 range keeps the route" do
    INSIDE_INT64.each do |label, (value, text)|
      it "#{label} — exact" do
        expect(route(value)).to eq(text)
      end
    end

    it "both ends, as hash values" do
      expect(route({ "id" => 2**63 - 1 })).to eq('{"id":9223372036854775807}')
      expect(route({ "min" => -(2**63), "max" => 2**63 - 1 }))
        .to eq('{"min":-9223372036854775808,"max":9223372036854775807}')
    end
  end

  describe "the public dump round-trips wide bignums on the marshal route" do
    # The route declines this host (pinned above), so the per-node walk
    # owns the bytes: each Integer is written from Integer#to_s.
    it "writes the exact numbers the old route scrambled" do
      host = { "id" => 2**63, "neg" => -(2**63) - 1, "u" => 2**64 - 1 }
      out = without_native { ::Yeptris::JSON.dump(host) }
      expect(out).to eq('{"id":9223372036854775808,"neg":-9223372036854775809,"u":18446744073709551615}')
      expect(JSON.parse(out)).to eq(host)
    end
  end
end
