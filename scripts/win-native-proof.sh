#!/bin/sh
# win-native-proof.sh — build the native materializer for THIS Ruby and
# prove it LOADS from the gem's own Windows layout (yeptris-ruby#528).
#
# The defect this gate exists for: Windows resolves a DLL import by
# LOADED-MODULE BASE NAME first and then the search path (the ruby.exe
# dir, the system dirs, the cwd, PATH) — a gem's lib/ is never
# searched. mingw ld records the engine's INTERNAL export name in the
# bundle's import table (yeptris.dll for the MSVC/ucrt build,
# libyeptris.dll for the mingw32 build, where gcc keeps the prefix), so
# a gem shipping the engine under any OTHER file name ships a bundle
# that can only LoadError — and lib/yeptris.rb's rescue LoadError drops
# the host onto the FFI ladder in silence. That was 0.6.120.0's
# x64/aarch64-mingw-ucrt gems (lib/libyeptris.dll against import
# yeptris.dll): every Windows ruby ran 0.08-0.14x with the FFI-ladder
# allocation signature (serialbench 2026-12-27) while every gate stayed
# green, because no lane ever asserted the load from the SHIPPED names.
#
# This reproduces the shipped layout exactly — lib/<the engine's own
# name>.dll plus the per-minor bundle at lib/yeptris/, and no second
# engine copy anywhere in the tree — builds the bundle against that
# engine, and demands Yeptris::Native from a FRESH process with
# YEPTRIS_LIB_PATH unset, so the loader's own candidate list carries the
# whole load exactly as it does on a user's machine.
#
# Usage: win-native-proof.sh <path/to/the/engine.dll> [repo-root]
# Env:  YEPTRIS_SRC — the engine's src tree (headers); required

set -eu

dll="${1:?usage: win-native-proof.sh <path/to/the/engine.dll> [repo-root] (set YEPTRIS_SRC)}"
root="${2:-$(pwd)}"
src="${YEPTRIS_SRC:-}"

# mkmf hands these paths to the compiler (-I) and to Dir[] globs: a
# mixed-separator Windows path (D:\a/_temp/...) breaks both, so
# normalize to forward slashes where cygpath exists (Git-Bash); a POSIX
# host passes through unchanged.
norm() { cygpath -m "$1" 2>/dev/null || printf '%s' "$1"; }
dll="$(norm "$dll")"
root="$(norm "$root")"
src="$(norm "$src")"

[ -f "$dll" ] || { echo "win-native-proof: no engine at $dll" >&2; exit 2; }
[ -n "$src" ] || { echo "win-native-proof: set YEPTRIS_SRC (the engine headers)" >&2; exit 2; }
[ -d "$root/ext/yeptris_native" ] || { echo "win-native-proof: $root is not the binding checkout" >&2; exit 2; }

cd "$root"
# The proof must not be satisfied by a stale engine copy an earlier step
# staged under the other name (a base-name match on THAT copy is exactly
# the false pass this gate refuses). Build artifacts only — never a
# tracked file.
rm -f lib/libyeptris.dll lib/yeptris.dll
mkdir -p lib
cp "$dll" "lib/$(basename "$dll")"

# the bundle for the RUNNING Ruby minor, linked against that engine
(
  cd ext/yeptris_native
  YEPTRIS_LIB_PATH="$dll" YEPTRIS_SRC="$src" ruby extconf.rb
  make
)
minor="$(ruby -e 'print RUBY_VERSION[/\A\d+\.\d+/].tr(".", "_")')"
bundle=""
for cand in "yeptris_native_${minor}.so" "yeptris_native_${minor}.bundle" "yeptris_native_${minor}.dll"; do
  [ -f "ext/yeptris_native/$cand" ] && bundle="$cand" && break
done
[ -n "$bundle" ] || { echo "win-native-proof: no yeptris_native_${minor} bundle was built" >&2; exit 1; }
cp "ext/yeptris_native/$bundle" "lib/yeptris/$bundle"
echo "win-native-proof: staged lib/$(basename "$dll") + lib/yeptris/$bundle"

# A FRESH process with no explicit library path: the loader's own
# candidate list (env -> vendor tree -> flat lib/) must find the engine,
# and the bundle's import must resolve against the loaded module's base
# name. The require error and the staged file names ride the failure so
# a future mismatch names its own files.
unset YEPTRIS_LIB_PATH
ruby -I lib - <<'RUBY'
require "yeptris"

if defined?(::Yeptris::Native)
  puts "win-native-proof OK: Yeptris::Native riding on #{RUBY_VERSION} #{RUBY_PLATFORM}"
  exit 0
end

begin
  require Yeptris.native_bundle_feature
  diag = "the re-require activated it"
rescue LoadError, RuntimeError => e
  diag = "#{e.class}: #{e.message}"
end
warn "win-native-proof: engine at lib/: #{Dir[File.join('lib', '*.dll')].join(', ')}"
warn "win-native-proof: bundles at lib/yeptris/: #{Dir[File.join('lib', 'yeptris', 'yeptris_native_*')].join(', ')}"
warn "win-native-proof: the bundle's engine import: " \
     "#{Dir[File.join('lib', 'yeptris', 'yeptris_native_*')].flat_map { |b| File.binread(b).scan(/[A-Za-z0-9_.+-]+\.dll/i) }.select { |n| n.downcase.include?('yeptris') }.uniq.join(', ')}"
abort "win-native-proof FAIL: the bundle shipped but did not load (#{diag})"
RUBY
