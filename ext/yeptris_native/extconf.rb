# frozen_string_literal: true

# Builds the native JSON/CBOR materializer (yeptris-ruby#311) as the
# per-minor DOT-FREE bundle the loader requires
# (lib/yeptris/yeptris_native_<major>_<minor>.<ext>; the org
# native-layer contract clause 2). mkmf's target name IS the staged
# file name and the Init_ symbol — yeptris_native_3_4 resolves
# Init_yeptris_native_3_4 — so a pure (ruby-platform) gem's install
# lands the bundle exactly where the loader looks, for the installing
# Ruby, ABI-correct on every minor. The GEM-NAME prefix keeps the
# init symbol unique: the old native_3_4 target resolved
# Init_native_3_4, the same symbol leptris's and teptris's bundles
# export, and Ruby opens extensions RTLD_LAZY|RTLD_GLOBAL (ruby 3.4
# dln.c:388), so the first-loaded gem's init won on glibc (serialbench
# 2026-12-27).
# Installs must NEVER fail: any miss (no engine binary, no headers,
# no usable toolchain) degrades to a no-op Makefile and the FFI
# ladder carries the load, exactly as today.

require "mkmf"
require "fileutils"

gem_root = File.expand_path("../..", __dir__)
vendored = File.join(gem_root, "vendor", "libyeptris")

def write_dummy_makefile(reason)
  File.write("Makefile", <<~MAKE)
    all:
    \t@echo "#{reason}"
    install:
    clean:
  MAKE
end

# 1. The engine binary to LINK. Order mirrors the loader's candidate
# list (the org native-layer contract clause 1): CI/dev explicit,
# then the platform gems' vendor tree, then the flat lib/ layout
# (where the pure gem's ext/libyeptris extconf stages its build
# BEFORE this extension runs — rubygems builds extensions in
# gemspec order).
lib = ENV["YEPTRIS_LIB_PATH"]
lib = nil unless lib && File.file?(lib)
if lib.nil?
  vendor_libs = Dir[File.join(gem_root, "lib", "yeptris", "vendor", "*", "libyeptris.*")]
  # BOTH Windows spellings: the platform gem ships the engine under
  # its IMPORT name (yeptris-ruby#528) — libyeptris.dll on the
  # mingw32 leg (Ruby <= 3.0; gcc keeps the lib prefix and the extconf
  # links the DLL directly), yeptris.dll on the ucrt/MSVC legs (the
  # name mingw ld records in the bundle's import table). Only one of
  # the two ships; the list probes both.
  flat_libs = %w[libyeptris.so libyeptris.dylib libyeptris.dll yeptris.dll]
              .map { |n| File.join(gem_root, "lib", n) }
  lib = (vendor_libs + flat_libs).find { |f| File.exist?(f) }
end

# 2. The engine headers: CI/dev checkout, then the vendored tree that
# rides every gem artifact (the packaging doctrine's recompile half).
src_roots = [ENV["YEPTRIS_SRC"]].compact
src_roots << File.join(vendored, "src")
src_root = src_roots.find { |d| d && File.directory?(File.join(d, "include")) }

# 0. The toolchain probe — the docstring's third miss (yeptris-ruby#317):
# a toolchain-free image (the alpine musl smoke has no compiler) must
# degrade to the no-op Makefile, not abort inside mkmf's sanity link.
if !have_devel?
  write_dummy_makefile("yeptris: no usable toolchain for the materializer; the FFI ladder carries the load")
elsif lib.nil?
  write_dummy_makefile("yeptris: no libyeptris binary for the materializer; the FFI ladder carries the load")
elsif src_root.nil?
  write_dummy_makefile("yeptris: no engine headers for the materializer; the FFI ladder carries the load")
