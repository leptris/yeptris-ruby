# frozen_string_literal: true

require "yeptris"
require "timeout"

# Ractor support (the C core's concurrency contract: one document per
# thread; read-only sharing safe — the parse path is per-call state on
# the native side and per-Ractor state on the Ruby side). The parse
# path must be pre-warmed on the main Ractor before spawning (the
# require does it: FFI attaches and the autoloads resolve there —
# require/autoload cannot run inside a non-main Ractor).
# Ruby 3.0's Ractor VM aborts the whole process mid-suite (core dump,
# nondeterministic) — the pin gates to 3.1+, where Ractor runs stable.
RACTOR_SUPPORTED = defined?(Ractor) && Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("3.1.0")

# Some ffi platform variants predate ffi 1.17's Ractor support and
# raise "defined with an un-shareable Proc in a different Ractor" on
# the first FFI call inside a non-main Ractor (observed: the
# windows-arm ffi variant). Probe for it once; skip with the reason
# instead of failing — the pin stays enforcing everywhere the
# runtime's ffi actually supports Ractors.
# The probe itself spawns a Ractor — it must NOT run on the 3.0 VM
# (it would crash the process the gate exists to protect).
#
# Ruby 4.0 removed Ractor#take (#460): the join+receive API is
# Ractor#value there. Feature-probe, never assume take — the old
# probe called take unconditionally, raised NoMethodError, flipped
# RACTOR_FFI_CAPABLE false and silently skipped EVERY Ractor example
# on every 4.0 CI leg (the very ruby the production reports run).
RACTOR_VALUE = lambda do |ractor|
  ractor.respond_to?(:value) ? ractor.value : ractor.take
end

# The skip is LOUD: the probe's own failure rides the pending message
# (a silent early return is how the 4.0 gap hid for a release).
RACTOR_FFI_PROBE_ERROR = []
RACTOR_FFI_CAPABLE =
  if RACTOR_SUPPORTED
    begin
      probe = Ractor.new do
        Yeptris::FFI.yeptris_version.to_s
        true
      rescue RuntimeError => e
        e.message
      end
      result = RACTOR_VALUE.call(probe)
      if result == true
        true
      else
        RACTOR_FFI_PROBE_ERROR << result.to_s
        false
      end
    rescue StandardError => e
      RACTOR_FFI_PROBE_ERROR << "#{e.class}: #{e.message}"
      false
    end
  else
    false
  end

# The face work the Ractor children call. Methods on a module, not
# Procs: a Proc cannot cross a Ractor boundary, a shareable module can.
module Ractor460Faces
  module_function

  # The JSON tape face (lib/yeptris/json/tape.rb — Tape + Columns):
  # every column read the #460 law covers, plus per-record #value
  # (the Tape-side offs/lens/int_min readers).
  def tape_capture(src)
    t = Yeptris::JSON::Tape.parse(src)
    begin
      c = t.columns
      vals = (0...t.count).map { |i| t.value(i) }
      [t.count, t.kinds, vals,
       c.kinds_bytes, c.offs_bytes, c.lens_bytes,
       c.offs, c.lens, c.ints, c.floats, c.strs]
    ensure
      t.free
    end
  end

  # The bulk build lane (BulkBuilder -> Document#build_entries ->
  # serialize): the Psych facade (header: true rides EmitOptions) and
  # the neutral dump, plus the two merge-key verdicts.
  def dump_capture(payload, yaml_src)
    psy = Yeptris::Psych.dump(payload)
    [psy, Yeptris::YAML.dump(payload, header: true),
     Yeptris::YAML.load(yaml_src), Yeptris::Psych.safe_load(psy)]
  end

  # A JSON fixture sized so every column read has real work (50 ids).
  # Strict JSON: a "<<" member is an ordinary string key, never a YAML
  # merge.
  def tape_src
    '{"a":[1,2.5,"x",true,null],"b":{"c":false},"<<":"literal","ids":[' +
      (1..50).to_a.join(",") + "]}"
  end
end

