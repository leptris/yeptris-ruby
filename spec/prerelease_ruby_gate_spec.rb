# frozen_string_literal: true

# The prerelease-interpreter gate (leptris-ruby#763, the org native-layer
# pattern — the same module the sibling tris gems ship): a platform gem's
# bundle for a released minor must be built by that minor's RELEASED Ruby
# — a prerelease build is a different binary even where the ABI number
# matches. ext/build_native_per_minor.rb — the one builder `rake
# native:ext` / `rake compile` run — asks this gate. Its marker is
# anchored to the version token so host tags like [aarch64-linux] cannot
# match "rc" (the 0.6.121.0 train's aarch64 legs; leptris-ruby#798).
require_relative "../ext/prerelease_ruby_gate"

RSpec.describe "Yeptris::PrereleaseRubyGate" do
  let(:gate) { Yeptris::PrereleaseRubyGate }

  released = "ruby 4.1.0 (2026-12-25 revision 123456789012) [x86_64-linux]"

  describe ".prerelease?" do
    it "is false for a released interpreter" do
      expect(gate.prerelease?(patchlevel: 0, description: released)).to be(false)
    end

    it "is true for a negative patchlevel (a prerelease build)" do
      expect(gate.prerelease?(patchlevel: -1, description: released)).to be(true)
    end

    it "reads the marker off RUBY_DESCRIPTION — RUBY_VERSION/patchlevel alone is not the signal" do
      preview = "ruby 4.1.0preview2 (2026-11-01 revision 000000000000) [x86_64-linux]"
      expect(gate.prerelease?(patchlevel: 0, description: preview)).to be(true)
      expect(gate.prerelease?(patchlevel: 0, description: preview.sub("preview2", "rc1"))).to be(true)
    end

    it "does not read the marker out of the host tag — aarch64 contains 'rc'" do
      arm = "ruby 3.3.14 (2026-11-19 revision f4c37f481b) [aarch64-linux]"
      expect(gate.prerelease?(patchlevel: 0, description: arm)).to be(false)
    end

    it "still flags a real prerelease whose host tag also carries aarch64" do
      arm_preview = "ruby 4.1.0preview2 (2026-11-01 revision 000000000000) [aarch64-linux]"
      expect(gate.prerelease?(patchlevel: -1, description: arm_preview)).to be(true)
      expect(gate.prerelease?(patchlevel: 0, description: arm_preview)).to be(true)
    end
  end

  describe ".check!" do
    it "passes a released interpreter through" do
      expect(gate.check!(env: {}, patchlevel: 0, description: released)).to be_nil
    end

    it "refuses a prerelease interpreter on a hosted cell" do
      expect {
        gate.check!(env: {}, patchlevel: -1, description: released.sub("4.1.0", "4.1.0preview2"))
      }.to raise_error(SystemExit, /prerelease interpreter .*preview2.*released Ruby/)
    end

    it "takes the explicit YEPTRIS_PRERELEASE_RUBY=1 probe-lane opt-in" do
      expect {
        gate.check!(env: { "YEPTRIS_PRERELEASE_RUBY" => "1" }, patchlevel: -1,
                    description: released.sub("4.1.0", "4.1.0preview2"))
      }.not_to raise_error
    end

    it "names the minor of the bundle it refused" do
      expect {
        gate.check!(env: {}, patchlevel: -1, description: "ruby 4.1.0preview2 (build) [x]")
      }.to raise_error(SystemExit, /yeptris_native_#{RUBY_VERSION[/\A\d+\.\d+/].tr('.', '_')}/)
    end
  end
end
