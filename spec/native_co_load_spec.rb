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
# Only meaningful where a leptris gem is installed for this Ruby and a
# dev-built bundle sits at lib/yeptris/yeptris_native_<minor>.<dlext>
# (the CI legs and dev checkouts build it; a bare checkout skips).
require "rbconfig"
require "open3"
require "rubygems"

RSpec.describe "leptris co-load (the RTLD_GLOBAL Init collision)" do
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
    minor = RUBY_VERSION[/\A\d+\.\d+/].tr(".", "_")
    bundle = File.join(repo_lib, "yeptris",
                       "yeptris_native_#{minor}.#{RbConfig::CONFIG['DLEXT']}")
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
end