RSpec.describe "Ractor" do
  before do
    skip "Ractor aborts the 3.0 VM (core dump); 3.1+ runs it stable" unless RACTOR_SUPPORTED
    unless RACTOR_FFI_CAPABLE
      skip "this ffi platform variant lacks Ractor support " \
           "(#{RACTOR_FFI_PROBE_ERROR.first || 'the capability probe failed'}); " \
           "ffi >= 1.17 provides it"
    end
  end

  # The windows VM intermittently wedges `take` — the #264/#504 class.
  # Round 1 of #285 parked the cross-talk example for the full raised
  # 360s cap; the #286 windows run then wedged a DIFFERENT example
  # ("produces shareable results", 120s) — the wedge hits arbitrary
  # takes, not one burst. Bound every take at 60s: on windows an
  # expiry becomes a LOUD skip (data for the #504 observational
  # ledger); everywhere else it stays a hard failure. Ruby 4.0's
  # Ractor#value rides the same bound (RACTOR_VALUE).
  def take_bounded(ractor)
    Timeout.timeout(60) { RACTOR_VALUE.call(ractor) }
  rescue Timeout::Error
    if RUBY_PLATFORM =~ /mingw|mswin/
      skip "ractor take wedged on #{RUBY_PLATFORM} (the #264/#504 class)"
    else
      raise
    end
  end

  it "parses inside a non-main Ractor" do
    r = Ractor.new do
      Yeptris::YAML.load("a: 1\nb: [x, y]\nc: {d: true}")
    end
    expect(take_bounded(r)).to eq("a" => 1, "b" => %w[x y], "c" => { "d" => true })
  end

  it "returns identical results across many parallel Ractors" do
    yaml = "defaults: &d\n  a: 1\n  b: 2\nitem:\n  <<: *d\n  x: y\n"
    expected = Yeptris::YAML.load(yaml)
    rs = 4.times.map do
      Ractor.new(yaml) { |y| d = nil; 3.times { d = Yeptris::YAML.load(y) }; d }
    end
    results = rs.map { |r| take_bounded(r) }.compact
    expect(results).to all(eq(expected))
  end

  it "produces shareable results" do
    s = Ractor.make_shareable(Yeptris::YAML.load("a: [1, {b: c}]"))
    expect(Ractor.shareable?(s)).to be(true)
    r = Ractor.new(s) { |shared| shared["a"].first + 1 }
    expect(take_bounded(r)).to eq(2)
  end

  it "parses distinct inputs in parallel without cross-talk" do
    rs = 6.times.map do |i|
      Ractor.new(i) { |n| Yeptris::YAML.load("k: v#{n}\nl: [#{n}, #{n + 1}]") }
    end
    results = rs.map { |r| take_bounded(r) }.compact
    expect(results).to eq(
      6.times.map { |n| { "k" => "v#{n}", "l" => [n, n + 1] } }
    )
  end

  # yeptris-ruby#456 family: the columns lane inside parallel Ractors.
  # The merge key refuses the marshal lane (ValueML.marshal_lane_ok?),
  # so this fixture rides load_all_columns INSIDE each Ractor — the
  # lane behind three intermittent CI failures (run 47607340219,
  # macos-15-intel: "undefined method 'read_bytes' for an instance of
  # Integer" at the column reads; run 47623105695, ubuntu: length-on-
  # nil in str_to_value from out-of-arena byteslice bounds; windows:
  # the "<<"/TAG_MERGE marker surviving as a literal key when the tag
  # bytes arrived from the wrong column). Root cause: ffi's Struct#[]
  # consults a per-layout field cache — a 256-row slot table ON the
  # class-level layout object, written UNSYNCHRONIZED (fieldName store,
  # then field store) by every Ractor sharing the class. Colliding
  # field names (a symbol-bits birthday over the 256 rows) tear under
  # parallel Ractors and a reader receives another field's StructField:
  # a size_t where a pointer was asked (the Integer), or the wrong
  # column's bytes (corrupted offsets/lengths -> the nil; corrupted
  # tags -> the surviving "<<"). The face now reads by the frozen
  # FFI::VALUE_COLUMNS_OFFSET offsets and never calls Struct#[]
  # Ractor-reachably — nothing mutable crosses a Ractor boundary; every
  # read_bytes receiver is a fresh FFI::Pointer built by get_pointer.
  # The pin: 4 parallel Ractors x 25 rounds = x100 loads, every result
  # equal to the main-Ractor answer, the applied merge included ("<<"
  # must merge, never survive as data). Against the defect this fires
  # when the process's slot collision and the scheduling align (the CI
  # legs did); with the offsets contract the lane is clean regardless
  # of both.
  it "runs the columns lane inside parallel Ractors (the #456 family pin, x100)" do
    yaml = "defaults: &d\n  a: 1\n  b: 2\nitem:\n  <<: *d\n  x: y\n"
    expected = Yeptris::ValueML.load_all_columns(yaml)
    expect(expected.first["item"]).to eq("a" => 1, "b" => 2, "x" => "y")
    rs = 4.times.map do
      Ractor.new(yaml) do |src|
        last = nil
        25.times { last = Yeptris::ValueML.load_all_columns(src) }
        last
      end
    end
    results = rs.map { |r| take_bounded(r) }.compact
    expect(results).to all(eq(expected))
  end

  # yeptris-ruby#460 — the JSON tape face (Tape + Tape::Columns), one
  # of the two faces #456's follow-up named. Its field reads rode
  # Struct#[]/[:int_min] on the class-level JsonTape layout, so any
  # Ractor parsing/reading a tape shared the cache the #456 defect
  # tears. The tape layout is armed on real boots (a ruby 3.3.12
  # process image put kinds+offs+lens+int_min in ONE cache slot —
  # reproduced there before the fix: torn :offs/:lens handed nil
  # byteslices, "force_encoding on nil"). The face now reads by the
  # frozen FFI::JSON_TAPE_OFFSET offsets; the pin runs the whole face
  # (parse, count, kinds, per-record value, all four Columns readers)
  # in 4 parallel Ractors x 25 rounds = x100, every result equal to
  # the main-Ractor answer. Strict JSON has no YAML merge: the "<<"
  # member is an ordinary string key of the tape's string column.
  # The pin also exercises handle create/free churn: MRI's process-wide
  # finalizer table desyncs when ObjectSpace finalizers are defined or
  # undefined from parallel Ractors (its first CI run aborted ruby
  # 3.4.13 with "FL_FINALIZE flag is set, but finalizers are not
  # found"), so every handle backstop is main-Ractor-only now
  # (Yeptris.define_gc_finalizer; a Ractor-created handle is
  # caller-owned and must be #free'd).
  it "runs the JSON tape columns face inside parallel Ractors (the #460 tape pin, x100)" do
    src = Ractor460Faces.tape_src
    expected = Ractor460Faces.tape_capture(src)
    expect(expected[2]).to include(1, 2.5, "x", true, nil)
    # strict JSON has no merge: "<<" is an ordinary string key here
    expect(expected[10]).to include("<<", "literal")
    rs = 4.times.map do
      Ractor.new(src) do |s|
        last = nil
        25.times { last = Ractor460Faces.tape_capture(s) }
        last
      end
    end
    results = rs.map { |r| take_bounded(r) }.compact
    expect(results).to all(eq(expected))
  end

  # yeptris-ruby#460 — the dump/build lane (the issue's "BuildEntry"
  # face). BulkBuilder packs 12-byte entries into ONE String and
  # yeptris_document_build reads that buffer in C: the BuildEntry
  # struct is never constructed or dereferenced, so the lane has no
  # Struct#[] lookup (and the frozen BUILD_ENTRY_OFFSET exists for
  # any future consumer). The struct writes the lane DID make —
  # ParseOptions/EmitOptions []= — now ride frozen offsets too, so the
  # whole load/dump lane is cache-free. The pin runs dump+load in 4
  # parallel Ractors x 25 rounds and asserts BOTH merge-key
  # directions: a real "<<" merges on load (never a literal key), and
  # a literal "<<" key dumps with the explicit !!str tag so it
  # re-loads literally (never a merge).
  it "runs the bulk build lane inside parallel Ractors (the #460 build pin, x100)" do
    payload = Ractor.make_shareable(
      { "defaults" => { "a" => 1, "b" => 2 }, "item" => { "x" => "y" },
        "<<" => "literal" }
    )
    yaml_src = "defaults: &d\n  a: 1\n  b: 2\nitem:\n  <<: *d\n  x: y\n"
    expected = Ractor460Faces.dump_capture(payload, yaml_src)
    expect(expected[0]).to include("!!str '<<'")
    expect(expected[2]).to eq("defaults" => { "a" => 1, "b" => 2 },
                              "item" => { "a" => 1, "b" => 2, "x" => "y" })
    expect(expected[3]).to eq(payload)
    rs = 4.times.map do
      Ractor.new(payload, yaml_src) do |p, y|
        last = nil
        25.times { last = Ractor460Faces.dump_capture(p, y) }
        last
      end
    end
    results = rs.map { |r| take_bounded(r) }.compact
    expect(results).to all(eq(expected))
  end
end
