# frozen_string_literal: true

# Artifact smoke (TODO.restructure/40): release-time proof that the
# BUILT GEM is semantically correct on whatever engine it ships —
# the 0.1.13.5 train shipped a gem whose native path failed its own
# spec suite because only local (working-tree) runs were green.
#
# Usage: ruby scripts/gem-smoke.rb <expected_version>
#
# The CALLER controls isolation: release workflows install the .gem
# into a scratch GEM_HOME so `require "yeptris"` resolves to the
# installed gem (never a repo checkout); the spec suite runs this
# same battery against the repo lib (spec/gem_smoke_spec.rb) so the
# battery itself cannot rot. This is a canary battery, not the
# suite — full semantics stay in rspec.

def assert_eq(got, want, what)
  raise "SMOKE FAIL #{what}: got #{got.inspect}, want #{want.inspect}" unless got == want
end

expected = ARGV[0] or raise "usage: ruby scripts/gem-smoke.rb <expected_version>"
require "yeptris"
assert_eq(Yeptris::VERSION, expected, "version")

# The engine binaries a platform gem ships, by the loader's own two
# layouts (flat lib/ on windows, the vendor tree elsewhere).
def shipped_engines(gem_dir)
  (Dir[File.join(gem_dir, "lib", "*.dll")] +
   Dir[File.join(gem_dir, "lib", "yeptris", "vendor", "*", "*")])
    .select { |f| File.file?(f) }
    .map { |f| f.delete_prefix(gem_dir + File::SEPARATOR) }
end

# The engine IMPORT names the shipped bundles record (yeptris-ruby#528).
# A PE import directory stores the dependency's name as plain ASCII, so
# a byte scan answers it with no llvm/objdump on the runner. Windows
# resolves an import by LOADED-MODULE BASE NAME first and then the
# search path (ruby.exe dir, system dirs, cwd, PATH — a gem's lib/ is
# never searched), so a shipped engine whose FILE name differs from the
# import name cannot be loaded by the bundle at all.
def engine_imports(gem_dir)
  Dir.glob(File.join(gem_dir, "lib", "yeptris", "yeptris_native_*.{bundle,so,dll}"))
     .flat_map { |b| File.binread(b).scan(/[A-Za-z0-9_.+-]+\.dll/i) }
     .select { |n| n.downcase.include?("yeptris") }
     .uniq
end

windows_host = RbConfig::CONFIG["host_os"] =~ /mingw|mswin|windows/

