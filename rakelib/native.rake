# frozen_string_literal: true

# The org release train's Rake surface (leptris/.github issue #1,
# docs/ruby-native-release.md): the shared native-gem-release workflow
# calls exactly these entry points —
#
#   rake compile              engine + the current ruby's native bundle
#   rake native:ext           the extension only, against the engine
#                             rake compile built in the workspace
#   rake gem:pack:<platform>  pack a platform gem from the staged lib/
#                             (canonical RubyGems platform name, no compile)
#   rake gem:source           pack the ruby-platform source gem
#
# The platform list, the per-platform minor map and the glibc floors
# live in lib/yeptris/supported.rb (the SSOT) — never in this file or
# a workflow. The engine pin is the lockstep VERSION's first three
# segments unless ENGINE_VERSION (the workflow's engine_version input)
# overrides it; ENGINE_REPO defaults to leptris/yeptris.
#
# Ruby 3.0 compatible syntax: `rake compile` runs under the 3.0
# x64-mingw32 leg and the detached (no-Bundler) rake fallback.

require "rbconfig"
require "fileutils"
require "open3"

# The prerelease-interpreter gate — ONE copy, shared with the standalone
# per-minor script (ext/build_native_per_minor.rb). The org release
# train's cells build through the tasks below, so the gate must sit on
# THIS path: refusing a preview interpreter anywhere else would leave
# `rake compile` / `rake native:ext` publishing pre-final bundles.
# Opt-ins and their records: ext/prerelease_ruby_gate.rb.
require_relative "../ext/prerelease_ruby_gate"

