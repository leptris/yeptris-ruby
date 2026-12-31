# frozen_string_literal: true

module Yeptris
  # The release train's SINGLE SOURCE OF TRUTH (leptris/.github issue
  # #1; docs/ruby-native-release.md in leptris/.github): the canonical
  # RubyGems platform names this gem publishes, the per-platform ruby
  # minor map, and the gnu glibc floors live HERE. The shared
  # native-gem-release workflow's plan job reads this file; no workflow
  # inlines any of these lists, and every matrix/gate consumes the plan
  # outputs derived from it.
  #
  # This file must load standalone (no gem dependencies, no requires):
  #   ruby -Ilib -ryeptris/supported
  module Supported
    # The canonical RubyGems platform names of the prebuilt platform
    # gems (the 0.6.126.0 shipped set). The ruby-platform source gem is
    # built and published separately (rake gem:source) and is not listed
    # here. All names are RubyGems-canonical: powerpc64le-linux-gnu (not
    # ppc64le-...), arm-linux-gnu / arm-linux-musl (the -gnueabihf /
    # -musleabihf spellings normalize to the same Linux libc version and
    # match the same hosts), and the gnu-suffixed x86_64/aarch64 forms.
    PLATFORMS = %w[
      x86_64-linux-gnu x86_64-linux-musl
      aarch64-linux-gnu aarch64-linux-musl
      arm-linux-gnu arm-linux-musl
      powerpc64le-linux-gnu
      s390x-linux-gnu
      riscv64-linux-gnu
      arm64-darwin x86_64-darwin
      x64-mingw32 x64-mingw-ucrt aarch64-mingw-ucrt
    ].freeze

    # The minor set every platform ships unless overridden below.
    # 3.2 is carried so the Ruby 3.2 boards get the per-minor native
    # bundle instead of the FFI ladder (leptris/yeptris#2013).
    DEFAULT_MINORS = %w[3.2 3.3 3.4 4.0 4.1].freeze

    # Platforms whose minor set differs from DEFAULT_MINORS. Each set
    # is the platform's shipped policy:
    #
    #   s390x-linux-gnu:  the leg ships the 3.2 floor only
    #   riscv64-linux-gnu: no official ruby image ships the variant;
    #                     the leg rides debian:trixie's distro ruby 3.3
    #   x64-mingw32:      the legacy msvcrt ABI is Ruby <= 3.0 only
    #   x64-mingw-ucrt:   Ruby 3.2+ (RubyInstaller's ucrt ABI) through
    #                     4.1 (4.1 since RubyInstaller-4.1.0-1 /
    #                     setup-ruby v1.352.0, yeptris-ruby#526)
    #   aarch64-mingw-ucrt: 3.4/4.0/4.1 (3.3 and earlier unavailable on
    #                     windows-arm; 4.1 since #526)
    MINORS_BY_PLATFORM = {
      "s390x-linux-gnu" => %w[3.2],
      "riscv64-linux-gnu" => %w[3.3],
      "x64-mingw32" => %w[3.0],
      "x64-mingw-ucrt" => %w[3.2 3.3 3.4 4.0 4.1],
      "aarch64-mingw-ucrt" => %w[3.4 4.0 4.1]
    }.freeze

    # The max GLIBC_2.X symbol version a packed gnu platform gem may
    # bind (integer X) — the value the shared assemble floor gate
    # asserts over every .so in the gem. nil for musl/darwin/mingw
    # (no glibc version strings).
    #
    # Measured on the published 0.6.126.0 artifacts (yeptris-ruby #404,
    # the leptris-ruby #2109 class) and the shared build families
    # (leptris/.github native_plan.rb TOPOLOGY):
    #
    #   x86_64-linux-gnu: engine 2.14, per-minor bundles 2.17 — the
    #     engine's pthread references are .symver-pinned to GLIBC_2.2.5
    #     (batch.c), so the bullseye-built engine and the bookworm-built
    #     4.0/4.1 bundles stay at 2.14/2.17; the gate is the repo's
    #     documented 2.17 ceiling (tighter than bullseye's 31).
    #   aarch64-linux-gnu: engine 2.17 (the port's baseline; pthread
    #     pinned to 2.17), bundles 2.17.
    #   arm-linux-gnu: bullseye-built (the "bullseye bookworm" family:
    #     3.2/3.3/3.4 bullseye = glibc 2.31, 4.0/4.1 bookworm = 2.36; the
    #     engine compiles once in the first-minor bullseye container and
    #     arm has no pthread .symver pin, so the 0.6.126.0 gem's
    #     bookworm-built engine bound pthread_*@GLIBC_2.34 and LoadErrors
    #     on pre-2.34 hosts — teptris-ruby#244). 31 gates that class out.
    #   powerpc64le-linux-gnu: bookworm-built (glibc 2.36); engine 2.34
    #     (pthread merge), bundles 2.22.
    #   s390x-linux-gnu: the shared topology resolves 3.2 to
    #     ruby:3.2-trixie; the unpinned pthread references bind 2.34 (the
    #     0.6.126.0 bookworm gem measured 2.34); 36 holds the previous
    #     bookworm support line and gates a trixie re-bind.
    #   riscv64-linux-gnu: debian:trixie distro ruby (glibc 2.41); engine
    #     2.34, bundle 2.27.
    GLIBC_FLOORS = {
      "x86_64-linux-gnu" => 17,
      "aarch64-linux-gnu" => 17,
      "arm-linux-gnu" => 31,
      "powerpc64le-linux-gnu" => 36,
      "s390x-linux-gnu" => 36,
      "riscv64-linux-gnu" => 41
    }.freeze

    def self.platforms
      PLATFORMS
    end

    def self.minors_for(platform)
      MINORS_BY_PLATFORM.fetch(platform, DEFAULT_MINORS)
    end

    # Workflow map shape: "plat:min_a_min_b ..." (underscores between
    # the minors). Built from platforms/minors_for — never a copy.
    def self.minors_map
      platforms.map { |p| "#{p}:#{minors_for(p).join("_")}" }.join(" ")
    end

    def self.glibc_floor_for(platform)
      GLIBC_FLOORS[platform]
    end
  end
end
