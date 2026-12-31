# frozen_string_literal: true

# The leptris co-load regression (serialbench 2026-12-27): the leptris
# gem ships its own per-minor bundle (lib/leptris/xml/native_<minor>.*)
# exporting Init_native_<minor>, and Ruby opens extensions
# RTLD_LAZY|RTLD_GLOBAL (ruby 3.4 dln.c:388). While yeptris's bundle
# carried the SAME symbol, `require "leptris"` first made yeptris's
# require land on leptris's init: it succeeded silently, Yeptris::Native
# stayed undefined, and every Yeptris::JSON.load fell to the FFI ladder
# (ubuntu/windows 0.08-0.26x vs macOS parity). The yeptris bundle is
# gem-namespaced now (yeptris_native_<minor> -> Init_yeptris_native_
# <minor>); this spec proves the leptris-first load order activates
# yeptris's own bundle in a FRESH process.
#
# serialbench 2026-12-31 (the second layer of the same class): the
# gem-namespaced stub fixed the require-time lookup, but its body was
# still an exported `Init_native` called through the PLT — under
# RTLD_GLOBAL leptris's already-loaded Init_native satisfied the call,
# so Yeptris::Native stayed undefined on glibc for every Linux env of
# the fold. The hermetic example below reproduces it WITHOUT the
# leptris gem installed (the reason the leptris-gem example skips on
# CI lanes): a synthetic ELF library exporting `Init_native` is
# dlopen'ed RTLD_GLOBAL in a fresh child before `require "yeptris"`.
#
# Only meaningful where a dev-built bundle sits at lib/yeptris/
# yeptris_native_<minor>.<dlext> (the CI legs and dev checkouts build
# it; a bare checkout skips).
require "rbconfig"
require "open3"
require "rubygems"
require "shellwords"
require "tmpdir"

