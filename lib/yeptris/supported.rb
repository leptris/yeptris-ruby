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
    # gems. The ruby-platform source gem is built and published
    # separately (rake gem:source) and is not listed here. All names
    # are RubyGems-canonical: powerpc64le-linux-gnu (not ppc64le-...),
    # arm-linux-gnu / arm-linux-musl (the -gnueabihf / -musleabihf
    # spellings match the same hosts but the canonical form is what
    # RubyGems normalizes to), and the gnu-suffixed x86_64/aarch64 forms.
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
    DEFAULT_MINORS = %w[3.3 3.4 4.0 4.1].freeze

    # Platforms whose minor set differs from DEFAULT_MINORS. Each set
    # is the platform's shipped policy (the pre-migration release.yml
    # matrix declared exactly these):
    #
    #   s390x-linux-gnu:  the official ruby images stop at 3.2 for the
    #                     s390x variant (3.3+ dropped it) — the leg
    #                     carries the 3.2 floor only
    #   riscv64-linux-gnu: no official ruby image ships the variant;
    #                     the leg rides debian:trixie's distro ruby 3.3
    #   x64-mingw32:      the legacy msvcrt ABI is Ruby <= 3.0 only
    #   x64-mingw-ucrt:   3.3/3.4/4.0 — no Windows 4.1 ucrt build exists
    #                     yet (Ruby 4.1 on Windows is the MSVC mswin
    #                     build, a different ABI from the mingw-ucrt
    #                     platform gems; Windows 4.1 rides the FFI
    #                     ladder until a ucrt build lands)
    #   aarch64-mingw-ucrt: 3.4/4.0 (3.3 unavailable on windows-arm)
    MINORS_BY_PLATFORM = {
      "s390x-linux-gnu" => %w[3.2],
      "riscv64-linux-gnu" => %w[3.3],
      "x64-mingw32" => %w[3.0],
      "x64-mingw-ucrt" => %w[3.3 3.4 4.0],
      "aarch64-mingw-ucrt" => %w[3.4 4.0]
    }.freeze

    # The max GLIBC_2.X symbol version a packed gnu platform gem may
    # bind (integer X) — the value the shared assemble floor gate
    # asserts over every .so in the gem. nil for musl/darwin/mingw
    # (no glibc version strings).
    #
    # Measured history (yeptris-ruby #404, the leptris-ruby #2109
    # class): libyeptris.so bound x86_64 2.14 (the memcpy bump),
    # aarch64 2.17; the per-minor native_<minor>.so bound 2.17 on both
    # (clock_gettime moved librt->libc at 2.17). The shared gate is one
    # integer per platform over ALL .so files, so x86_64-linux-gnu
    # carries 17 (the native bundle's 2.17; the engine's 2.14 stays the
    # documented engine value). The qemu-built gnu platforms (arm,
    # powerpc64le, s390x, riscv64) were built in bookworm/trixie
    # images and ship max 2.34 today (pthread merge) — gated from the
    # measured artifacts on the first shared run.
    GLIBC_FLOORS = {
      "x86_64-linux-gnu" => 17,
      "aarch64-linux-gnu" => 17,
      "arm-linux-gnu" => 34,
      "powerpc64le-linux-gnu" => 34,
      "s390x-linux-gnu" => 34,
      "riscv64-linux-gnu" => 34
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
