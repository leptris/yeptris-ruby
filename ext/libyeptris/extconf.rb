# frozen_string_literal: true

# Builds the vendored libyeptris at gem-install time so EVERY install
# carries the engine (the pure `ruby`-platform gem has no prebuilt
# binary). Platform gems vendor the prebuilt lib in the vendor tree
# (lib/yeptris/vendor/<platform>/) — when one is present this
# extension no-ops.

require "mkmf"
require "fileutils"

gem_root = File.expand_path("../..", __dir__)
vendored = File.join(gem_root, "vendor", "libyeptris")

# the prebuilt probes ride the loader's candidate layouts (the org
# native-layer contract clause 1): the platform gems' vendor tree,
# then the flat lib/ spelling. BOTH Windows engine spellings: the gem
# ships the DLL under its IMPORT name (yeptris-ruby#528) —
# libyeptris.dll on the mingw32 leg, yeptris.dll on the ucrt/MSVC
# legs (the name the bundle's import table records).
prebuilt = Dir[File.join(gem_root, "lib", "yeptris", "vendor", "*", "libyeptris.*")] +
           %w[libyeptris.so libyeptris.dylib libyeptris.dll yeptris.dll]
             .map { |n| File.join(gem_root, "lib", n) }
prebuilt = prebuilt.any? { |f| File.exist?(f) }

def write_dummy_makefile(reason)
  File.write("Makefile", <<~MAKE)
    all:
    \t@echo "#{reason}"
    install:
    clean:
  MAKE
end

if prebuilt
  write_dummy_makefile("yeptris: prebuilt libyeptris ships in this gem; source build skipped")
elsif !File.directory?(vendored)
  write_dummy_makefile("yeptris: no vendored libyeptris sources; set YEPTRIS_LIB_PATH at require time")
elsif find_executable("cmake").nil?
  write_dummy_makefile("yeptris: cmake not found; set YEPTRIS_LIB_PATH at require time")
else
  # Out-of-source into the ext workdir; the shared lib then moves to
  # the flat lib/ layout (contract clause 1.3), where ffi.rb's
  # candidate list probes it.
  build = File.join(Dir.pwd, "libyeptris-build")
  # BUILD_TESTING (the CMake standard) gates test/ — the vendored
  # tree ships no test dir; the static target must build because the
  # unconditional install(TARGETS yeptris_static) expects it
  args = [
    "-DCMAKE_BUILD_TYPE=Release",
    "-DBUILD_TESTING=OFF",
    "-DYEPTRIS_BUILD_CLI=OFF",
    "-DYEPTRIS_BUILD_BENCHMARKS=OFF",
    "-DYEPTRIS_BUILD_SHARED=ON",
  ]
  ok = system("cmake", "-S", vendored, "-B", build, *args) &&
       system("cmake", "--build", build, "--config", "Release")
  lib = Dir.glob(File.join(build, "**", "libyeptris.{so,dylib}")).first
  if ok && lib
    FileUtils.mkdir_p(File.join(gem_root, "lib"))
    dest = File.join(gem_root, "lib", File.basename(lib))
    FileUtils.cp(lib, dest)
    # ELF: the materializer bundle's DT_NEEDED names the engine's
    # SONAME (libyeptris.so.0) — stage the alias beside the engine so
    # the bundle's $ORIGIN/.. RUNPATH resolves it (musl resolves a
    # DT_NEEDED by path only). Relative symlink = one inode.
    if dest.end_with?(".so")
      alias_dest = "#{dest}.0"
      FileUtils.rm_f(alias_dest)
      File.symlink(File.basename(dest), alias_dest)
    end
    write_dummy_makefile("yeptris: built vendored libyeptris at gem install")
  else
    # a failed build must not abort the install — require-time raises
    # the informative ladder error instead
    write_dummy_makefile("yeptris: libyeptris source build failed; set YEPTRIS_LIB_PATH at require time")
  end
end
