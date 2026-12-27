# frozen_string_literal: true

# The prerelease-interpreter gate (leptris-ruby#763/#766, the org
# native-layer pattern; yeptris-ruby#516's merge carries it from the
# hand-written release train into the shared-workflow build path).
#
# A released minor's bundle must come from a released interpreter. A
# prerelease Ruby is a different build than the final even where the ABI
# number matches — the 4.1 bundles in 0.6.119.4 were compiled by
# 4.1.0-preview2 — and the bundle records nothing about which one built
# it, so the only place the distinction can be enforced is here, before
# the compile.
#
# ONE gate, every build entry point: ext/build_native_per_minor.rb (the
# standalone per-minor script) and rakelib/native.rake's extension build
# (`rake compile` / `rake native:ext` — what the org release train's
# cells run) both call check! here. A second copy of the predicate would
# drift the first time one caller is taught a new marker.
#
# RUBY_VERSION is NOT the prerelease signal: a 4.1.0preview2 build
# reports RUBY_VERSION "4.1.0" exactly like the final; the marker lives
# in RUBY_DESCRIPTION ("ruby 4.1.0preview2 (...)") and in RUBY_PATCHLEVEL,
# which is -1 on a prerelease and >= 0 on a release.
module Yeptris
  module PrereleaseRubyGate
    # A lane that deliberately exercises a prerelease interpreter opts in
    # with this variable; the hosted release cells never set it.
    OPT_IN = "YEPTRIS_PRERELEASE_RUBY"

    # docker's marker file: the shared native-gem-release train's linux
    # cells build inside `docker run`, the hosted (darwin/windows/VM)
    # cells do not.
    DOCKERENV = "/.dockerenv"

    module_function

    # The marker is the token right after the version in RUBY_DESCRIPTION
    # ("ruby 4.1.0preview2 (...)", "ruby 4.1.0rc1 (...)") — anchored there
    # so host tags like [aarch64-mingw-ucrt] cannot match ("rc" inside
    # "aarch64": the aarch64-mingw-ucrt dry-run cell hit that false
    # positive).
    PRERELEASE_DESCRIPTION = /\Aruby\s+\d+(?:\.\d+)*(?:preview|rc)\d*/

    # Whether the interpreter that would build the bundle is a prerelease.
    def prerelease?(patchlevel: RUBY_PATCHLEVEL, description: RUBY_DESCRIPTION)
      patchlevel.negative? || description.match?(PRERELEASE_DESCRIPTION)
    end

    # Raises (abort) unless the interpreter is a release, or the lane
    # opted in. Two opt-ins, both deliberate:
    #
    #   ENV[YEPTRIS_PRERELEASE_RUBY] = "1"  a probe lane's explicit ask.
    #
    #   a container build                 the release train's linux cells
    #     take whatever toolchain docker-library publishes for the minor,
    #     and for 4.1 that is still the ruby:4.1-rc-* set (4.1.0-preview2,
    #     ABI 8 = the final's — Docker Hub has no stable ruby:4.1-* tag:
    #     docker-library/ruby#541, tracked by rake-compiler-dock#222). The
    #     hand-written train this repo shipped before the shared workflow
    #     set the env var on exactly those legs and nowhere else; a
    #     reusable workflow cannot forward an env var into its docker
    #     step, so the container itself is the record. The hosted cells
    #     resolve the RELEASED interpreter through ruby/setup-ruby
    #     (v1.350.0 ships ruby-4.1.0) and are refused as before.
    #
    # kwargs are injectable for the specs; nothing passes them in a build.
    def check!(env: ENV, in_container: File.exist?(DOCKERENV),
               patchlevel: RUBY_PATCHLEVEL, description: RUBY_DESCRIPTION)
      return unless prerelease?(patchlevel: patchlevel, description: description)
      return if env[OPT_IN] == "1"
      return if in_container

      abort "refusing to build the native_#{RUBY_VERSION[/\A\d+\.\d+/].tr('.', '_')} " \
            "bundle with the prerelease interpreter #{description}: a platform " \
            "gem's bundle for a released minor must be built by that minor's " \
            "released Ruby. Set #{OPT_IN}=1 for a lane that only probes a " \
            "prerelease toolchain."
    end
  end
end
