# Round-trips the INSTALLED gem (from rubygems in the smoke workflow, or
# assembled locally by the shared verify-gems cells) across the surfaces
# users touch first: YAML load + schema, datetime mapping, the Psych
# drop-in (the process-wide surface — #318's amplifier), JSON load and
# the JSON write shape. Fails loudly on any missing-constant/packaging
# skew.
#
# For a PLATFORM gem it also hard-gates the per-minor native bundle
# (yeptris-ruby#514, the #157 class): a platform gem ships
# yeptris_native_<minor> for THIS ruby, and its activation is the proof
# the shipped engine + bundle actually load (a silent fallback to the
# FFI ladder — a missing bundle, a wrong Windows engine import name, a
# musl rpath miss — fails here by name). The source gem compiles its
# bundle at install when a toolchain is present (absent is its
# documented FFI fallback) and is not gated.
#
# The shared pre-publish verify harness (leptris/.github
# native_install_smoke.sh) installs the assembled .gem with
# `gem install --local --force` — no dependency resolution — so the
# runtime dependency (ffi) may be absent on a fresh ruby. Fetch it
# before requiring yeptris (the same pattern as the json install
# below).
begin
  require "ffi"
rescue LoadError
  ok = system("gem", "install", "ffi", "--no-document", "--conservative")
  abort "yeptris smoke: cannot install the ffi runtime dependency" unless ok
  Gem::Specification.reset
  require "ffi"
end
require "yeptris"
require "yeptris/psych/drop_in"
require "date"

def assert_eq(got, want, what)
  raise "yeptris smoke FAIL #{what}: got #{got.inspect}, want #{want.inspect}" unless got == want
end

src = <<~YAML
  i: 1
  s: x
  d: 1979-05-27
  f: 1.5
  arr: [1, 2, {n: 3}]
YAML

doc = Yeptris::YAML.load(src)
raise "int" unless doc["i"] == 1
raise "str" unless doc["s"] == "x"
raise "date" unless doc["d"] == Date.new(1979, 5, 27)
raise "float" unless doc["f"] == 1.5
raise "nested" unless doc["arr"].last["n"] == 3

# the schema-conditioned YAML typing (core 1.2 vs the Psych 1.1 quirk
# table) and the Document node surface
yaml = Yeptris::YAML
assert_eq(yaml.load("k: 1e3\n", schema: :core_12), { "k" => 1000.0 }, "core_12 spec typing")
assert_eq(yaml.load("k: 1e3\n", schema: :compat_11), { "k" => "1e3" }, "compat_11 Psych quirk")
assert_eq(yaml.load("k: 0x3A\n", schema: :core_12), { "k" => 58 }, "core_12 hex")
tree = { "n" => 2, "f" => 0.5, "s" => "héllo", "a" => [1, "two"] }
assert_eq(yaml.load(yaml.dump(tree)), tree, "dump/load round-trip")
node_doc = Yeptris::Document.parse("k: 1e3\n", schema: :core_12)
assert_eq(node_doc.root["k"].to_ruby, 1000.0, "node surface schema-conditioned")
node_doc.free

# the psych surface (process-wide under the rebind): plain Hash#to_yaml
# is the exact call that died on the broken mingw packages (#318)
h = { "content" => "x", "nest" => { "x" => [1, 2] } }
y = h.to_yaml
raise "to_yaml" unless y.start_with?("---") && y.include?("nest:")
raise "psych round" unless ::Psych.load(y) == h
raise "json" unless Yeptris::JSON.load('{"a": [1, 2]}') == { "a" => [1, 2] }

