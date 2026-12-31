# frozen_string_literal: true

module Yeptris
  # The single source of the gem's version. The org release workflow's
  # bump job edits THIS constant (leptris/.github native-gem-release);
  # the gemspec reads it as text (it cannot require the library before
  # dependencies install). Lockstep scheme: {engine-semver}.{binding-patch}
  # — 0.6.126.1 corresponds to engine release v0.6.126.
  VERSION = "0.6.126.1".freeze
end
