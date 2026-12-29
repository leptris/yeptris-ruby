# frozen_string_literal: true

# The prerelease-interpreter gate (leptris-ruby#763/#766, the org
# native-layer pattern — the same module the sibling tris gems ship).
#
# A released minor's bundle must come from a released interpreter. A
# prerelease Ruby is a different build than the final even where the ABI
# number matches — the 4.1 bundles in 0.6.119.4 were compiled by
# 4.1.0-preview2 — and the bundle records nothing about which one built
# it, so the only place the distinction can be enforced is here, before
# the compile.
#
# ONE gate, every build entry point: ext/build_native_per_minor.rb (the
# per-minor builder `rake native:ext` and `rake compile` run) calls
# check! here. A second copy of the predicate would drift the first time
# one caller is taught a new marker.
#
# RUBY_VERSION is NOT the prerelease signal: a 4.1.0preview2 build
# reports RUBY_VERSION "4.1.0" exactly like the final; the marker lives
# in RUBY_DESCRIPTION ("ruby 4.1.0preview2 (...)") and in RUBY_PATCHLEVEL,
# which is -1 on a prerelease and >= 0 on a release.
module Yeptris
  module PrereleaseRubyGate
    # A lane that deliberately exercises a prerelease interpreter opts in
    # with this variable; the release cells never set it.
    OPT_IN = "YEPTRIS_PRERELEASE_RUBY"

    # The marker is the token right after the version in RUBY_DESCRIPTION
    # ("ruby 4.1.0preview2 (...)", "ruby 4.1.0rc1 (...)") — anchored there
    # so host tags like [aarch64-linux] cannot match ("rc" inside
    # "aarch64": the unanchored form refused a released 3.3.14 on every
    # aarch64 cell — the 0.6.121.0 train failure; leptris-ruby#798).
    PRERELEASE_DESCRIPTION = /\Aruby\s+\d+(?:\.\d+)*(?:preview|rc)\d*/

    module_function

    # Whether the interpreter that would build the bundle is a prerelease.
    def prerelease?(patchlevel: RUBY_PATCHLEVEL, description: RUBY_DESCRIPTION)
      patchlevel.negative? || description.match?(PRERELEASE_DESCRIPTION)
    end

    # Aborts unless the interpreter is a release, or the lane opted in
    # with ENV[YEPTRIS_PRERELEASE_RUBY] = "1". kwargs are injectable for
    # the specs; nothing passes them in a build.
    def check!(env: ENV, patchlevel: RUBY_PATCHLEVEL, description: RUBY_DESCRIPTION)
      return unless prerelease?(patchlevel: patchlevel, description: description)
      return if env[OPT_IN] == "1"

      abort "refusing to build the yeptris_native_#{RUBY_VERSION[/\A\d+\.\d+/].tr('.', '_')} " \
            "bundle with the prerelease interpreter #{description}: a platform " \
            "gem's bundle for a released minor must be built by that minor's " \
            "released Ruby (leptris-ruby#763). Set #{OPT_IN}=1 for a lane that " \
            "only probes a prerelease toolchain."
    end
  end
end