spec = Gem.loaded_specs["yeptris"]
# the per-minor DOT-FREE bundles (the org native-layer contract
# clause 2): yeptris_native_<major>_<minor>.{bundle,so,dll} at
# lib/yeptris/ (gem-namespaced since the RTLD_GLOBAL Init collision
# fix — see the co-load lane below)
if spec && Dir.glob(File.join(spec.gem_dir, "lib", "yeptris", "yeptris_native_*.{bundle,so,dll}")).any?
  # a platform gem carries bundles: THIS ruby's bundle MUST activate
  # (a silent fallback would ship the perf win dead — the
  # libruby-link bug). DLEXT is "so" on windows (mkmf names the bundle
  # yeptris_native_<minor>.so — DLL content, .so spelling), so the glob
  # matches there too.
  dlext = RbConfig::CONFIG["DLEXT"]
  this_minor = RUBY_VERSION[/\A\d+\.\d+/].tr(".", "_")
  staged = shipped_engines(spec.gem_dir)
  imports = windows_host ? engine_imports(spec.gem_dir) : []
  base_names = staged.map { |f| File.basename(f).downcase }
  if windows_host && imports.any? { |n| !base_names.include?(n.downcase) }
    # yeptris-ruby#528: 0.6.120.0's x64/aarch64-mingw-ucrt gems shipped
    # lib/libyeptris.dll while every bundle imported yeptris.dll — the
    # bundle's LoadLibrary could only fail, and lib/yeptris.rb's rescue
    # LoadError dropped every Windows host onto the FFI ladder with no
    # symptom but the number. Name the files, fail hard (warn only on
    # the repo-lib face, where the checkout's dev build is the dev's).
    msg = "SMOKE FAIL engine import mismatch: the bundles import " \
          "#{imports.join(', ')} but the gem ships #{staged.join(', ')} " \
          "(Windows resolves an import by loaded-module base name and " \
          "never searches the gem's lib/ — yeptris-ruby#528)"
    if ENV["YEPTRIS_SMOKE_REPO_LIB"]
      warn "#{msg}; repo-lib face continues"
    else
      raise msg
    end
  end
  if Dir.glob(File.join(spec.gem_dir, "lib", "yeptris", "yeptris_native_#{this_minor}.#{dlext}")).any? &&
     !defined?(::Yeptris::Native)
    # DIAGNOSE before judging: re-run the loader's own require and
    # surface the real LoadError (system-loader dependency resolution
    # of the bundle's libyeptris dependency differs per environment —
    # FFI's YEPTRIS_LIB_PATH dlopen does not register a lookup path
    # for MRI's require).
    begin
      require Yeptris.native_bundle_feature
      diag = "the re-require activated it"
    rescue LoadError, RuntimeError => e
      diag = "#{e.class}: #{e.message}"
    end
    diag = "#{diag}; shipped engine: #{staged.join(', ')}; " \
           "bundle imports: #{imports.join(', ')}"
    # the repo-lib face (spec/gem_smoke_spec.rb, YEPTRIS_SMOKE_REPO_LIB)
    # runs against a DEV-built bundle whose engine dependency lives
    # outside any loader path the gem controls: report, do not fail.
    # The platform-gem face (the release workflows, against the
    # installed gem where the vendored engine ships beside the
    # bundle) keeps the hard gate.
    if ENV["YEPTRIS_SMOKE_REPO_LIB"]
      warn "smoke: yeptris_native_#{this_minor} present but not loaded (#{diag}); " \
           "repo-lib face continues on the FFI ladder"
    else
      raise "SMOKE FAIL native bundle shipped but not loaded (#{diag})"
    end
  end
end
engine = defined?(::Yeptris::Native) ? "native+ffi" : "ffi"

# yeptris-ruby#526: the Ruby 4.1 platform gems (Windows ucrt included,
# since RubyInstaller-4.1.0-1) must ride the per-minor native bundle.
# The release smoke legs set YEPTRIS_REQUIRE_NATIVE=1 on their 4.1
# rows: an install that fell back to the FFI ladder (a missing 4_1
# bundle, an engine import-name mismatch) fails the leg by name
# instead of passing on the round trip.
if ENV["YEPTRIS_REQUIRE_NATIVE"] == "1" &&
   !(defined?(::Yeptris::Native) && ::Yeptris::Native.respond_to?(:load_json))
  raise "SMOKE FAIL native materializer not riding on Ruby #{RUBY_VERSION} " \
        "(#{RUBY_PLATFORM}): YEPTRIS_REQUIRE_NATIVE=1 demands the " \
        "per-minor bundle (yeptris-ruby#526)"
end

# The co-load lane (serialbench 2026-12-27): the leptris gem ships its
# own bundle exporting Init_native_<minor> (lib/leptris/xml/
# native_<minor>.so), and Ruby opens extensions RTLD_LAZY|RTLD_GLOBAL
# (ruby 3.4 dln.c:388) — while yeptris's bundle carried the SAME
# symbol, `require "leptris"` first made yeptris's require run
# leptris's init silently: Yeptris::Native stayed undefined and every
# Yeptris::JSON.load fell to the FFI ladder (ubuntu/windows 0.08-0.26x
# vs macOS parity). The bundle is gem-namespaced now
# (yeptris_native_<minor> -> Init_yeptris_native_<minor>); prove the
# leptris-first order activates yeptris's own bundle, in a FRESH
# process (this one already loaded yeptris). The repo-lib face puts
# the checkout's lib first; the installed-gem face inherits the
# caller's GEM_HOME. The child runs BUNDLER-FREE: Bundler narrows the
# gem set to the Gemfile (leptris is not a dependency), so under
# `bundle exec` both the probe and the child's `require "leptris"`
# must look past it.
def leptris_gem_installed?
  begin
    Gem::Specification.find_by_name("leptris")
    return true
  rescue Gem::MissingSpecError, LoadError
    nil
  end
  Gem.path.any? { |dir| Dir.glob(File.join(dir, "gems", "leptris-[0-9]*")).any? }