# the JSON value shapes (engine serializer + parser round-trip)
json = Yeptris::JSON
assert_eq(json.load('{"a": 1e3}'), { "a" => 1000.0 }, "json float shape (spec 10.3.2)")
assert_eq(json.load('{"n": -9223372036854775808}')["n"], -9223372036854775808, "json int64 floor")
assert_eq(json.load('{"b": 92233720368547758089999}')["b"], 92233720368547758089999, "json big int exact")
assert_eq(json.load('{"u": "\\u00e9\\ud83d\\ude00"}')["u"], "\u00e9" + [0x1F600].pack("U"), "json unicode escapes (pair combines)")
assert_eq(json.load("[[[[1]]]]"), [[[[1]]]], "json nesting")
assert_eq(json.load('{"k": "\\u0041"}')["k"], "A", "json escaped ascii fold")
["{\"a\":}", "[1,]", '{"a":1}{', "nul"].each do |bad|
  begin
    json.load(bad)
    raise "yeptris smoke FAIL json reject: #{bad.inspect} parsed"
  rescue Yeptris::JSON::ParseError
    nil
  end
end

# The strict-JSON duplicate-key contract (issue #37, canon's CI):
# Yeptris::JSON.load must follow the RESOLVED json gem's own verdict —
# json >= 3 raises, 2.x last-wins. Lane diagnostics ride the failure:
# this is the only Windows-executing guard for the lane selection.
# Exercise the json >= 3 lane explicitly: the verdict only bites when
# the resolved json gem raises (canon's CI resolved json 3.1.0; legs
# whose default json is 2.x pass vacuously).
system("gem install json -v '~> 3.0' --no-document --conservative >/dev/null 2>&1 || true")
require "json"
dup_src = '{"a":1,"a":2}'
stdlib_dup = begin
  JSON.parse(dup_src)
rescue JSON::ParserError
  :raised
end
yep_dup = begin
  Yeptris::JSON.load(dup_src)
rescue StandardError
  :raised
end
if yep_dup != stdlib_dup
  marshal = begin
    ::Yeptris::FFI::MARSHAL_STRICT_DUP
  rescue StandardError
    :n_a
  end
  strict = begin
    ::Yeptris::JSON::STRICT_DUPLICATE_KEYS
  rescue StandardError
    :n_a
  end
  warn "dup-contract lane: Native=#{defined?(::Yeptris::Native).inspect} " \
       "MARSHAL_STRICT_DUP=#{marshal.inspect} " \
       "STRICT_DUPLICATE_KEYS=#{strict.inspect} " \
       "json=#{::JSON::VERSION} " \
       "yeptris=#{Gem.loaded_specs['yeptris']&.version}"
  raise "duplicate-key verdict drift: stdlib=#{stdlib_dup.inspect} yeptris=#{yep_dup.inspect}"
end

# A platform gem carries its per-minor native bundle: THIS ruby's
# bundle must be in the gem and must activate — a silent fallback would
# ship the perf win dead (yeptris-ruby#157) and is exactly what the
# hosted-cell artifact battery existed to catch (yeptris-ruby#514).
loaded = Gem.loaded_specs["yeptris"]
if loaded && loaded.platform.to_s != "ruby"
  minor_us = RUBY_VERSION[/\A\d+\.\d+/].tr(".", "_")
  bundled = Dir.glob(File.join(loaded.gem_dir, "lib", "**",
                               "yeptris_native_#{minor_us}.{so,bundle,dll}"))
  if bundled.empty?
    abort "yeptris smoke FAIL: #{loaded.full_name} ships no " \
          "yeptris_native_#{minor_us} bundle for ruby #{RUBY_VERSION}"
  end
  unless defined?(Yeptris::Native) && Yeptris::Native.respond_to?(:load_json)
    shipped = Dir.glob(File.join(loaded.gem_dir, "lib", "**", "*")).select do |f|
      File.file?(f) && f =~ /yeptris_native_|\.(?:dll|so|dylib|bundle)(?:\.\d+)?\z/
    end
    abort "yeptris smoke FAIL: the native materializer did not ride on " \
          "ruby #{RUBY_VERSION} (#{loaded.full_name}; bundle " \
          "#{File.basename(bundled.first)} present but inactive — the FFI " \
          "ladder took the load; shipped: " \
          "#{shipped.map { |f| f.sub("#{loaded.gem_dir}/", "") }.sort.join(', ')})"
  end
end

puts "PUBLISHED GEM OK #{RUBY_VERSION} #{RUBY_PLATFORM} yeptris=#{Yeptris::VERSION}"
