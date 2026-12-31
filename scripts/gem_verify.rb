# frozen_string_literal: true

# Pre-publish packaging-doctrine assertions on the INSTALLED gem
# (leptris/.github docs/ruby-native-release.md — run by the shared
# verify-gems cells right after `gem install`). The runtime twin of
# scripts/audit_gem_doctrine.rb (which inspects the packed .gem file):
# this one reads the installed spec tree and adds the half a file list
# cannot see — the per-minor native materializer for the RUNNING ruby
# must exist and actually ride (a silently-missing bundle is the
# perf-win-dead class, yeptris-ruby #157; the native-load gate is
# yeptris-ruby#514).
#
# Run from the calling repo checkout (scripts/gem_verify.rb), after
# `gem install --local <gemfile>`.

require "rbconfig"
require "rubygems"

spec = Gem.loaded_specs["yeptris"] || Gem::Specification.find_by_name("yeptris")
gem_dir = spec.gem_dir

def fail_gate(msg)
  abort "gem_verify FAIL: #{msg}"
end

# Every variant carries the engine build inputs (the recompile half):
# the vendored engine source tree + the install-time source extconf.
# (An installed Gem::Specification carries an empty files list, so the
# installed tree itself is the evidence.)
%w[vendor/libyeptris/CMakeLists.txt ext/libyeptris/extconf.rb].each do |must|
  unless File.file?(File.join(gem_dir, must))
    fail_gate("#{spec.full_name}: missing #{must}")
  end
end
src_count = Dir.glob(File.join(gem_dir, "vendor/libyeptris/src/**/*"))
               .count { |f| File.file?(f) }
if src_count < 50
  fail_gate("#{spec.full_name}: only #{src_count} vendored engine source files")
end

platform = spec.platform.to_s
minor_us = RUBY_VERSION[/\A\d+\.\d+/].tr(".", "_")

if platform == "ruby"
  if spec.extensions.empty?
    fail_gate("#{spec.full_name}: source gem lost its install-time extensions")
  end
else
  if !spec.extensions.empty?
    fail_gate("#{spec.full_name}: platform gem registers install-time " \
              "extensions (#{spec.extensions.inspect}) — platform gems are " \
              "toolchain-free installs")
  end
  # the prebuilt engine: the vendor tree on POSIX, the flat gem root on
  # Windows (yeptris.dll on the ucrt/MSVC legs, libyeptris.dll on the
  # mingw32 leg — each staged under its own import name, yeptris-ruby#528)
  engine_bin = Dir.glob(File.join(gem_dir, "lib", "yeptris", "vendor", "*",
                                  "{libyeptris,yeptris}.{so,dylib,dll}")) +
               Dir.glob(File.join(gem_dir, "lib",
                                  "{libyeptris,yeptris}.{so,dylib,dll}"))
  if engine_bin.empty?
    fail_gate("#{spec.full_name}: platform gem without the prebuilt engine binary")
  end
end

# The runtime half: the per-minor bundle for the running ruby must be
# on a require path and must activate (not fall back to the FFI ladder).
# The gem-namespaced name is the contract (Init_yeptris_native_<minor>
# cannot collide with a sibling gem's Init_native_<minor> under
# RTLD_GLOBAL); the legacy bare name stays accepted for an old gem.
bundle = spec.full_require_paths.flat_map do |p|
  Dir.glob(File.join(p, "yeptris", "yeptris_native_#{minor_us}.{so,bundle,dll}")) +
    Dir.glob(File.join(p, "yeptris", "native_#{minor_us}.{so,bundle,dll}"))
end.first
if bundle.nil?
  fail_gate("#{spec.full_name}: no yeptris_native_#{minor_us} bundle on the " \
            "require paths for ruby #{RUBY_VERSION}")
end

# The shared verify harness installs with `--local --force` (no
# dependency resolution): make the runtime dependency (ffi) available
# before the require.
begin
  require "ffi"
rescue LoadError
  unless system("gem", "install", "ffi", "--no-document", "--conservative")
    fail_gate("could not install the ffi runtime dependency")
  end
  Gem::Specification.reset
  require "ffi"
end

require "yeptris"
unless defined?(Yeptris::Native) && Yeptris::Native.respond_to?(:load_json)
  shipped = Dir.glob(File.join(gem_dir, "lib", "**", "*")).select do |f|
    File.file?(f) && f =~ /yeptris_native_|\.(?:dll|so|dylib|bundle)(?:\.\d+)?\z/
  end
  fail_gate("#{spec.full_name}: the native materializer did not ride on " \
            "ruby #{RUBY_VERSION} (#{File.basename(bundle)} present but " \
            "inactive — the FFI ladder took the load; shipped: " \
            "#{shipped.map { |f| f.sub("#{gem_dir}/", "") }.sort.join(', ')})")
end

puts "gem_verify OK: #{spec.full_name} ruby #{RUBY_VERSION} #{File.basename(bundle)} riding"