end

# The env hash is a DELTA over the inherited environment (a deleted key
# stays inherited), so the bundler keys ride as explicit nils.
def co_load_child_env
  env = {}
  ENV.each_key do |k|
    env[k] = nil if k == "RUBYOPT" || k.start_with?("BUNDLER_", "BUNDLE_")
  end
  rubyopt = ENV["RUBYOPT"].to_s.split.reject { |opt| opt.include?("bundler") }
  env["RUBYOPT"] = rubyopt.join(" ") unless rubyopt.empty?
  env
end

if leptris_gem_installed?
  co_load = 'require "leptris"; require "yeptris"; exit(defined?(::Yeptris::Native) ? 0 : 1)'
  argv = [RbConfig.ruby]
  argv += ["-I", File.expand_path("../lib", __dir__)] if ENV["YEPTRIS_SMOKE_REPO_LIB"]
  argv += ["-e", co_load]
  out = IO.popen(co_load_child_env, argv, err: [:child, :out], &:read)
  native = $?.success?
  puts "co-load lane: leptris-first Native=#{native ? 'defined' : 'nil'}"
  unless native
    msg = "SMOKE FAIL co-load lane: require \"leptris\" then \"yeptris\" left " \
          "Yeptris::Native undefined (#{out.to_s.strip})"
    if ENV["YEPTRIS_SMOKE_REPO_LIB"]
      warn "#{msg}; repo-lib face continues"
    else
      raise msg
    end
  end
else
  puts "co-load lane: skipped (no leptris gem)"
end

