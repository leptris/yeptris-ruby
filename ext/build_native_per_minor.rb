# frozen_string_literal: true

# Builds the native materializer for the CURRENT Ruby and stages it
# as the per-minor DOT-FREE bundle
# (lib/yeptris/yeptris_native_<major>_<minor>.<so|bundle|dll>; the org
# native-layer contract clause 2 — the leptris-ruby#671 canonical
# shape, migrating the old <minor>/native.so subdirs away).
#
# The leptris-ruby Windows lesson (#207/#227): a PE DLL cannot
# resolve Ruby imports lazily — it must bind the build Ruby's
# x64-ucrt-rubyNNN.dll. One bundle per supported minor therefore ships
# in the platform gems, and the loader in lib/yeptris.rb picks by
# RUBY_VERSION at require. Ruby 3.3 has no arm64 build: that cell
# ships no artifact and falls back loudly to the FFI ladder.
#
# MRI derives the init symbol from the feature basename cut at the
# first dot — yeptris_native_3_4.so resolves Init_yeptris_native_3_4.
# The gem-name prefix keeps the init symbol unique across the tris
# gems: the old native_3_4.so resolved Init_native_3_4, the same
# symbol leptris's and teptris's bundles export, and Ruby's
# RTLD_GLOBAL dlopen let the first-loaded gem's init win on glibc
# (serialbench 2026-12-27; the even older native-<minor>.so name
# asked for the untypeable "Init_native-3", #157; the extconf's mkmf
# target name IS this file name).
#
# Unix bundles link the same shape build-platform-gem.sh uses — no
# libruby DT_NEEDED (its absolute build-runner path dangles on user
# machines; Ruby API symbols resolve from the host process), and
# darwin links with -undefined dynamic_lookup.
#
# Standalone by design: the release workflow runs this under each
# Ruby minor of SUPPORTED_MINORS with no bundler context.

require "rbconfig"
require "fileutils"

root = File.expand_path("..", __dir__)
ext_dir = File.join(root, "ext", "yeptris_native")
minor = RUBY_VERSION[/\A\d+\.\d+/].tr(".", "_")
windows = RbConfig::CONFIG["host_os"] =~ /mingw|mswin/

# A released minor's bundle must come from a released interpreter
# (leptris-ruby#763/#766, the org native-layer pattern). A prerelease
# Ruby is a different build than the final even where the ABI number
# matches — the 4.1 bundles in 0.6.119.4 were compiled by
# 4.1.0-preview2 — and the bundle records nothing about which one
# built it, so the only place the distinction can be enforced is here,
# before the compile.
#
# RUBY_VERSION is NOT the prerelease signal: a 4.1.0preview2 build
# reports RUBY_VERSION "4.1.0" exactly like the final; the marker
# lives in RUBY_DESCRIPTION ("ruby 4.1.0preview2 (...)") and in
# RUBY_PATCHLEVEL, which is -1 on a prerelease and >= 0 on a release.
#
# A lane that deliberately exercises a prerelease interpreter opts in
# with YEPTRIS_PRERELEASE_RUBY=1; the release train never sets it.
prerelease_ruby =
  RUBY_PATCHLEVEL.negative? ||
  RUBY_DESCRIPTION.match?(/(?:preview|rc)\d*/)
if prerelease_ruby && ENV["YEPTRIS_PRERELEASE_RUBY"] != "1"
  abort "refusing to build the yeptris_native_#{minor} bundle with the " \
        "prerelease interpreter #{RUBY_DESCRIPTION}: a platform gem's " \
        "bundle for a released minor must be built by that minor's " \
        "released Ruby. Set YEPTRIS_PRERELEASE_RUBY=1 for a lane that " \
        "only probes a prerelease toolchain."
end

Dir.chdir(ext_dir) do
  system(RbConfig.ruby, "extconf.rb") or abort "extconf failed under #{RUBY_VERSION}"
  # mkmf's link binds the CURRENT Ruby's runtime DLL — exactly
  # what the per-minor scheme is for.
  if windows
    success = system("make")
  else
    darwin = RbConfig::CONFIG["host_os"] =~ /darwin/
    dld = darwin ? "-dynamic -bundle -undefined dynamic_lookup" : ""
    success = system("make", "LIBRUBYARG_SHARED=", "LIBRUBYARG_STATIC=",
                     "DLDFLAGS=#{dld}")
  end
  abort "make failed under #{RUBY_VERSION}" unless success
  so = Dir.glob("yeptris_native_#{minor}.{so,bundle,dll}").first
  abort "yeptris_native_#{minor} bundle not produced under #{RUBY_VERSION}" unless so
  dest_dir = File.join(root, "lib", "yeptris")
  dest = File.join(dest_dir, File.basename(so))
  # The artifact must reference only this minor's Ruby DLL.
  imported = `strings #{so} 2>/dev/null`[/[a-z0-9-]*ruby\d{3,}\.dll/i]
  dll_minor = RUBY_VERSION[/\A\d+\.\d+/].delete(".")
  if imported && !imported.include?("ruby#{dll_minor}")
    abort "#{so} imports #{imported} but was built under #{RUBY_VERSION} — refuse to mis-name it"
  end
  FileUtils.mkdir_p(dest_dir)
  FileUtils.cp(so, dest)
  puts "Installed native materializer for Ruby #{RUBY_VERSION} -> #{dest} (#{imported || 'no ruby dll string found'})"
end
