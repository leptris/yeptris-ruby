# encoding: utf-8
# frozen_string_literal: true

# encoding is pinned: the description carries an em-dash, and under a
# C/POSIX locale Ruby parses source as US-ASCII, where the literal is
# a SyntaxError and Gem::Specification.load answers nil (surfaced by
# the riscv64-linux platform-gem leg; bundle install on C-locale user
# machines rides the same path).

lib = File.expand_path("lib", __dir__)
$LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)
# The gemspec is evaluated by bundle BEFORE dependencies install, so
# it must not require the library (the ffi chain would explode). The
# version has ONE source — lib/yeptris/version.rb (the canonical home
# the org release workflow's bump job edits) — read as text.
# encoding: pinned UTF-8 — the file carries UTF-8 prose (em-dashes in
# comments) and a C/POSIX locale defaults the read to US-ASCII, where
# this probe's match raises invalid byte sequence (surfaced by the
# riscv64-linux platform-gem leg).
version = File.read(File.expand_path("lib/yeptris/version.rb", __dir__), encoding: "UTF-8")
  .match(/\sVERSION\s=\s"([^"]+)"/)&.captures&.first
raise "VERSION not found in lib/yeptris/version.rb" unless version

Gem::Specification.new do |spec|
  spec.name = "yeptris"
  spec.version = version
  spec.authors = ["Ribose Inc."]
  spec.email = ["open.source@ribose.com"]

  spec.summary = "The YAML counterpart of libleptris: ultra-performance YAML 1.2 for Ruby"
  spec.description =
    "A Ruby YAML library over libyeptris — Psych-compatible semantics " \
    "with libleptris-class performance, and a fused native JSON " \
    "materializer that outperforms JSON.parse on JSON-shaped input."

  spec.homepage = "https://github.com/leptris/yeptris"
  spec.license = "MIT"

  # libyeptris rides EVERY artifact (the org native-layer contract,
  # leptris-ruby#671 clause 3): platform gems vendor the prebuilt
  # shared lib in the vendor tree (lib/yeptris/vendor/<platform>/;
  # windows: flat lib/) plus one DOT-FREE per-minor materializer
  # bundle, and the pure `ruby`-platform gem carries the C sources
  # under vendor/ + extensions that build them at install time (the
  # engine lands flat lib/, the bundle at its per-minor name).
  spec.files = Dir["lib/**/*.rb"] + Dir["lib/**/*.{so,dylib,dll,bundle}"] +
               # the engine's SONAME alias (libyeptris.so.0 -> libyeptris.so)
               # the bundle's DT_NEEDED resolves through the RUNPATH
               Dir["lib/**/libyeptris.so.*"] +
               Dir["ext/**/*.{c,h,rb}"] +
               Dir["vendor/libyeptris/**/*"].select { |f| File.file?(f) } +
               %w[README.adoc]
  # The PURE gem builds the whole engine at install (libyeptris from
  # vendor/ into flat lib/, then the native materializer against it).
  # PLATFORM gems vendor the prebuilt engine binary and register NO
  # install-time extension — toolchain-free installs (the alpine musl
  # smoke has no make; the 627509b law, #317: the #311 no-op
  # assumption was wrong, extconf ABORTS without a compiler). The
  # platform-gem script stages .yeptris-platform-gem as the marker.
  spec.extensions =
    if File.exist?(File.expand_path(".yeptris-platform-gem", __dir__))
      []
    else
      ["ext/libyeptris/extconf.rb", "ext/yeptris_native/extconf.rb"]
    end
  spec.require_paths = ["lib"]

  spec.required_ruby_version = ">= 3.0"

  spec.add_runtime_dependency "ffi", "~> 1.15"

  spec.metadata = {
    "homepage_uri" => spec.homepage,
    "source_code_uri" => spec.homepage,
    "changelog_uri" => "#{spec.homepage}/releases",
  }
end