RSpec.describe "leptris co-load (the RTLD_GLOBAL Init collision)" do
  def dev_bundle
    repo_lib = File.expand_path("../lib", __dir__)
    minor = RUBY_VERSION[/\A\d+\.\d+/].tr(".", "_")
    File.join(repo_lib, "yeptris",
              "yeptris_native_#{minor}.#{RbConfig::CONFIG['DLEXT']}")
  end

  # the ffi gem's lib dir: the child runs bundler-free, so it needs the
  # parent process's load path entry for `require "ffi"` explicitly
  def ffi_lib_dir
    feature = $LOADED_FEATURES.find { |f| f.end_with?("/lib/ffi.rb") }
    feature && File.dirname(feature)
  end

  # Bundler narrows Gem::Specification to the Gemfile (leptris is not a
  # dependency of this gem), so an INSTALLED leptris is invisible to
  # find_by_name under `bundle exec rspec` — probe the gem dirs too,
  # the same place the bundler-free child below resolves it from.
  def leptris_installed?
    begin
      Gem::Specification.find_by_name("leptris")
      return true
    rescue Gem::MissingSpecError, LoadError
      nil
    end
    Gem.path.any? { |dir| Dir.glob(File.join(dir, "gems", "leptris-[0-9]*")).any? }
  end

  # The child runs BUNDLER-FREE: RUBYOPT's -rbundler/setup and BUNDLE_*
  # vars would narrow its gem set to the Gemfile, where leptris is
  # absent (`cannot load such file -- leptris`). An env hash passed to
  # spawn is a DELTA over the inherited environment — a deleted key
  # stays inherited, so the bundler keys ride as explicit nils.
  # Everything else (YEPTRIS_LIB_PATH — the engine this process
  # loaded — the GEM_HOME of an installed-gem smoke) is inherited.
  def child_env
    env = {}
    ENV.each_key do |k|
      env[k] = nil if k == "RUBYOPT" || k.start_with?("BUNDLER_", "BUNDLE_")
    end
    rubyopt = ENV["RUBYOPT"].to_s.split.reject { |opt| opt.include?("bundler") }
    env["RUBYOPT"] = rubyopt.join(" ") unless rubyopt.empty?
    env
  end

  it "activates Yeptris::Native with leptris required first" do
    skip "no leptris gem installed for this Ruby — the co-load condition is absent" unless leptris_installed?

    repo_lib = File.expand_path("../lib", __dir__)
    bundle = dev_bundle
    skip "no dev-built native bundle at #{bundle} — build ext/yeptris_native first" unless File.file?(bundle)

    # the repo lib FIRST; leptris resolves from the installed gem
    script = 'require "leptris"; require "yeptris"; exit(defined?(::Yeptris::Native) ? 0 : 1)'
    out, err, status = Open3.capture3(child_env, RbConfig.ruby, "-I", repo_lib, "-e", script)
    if err.match?(/cannot load such file -- leptris/)
      skip "the leptris gem is not loadable for this Ruby — the co-load condition is absent"
    end
    expect(status.exitstatus).to eq(0),
                                 "leptris-first co-load left Yeptris::Native undefined " \
                                 "(stdout=#{out.inspect} stderr=#{err.inspect})"
    expect(err).not_to match(/Error|undefined/)
  end

  # serialbench 2026-12-31: no leptris gem needed. A synthetic ELF
  # library exporting `Init_native` plays leptris's role (its bundle
  # exports the same symbol) — dlopen'ed RTLD_GLOBAL first, it used to
  # satisfy the bundle's PLT call to the exported Init_native body and
  # silence the init. The fixed bundle's static body has no PLT hop.
  it "activates Yeptris::Native when another RTLD_GLOBAL library exports Init_native" do
    skip "the RTLD_GLOBAL Init_native preemption is the Linux ELF class" unless RUBY_PLATFORM =~ /linux/

    repo_lib = File.expand_path("../lib", __dir__)
    bundle = dev_bundle
    skip "no dev-built native bundle at #{bundle} — build ext/yeptris_native first" unless File.file?(bundle)

    # fiddle drives the child's RTLD_GLOBAL dlopen; it left the default
    # gems in Ruby 4.1 (and is not in this gem's Gemfile), so probe it
    # here and skip the lane where it is absent instead of failing the
    # child's `ruby -rfiddle` with LoadError.
    fiddle_lib = begin
      require "fiddle"
      feature = $LOADED_FEATURES.find { |f| f.end_with?("/fiddle.rb") }
      feature && File.dirname(feature)
    rescue LoadError
      nil
    end
    skip "fiddle is not available on Ruby #{RUBY_VERSION} — the synthetic preemption lane is absent" if fiddle_lib.nil?

    cc = Shellwords.split(RbConfig::CONFIG["CC"].to_s)
    skip "no C compiler to build the synthetic Init_native library" if cc.empty? ||
                                                                     !system(*cc, "--version", out: File::NULL, err: File::NULL)

    Dir.mktmpdir("yeptris-co-load") do |dir|
      c_file = File.join(dir, "fake_init.c")
      so_file = File.join(dir, "libfake_init.so")
      File.write(c_file, "void Init_native(void) {}\n")
      ok = system(*cc, "-shared", "-fPIC", "-o", so_file, c_file)
      skip "the synthetic Init_native library did not compile" unless ok

      argv = [RbConfig.ruby, "-rfiddle"]
      argv += ["-I", repo_lib]
      argv += ["-I", fiddle_lib]
      argv += ["-I", ffi_lib_dir] if ffi_lib_dir
      argv += ["-e", 'Fiddle::Handle.new(ARGV[0], Fiddle::RTLD_GLOBAL | Fiddle::RTLD_LAZY); ' \
                     'require "yeptris"; exit(defined?(::Yeptris::Native) ? 0 : 1)', so_file]
      out, err, status = Open3.capture3(child_env, *argv)
      expect(status.exitstatus).to eq(0),
                                   "a preloaded RTLD_GLOBAL Init_native preempted the yeptris init " \
                                   "(stdout=#{out.inspect} stderr=#{err.inspect})"
      expect(err).not_to match(/Error|undefined/)
    end
  end
end