module YeptrisRelease
  ROOT = File.expand_path("..", __dir__)

  module_function

  def root
    ROOT
  end

  def windows?
    RbConfig::CONFIG["host_os"].to_s =~ /mswin|mingw|cygwin/ ? true : false
  end

  def darwin?
    RbConfig::CONFIG["host_os"].to_s =~ /darwin/ ? true : false
  end

  def musl?
    RUBY_PLATFORM.include?("musl")
  end

  def minor
    RUBY_VERSION[/\A\d+\.\d+/]
  end

  def minor_us
    minor.tr(".", "_")
  end

  # The gem's version (the lockstep scheme's first three segments name
  # the engine release).
  def version
    @version ||= begin
      path = File.join(root, "lib", "yeptris", "version.rb")
      v = File.read(path, encoding: "UTF-8")[/VERSION\s*=\s*"([^"]+)"/, 1]
      abort "no VERSION in #{path}" if v.nil? || v.empty?
      v
    end
  end

  def engine_repo
    v = ENV["ENGINE_REPO"].to_s
    v.empty? ? "leptris/yeptris" : v
  end

  # ENGINE_VERSION (the workflow's engine_version input) wins; otherwise
  # the lockstep pin derived from VERSION (0.6.120.0 -> 0.6.120).
  def engine_version
    v = ENV["ENGINE_VERSION"].to_s
    return v unless v.empty?

    version.split(".")[0, 3].join(".")
  end

  def engine_root(ver = engine_version)
    File.join(root, "tmp", "yeptris-c-#{ver}")
  end

  def ext_dir
    File.join(root, "ext", "yeptris_native")
  end

  def run(*cmd)
    ok = system(*cmd)
    abort "command failed: #{cmd.join(' ')}" unless ok
  end

  def run_env(env, *cmd)
    ok = system(env, *cmd)
    abort "command failed: #{cmd.join(' ')}" unless ok
  end

  def which(cmd)
    exts = windows? ? %w[.exe .bat .cmd .com] : [""]
    ENV["PATH"].to_s.split(File::PATH_SEPARATOR).each do |dir|
      exts.each do |e|
        p = File.join(dir, "#{cmd}#{e}")
        return p if File.file?(p) && File.executable?(p)
      end
    end
    nil
  end

  # Fetch the engine source at its release tag into tmp/ (cached).
  def fetch_engine!(ver = engine_version)
    dest = engine_root(ver)
    return dest if File.file?(File.join(dest, "CMakeLists.txt"))

    FileUtils.rm_rf(dest)
    FileUtils.mkdir_p(File.dirname(dest))
    repo = engine_repo
    url = repo.include?("://") ? repo : "https://github.com/#{repo}.git"
    puts "fetching engine #{repo} v#{ver}"
    ok = system("git", "clone", "--quiet", "--depth", "1",
                "--branch", "v#{ver}", url, dest)
    unless ok
      abort "engine fetch failed: #{repo} tag v#{ver} — does the tag exist? " \
            "(ENGINE_VERSION or the Rakefile's lockstep pin)"
    end
    dest
  end

  # The engine header tree (a dir carrying include/) — from YEPTRIS_SRC,
  # the compile workspace clone, or the vendored gem tree.
  def engine_src_root(ver = engine_version)
    env_src = ENV["YEPTRIS_SRC"].to_s
    unless env_src.empty?
      candidate = File.expand_path(env_src)
      return candidate if File.directory?(File.join(candidate, "include"))
    end
    [File.join(engine_root(ver), "src"),
     File.join(root, "vendor", "libyeptris", "src")].each do |c|
      return c if File.directory?(File.join(c, "include"))
    end
    nil
  end

  # x64-mingw32 is Ruby <= 3.0 (the msvcrt ABI, mingw-w64 gcc via
  # Ninja); the ucrt Windows rubies build the engine with MSVC.
  def mingw32?
    Gem::Platform.local.to_s == "x64-mingw32"
  rescue StandardError
    false
  end

  def msvc?
    windows? && !mingw32?
  end

  # Build the engine shared library from the pinned tag; returns the
  # library path (the MSVC-named DLL aliased to libyeptris.dll beside it).
  def build_engine!(ver = engine_version)
    src = fetch_engine!(ver)
    build = File.join(src, "build")
    FileUtils.rm_rf(build)
    args = ["cmake", "-S", src, "-B", build,
            "-DCMAKE_BUILD_TYPE=Release",
            "-DBUILD_TESTING=OFF",
            "-DYEPTRIS_BUILD_CLI=OFF",
            "-DYEPTRIS_BUILD_SHARED=ON"]
    if windows?
      if mingw32?
        cc = RbConfig::CONFIG["CC"].to_s.split.first
        args += ["-G", "Ninja"]
        args << "-DCMAKE_C_COMPILER=#{cc}" if cc
      end
      # ucrt/arm64 windows: the MSVC default generator
    elsif which("ninja")
      args += ["-G", "Ninja"]
    end
    run(*args)
    cmd = ["cmake", "--build", build]
    cmd += ["--config", "Release"] if msvc?
    run(*cmd)
    lib = locate_engine_lib(build)
    abort "engine shared library not found under #{build}" if lib.nil?
    lib
  end

  def locate_engine_lib(build)
    if windows?
      if msvc?
        cands = [File.join(build, "bin", "Release", "yeptris.dll"),
                 File.join(build, "src", "Release", "yeptris.dll"),
                 File.join(build, "src", "yeptris.dll"),
                 File.join(build, "bin", "Release", "libyeptris.dll"),
                 File.join(build, "src", "Release", "libyeptris.dll")]
        hit = cands.find { |c| File.file?(c) }
        return nil if hit.nil?
        # yeptris-ruby#528: never rename the DLL — its own basename
        # (yeptris.dll for the MSVC generator) is the name the bundle's
        # import table records; the extconf stages a build-local
        # lib-prefixed copy for the mkmf probe itself.
        hit
      else
        [File.join(build, "src", "libyeptris.dll"),
         File.join(build, "src", "Release", "libyeptris.dll"),
         File.join(build, "src", "yeptris.dll")].find { |c| File.file?(c) }
      end
    else
      [File.join(build, "src", "libyeptris.so"),
       File.join(build, "src", "libyeptris.dylib"),
       File.join(build, "src", "Release", "libyeptris.so"),
       File.join(build, "src", "Release", "libyeptris.dylib")]
        .find { |c| File.file?(c) }
    end
  end

  # The vendor-tree dir spelling for the current RUBY_PLATFORM — the
  # loader's NativeLayout is the SSOT (never a second list). A musl
  # build stages into its own musl dir; gnu into the gnu dir.
  def vendor_dir_current
    dirs = Yeptris::NativeLayout.vendor_platforms_for(RUBY_PLATFORM)
    return dirs.first if dirs.empty?

    musl? ? (dirs.find { |d| d.include?("musl") } || dirs.first) : dirs.first
  end

  # Stage the engine binary where the loader's candidate list finds it:
  # lib/yeptris/vendor/<platform>/ on POSIX, flat lib/libyeptris.dll on
  # Windows (contract clause 1.2 / 1.3). Returns the staged path.
  def stage_engine!(lib)
    if windows?
      # yeptris-ruby#528: the shipped engine DLL's base name must equal
      # the name in the bundles' import tables (Windows resolves an
      # import by loaded-module base name first). ld records the DLL's
      # INTERNAL export name — yeptris.dll for the ucrt/MSVC engine,
      # libyeptris.dll for the mingw32 engine — so stage under its own
      # basename, never rename.
      dest = File.join(root, "lib", File.basename(lib))
      FileUtils.mkdir_p(File.dirname(dest))
      FileUtils.cp(lib, dest) unless File.expand_path(lib) == File.expand_path(dest)
      return dest
    end
    dir = vendor_dir_current
    if dir.nil?
      abort "no vendor tree spelling for RUBY_PLATFORM=#{RUBY_PLATFORM} — " \
            "the gem would ship an unreachable engine binary"
    end
    dest_dir = File.join(root, "lib", "yeptris", "vendor", dir)
    FileUtils.mkdir_p(dest_dir)
    dest = File.join(dest_dir, File.basename(lib))
    FileUtils.cp(lib, dest) unless File.expand_path(lib) == File.expand_path(dest)
    # The bundle's DT_NEEDED records the engine's SONAME
    # (libyeptris.so.0) while the engine ships under its unversioned
    # name. Stage the SONAME alias beside it so the bundle's
    # $ORIGIN-relative RUNPATH resolves the dependency on every loader
    # (musl resolves a DT_NEEDED by path only; glibc reused the
    # ffi-preloaded engine's soname and hid the gap). A relative
    # symlink keeps ONE inode: the loader dedupes the preloaded engine
    # and the bundle's dependency as the same mapped object. RubyGems
    # preserves symlinks (Gem::Package#add_files).
    if dest.end_with?(".so")
      alias_dest = "#{dest}.0"
      FileUtils.rm_f(alias_dest)
      File.symlink(File.basename(dest), alias_dest)
    end
    dest
  end

  # The already-staged engine binary for the current platform (compile
  # ran in this workspace — first-minor docker container or host cell).
  def staged_engine_lib
    if windows?
      %w[yeptris.dll libyeptris.dll].each do |n|
        p = File.join(root, "lib", n)
        return p if File.file?(p)
      end
      return nil
    end
    dir = vendor_dir_current
    return nil if dir.nil?

    %w[libyeptris.dylib libyeptris.so].map do |n|
      File.join(root, "lib", "yeptris", "vendor", dir, n)
    end.find { |c| File.file?(c) }
  end

  # Build the native materializer for the Ruby on PATH against the
  # given engine binary + header tree. Returns the artifact path.
  def build_ext!(engine_lib, src_root)
    # A platform gem's bundle for a released minor comes from that
    # minor's released Ruby — refused here, before the compile (the
    # standalone per-minor script asks the same gate).
    Yeptris::PrereleaseRubyGate.check!

    ext = ext_dir
    Dir.chdir(ext) do
      # A stale Makefile/objects from another ruby minor must never be
      # reused — the host cell reuses the checkout across minors.
      FileUtils.rm_f(["Makefile", "extconf.h", "version.h"])
      (Dir["*.o"] + Dir["yeptris_native_*.so"] + Dir["yeptris_native_*.bundle"] + Dir["yeptris_native_*.dll"])
        .each { |f| FileUtils.rm_f(f) }
      env = { "YEPTRIS_LIB_PATH" => engine_lib, "YEPTRIS_SRC" => src_root }
      run_env(env, RbConfig.ruby, "extconf.rb")
      if windows?
        # PE has no lazy binding: the bundle links this minor's ruby DLL
        run_env(env, "make")
      else
        # clear libruby (its absolute build path dangles on user
        # machines; Ruby symbols resolve from the loading interpreter).
        # NEVER override DLDFLAGS on linux: mkmf's recipe defines
        # DLDFLAGS = $(ldflags) ..., and ldflags carries the extconf's
        # $LDFLAGS — including the bundle's $ORIGIN RUNPATH. A
        # DLDFLAGS= command-line override wipes it, leaving only the
        # build-time absolute -rpath mkmf emits for $LIBPATH entries
        # (the musl LoadError, yeptris-ruby#516).
        make_args = ["LIBRUBYARG_SHARED=", "LIBRUBYARG_STATIC="]
        if darwin?
          make_args << "DLDFLAGS=-dynamic -bundle -undefined dynamic_lookup"
        end
        run_env(env, "make", *make_args)
      end
      artifact = Dir.glob(File.join(ext, "yeptris_native_#{minor_us}.{so,bundle,dll}")).first
      abort "extconf produced no yeptris_native_#{minor_us} bundle under #{ext}" if artifact.nil?
      artifact
    end
  end

  # The per-minor artifact must exist, export Init_yeptris_native_<minor>, and
  # carry no libruby reference (the Windows DLL export gate / dlopen
  # contract). Fails loudly otherwise.
  def verify_ext_artifact!(artifact)
    flat = minor_us
    base = File.basename(artifact)
    unless base.start_with?("yeptris_native_#{flat}.")
      abort "artifact #{base} does not carry this ruby's minor #{flat}"
    end
    sym = "Init_yeptris_native_#{flat}"
    exported = ext_exports_symbol?(artifact, sym)
    unless exported
      abort "#{base} does not export #{sym} — the bundle would fail to load " \
            "on ruby #{RUBY_VERSION}"
    end
    if windows?
      verify_windows_import!(artifact)
      return
    end

    refs_libruby = ext_references_libruby?(artifact)
    if refs_libruby
      abort "#{base} still references libruby — the absolute build path " \
            "dangles on user machines"
    end
  end

  # The import-name gate (yeptris-ruby#528): Windows resolves a DLL
  # import by LOADED-MODULE BASE NAME first and never searches the gem's
  # lib/, so the engine DLL shipped at lib/ must have the exact basename
  # the bundle's PE import table names (yeptris.dll on the ucrt/MSVC
  # legs, libyeptris.dll on the mingw32 leg). The name is plain ASCII in
  # the import directory — a byte scan needs no binutils on the runner.
  def verify_windows_import!(artifact)
    base = File.basename(artifact)
    imported = File.binread(artifact)
                   .scan(/[A-Za-z0-9_.+-]+\.dll/i)
                   .select { |n| n.downcase.include?("yeptris") }
                   .uniq
    if imported.empty?
      abort "#{base} imports no yeptris*.dll — it cannot bind the engine " \
            "(yeptris-ruby #528)"
    end
    shipped = Dir.glob(File.join(root, "lib", "*.dll")).map { |f| File.basename(f) }
    imported.each do |name|
      next if shipped.include?(name)

      abort "#{base} imports '#{name}' but lib/ ships " \
            "#{shipped.empty? ? 'no engine DLL' : shipped.join(', ')} — Windows " \
            "resolves an import by loaded-module base name and never searches " \
            "the gem's lib/, so this bundle can only LoadError (yeptris-ruby #528)"
    end
  end

  def ext_exports_symbol?(artifact, sym)
    if windows?
      [["objdump", "-p", artifact], ["nm", "-g", artifact]].each do |cmd|
        out, _st = open3_capture(cmd)
        return true if out.include?(sym)
      end
      # no binutils on PATH: the export name rides the PE export
      # directory as an ASCII string (mkmf's .def, generated from the
      # target name — an unexportable symbol is an ld error anyway)
      File.binread(artifact).include?(sym)
    else
      nm = RbConfig::CONFIG["NM"].to_s
      nm = "nm" if nm.empty?
      out, _st = open3_capture([nm, "-g", artifact])
      return true if out.include?(sym)

      File.binread(artifact).include?(sym)
    end
  rescue StandardError
    false
  end

  def ext_references_libruby?(artifact)
    if darwin?
      out, _st = open3_capture(["otool", "-L", artifact])
      out.include?("libruby")
    else
      out, _st = open3_capture(["ldd", artifact])
      out.include?("libruby")
    end
  rescue StandardError
    false
  end

  def open3_capture(cmd)
    out, st = Open3.capture2e(*cmd)
    [out.to_s, st]
  rescue StandardError => e
    ["", e]
  end

  # Stage the built artifact into lib/yeptris/native_<maj>_<min>.<ext>.
  def build_and_stage_ext!(engine_lib, src_root)
    artifact = build_ext!(engine_lib, src_root)
    verify_ext_artifact!(artifact)
    dest = File.join(root, "lib", "yeptris", File.basename(artifact))
    FileUtils.mkdir_p(File.dirname(dest))
    FileUtils.cp(artifact, dest)
    puts "staged native materializer -> #{File.join('lib', 'yeptris', File.basename(artifact))}"
    dest
  end

  # `rake compile`: engine (ENGINE_VERSION / lockstep pin) + the current
  # ruby's native materializer into the lib/ layout.
  def compile
    ver = engine_version
    env_lib = ENV["YEPTRIS_LIB_PATH"].to_s
    env_src = ENV["YEPTRIS_SRC"].to_s
    if !env_lib.empty? && File.file?(env_lib) && !env_src.empty? &&
       File.directory?(File.join(File.expand_path(env_src), "include"))
      puts "compile: using YEPTRIS_LIB_PATH=#{env_lib} and YEPTRIS_SRC=#{env_src}"
      built = env_lib
      src = File.expand_path(env_src)
    else
      built = build_engine!(ver)
      src = File.join(engine_root(ver), "src")
    end
    staged = stage_engine!(built)
    puts "staged engine -> #{staged.sub("#{root}/", '')}"
    build_and_stage_ext!(staged, src)
  end

  # `rake native:ext`: extension only, against the engine compile built.
  def native_ext
    staged = staged_engine_lib
    if staged.nil?
      abort "native:ext: no staged libyeptris under lib/ for #{RUBY_PLATFORM} — " \
            "run `rake compile` in this workspace first (it builds the engine)"
    end
    src = engine_src_root
    if src.nil?
      abort "native:ext: no engine headers found (tmp/yeptris-c-#{engine_version}/src " \
            "or vendor/libyeptris/src) — run `rake compile` first"
    end
    build_and_stage_ext!(staged, src)
  end

  # Stage the pinned engine sources under vendor/libyeptris (the
  # packaging doctrine's recompile half every gem carries).
  def ensure_vendored_engine!(ver = engine_version)
    dest = File.join(root, "vendor", "libyeptris")
    return dest if File.file?(File.join(dest, "CMakeLists.txt"))

    eng = fetch_engine!(ver)
    FileUtils.rm_rf(dest)
    FileUtils.mkdir_p(dest)
    FileUtils.cp(File.join(eng, "CMakeLists.txt"), dest)
    FileUtils.cp_r(File.join(eng, "cmake"), dest)
    FileUtils.cp_r(File.join(eng, "src"), dest)
    dest
  end

  def load_gemspec
    spec = Gem::Specification.load(File.join(root, "yeptris.gemspec"))
    abort "could not load yeptris.gemspec" if spec.nil?
    spec
  end

  def build_pkg(spec)
    require "rubygems/package"
    built = spec.file_name
    FileUtils.rm_f(File.join(root, "pkg", built))
    Dir.chdir(root) do
      FileUtils.rm_f(built)
      Gem::Package.build(spec)
      unless File.file?(built)
        abort "Gem::Package.build produced no #{built} (expected #{spec.file_name})"
      end
      FileUtils.mkdir_p("pkg")
      FileUtils.mv(built, File.join("pkg", built))
    end
    File.join("pkg", built)
  end

  # `rake gem:pack:<platform>`: pack the canonical platform gem from the
  # natives staged in lib/ — NO compile (the workflow restores a
  # pristine lib/ and overlays the build cell's ext artifact).
  def pack_platform(platform)
    supported = Yeptris::Supported
    unless supported.platforms.include?(platform)
      abort "unknown platform #{platform.inspect} — the canonical list lives " \
            "in lib/yeptris/supported.rb (#{supported.platforms.join(' ')})"
    end
    Dir.chdir(root) do
      missing = supported.minors_for(platform).reject do |m|
        flat = m.tr(".", "_")
        !Dir.glob(File.join(root, "lib", "**", "yeptris_native_#{flat}.*")).empty?
      end
      unless missing.empty?
        abort "#{platform}: missing per-minor bundles in lib/ for " \
              "#{missing.join(' ')} — the build cell did not stage them"
      end
      ensure_vendored_engine!
      spec = load_gemspec
      spec.platform = Gem::Platform.new(platform)
      # platform gems are toolchain-free installs: no build extensions
      # (the prebuilt engine + per-minor bundles ride lib/)
      spec.extensions = []
      spec.files = spec.files.uniq
      gemfile = build_pkg(spec)
      puts "packed #{gemfile} (#{spec.platform})"
      run(RbConfig.ruby, "scripts/audit_gem_doctrine.rb", gemfile)
      gemfile
    end
  end

  # `rake gem:source`: the ruby-platform source gem (engine + extension
  # compile at install).
  def pack_source
    Dir.chdir(root) do
      ensure_vendored_engine!
      spec = load_gemspec
      # never carry the builder's compiled artifacts (a dev tree may
      # still hold a prior rake compile's staged natives: the vendor
      # engine, the SONAME alias, the flat dll, the per-minor bundles)
      spec.files = spec.files.reject do |f|
        f.start_with?("lib/") && f =~ /\.(?:so|dylib|dll|bundle)(?:\.\d+)?\z/
      end
      spec.extensions = ["ext/libyeptris/extconf.rb", "ext/yeptris_native/extconf.rb"]
      gemfile = build_pkg(spec)
      puts "packed #{gemfile} (#{spec.platform})"
      run(RbConfig.ruby, "scripts/audit_gem_doctrine.rb", gemfile)
      gemfile
    end
  end
end

# The loader's NativeLayout and the release SSOT are the only repo
# libraries these tasks read (both are ffi-free and dependency-free).
$LOAD_PATH.unshift(File.join(YeptrisRelease::ROOT, "lib")) unless
  $LOAD_PATH.include?(File.join(YeptrisRelease::ROOT, "lib"))
require "yeptris/native_layout"
require "yeptris/supported"

desc "Build the engine (ENGINE_VERSION / lockstep pin) + this Ruby's native materializer into lib/"
task :compile do
  YeptrisRelease.compile
end

namespace :native do
  desc "Build only the native materializer for the Ruby on PATH (against the engine rake compile built)"
  task :ext do
    YeptrisRelease.native_ext
  end
end

Yeptris::Supported.platforms.each do |platform|
  desc "Pack the #{platform} platform gem from the natives staged in lib/ (no compile)"
  task "gem:pack:#{platform}" do
    YeptrisRelease.pack_platform(platform)
  end
end

desc "Pack the ruby-platform source gem (engine + extension compile at install)"
task "gem:source" do
  YeptrisRelease.pack_source
end