else
  $INCFLAGS << " -I#{src_root}/include -I#{src_root}/yeptris"
  # The dump face's float printer (yeptris-ruby#445): yep_d2s_json — the
  # json-gem byte shape the engine's JSON writer runs (yeptris#651) —
  # lives in emit/float/fpconv.c and is not exported from the shared
  # library, so json_dump.c unity-includes the SAME source. A tree
  # without the file builds with YEP_NO_D2S_JSON: the bundle registers
  # no dump_json and JSON.dump keeps its FFI routes.
  fpdir = File.join(src_root, "yeptris", "emit", "float")
  if File.exist?(File.join(fpdir, "fpconv.c")) && File.exist?(File.join(fpdir, "api.h"))
    $INCFLAGS << " -I#{fpdir}"
  else
    $CFLAGS << " -DYEP_NO_D2S_JSON"
  end
  %w[build-validate/generated build/generated].each do |g|
    d = File.join(File.dirname(src_root), g)
    $INCFLAGS << " -I#{d}" if File.directory?(d)
  end
  # the generated version.h: nothing in the materializer's include
  # chain needs it today; generate it into the workdir so a future
  # include cannot break installs (the vendored tree ships only .in)
  vhin = File.join(src_root, "include", "yeptris", "version.h.in")
  unless File.exist?(File.join(src_root, "include", "yeptris", "version.h"))
    if File.exist?(vhin)
      # CMakeLists sits at the engine tree's root: the vendored gem
      # tree (vendor/libyeptris) or the CI checkout (libyeptris-src).
      # encoding: pinned UTF-8 — the engine sources carry UTF-8 prose
      # (em-dashes in comments), and a POSIX/C-locale environment
      # (debian distro ruby, LC_ALL=C users building the source gem)
      # defaults Ruby's external encoding to US-ASCII, where any byte
      # >= 0x80 makes this regex raise "invalid byte sequence"
      # (surfaced by the riscv64-linux platform-gem leg).
      ver = File.read(File.join(File.dirname(src_root), "CMakeLists.txt"), encoding: "UTF-8")[/project\s*\([^)]*?VERSION\s+([0-9.]+)/m, 1] || "0.0.0"
      maj, min, pat = ver.split(".")
      File.write("version.h", File.read(vhin, encoding: "UTF-8")
        .gsub("@PROJECT_VERSION_MAJOR@", maj || "0")
        .gsub("@PROJECT_VERSION_MINOR@", min || "0")
        .gsub("@PROJECT_VERSION_PATCH@", pat || "0")
        .gsub("@PROJECT_VERSION@", ver))
      $INCFLAGS << " -I."
    end
  end

  require "pathname"
  libdir = File.dirname(lib)
  # mkmf turns every $LIBPATH entry into `-L<dir> -Wl,-rpath,<dir>`
  # (RPATHFLAG), which would bake the BUILD-time engine dir in as an
  # absolute RUNPATH in the shipped bundle. A relative entry (the
  # libpathflag \A\. branch) keeps the -L for the probe without the
  # rpath; the bundle's own RUNPATH is set below.
  rel_engine_dir =
    Pathname.new(File.expand_path(libdir))
            .relative_path_from(Pathname.new(File.expand_path(Dir.pwd))).to_s
  $LIBPATH << (rel_engine_dir.start_with?(".") ? rel_engine_dir : "./#{rel_engine_dir}")
  # The bundle's DT_NEEDED is the engine's SONAME (libyeptris.so.0);
  # the engine ships under the unversioned name with the SONAME alias
  # staged beside it (rakelib/native.rake, ext/libyeptris/extconf.rb).
  # glibc reused the ffi-preloaded engine by soname, which masked the
  # rpath being the BUILD-time absolute dir: on musl the dependency is
  # resolved by filesystem path only, the build dir is gone in the
  # installed gem, and the require fell to the FFI ladder silently.
  # Bake an $ORIGIN-relative RUNPATH from the bundle's installed dir
  # (lib/yeptris/) to the engine dir whenever the engine sits inside
  # this gem tree (platform gem: vendor/<platform>/, source gem: ..);
  # a dev checkout keeps the absolute dir (engine outside the tree).
  if RUBY_PLATFORM =~ /linux/
    bundle_dir = File.expand_path(File.join(gem_root, "lib", "yeptris"))
    libdir_abs = File.expand_path(libdir)
    gem_lib = File.expand_path(File.join(gem_root, "lib"))
    in_gem = libdir_abs == gem_lib ||
             libdir_abs.start_with?(gem_lib + File::SEPARATOR)
    if in_gem && libdir_abs != bundle_dir
      rel = Pathname.new(libdir_abs).relative_path_from(Pathname.new(bundle_dir)).to_s
      # make eats a bare $O ($ORIGIN -> RIGIN, the build-platform-gem.sh
      # lesson) and the shell would expand $ORIGIN as a variable: $$ and
      # the single quotes carry the literal through make to the linker.
      $LDFLAGS << " -Wl,-z,origin -Wl,-rpath,'$$ORIGIN/#{rel}'"
    else
      $LDFLAGS << " -Wl,-rpath,#{libdir}"
    end
  elsif RUBY_PLATFORM =~ /darwin/
    $LDFLAGS << " -Wl,-rpath,#{libdir}"
  end
  # Windows + the no-lib-prefix DLL spelling (yeptris-ruby#528): mkmf
  # probes with -lyeptris, and mingw ld's archive search looks for
  # libyeptris.{dll.a,a,lib,dll} in $LIBPATH — the ucrt/MSVC engine
  # ships as yeptris.dll (the IMPORT name the bundle must carry), so
  # the lib-prefixed search can miss it. Stage a byte-identical
  # build-local copy under the lib-prefixed name in the ext's OWN
  # workdir (never shipped, never beside the engine) so the probe and
  # the link stay on today's proven path. The copy's FILE name does
  # not reach the import table: ld records the DLL's internal export
  # name (yeptris.dll), which is the name the gem must ship.
  if RUBY_PLATFORM =~ /mswin|mingw/
    ext = File.extname(lib)
    stem = File.basename(lib, ext)
    unless stem.start_with?("lib")
      alias_dir = File.join(Dir.pwd, "engine-link")
      FileUtils.mkdir_p(alias_dir)
      FileUtils.cp(lib, File.join(alias_dir, "lib#{stem}#{ext}"))
      $LIBPATH << alias_dir
    end
  end

  if have_library("yeptris", "yep_json_string") && have_library("yeptris", "yeptris_visit_json")
    # Windows resolves DLL dependencies beside the loading module —
    # install the dll beside the built bundle (lib/yeptris/), under its
    # OWN name: the base name must equal the import name the bundle
    # just recorded (yeptris-ruby#528 — a rename here ships a bundle
    # that can only LoadError)
    if RUBY_PLATFORM =~ /mswin|mingw/
      ($INSTALLFILES ||= []) << [lib, "$(RUBYARCHDIR)/yeptris"]
    end
    $CFLAGS << " -O3 -fvisibility=hidden" unless RUBY_PLATFORM =~ /mswin|mingw/
    # the DOT-FREE per-minor target (contract clause 2): the file
    # name and the Init_ symbol in one — the loader's feature name
    # (gem-namespaced: Init_yeptris_native_<minor> cannot collide
    # with leptris's/teptris's Init_native_<minor> under RTLD_GLOBAL)
    minor = RUBY_VERSION[/\A\d+\.\d+/].tr(".", "_")
    create_makefile("yeptris/yeptris_native_#{minor}")
  else
    write_dummy_makefile("yeptris: materializer link probe failed; the FFI ladder carries the load")
  end
end