# The hermetic preemption lane (serialbench 2026-12-31, the second
# layer of the co-load class): the leptris lane above skips wherever
# the leptris gem is not installed — the release smoke installs
# yeptris alone, which is how the exported `Init_native` body shipped
# broken through 0.6.121-0.126. Every tris bundle exports an
# `Init_native`; under RTLD_GLOBAL on glibc the first-loaded one
# satisfied the bundle's PLT call to its own exported body (leptris
# boots before yeptris in serialbench), so the require succeeded
# silently and Yeptris::Native stayed undefined. A synthetic ELF
# library exporting `Init_native`, dlopen'ed RTLD_GLOBAL in a fresh
# child before `require "yeptris"`, reproduces leptris's role with no
# leptris gem installed. The bundle's init body is file-local/static
# now: there is no PLT hop to preempt.
if RUBY_PLATFORM =~ /linux/
  # fiddle drives the child's RTLD_GLOBAL dlopen; it left the default
  # gems in Ruby 4.1 (and is not in this gem's Gemfile), so probe it and
  # skip the lane where absent instead of failing the child's -rfiddle.
  fiddle_feature = begin
    require "fiddle"
    $LOADED_FEATURES.find { |f| f.end_with?("/fiddle.rb") }
  rescue LoadError
    nil
  end
  cc = RbConfig::CONFIG["CC"].to_s.split
  if fiddle_feature.nil?
    puts "preemption lane: skipped (fiddle is not available on Ruby #{RUBY_VERSION})"
  elsif cc.empty? || !system(*cc, "--version", out: File::NULL, err: File::NULL)
    puts "preemption lane: skipped (no C compiler)"
  else
    require "tmpdir"
    ffi_feature = $LOADED_FEATURES.find { |f| f.end_with?("/lib/ffi.rb") }
    Dir.mktmpdir("yeptris-smoke") do |dir|
      c_file = File.join(dir, "fake_init.c")
      so_file = File.join(dir, "libfake_init.so")
      File.write(c_file, "void Init_native(void) {}\n")
      unless system(*cc, "-shared", "-fPIC", "-o", so_file, c_file)
        puts "preemption lane: skipped (synthetic library did not compile)"
        next
      end
      pre = 'require "fiddle"; ' \
            'Fiddle::Handle.new(ARGV[0], Fiddle::RTLD_GLOBAL | Fiddle::RTLD_LAZY); ' \
            'require "yeptris"; exit(defined?(::Yeptris::Native) ? 0 : 1)'
      argv = [RbConfig.ruby]
      argv += ["-I", File.expand_path("../lib", __dir__)] if ENV["YEPTRIS_SMOKE_REPO_LIB"]
      argv += ["-I", File.dirname(fiddle_feature)]
      argv += ["-I", File.dirname(ffi_feature)] if ffi_feature
      argv += ["-e", pre, so_file]
      out = IO.popen(co_load_child_env, argv, err: [:child, :out], &:read)
      native = $?.success?
      puts "preemption lane: preloaded RTLD_GLOBAL Init_native -> Native=#{native ? 'defined' : 'nil'}"
      next if native

      msg = "SMOKE FAIL preemption lane: a preloaded RTLD_GLOBAL Init_native " \
            "preempted the yeptris bundle's init (#{out.to_s.strip})"
      if ENV["YEPTRIS_SMOKE_REPO_LIB"]
        warn "#{msg}; repo-lib face continues"
      else
        raise msg
      end
    end
  end
else
  puts "preemption lane: skipped (the RTLD_GLOBAL Init_native preemption is the Linux ELF class)"
end

json = Yeptris::JSON
assert_eq(json.load('{"a": 1e3}'), { "a" => 1000.0 }, "json float shape (spec 10.3.2)")
assert_eq(json.load('{"n": -9223372036854775808}')['n'], -9223372036854775808, "json int64 floor")
assert_eq(json.load('{"b": 92233720368547758089999}')['b'], 92233720368547758089999, "json big int exact")
assert_eq(json.load('{"u": "\\u00e9\\ud83d\\ude00"}')['u'], "\u00e9" + [0x1F600].pack("U"), "json unicode escapes (pair combines)")
assert_eq(json.load("[[[[1]]]]"), [[[[1]]]], "json nesting")
assert_eq(json.load('{"k": "\\u0041"}')['k'], "A", "json escaped ascii fold")
["{\"a\":}", "[1,]", '{"a":1}{', "nul"].each do |bad|
  begin
    json.load(bad)
    raise "SMOKE FAIL json reject: #{bad.inspect} parsed"
  rescue Yeptris::JSON::ParseError
    nil
  end
end

yaml = Yeptris::YAML
assert_eq(yaml.load("k: 1e3\n", schema: :core_12), { "k" => 1000.0 }, "core_12 spec typing")
assert_eq(yaml.load("k: 1e3\n", schema: :compat_11), { "k" => "1e3" }, "compat_11 Psych quirk")
assert_eq(yaml.load("k: 0x3A\n", schema: :core_12), { "k" => 58 }, "core_12 hex")
assert_eq(yaml.load(%(["a", 1])), ["a", 1], "flow")
tree = { "n" => 2, "f" => 0.5, "s" => "héllo", "a" => [1, "two"] }
assert_eq(yaml.load(yaml.dump(tree)), tree, "dump/load round-trip")
doc = Yeptris::Document.parse("k: 1e3\n", schema: :core_12)
assert_eq(doc.root["k"].to_ruby, 1000.0, "node surface schema-conditioned")
doc.free

puts "SMOKE PASS yeptris #{expected} (#{engine})"
