# frozen_string_literal: true

# The prerelease-interpreter gate (leptris-ruby#763/#766, carried into
# the shared-workflow build path by yeptris-ruby#516's merge): a platform
# gem's bundle for a released minor must be built by that minor's
# RELEASED Ruby — a prerelease build is a different binary even where the
# ABI number matches (the 4.1 bundles in 0.6.119.4 came from
# 4.1.0-preview2), and the bundle records nothing about its builder.
#
# Both build entry points ask the same gate (ext/build_native_per_minor.rb
# and rakelib/native.rake's `rake compile` / `rake native:ext`), so this
# spec pins the predicate, the refusal, and the two deliberate opt-ins.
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
      arm = "ruby 3.4.13 (2026-11-19 revision 48857d6f2e) +PRISM [aarch64-mingw-ucrt]"
      expect(gate.prerelease?(patchlevel: 255, description: arm)).to be(false)
    end

    it "still flags a real prerelease whose host tag also carries aarch64" do
      arm_preview = "ruby 4.1.0preview2 (2026-11-01 revision 000000000000) [aarch64-linux]"
      expect(gate.prerelease?(patchlevel: -1, description: arm_preview)).to be(true)
      expect(gate.prerelease?(patchlevel: 0, description: arm_preview)).to be(true)
    end
  end

  describe ".check!" do
    it "passes a released interpreter through" do
      expect(gate.check!(env: {}, in_container: false,
                         patchlevel: 0, description: released)).to be_nil
    end

    it "refuses a prerelease interpreter on a hosted cell" do
      expect {
        gate.check!(env: {}, in_container: false,
                    patchlevel: -1, description: released.sub("4.1.0", "4.1.0preview2"))
      }.to raise_error(SystemExit, /prerelease interpreter .*preview2.*released Ruby/)
    end

    it "takes the explicit YEPTRIS_PRERELEASE_RUBY=1 probe-lane opt-in" do
      expect {
        gate.check!(env: { "YEPTRIS_PRERELEASE_RUBY" => "1" }, in_container: false,
                    patchlevel: -1, description: released.sub("4.1.0", "4.1.0preview2"))
      }.not_to raise_error
    end

    # The release train's linux cells build inside `docker run`, and for
    # 4.1 docker-library publishes only the ruby:4.1-rc-* images
    # (docker-library/ruby#541) — the hand-written train set the env var
    # on exactly those legs, and a reusable workflow cannot forward one
    # into its docker step, so the container is the record.
    it "takes the container opt-in (the rc-image legs have no other toolchain)" do
      expect {
        gate.check!(env: {}, in_container: true,
                    patchlevel: -1, description: released.sub("4.1.0", "4.1.0preview2"))
      }.not_to raise_error
    end

    it "names the minor of the bundle it refused" do
      expect {
        gate.check!(env: {}, in_container: false,
                    patchlevel: -1, description: "ruby 4.1.0preview2 (build) [x]")
      }.to raise_error(SystemExit, /native_#{RUBY_VERSION[/\A\d+\.\d+/].tr('.', '_')}/)
    end
  end
end
