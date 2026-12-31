# frozen_string_literal: true

# The org native-layer contract (leptris-ruby#671's
# NATIVE_LAYER_CONTRACT.md; yeptris-ruby#409): the FFI candidate
# order (env -> vendor tree -> flat lib/ -> system -> soname), the
# per-minor DOT-FREE bundle naming with NO unversioned fallback, and
# the vendor-tree packaging. Each clause mirrors the shipped
# leptris-ruby behavior; divergence is a bug.
require "fileutils"

RSpec.describe "the native-layer contract" do
  describe "FFI.lib_candidates (the single source of truth)" do
    let(:candidates) { Yeptris::FFI.lib_candidates }

    it "leads with the explicit env override" do
      expect(candidates.first).to eq(ENV["YEPTRIS_LIB_PATH"])
    end

    it "compacts the absent env override" do
      env = ENV["YEPTRIS_LIB_PATH"]
      ENV.delete("YEPTRIS_LIB_PATH")
      expect(Yeptris::FFI.lib_candidates.first).not_to be_nil
      expect(Yeptris::FFI.lib_candidates).not_to include(nil)
    ensure
      ENV["YEPTRIS_LIB_PATH"] = env
    end

    it "orders env -> vendor tree -> flat lib/ -> system -> soname" do
      # windows has no vendor tree by contract (the DLL is gem-local
      # flat): assert the rest of the ladder there
      windows_host = RbConfig::CONFIG["host_os"] =~ /mingw|mswin|windows/
      unless windows_host
        # synthesize a vendor cell for THIS platform so the ordering
        # is observable (the dir need not carry a loadable binary —
        # the env override wins long before anything dlopens). Only a
        # cell ABSENT before the spec is the spec's to remove below: a
        # dev checkout may carry the real `rake vendor:local` binary
        # here, and the unconditional rm_rf deleted it (#445's setup)
        platform = Yeptris::FFI.vendor_platforms_for(RUBY_PLATFORM).first
        vendor_dir = File.expand_path("../lib/yeptris/vendor/#{platform}", __dir__)
        created_vendor_dir = !File.exist?(vendor_dir)
        FileUtils.mkdir_p(vendor_dir)
      end
      begin
        candidates = Yeptris::FFI.lib_candidates
        unless windows_host
          vendor_i = candidates.find_index { |c| c.to_s.include?("/vendor/") }
          flat_i = candidates.find_index { |c| c.to_s.end_with?("lib/libyeptris.dylib") }
          expect(vendor_i).to be < flat_i
        end
        flat_i = candidates.find_index { |c| c.to_s.end_with?("lib/libyeptris.dylib") }
        sys_i = candidates.index("/usr/local/lib/libyeptris.dylib")

        expect(flat_i).to be < sys_i
        expect(candidates.last).to eq("yeptris")
      ensure
        # the fixture cell is the spec's own creation — remove it so
        # a dev checkout gains no stray vendor tree (a cell that was
        # already there is the checkout's: #445's setup lost its
        # vendored engine to this rm_rf)
        FileUtils.rm_rf(vendor_dir) if created_vendor_dir && !windows_host
      end
    end

    it "carries every flat spelling at lib/ (dylib, so, dll)" do
      dir = File.expand_path("../lib", __dir__)
      %w[libyeptris.dylib libyeptris.so libyeptris.dll yeptris.dll].each do |name|
        expect(candidates).to include(File.join(dir, name))
      end
    end

    it "probes libyeptris.dll before yeptris.dll (the per-leg shipped name)" do
      # yeptris-ruby#528: the Windows engine ships under its IMPORT name
      # — libyeptris.dll on the mingw32 leg (Ruby <= 3.0), yeptris.dll
      # on the ucrt/MSVC legs. Only one of the two ever ships; the
      # order keeps the mingw32 spelling first.
      dir = File.expand_path("../lib", __dir__)
      flat = candidates.select { |c| c.to_s.start_with?(dir) }
      expect(flat.index(File.join(dir, "libyeptris.dll")))
        .to be < flat.index(File.join(dir, "yeptris.dll"))
    end

    it "resolves the vendor tree under lib/yeptris/vendor/<platform>" do
      Yeptris::FFI.vendor_dirs.each do |dir|
        expect(dir).to match(%r{/lib/yeptris/vendor/[^/]+\z})
      end
    end

    it "is ONE list (the two-images law): the load uses it verbatim" do
      # the library this process loaded must be reachable through the
      # same candidate list — two differently-pathed copies load as
      # two images with split per-document state
      loaded = Yeptris::FFI.ffi_libraries.map(&:name).flatten.compact
      expect(loaded).not_to be_empty
      hit = loaded.any? do |lib|
        candidates.any? { |c| c == lib || File.expand_path(c) == File.expand_path(lib) }
      end
      expect(hit).to be(true)
    end
  end

  describe "vendor_platforms_for (the vendor tree's dir spelling)" do
    def plats(platform)
      Yeptris::FFI.vendor_platforms_for(platform)
    end

    it "maps the darwin platforms" do
      expect(plats("arm64-darwin")).to eq(%w[arm64-darwin])
      expect(plats("x86_64-darwin")).to eq(%w[x86_64-darwin])
    end

    it "tries glibc before musl on linux" do
      expect(plats("x86_64-linux")).to eq(%w[x86_64-linux x86_64-linux-musl])
      expect(plats("aarch64-linux")).to eq(%w[aarch64-linux aarch64-linux-musl])
    end

    it "maps the qemu-adjacent platforms" do
      expect(plats("armv7l-linux")).to eq(%w[arm-linux arm-linux-musl])
      # a real CRuby on POWER reports powerpc64le (RbConfig host_cpu);
      # the gem vendor tier is the platform spelling ppc64le-linux —
      # both spellings resolve (run 45407198542's ppc64le leg: the []
      # lookup shipped no vendor tree)
      expect(plats("powerpc64le-linux")).to eq(%w[ppc64le-linux])
      expect(plats("ppc64le-linux")).to eq(%w[ppc64le-linux])
      expect(plats("s390x-linux")).to eq(%w[s390x-linux s390x-linux-musl])
      expect(plats("riscv64-linux-gnu")).to eq(%w[riscv64-linux])
    end

    it "never matches aarch64 as 32-bit arm" do
      expect(plats("aarch64-linux")).not_to include("arm-linux")
    end

    it "answers nothing on windows (the dll is gem-local flat)" do
      expect(plats("x64-mingw-ucrt")).to eq([])
      expect(plats("x64-mingw32")).to eq([])
    end

    it "rebuilds the java engines' lost cpu-os from RbConfig" do
      dirs = plats("x86_64-java")
      # a windows host has no vendor tree by contract — the rebuild
      # answers [] there (the .dll is gem-local flat)
      host_os = RbConfig::CONFIG["host_os"].to_s
      if host_os =~ /mingw|mswin|windows/
        expect(dirs).to eq([])
      else
        expect(dirs).not_to be_empty
        # the rebuilt family names the real host os — the FULL host
        # mapping on linux carries the gnu->musl ladder, whose musl
        # entries end in the "-musl" qualifier, so the os SEGMENT is
        # the contract (a terminal-suffix assertion would misjudge
        # "aarch64-linux-musl", the canonical vendor-dir spelling;
        # no cpu spelling contains "-linux"/"-darwin")
        segment = host_os =~ /darwin/ ? "darwin" : "linux"
        dirs.each do |d|
          expect(d).to match(/-#{segment}/)
        end
      end
    end

    it "answers nothing for unknown platforms" do
      expect(plats("wasm32-unknown")).to eq([])
    end
  end

  describe "the per-minor DOT-FREE bundle naming" do
    it "names the feature yeptris_native_<major>_<minor> under yeptris/" do
      expect(Yeptris.native_bundle_feature)
        .to eq("yeptris/yeptris_native_#{RUBY_VERSION[/\A\d+\.\d+/].tr('.', '_')}")
    end

    it "namespaces the feature with the gem name (the Init_ symbol is unique)" do
      # serialbench 2026-12-27: the old native_<minor> feature resolved
      # Init_native_<minor> — the same symbol leptris's and teptris's
      # bundles export — and Ruby opens extensions RTLD_LAZY|
      # RTLD_GLOBAL (ruby 3.4 dln.c:388), so on glibc the first-loaded
      # gem's init won and Yeptris::Native stayed undefined.
      expect(Yeptris.native_bundle_feature).to start_with("yeptris/yeptris_native_")
    end

    it "keeps the init-symbol basename dot-free (MRI cuts at the first dot)" do
      basename = File.basename(Yeptris.native_bundle_feature)
      expect(basename).not_to include(".")
      expect(basename).to match(/\Ayeptris_native_\d+_\d+\z/)
    end
  end

  describe "the packaging pipeline pin (extconf -> rakelib -> loader)" do
    # run 45397564333's failure class: the extension built its per-minor
    # bundle fine and every packaging leg still died at "no ext bundle
    # native_<minor>.<ext>" — the old script checked a repo-root-relative
    # path while its CWD was still ext/yeptris_native, and the windows
    # block asked for a .dll mkmf never emits (its windows bundle is
    # .so, DLEXT). The pipeline's name derivations (extconf target,
    # rakelib stage path, loader feature) must agree, and the ext must
    # export Init_yeptris_native_<minor> for every minor a leg can name —
    # the gem-namespaced symbol that cannot collide with
    # leptris's/teptris's Init_native_<minor> under RTLD_GLOBAL.

    let(:extconf) { File.read(File.expand_path("../ext/yeptris_native/extconf.rb", __dir__)) }
    let(:rake) { File.read(File.expand_path("../rakelib/native.rake", __dir__)) }
    let(:ext_src) { File.read(File.expand_path("../ext/yeptris_native/yeptris_native.c", __dir__)) }
    let(:supported_minors) { File.read(File.expand_path("../SUPPORTED_MINORS", __dir__)).split }

    it "stages the windows engine under its own name (the bundles' import name; no rename)" do
      # yeptris-ruby#528: the DLL's base name must equal the import name
      # recorded in the bundles (ld records the DLL's internal export
      # name: yeptris.dll on the ucrt/MSVC legs, libyeptris.dll on the
      # mingw32 leg). The staged file keeps that basename; the rakelib
      # never aliases to libyeptris.dll nor adds a beside-the-bundle copy.
      expect(rake).to include("dest = File.join(root, \"lib\", File.basename(lib))")
      expect(rake).not_to include('File.join(root, "lib", "libyeptris.dll")')
    end

    it "derives the extconf target minor exactly like NativeLayout" do
      # mkmf's target name IS the staged file name and the Init_ symbol
      expect(extconf).to include('minor = RUBY_VERSION[/\A\d+\.\d+/].tr(".", "_")')
      expect(extconf).to include('create_makefile("yeptris/yeptris_native_#{minor}")')
      expect(File.read(File.expand_path("../lib/yeptris/native_layout.rb", __dir__)))
        .to include('version[/\A\d+\.\d+/].tr(".", "_")')
    end

    it "stages the bundle flat at lib/yeptris/ (contract clause 2)" do
      expect(rake).to include('File.join(root, "lib", "yeptris", File.basename(artifact))')
    end

    it "builds the extension in ext/yeptris_native, then gates and stages the artifact" do
      # the extconf target lives in ext/yeptris_native; the rakelib finds
      # the artifact there by the mkmf-emitted name (DLEXT .so on
      # windows too — never a hardcoded .dll), checks it, then copies it
      # to the flat lib/yeptris/ layout
      expect(rake).to include("Dir.chdir(ext)")
      expect(rake).to include('Dir.glob(File.join(ext, "yeptris_native_#{minor_us}.{so,bundle,dll}"))')
      expect(rake).to include("verify_ext_artifact!(artifact)")
      expect(rake).to include("Yeptris::PrereleaseRubyGate.check!")
    end

    it "stages the windows bundle under the mkmf-emitted name (no hardcoded .dll)" do
      expect(rake).not_to include("yeptris_native_${MINOR_US}.dll")
      expect(rake).not_to include('BUNDLE="yeptris_native_${MINOR_US}.dll"')
      expect(rake).to include('yeptris_native_#{minor_us}.{so,bundle,dll}')
    end

    it "exports Init_yeptris_native_<minor> for every SUPPORTED_MINORS member" do
      supported_minors.each do |m|
        m_us = m.tr(".", "_")
        expect(ext_src).to include("void Init_yeptris_native_#{m_us}(void) { yeptris_native_init(); }")
      end
    end

    it "does NOT export the colliding Init_native_<minor> symbols" do
      # serialbench 2026-12-27: leptris's and teptris's bundles export
      # Init_native_<minor>; Ruby's RTLD_GLOBAL dlopen let the
      # first-loaded gem's init run for the second require on glibc.
      expect(ext_src).not_to match(/Init_native_[0-9]/)
    end

    it "keeps the init body file-local so no gem's Init_native can preempt it" do
      # serialbench 2026-12-31 (0.6.121-0.126 Linux FFI-ladder class):
      # the gem-namespaced stub fixed the require-time symbol lookup,
      # but the body was an exported `Init_native` called through the
      # PLT — under RTLD_GLOBAL the first-loaded gem exporting
      # Init_native (leptris, booted before yeptris) satisfied the call
      # and Yeptris::Native stayed undefined on glibc. A static body is
      # called directly, is not preemptible, and is not exported.
      expect(ext_src).to match(/^static void yeptris_native_init\(void\) \{$/)
      expect(ext_src).not_to match(/RUBY_FUNC_EXPORTED\s+void\s+Init_native\b/)
      expect(ext_src).not_to include("{ Init_native(); }")
    end

    it "exports the windows mingw 3.0 leg's Init_yeptris_native_3_0" do
      # mkmf generates the leg's .def from the target name; an export
      # the object does not define is an ld error ("cannot export
      # Init_yeptris_native_3_0: symbol not defined")
      expect(ext_src).to include("void Init_yeptris_native_3_0(void) { yeptris_native_init(); }")
    end
  end

  describe "the Windows engine import-name rule (yeptris-ruby#528)" do
    # Windows resolves a DLL import by LOADED-MODULE BASE NAME first and
    # then the search path (the ruby.exe dir, the system dirs, the cwd,
    # PATH) — a gem's lib/ is never searched. mingw ld records the
    # engine's INTERNAL export name in the bundle's import table, so the
    # shipped engine's FILE name must equal it: 0.6.120.0's
    # x64/aarch64-mingw-ucrt gems shipped lib/libyeptris.dll against
    # import yeptris.dll, the bundle's LoadLibrary could only fail, and
    # lib/yeptris.rb's rescue LoadError dropped every Windows host onto
    # the FFI ladder in silence (serialbench 2026-12-27: 0.08-0.14x with
    # the FFI-ladder allocation signature).

    let(:rake) { File.read(File.expand_path("../rakelib/native.rake", __dir__)) }
    let(:native_extconf) { File.read(File.expand_path("../ext/yeptris_native/extconf.rb", __dir__)) }
    let(:engine_extconf) { File.read(File.expand_path("../ext/libyeptris/extconf.rb", __dir__)) }
    let(:smoke) { File.read(File.expand_path("../scripts/gem-smoke.rb", __dir__)) }
    let(:gem_smoke_rb) { File.read(File.expand_path("../scripts/gem_smoke.rb", __dir__)) }
    let(:release) { File.read(File.expand_path("../.github/workflows/release.yml", __dir__)) }
    let(:gem_smoke_yml) { File.read(File.expand_path("../.github/workflows/gem-smoke.yml", __dir__)) }
    let(:ci) { File.read(File.expand_path("../.github/workflows/ci.yml", __dir__)) }

    it "stages the engine under its own basename, never renamed" do
      # the build's own name IS the import name: yeptris.dll on the
      # ucrt/MSVC legs, libyeptris.dll on the mingw32 leg (gcc keeps the
      # prefix and that leg's extconf links the DLL directly)
      expect(rake).to include("dest = File.join(root, \"lib\", File.basename(lib))")
      expect(rake).not_to include('File.join(root, "lib", "libyeptris.dll")')
      expect(rake).not_to include('FileUtils.cp(lib, File.join(root, "lib", "libyeptris.dll"))')
    end

    it "refuses a bundle whose engine import names no shipped file" do
      # the gate that would have refused 0.6.120.0's ucrt gems: a bare
      # byte scan of the PE import directory (plain ASCII) — no
      # llvm/objdump on the runner. One copy in rakelib/native.rake
      # (rake native:ext on the windows host cells), one in the
      # installed-gem smoke (scripts/gem_smoke.rb).
      expect(rake).to include("verify_windows_import!(artifact)")
      expect(rake).to include("imports no yeptris*.dll")
      expect(rake).to include("yeptris-ruby #528")
      expect(gem_smoke_rb).to include('defined?(Yeptris::Native)')
    end

    it "teaches both extconfs the import-name spelling" do
      expect(native_extconf).to include("%w[libyeptris.so libyeptris.dylib libyeptris.dll yeptris.dll]")
      expect(engine_extconf).to include("%w[libyeptris.so libyeptris.dylib libyeptris.dll yeptris.dll]")
    end

    it "links the no-lib-prefix DLL without renaming the engine" do
      # mkmf probes -lyeptris; the extconf stages its own lib-prefixed
      # copy in the ext's workdir rather than an alias beside the engine
      expect(native_extconf).to include('File.join(Dir.pwd, "engine-link")')
      expect(native_extconf).not_to match(/FileUtils\.cp\(lib, File\.dirname\(lib\)/)
    end

    it "hands the build to the shared native-gem-release workflow (thin caller)" do
      expect(release).to include("uses: leptris/.github/.github/workflows/native-gem-release.yml@main")
      expect(release).to include("gem: yeptris")
      expect(release).to include("engine_repo: leptris/yeptris")
      expect(release).to include("publish: true")
      expect(release).not_to include("build-platform-gem")
      expect(release).not_to include("YEPTRIS_LIB_PATH")
    end

    it "hands the post-publish smoke to the shared native-gem-smoke workflow (thin caller)" do
      expect(gem_smoke_yml).to include("uses: leptris/.github/.github/workflows/native-gem-smoke.yml@main")
      expect(gem_smoke_yml).to include("gem: yeptris")
      expect(gem_smoke_yml).to include("workflows: [release]")
      expect(gem_smoke_yml).to include("secrets: inherit")
      # the native-load hard gate (#514) lives in the repo's smoke script
      expect(gem_smoke_rb).to include("the native materializer did not ride")
      expect(gem_smoke_rb).to include("defined?(Yeptris::Native)")
      expect(gem_smoke_rb).to include("ships no")
    end

    it "gates the artifact smoke on the import name (hard, named files)" do
      expect(smoke).to include("SMOKE FAIL engine import mismatch")
      expect(smoke).to include("shipped_engines(spec.gem_dir)")
      # the repo-lib face stays warn-only (a dev-built bundle's engine
      # dependency lives outside the gem's loader paths)
      expect(smoke).to include('if ENV["YEPTRIS_SMOKE_REPO_LIB"]')
    end

    it "runs a Windows lane that loads the bundle from the gem layout" do
      # the spec lanes build no Windows ext at all — the proof builds it
      # for the running Ruby and asserts Yeptris::Native from a fresh
      # process with no YEPTRIS_LIB_PATH
      proof = File.expand_path("../scripts/win-native-proof.sh", __dir__)
      expect(File.exist?(proof)).to be(true)
      expect(File.read(proof)).to include("unset YEPTRIS_LIB_PATH")
      expect(ci).to include('bash scripts/win-native-proof.sh "$YEPTRIS_LIB" "$(pwd)"')
    end
  end

  describe "no unversioned fallback, ever" do
    it "never requires the unversioned yeptris/native feature" do
      # violation case: a version-agnostic native.so loads under ANY
      # Ruby and is a wrong-ABI gamble across minors (the compiled-in
      # RString layout changed in 3.2 — the 3.1 segfault class; the
      # JSON-parse failure Ruby 3.0 hit under a 3.3-built ext)
      src = File.read(File.expand_path("../lib/yeptris.rb", __dir__))
      expect(src).not_to match(/require\s+["']yeptris\/native["']/)
    end

    it "never requires the old un-namespaced per-minor feature" do
      # serialbench 2026-12-27: yeptris/native_<minor> resolved
      # Init_native_<minor> — the symbol leptris's/teptris's bundles
      # export (RTLD_GLOBAL let the first-loaded init win on glibc).
      src = File.read(File.expand_path("../lib/yeptris.rb", __dir__))
      expect(src).not_to match(/require\s+["']yeptris\/native_\d/)
    end

    it "stages nothing under the old per-minor DIRECTORY layout" do
      # the contract migrates <minor>/native.so subdirs away; the
      # canonical shape is the flat DOT-FREE file
      old = File.expand_path("../lib/yeptris/#{RUBY_VERSION[/\A\d+\.\d+/]}", __dir__)
      expect(File.exist?(old)).to be(false)
    end
  end

  describe "the linux gnu platform tags (musl resolution)" do
    let(:rake) { File.read(File.expand_path("../rakelib/native.rake", __dir__)) }
    let(:workflow) { File.read(File.expand_path("../.github/workflows/release.yml", __dir__)) }

    it "packs canonical libc-explicit platform names from the SSOT, never a local rewrite" do
      # a versionless linux platform (x86_64-linux) matches musl hosts
      # too (the Gem::Platform#=== linux wildcard), so Alpine's bundler
      # could resolve the glibc gem over the musl one. The canonical
      # names in lib/yeptris/supported.rb ARE the libc-explicit stamp
      # (-linux-gnu / -linux-musl), and the rakelib assigns spec.platform
      # ONCE from the task argument (RubyGems <= 3.5 serializes the first
      # assignment into the gem metadata).
      expect(rake).to include("spec.platform = Gem::Platform.new(platform)")
      expect(rake).not_to include("spec.platform = Gem::Platform.local")
      %w[x86_64 aarch64 arm].each do |cpu|
        expect(Yeptris::Supported.platforms).to include("#{cpu}-linux-gnu",
                                                        "#{cpu}-linux-musl")
      end
      expect(Yeptris::Supported.platforms).to include("powerpc64le-linux-gnu",
                                                      "s390x-linux-gnu",
                                                      "riscv64-linux-gnu")
    end

    it "the gnu platform matches a glibc runtime and never a musl one" do
      gnu = Gem::Platform.new("x86_64-linux-gnu")
      # RubyGems 3.2 (Ruby 3.0) strips the gnu suffix at parse time
      # (its linux regex is /linux-?((?!gnu)\w+)?/) and so treats the
      # gnu platform as versionless — the libc-aware matching is
      # RubyGems 3.3+ (Ruby 3.1 and newer); every native bundle target
      # (SUPPORTED_MINORS 3.2+) ships on RubyGems 3.3+.
      skip "RubyGems #{Gem::VERSION} strips the gnu libc platform version" unless gnu.version == "gnu"
      expect(gnu =~ Gem::Platform.new("x86_64-linux")).to be_truthy
      expect(gnu =~ Gem::Platform.new("x86_64-linux-musl")).to be_falsy
      arm = Gem::Platform.new("arm-linux-gnueabihf")
      expect(arm =~ Gem::Platform.new("arm-linux-gnueabihf")).to be_truthy
      expect(arm =~ Gem::Platform.new("arm-linux-musleabihf")).to be_falsy
      # the canonical arm spellings name the same hosts as the historical
      # -gnueabihf / -musleabihf tags the 0.6.126.0 gems carried
      expect(Gem::Platform.new("arm-linux-gnu") =~ arm).to be_truthy
      musl_arm = Gem::Platform.new("arm-linux-musleabihf")
      expect(Gem::Platform.new("arm-linux-musl") =~ musl_arm).to be_truthy
    end

    it "lists the canonical gnu platform names in the release SSOT (never a workflow)" do
      %w[aarch64-linux-gnu arm-linux-gnu powerpc64le-linux-gnu
         riscv64-linux-gnu s390x-linux-gnu x86_64-linux-gnu].each do |p|
        expect(Yeptris::Supported.platforms).to include(p)
      end
      expect(Yeptris::Supported.platforms).not_to include("arm-linux-eabihf")
      expect(Yeptris::Supported.platforms).not_to include("ppc64le-linux-gnu")
      # the thin caller inlines no platform list (leptris/.github issue #1)
      %w[aarch64-linux-gnu arm-linux-gnu powerpc64le-linux-gnu
         riscv64-linux-gnu s390x-linux-gnu x86_64-linux-gnu arm-linux-eabihf].each do |p|
        expect(workflow).not_to include(p)
      end
    end
  end

  describe "the release SSOT (lib/yeptris/supported.rb)" do
    let(:supported) { Yeptris::Supported }
    let(:root) { File.expand_path("..", __dir__) }
    let(:rake) { File.read(File.expand_path("../rakelib/native.rake", __dir__)) }

    it "loads standalone with no gem dependencies" do
      require "open3"
      out, err, st = Open3.capture3(
        RbConfig.ruby, "-I", File.join(root, "lib"),
        "-ryeptris/supported", "-e",
        'print Yeptris::Supported.platforms.length, " ", Yeptris::Supported.glibc_floor_for("x86_64-linux-gnu")'
      )
      expect(st).to be_success, err
      expect(out).to eq("#{supported.platforms.length} 17")
    end

    it "names every platform canonically (RubyGems-canonical spellings)" do
      expect(supported.platforms).not_to be_empty
      supported.platforms.each do |p|
        parsed = Gem::Platform.new(p).to_s
        # RubyGems 3.2 (Ruby 3.0) strips a -gnu suffix at parse time
        # (its linux regex is /linux-?((?!gnu)\w+)?/); the libc-aware
        # parsing is RubyGems 3.3+ (the guard in the gnu-platform
        # example below). Both spellings name the same host.
        allowed = [p]
        allowed << p.sub(/-gnu\z/, "") if p.end_with?("-linux-gnu")
        expect(allowed).to include(parsed), "#{p.inspect} parsed as #{parsed.inspect}"
      end
    end

    it "gives every platform a non-empty minor set and a full minors_map" do
      supported.platforms.each do |p|
        expect(supported.minors_for(p)).not_to be_empty
        expect(supported.minors_for(p)).to all(match(/\A\d+\.\d+\z/))
      end
      entries = supported.minors_map.split
      expect(entries.length).to eq(supported.platforms.length)
      entries.each do |entry|
        plat, minors = entry.split(":")
        expect(supported.platforms).to include(plat)
        expect(minors.split("_")).to eq(supported.minors_for(plat))
      end
    end

    it "keeps the documented per-platform policy (the 0.6.126.0 shipped set)" do
      expect(supported.platforms.length).to eq(14)
      expect(supported.minors_for("s390x-linux-gnu")).to eq(%w[3.2])
      expect(supported.minors_for("riscv64-linux-gnu")).to eq(%w[3.3])
      expect(supported.minors_for("x64-mingw32")).to eq(%w[3.0])
      expect(supported.minors_for("x64-mingw-ucrt")).to eq(%w[3.2 3.3 3.4 4.0 4.1])
      expect(supported.minors_for("aarch64-mingw-ucrt")).to eq(%w[3.4 4.0 4.1])
      expect(supported.minors_for("x86_64-linux-gnu")).to eq(%w[3.2 3.3 3.4 4.0 4.1])
      expect(supported.minors_for("arm-linux-gnu")).to eq(%w[3.2 3.3 3.4 4.0 4.1])
      expect(supported.platforms).not_to include("s390x-linux-musl")
    end

    it "carries the Windows 4.1 ucrt bundles (yeptris-ruby#526)" do
      expect(supported.minors_for("x64-mingw-ucrt")).to include("4.1")
      expect(supported.minors_for("aarch64-mingw-ucrt")).to include("4.1")
      expect(supported.minors_for("x64-mingw32")).not_to include("4.1")
    end

    it "ships the 3.2 native bundle on every platform the 3.2 boards run" do
      # leptris/yeptris#2013: the Ruby 3.2 environments rode the FFI ladder
      # because the gem shipped native bundles only for 3.3-4.1.
      expect(supported.minors_for("x86_64-linux-gnu")).to include("3.2")
      expect(supported.minors_for("x86_64-linux-musl")).to include("3.2")
      expect(supported.minors_for("aarch64-linux-gnu")).to include("3.2")
      expect(supported.minors_for("aarch64-linux-musl")).to include("3.2")
      expect(supported.minors_for("arm-linux-gnu")).to include("3.2")
      expect(supported.minors_for("arm-linux-musl")).to include("3.2")
      expect(supported.minors_for("powerpc64le-linux-gnu")).to include("3.2")
      expect(supported.minors_for("arm64-darwin")).to include("3.2")
      expect(supported.minors_for("x86_64-darwin")).to include("3.2")
      expect(supported.minors_for("x64-mingw-ucrt")).to include("3.2")
      expect(supported.minors_for("s390x-linux-gnu")).to eq(%w[3.2])
      expect(supported.minors_for("riscv64-linux-gnu")).not_to include("3.2")
      expect(supported.minors_for("x64-mingw32")).not_to include("3.2")
      expect(supported.minors_for("aarch64-mingw-ucrt")).not_to include("3.2")
      expect(File.read(File.join(root, "SUPPORTED_MINORS")).split)
        .to include("3.2")
    end

    it "declares a glibc floor for exactly the gnu platforms (the arm bullseye fix)" do
      expect(supported.glibc_floor_for("x86_64-linux-gnu")).to eq(17)
      expect(supported.glibc_floor_for("aarch64-linux-gnu")).to eq(17)
      # teptris-ruby#244: the arm engine compiles in the first-minor
      # bullseye container (glibc 2.31); a bookworm re-bind is 2.34
      expect(supported.glibc_floor_for("arm-linux-gnu")).to eq(31)
      expect(supported.glibc_floor_for("powerpc64le-linux-gnu")).to eq(36)
      expect(supported.glibc_floor_for("s390x-linux-gnu")).to eq(36)
      expect(supported.glibc_floor_for("riscv64-linux-gnu")).to eq(41)
      supported.platforms.each do |p|
        floor = supported.glibc_floor_for(p)
        if p.end_with?("-linux-gnu")
          expect(floor).to be_a(Integer)
        else
          expect(floor).to be_nil, "#{p} must not declare a glibc floor"
        end
      end
    end

    it "keeps the legacy SUPPORTED_MINORS file in step with DEFAULT_MINORS" do
      file = File.read(File.join(root, "SUPPORTED_MINORS")).split
      expect(file).to eq(Yeptris::Supported::DEFAULT_MINORS)
    end

    it "packs platform gems from the canonical platform argument, toolchain-free" do
      expect(rake).to include("spec.platform = Gem::Platform.new(platform)")
      expect(rake).to include("spec.extensions = []")
      expect(rake).to include("spec.extensions = [\"ext/libyeptris/extconf.rb\", \"ext/yeptris_native/extconf.rb\"]")
    end
  end

  describe "the Windows Ruby 4.1 native bundle (yeptris-ruby#526)" do
    # RubyInstaller-4.1.0-1 (2026-12-26) + setup-ruby v1.352.0 put the
    # Windows 4.1 ucrt toolchain in reach, so the ucrt gems carry
    # yeptris_native_4_1.so like every other minor — the shared train
    # builds it on the windows runners through setup-ruby (no cross-build
    # dock image is involved; the running Ruby compiles its own bundle).
    let(:release) { File.read(File.expand_path("../.github/workflows/release.yml", __dir__)) }
    let(:gem_smoke) { File.read(File.expand_path("../.github/workflows/gem-smoke.yml", __dir__)) }
    let(:gem_smoke_rb) { File.read(File.expand_path("../scripts/gem_smoke.rb", __dir__)) }
    let(:readme) { File.read(File.expand_path("../README.adoc", __dir__), encoding: "UTF-8") }
    let(:ci) { File.read(File.expand_path("../.github/workflows/ci.yml", __dir__)) }
    let(:supported) { Yeptris::Supported }

    it "declares 4.1 in the SSOT for the ucrt legs (the plan builds it from there)" do
      expect(supported.minors_for("x64-mingw-ucrt")).to include("4.1")
      expect(supported.minors_for("aarch64-mingw-ucrt")).to include("4.1")
      expect(supported.minors_for("x64-mingw32")).to eq(%w[3.0])
    end

    it "puts the native-activation hard gate in the smoke script (yeptris-ruby#514)" do
      expect(gem_smoke_rb).to include("defined?(Yeptris::Native)")
      expect(gem_smoke_rb).to include('yeptris_native_#{minor_us}')
      expect(gem_smoke_rb).to include("the native materializer did not ride")
      expect(gem_smoke_rb).to include("the FFI")
    end

    it "delegates the release, smoke and parity lanes to the shared org workflows" do
      expect(release).to include("uses: leptris/.github/.github/workflows/native-gem-release.yml@main")
      expect(gem_smoke).to include("uses: leptris/.github/.github/workflows/native-gem-smoke.yml@main")
      # the callers inline no platform/minor list (the SSOT owns them)
      %w[x64-mingw-ucrt aarch64-mingw-ucrt x64-mingw32].each do |p|
        expect(release).not_to include(p)
        expect(gem_smoke).not_to include(p)
      end
      parity = File.read(File.expand_path("../.github/workflows/parity.yml", __dir__))
      expect(parity).to include("binding: yeptris-ruby")
      expect(parity).to include("engine_ref: v0.6.126")
      expect(parity).to include("report_only: true")
    end

    it "runs the Windows 4.1 spec legs at the merge (main push)" do
      expect(ci).to include('{"os":"windows-latest","ruby":"4.1"}')
      expect(ci).to include('{"os":"windows-11-arm","ruby":"4.1"}')
    end

    it "documents the Windows 4.1 bundle (no stale FFI-only note)" do
      expect(readme).to include("x64-mingw-ucrt 3.2–4.1")
      expect(readme).not_to include("Windows has no 4.1 bundle")
    end
  end
end
