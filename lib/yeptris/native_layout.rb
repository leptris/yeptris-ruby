# frozen_string_literal: true

module Yeptris
  # The native layout SSOT (the org native-layer contract,
  # leptris-ruby#671): the vendor-tree dir spellings and the per-minor
  # DOT-FREE bundle naming, in ONE ffi-free file so the loader, the
  # packaging script, and the CI gates consume the same mapping —
  # never a second list (the two-images law extended to layout).
  module NativeLayout
    module_function

    # Dir-name candidates for a RUBY_PLATFORM string, in preference
    # order (glibc before musl — dlopen falls through on musl hosts).
    # These name the cells under lib/yeptris/vendor/<platform>/.
    def vendor_platforms_for(ruby_platform)
      # JVM engines report "x86_64-java" or bare "java" — the OS
      # (and sometimes the arch) is lost. Rebuild cpu-os from
      # RbConfig so the native vendor binaries resolve there too.
      if ruby_platform =~ /java/
        host_os = RbConfig::CONFIG["host_os"].to_s
        if host_os =~ /mingw|mswin|windows/
          return [] # no windows vendor tree; the .dll is gem-local
        end
        cpu = RbConfig::CONFIG["host_cpu"].to_s
        cpu = "aarch64" if cpu.empty?
        # RbConfig says "powerpc64le"; the gem/vendor tier is
        # "ppc64le-linux" (the gem platform spelling).
        cpu = "ppc64le" if cpu == "powerpc64le"
        os = host_os =~ /darwin/ ? "darwin" : "linux"
        ruby_platform = "#{cpu}-#{os}"
      end
      case ruby_platform
      when /arm64.*darwin|aarch64.*darwin/ then %w[arm64-darwin]
      when /x86_64.*darwin/ then %w[x86_64-darwin]
      when /aarch64.*linux/ then %w[aarch64-linux aarch64-linux-musl]
      when /x86_64.*linux/ then %w[x86_64-linux x86_64-linux-musl]
      # 32-bit ARM (armv[567l]: "arm-linux", "armv7l-linux",
      # "armeb-linux", ...). Never matches aarch64 ("aarch" has
      # no "arm" substring).
      when /arm.*linux/ then %w[arm-linux arm-linux-musl]
      # POWER8+ little-endian and IBM Z (qemu-built platform gems).
      # A real CRuby reports powerpc64le (RbConfig host_cpu), the gem
      # vendor tier is the platform spelling ppc64le-linux — both
      # spellings must resolve or the gem stages no vendor tree (the
      # run 45407198542 ppc64le leg's "RUBY_PLATFORM: unbound
      # variable" — the [] lookup fell into the diagnostic, which set
      # -u then killed on the unset shell var)
      when /ppc64le.*linux/ then %w[ppc64le-linux]
      when /powerpc64le.*linux/ then %w[ppc64le-linux]
      when /s390x.*linux/ then %w[s390x-linux s390x-linux-musl]
      # the trixie distro-ruby leg (no musl ruby image ships the port)
      when /riscv64.*linux/ then %w[riscv64-linux]
      else []
      end
    end

    # The per-minor DOT-FREE bundle feature name (contract clause 2):
    # yeptris/yeptris_native_<major>_<minor> — MRI derives the init
    # symbol from the feature basename cut at the first dot, so the
    # file name carries no dot (yeptris_native_3_4.so resolves
    # Init_yeptris_native_3_4; the old native-<minor>.so name asked for
    # the untypeable "Init_native-3", #157).
    #
    # The GEM-NAME prefix is load-bearing (serialbench 2026-12-27):
    # the old native_<major>_<minor> name resolved Init_native_<minor>
    # — the SAME symbol leptris's bundle (lib/leptris/xml/
    # native_3_4.so) and teptris's export (each tris gem ships
    # Init_native_<minor> stubs) — and Ruby opens extensions
    # RTLD_LAZY|RTLD_GLOBAL (ruby 3.4 dln.c:388), so the first-loaded
    # gem's init won on glibc: `require "leptris"` followed by
    # `require "yeptris/native_3_4"` succeeded silently while running
    # leptris's init, leaving Yeptris::Native undefined and every
    # Yeptris::JSON.load on the FFI ladder (0.91-1.16x parity on
    # macOS vs 0.08-0.26x on ubuntu/windows; 90 vs 491 allocations for
    # a small load). The gem-namespaced feature makes the init symbol
    # unique — yeptris's require can never bind another gem's init.
    def bundle_feature(version = RUBY_VERSION)
      minor = version[/\A\d+\.\d+/].tr(".", "_")
      "yeptris/yeptris_native_#{minor}"
    end
  end
end
