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

# The face work the #463 Ractor children call (the Ractor460Faces
# pattern: methods on a shareable module, plain values in and out).
# Each capture runs its face's WHOLE read path — the fifteen CEvent
# member reads, the Schema descriptor writes + column-header reads, the
# PlanStr per-row (p,len) reads on both consumers, the diagnostic
# drain, and the three stream-status readers.
module Ractor463Faces
  module_function

  EVENTS_SRC = "--- &a !!int 42\n--- [x, {y: z}]\n--- w\n"

  # One event's every member as plain values: kind, style, the three
  # spans, the four marks, and the three flag bits.
  def event_facts(ev)
    [ev.kind, ev.style, ev.value, ev.anchor, ev.tag, ev.line, ev.col,
     ev.end_line, ev.end_col, ev.flow, ev.explicit_marker, ev.implicit]
  end

  # The events face (lib/yeptris/events.rb): all three consumption
  # models over one stream — the single-event cursor, the bulk batch
  # (yeptris_pull_next_batch, the stride walk over the event array) and
  # iterparse — plus the pull cursor's status reader.
  def events_capture(src)
    single = nil
    puller = Yeptris::Events.pull(src)
    begin
      single = puller.map { |ev| event_facts(ev) }
    ensure
      puller.close
    end

    batched = []
    status = nil
    batcher = Yeptris::Events.pull(src)
    begin
      loop do
        batch = batcher.next_batch(3)
        break if batch.empty?

        batched.concat(batch.map { |ev| event_facts(ev) })
      end
      status = batcher.status
    ensure
      batcher.close
    end

    slices = nil
    iter = Yeptris::Events.iterparse(src)
    begin
      slices = iter.map { |slice| slice.map { |ev| event_facts(ev) } }
    ensure
      iter.close
    end
    [single, batched, status, slices]
  end

  # The schema-descriptor face (lib/yeptris/schema.rb): one descriptor
  # covering a root sequence, its element mapping and five scalar types
  # (str/int/float/bool/null) — every DescNode write and every
  # SchemaColumn write/read the lane makes. The root-sequence shape is
  # the one load_records zips into per-row hashes.
  DESC = [
    { wire_name: nil, kind: :sequence, child_index: 1, child_count: 1 }.freeze,
    { wire_name: nil, kind: :mapping, child_index: 2, child_count: 5 }.freeze,
    { wire_name: "id", kind: :scalar, type: :int }.freeze,
    { wire_name: "name", kind: :scalar, type: :str }.freeze,
    { wire_name: "score", kind: :scalar, type: :float }.freeze,
    { wire_name: "on", kind: :scalar, type: :bool }.freeze,
    { wire_name: "gap", kind: :scalar, type: :null }.freeze
  ].freeze

  SCHEMA_SRC = <<~YAML
    - id: 1
      name: alpha
      score: 1.5
      on: true
      gap: ~
    - id: 2
      name: beta
      score: 2.25
      on: false
      gap: ~
  YAML

  def schema_capture(src)
    [Yeptris::Schema.load(src, schema: :compat_11, desc: DESC),
     Yeptris::Schema.load_records(src, schema: :compat_11, desc: DESC)]
  end

  # The compiled plan crosses as its ADDRESS: the main Ractor compiles,
  # owns and frees it, and the children only read through it (read-only
  # sharing is the engine's concurrency contract). A plan can also be
  # COMPILED inside a child Ractor since #466 gave it the #460
  # finalizer law — that path has its own pin (Ractor466Faces below);
  # this borrowed-address shape is the PlanStr READ pin, and it keeps
  # the handle count inside the children at zero.
  BorrowedPlan = ::Struct.new(:addr) do
    def c_ptr
      ::FFI::Pointer.new(addr)
    end

    def column_count
      ::Yeptris::FFI.yeptris_plan_column_count(c_ptr)
    end
  end

  PLAN_SPEC = '{"kind":"seq","children":[{"name":"id","kind":"int"},' \
              '{"name":"name","kind":"str"}]}'
  PLAN_NAMES = %w[id name].freeze
  PLAN_SRC = "- id: 1\n  name: one\n- id: 2\n  name: two\n"

  # The PlanStr face on BOTH its consumers: Plan's DOM str column
  # (Plan::PlanColumns#read_str_column) and the Descriptor's DOM leg
  # (JSON::Descriptor::PlanResult.read_dom). Handles created inside the
  # Ractor are freed there (no GC backstop off the main Ractor).
  def plan_str_capture(src, plan_addr)
    plan = BorrowedPlan.new(plan_addr)
    doc = Yeptris::Document.parse(src, schema: :compat_11)
    begin
      result = Yeptris::Plan.walk_document(doc, plan)
      begin
        columns = [result.ints(0), result.strs(1), result.nulls(1), result.rows,
                   result.column_kind(0), result.column_kind(1)]
      ensure
        result.free
      end

      st = ::FFI::MemoryPointer.new(:int)
      raw = Yeptris::FFI.yeptris_document_plan_walk(doc.c_ptr, plan.c_ptr, st)
      raise "plan walk failed (status=#{st.read_int})" if raw.null?

      begin
        rows = Yeptris::JSON::Descriptor::PlanResult.read_dom(raw, PLAN_NAMES)
        dom = [rows.rows, rows.column("id"), rows.column("name"), rows.to_a]
      ensure
        Yeptris::FFI.yeptris_plan_result_free(raw)
      end
      [columns, dom]
    ensure
      doc.free
    end
  end

  # The diagnostic drain (lib/yeptris/validation.rb): the JSON Schema
  # one-shot (two diagnostics: a type fault and an additional property)
  # and the schema-family walk, every CDiagnostic member included.
  SCHEMA_BYTES = '{"type":"object","properties":{"id":{"type":"integer"},' \
                 '"name":{"type":"string"}},"additionalProperties":false}'
  BAD_INSTANCE = '{"id":"no","name":"one","extra":true}'

  def diagnostic_facts(diags)
    diags.map { |d| [d.code, d.keyword, d.path, d.detail, d.line, d.col, d.offset] }
  end

  def diagnostic_capture(bytes)
    [diagnostic_facts(Yeptris::Validation.validate_schema(bytes, SCHEMA_BYTES)),
     diagnostic_facts(Yeptris::Validation.validate_family("a: 1\na: 2\n"))]
  end

  # The stream-status readers: the pull cursor's and iterparse's status
  # out-params and the tolerant stream iterator's per-document verdict
  # (Yeptris::YAML.each_document). None of them is a struct — they read
  # plain MemoryPointers — so this pin guards the face the issue named.
  BAD_STREAM = "--- a\n--- [unclosed\n--- c\n"

  def stream_status_capture(yaml)
    pull_status = nil
    puller = Yeptris::Events.pull(yaml)
    begin
      puller.next
      pull_status = puller.status
    ensure
      puller.close
    end

    slices = []
    iter_error = nil
    iter_status = nil
    iter = Yeptris::Events.iterparse(yaml)
    begin
      loop do
        begin
          slice = iter.next
        rescue Yeptris::ParseError => e
          iter_error = e.message
          break
        end
        break if slice.nil?

        slices << slice.length
      end
      iter_status = iter.status
    ensure
      iter.close
    end

    docs = []
    Yeptris::YAML.each_document(yaml) do |doc, err|
      docs << (err ? [:error, err.message] : [doc])
    end
    [pull_status, slices, iter_error, iter_status, docs]
  end
end

# The face work the #466 Ractor children call (the Ractor460Faces
# pattern: methods on a shareable module, plain values in and out).
# Both handle classes the #460 law missed are built, USED and released
# INSIDE the caller's Ractor: Yeptris::Plan (compile, column_count)
# and the Descriptor handle on both its legs (the JSON tape walk, the
# YAML DOM walk). A handle built in a child Ractor is caller-owned —
# #free is the release — so the capture frees every one of them and
# proves the release is idempotent.
module Ractor466Faces
  module_function

  PLAN_SPEC = '{"kind":"seq","children":[{"name":"id","kind":"int"},' \
              '{"name":"name","kind":"str"}]}'

  # shareable: the children receive it as a Ractor argument
  LEAVES = Ractor.make_shareable(
    [{ name: "id", kind: :int }, { name: "name", kind: :str }]
  )

  JSON_SRC = '[{"id":1,"name":"one"},{"id":2,"name":"two"}]'
  YAML_SRC = "- id: 1\n  name: one\n- id: 2\n  name: two\n"

  def handle_capture
    plan = Yeptris::Plan.compile(PLAN_SPEC)
    count = plan.column_count

    json_desc = Yeptris::JSON::Descriptor.build(kind: :seq, children: LEAVES)
    yaml_desc = Yeptris::YAML::Descriptor.build(kind: :seq, children: LEAVES)
    json_rows = json_desc.walk(JSON_SRC).to_a
    # one compile, many walks: the handle survives a walk untouched
    reused = json_desc.walk(JSON_SRC).column("id")
    yaml_rows = yaml_desc.walk(YAML_SRC).to_a

    # caller-owned release, idempotent (the Document law)
    json_desc.free
    json_desc.free
    yaml_desc.free
    plan.free
    plan.free

    [count, json_rows, reused, yaml_rows,
     json_desc.freed?, yaml_desc.freed?, plan.freed?]
  end
end

# The face work the #538 Ractor children call (the #460 pattern): the
# TOML DOM walk and the JMESPath result-tree walk (the frozen
# JmesValue offsets, never Struct#[]). Each capture builds, uses and
# frees its own handles inside the caller's Ractor (a child-Ractor
# handle is caller-owned — the #460 finalizer law), and the Ruby-object
# search route runs JSON.dump inside the Ractor too.
module Ractor538Faces
  module_function

  TOML_SRC = "title = \"toml\"\nwhen = 1979-05-27T07:32:00Z\nnums = [1, 2.5]\n[tbl]\nk = \"v\"\n"
  JMES_SRC = '{"list":[{"a":1,"b":"x"},{"a":4,"b":"y"}],"n":-3}'

  def toml_jmes_capture(toml_src, jmes_src)
    [Yeptris::TOML.load(toml_src),
     Yeptris::JMESPath.search("list[?a > `2`].b", jmes_src),
     Yeptris::JMESPath.search("n", { "n" => 7 })]
  end
end

# The native materializer + DOM/stream face work (yeptris-ruby Ractor
# campaign). The native bundle now declares itself Ractor-safe
# (rb_ext_ractor_safe in its Init): before that, calling ANY Native
# method from a non-main Ractor raised Ractor::UnsafeError — so
# JSON.load, JSON.dump, CBOR.load and the tape column reads were
# main-Ractor-only (the tape face silently fell back to the FFI
# reads). These captures run the whole face against plain values in
# and out; the pins in the describe below run them in 4 parallel
# Ractors x 25 rounds = x100 and require every answer to equal the
# main-Ractor one.
module RactorNativeFaces
  module_function

  JSON_SRC = ('{"a":[1,2.5,"x",true,null],"b":{"c":false},"ids":[' +
              (1..50).to_a.join(",") + "]}").freeze

  def json_capture(src)
    obj = Yeptris::JSON.load(src)
    [obj, Yeptris::JSON.dump(obj), Yeptris::JSON.dump(obj, pretty: true)]
  end

  def cbor_capture(src)
    obj = Yeptris::JSON.load(src)
    bytes = Yeptris::CBOR.dump(obj)
    [bytes.bytesize, Yeptris::CBOR.load(bytes)]
  end

  def dom_capture(src)
    doc = Yeptris::Document.parse(src)
    begin
      root = doc.root
      [root["a"].value, root["b"].seq_count, doc.serialize, doc.to_ruby]
    ensure
      doc.free
    end
  end

  STREAM_SRC = "--- a\n--- b\n--- c\n"

  def stream_capture(src)
    [Yeptris::YAML.load_stream(src), Yeptris::YAML.each_document(src).to_a,
     Yeptris::YAML.dump({ "k" => "v" })]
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

  # yeptris-ruby#463 — the residual Struct#[] faces, one pin each. The
  # #456/#460 law (no Struct#[]/#[]= in a Ractor-reachable face; the
  # offsets freeze once at require and every access goes by explicit
  # offset) now covers Events' CEvent, Schema's DescNode/SchemaColumn,
  # PlanStr on both its consumers, and the diagnostic drain. Each pin
  # runs its face's whole read path in 4 parallel Ractors x 25 rounds =
  # x100 and requires every answer to equal the main-Ractor one.

  # The events face: Events::Event#initialize reads all FIFTEEN members
  # of every event handed out — the gem's highest-call-count Struct#[]
  # face before this fix (the suite's own 56 events made 840 cache
  # writes on this one layout). The capture drives all three consumption
  # models plus the pull cursor's status reader.
  it "runs the events face inside parallel Ractors (the #463 CEvent pin, x100)" do
    src = Ractor463Faces::EVENTS_SRC
    expected = Ractor463Faces.events_capture(src)
    expect(expected[0].length).to eq(17) # three documents, every framing event
    expect(expected[0].first[0]).to eq(:stream_start)
    expect(expected[0].last[0]).to eq(:stream_end)
    # the anchored, tagged scalar: every member the face reads
    expect(expected[0]).to include(
      [:scalar, :plain, "42", "a", "tag:yaml.org,2002:int", 1, 5, 1, 16, false, false, true]
    )
    # the flow collection and the explicit document marker
    expect(expected[0]).to include([:sequence_start, nil, nil, nil, nil, 2, 5, 2, 6, true, false, false])
    expect(expected[0]).to include([:document_start, nil, nil, nil, nil, 1, 1, 1, 4, false, true, false])
    expect(expected[1]).to eq(expected[0]) # the batch lane reads the same bytes
    expect(expected[2]).to eq(status: 0, line: 0, col: 0)
    expect(expected[3].map(&:length)).to eq([4, 9, 3, 1]) # one slice per document + the end

    rs = 4.times.map do
      Ractor.new(src) do |s|
        last = nil
        25.times { last = Ractor463Faces.events_capture(s) }
        last
      end
    end
    results = rs.map { |r| take_bounded(r) }.compact
    expect(results).to all(eq(expected))
  end

  # The schema-descriptor face: Schema.run WRITES every descriptor node
  # and column header and Schema.drain reads them back — []= is a cache
  # write too, so this is the one face where a parallel Ractor could
  # tear the layout for every reader of it.
  it "runs the schema descriptor face inside parallel Ractors (the #463 DescNode/SchemaColumn pin, x100)" do
    src = Ractor463Faces::SCHEMA_SRC
    expected = Ractor463Faces.schema_capture(src)
    cols = expected[0]
    expect(cols[2]).to eq([1, 2])              # id INT
    expect(cols[3]).to eq(%w[alpha beta])      # name STR
    expect(cols[4]).to eq([1.5, 2.25])         # score FLOAT
    expect(cols[5]).to eq([true, false])       # on BOOL
    expect(cols[6]).to eq([nil, nil])          # gap NULL
    expect(expected[1]).to eq(
      [{ id: 1, name: "alpha", score: 1.5, on: true, gap: nil },
       { id: 2, name: "beta", score: 2.25, on: false, gap: nil }]
    )

    rs = 4.times.map do
      Ractor.new(src) do |s|
        last = nil
        25.times { last = Ractor463Faces.schema_capture(s) }
        last
      end
    end
    results = rs.map { |r| take_bounded(r) }.compact
    expect(results).to all(eq(expected))
  end

  # The PlanStr face: the DOM leg's str columns are (p,len) views read
  # PER ROW — 5021 of them in the suite — on the class-level PlanStr
  # layout, from two consumers (Plan's str column and the Descriptor's
  # read_dom). The compiled plan rides across as its address: the main
  # Ractor owns it, so no ffi AutoPointer (and no GC finalizer) is
  # created off the main Ractor (the #460 law).
  it "runs the PlanStr face inside parallel Ractors (the #463 PlanStr pin, x100)" do
    src = Ractor463Faces::PLAN_SRC
    plan = Yeptris::Plan.compile(Ractor463Faces::PLAN_SPEC)
    begin
      addr = plan.c_ptr.address
      expected = Ractor463Faces.plan_str_capture(src, addr)
      expect(expected[0][0]).to eq([1, 2])          # Plan: the int lane
      expect(expected[0][1]).to eq(%w[one two])     # Plan: the PlanStr lane
      expect(expected[1][1]).to eq([1, 2])          # Descriptor: the int lane
      expect(expected[1][2]).to eq(%w[one two])     # Descriptor: the PlanStr lane
      expect(expected[1][3]).to eq([{ "id" => 1, "name" => "one" },
                                    { "id" => 2, "name" => "two" }])

      rs = 4.times.map do
        Ractor.new(src, addr) do |s, a|
          last = nil
          25.times { last = Ractor463Faces.plan_str_capture(s, a) }
          last
        end
      end
      results = rs.map { |r| take_bounded(r) }.compact
      expect(results).to all(eq(expected))
    ensure
      plan.free
    end
  end

  # The diagnostic drain: the fourth residual Struct#[] face the census
  # found (validation.rb read code/line/col/offset through CDiagnostic
  # and its two texts through a runtime offset_of). Two entry points —
  # the JSON Schema one-shot (two diagnostics in one report) and the
  # schema-family walk (duplicate keys).
  it "runs the validation drain inside parallel Ractors (the #463 CDiagnostic pin, x100)" do
    bytes = Ractor463Faces::BAD_INSTANCE
    expected = Ractor463Faces.diagnostic_capture(bytes)
    expect(expected[0].length).to eq(2) # a type fault + an additional property
    expect(expected[0].map(&:first)).to eq([Yeptris::FFI::DIAG_TYPE,
                                            Yeptris::FFI::DIAG_ADDITIONAL_PROPERTY])
    expect(expected[0].first[6]).to eq(7) # offset
    expect(expected[0].last[2]).to eq("")  # path
    expect(expected[1].length).to eq(1) # the family walk: the duplicate key
    expect(expected[1].first[0]).to eq(Yeptris::FFI::DIAG_DUPLICATE_KEY)
    expect(expected[1].first[1]).to eq("duplicate-key")

    rs = 4.times.map do
      Ractor.new(bytes) do |b|
        last = nil
        25.times { last = Ractor463Faces.diagnostic_capture(b) }
        last
      end
    end
    results = rs.map { |r| take_bounded(r) }.compact
    expect(results).to all(eq(expected))
  end

  # The stream-status face the issue named. There is no status STRUCT in
  # the gem: the pull cursor's, iterparse's and the tolerant stream
  # iterator's verdicts all cross through plain MemoryPointer out-params
  # (read_uint32 — no layout, no field cache). The pin holds that true
  # under parallel Ractors: a broken middle document must report the
  # SAME positions from all three readers, and the valid documents
  # before and after it must still load.
  it "reads the stream-status faces inside parallel Ractors (the #463 stream-status pin, x100)" do
    yaml = Ractor463Faces::BAD_STREAM
    expected = Ractor463Faces.stream_status_capture(yaml)
    expect(expected[0]).to eq(status: 1, line: 3, col: 1)       # pull cursor status
    expect(expected[1]).to eq([4, 2])                           # iterparse slices before the fault
    expect(expected[2]).to include("status 1 at line 2, column 1") # iterparse's raise
    expect(expected[3]).to eq(status: 1, line: 2, col: 1)       # iterparse status
    expect(expected[4]).to eq([["a"],
                               [:error, "stream document 1: parse error at line 2, column 1"],
                               ["c"]]) # each_document keeps both valid documents

    rs = 4.times.map do
      Ractor.new(yaml) do |y|
        last = nil
        25.times { last = Ractor463Faces.stream_status_capture(y) }
        last
      end
    end
    results = rs.map { |r| take_bounded(r) }.compact
    expect(results).to all(eq(expected))
  end

  # yeptris-ruby#466 — the two handles that were FFI::AutoPointers, and
  # so defined a GC finalizer on WHATEVER Ractor built them: ffi's
  # AutoPointer calls ObjectSpace.define_finalizer in its constructor
  # (autopointer.rb), with no main-Ractor guard. MRI's process-wide
  # finalizer table desyncs under parallel-Ractor define/undefine, and
  # these two classes ALONE reproduce the #460 abort — on ruby 3.4.13,
  # 8 Ractors x 100 rounds of compile/build/walk/free with a GC between
  # rounds dies at <internal:gc> with "[BUG] FL_FINALIZE flag is set,
  # but finalizers are not found". Both now own a plain FFI::Pointer and
  # register their backstop through Yeptris.define_gc_finalizer (the
  # main Ractor only); a child-Ractor handle is caller-owned, so #free
  # is required — and the new JSON::Descriptor#free completes that
  # surface. The pin builds, walks and releases BOTH handles inside 4
  # parallel Ractors x 25 rounds = x100, every answer equal to the
  # main-Ractor one, and every handle released when the round ends.
  it "builds and frees both plan handles inside parallel Ractors (the #466 pin, x100)" do
    expected = Ractor466Faces.handle_capture
    expect(expected[0]).to eq(2)                                # the compiled columns
    expect(expected[1]).to eq([{ "id" => 1, "name" => "one" }, { "id" => 2, "name" => "two" }])
    expect(expected[2]).to eq([1, 2])                           # the handle is reusable
    expect(expected[3]).to eq(expected[1])                      # the YAML leg agrees
    expect(expected[4..6]).to eq([true, true, true])             # every handle released

    rs = 4.times.map do
      Ractor.new do
        last = nil
        25.times { last = Ractor466Faces.handle_capture }
        last
      end
    end
    results = rs.map { |r| take_bounded(r) }.compact
    expect(results).to all(eq(expected))
  end

  # yeptris-ruby#538 — the TOML and JMESPath faces inside 4 parallel
  # Ractors x 25 rounds = x100: the TOML DOM walk and the JMESPath
  # result-tree walk (the frozen JMES_VALUE_OFFSET reads, never
  # Struct#[]), every handle freed in-Ractor, every answer equal to
  # the main-Ractor one. The main-Ractor capture also resolves every
  # autoload before the spawn (Ractor pre-warm law).
  it "runs the TOML and JMESPath faces inside parallel Ractors (#538, x100)" do
    unless Yeptris::TOML.available? && Yeptris::JMESPath.available?
      skip "no TOML/JMESPath in this lib"
    end

    toml_src = Ractor538Faces::TOML_SRC
    jmes_src = Ractor538Faces::JMES_SRC
    expected = Ractor538Faces.toml_jmes_capture(toml_src, jmes_src)
    expect(expected[0]).to eq(
      "title" => "toml", "when" => "1979-05-27T07:32:00Z",
      "nums" => [1, 2.5], "tbl" => { "k" => "v" }
    )
    expect(expected[1]).to eq(["y"])
    expect(expected[2]).to eq(7)

    rs = 4.times.map do
      Ractor.new(toml_src, jmes_src) do |t, j|
        last = nil
        25.times { last = Ractor538Faces.toml_jmes_capture(t, j) }
        last
      end
    end
    results = rs.map { |r| take_bounded(r) }.compact
    expect(results).to all(eq(expected))
  end

  # The main-Ractor half of the same contract — the half the fix must
  # not break: a handle built on the main Ractor STILL frees itself at
  # GC when #free is never called, #free releases eagerly, and neither
  # path double-frees. A compiled plan is a few dozen bytes, so the pin
  # asserts the behavior (freed?, and 100 handles left to GC) rather
  # than a byte delta — a double free is a SIGABRT, the loudest
  # assertion there is.
  it "keeps the main-Ractor backstop and frees eagerly (#466)" do
    plan = Yeptris::Plan.compile(Ractor466Faces::PLAN_SPEC)
    expect(plan.freed?).to be(false)
    expect(plan.column_count).to eq(2)
    plan.free
    expect(plan.freed?).to be(true)
    expect { plan.free }.not_to raise_error # idempotent

    desc = Yeptris::JSON::Descriptor.build(
      kind: :seq, children: [{ name: "id", kind: :int }, { name: "name", kind: :str }]
    )
    expect(desc.column_count).to eq(2)
    expect(desc.walk(Ractor466Faces::JSON_SRC).to_a)
      .to eq([{ "id" => 1, "name" => "one" }, { "id" => 2, "name" => "two" }])
    expect(desc.freed?).to be(false)
    desc.free
    expect(desc.freed?).to be(true)
    expect { desc.free }.not_to raise_error # idempotent
    GC.start

    # left to GC: the main-Ractor backstop frees these (no #free call)
    50.times do
      Yeptris::Plan.compile(Ractor466Faces::PLAN_SPEC)
      Yeptris::YAML::Descriptor.build(
        kind: :seq, children: [{ name: "id", kind: :int }]
      )
    end
    GC.start
  end

  # yeptris-ruby Ractor campaign — the native materializer faces. The
  # bundle declares itself Ractor-safe (rb_ext_ractor_safe in Init):
  # without it EVERY Native method raised Ractor::UnsafeError off the
  # main Ractor, so JSON.load, JSON.dump and CBOR.load failed outright
  # in Ractors and JSON::Tape's column reads fell back to the slower
  # FFI path. The captures run both native faces; 4 Ractors x 25
  # rounds = x100, every answer equal to the main-Ractor one.
  it "runs the native materializer faces inside parallel Ractors (JSON, CBOR)" do
    skip "native materializer not loaded (FFI ladder carries this run)" unless defined?(::Yeptris::Native)

    src = RactorNativeFaces::JSON_SRC
    expected_json = RactorNativeFaces.json_capture(src)
    expected_cbor = RactorNativeFaces.cbor_capture(src)
    expect(expected_json[0]).to include("a" => [1, 2.5, "x", true, nil])
    expect(expected_json[1]).to start_with('{"a":[1,2.5,"x",true,null]')
    expect(expected_cbor[1]).to eq(expected_json[0])

    rs = 4.times.map do
      Ractor.new(src) do |s|
        last = nil
        25.times { last = [RactorNativeFaces.json_capture(s), RactorNativeFaces.cbor_capture(s)] }
        last
      end
    end
    results = rs.map { |r| take_bounded(r) }.compact
    expect(results).to all(eq([expected_json, expected_cbor]))
  end

  # The DOM + stream faces: Document.parse -> node walk -> serialize ->
  # to_ruby, and YAML.load_stream / each_document / dump — all freed
  # in-Ractor (a handle built off the main Ractor is caller-owned).
  it "runs the DOM and stream faces inside parallel Ractors" do
    dom_src = "a: 1\nb: [x, y]\nc: {d: true}\n"
    expected_dom = RactorNativeFaces.dom_capture(dom_src)
    expect(expected_dom[0]).to eq("1")
    expect(expected_dom[1]).to eq(2)
    expected_stream = RactorNativeFaces.stream_capture(RactorNativeFaces::STREAM_SRC)

    rs = 4.times.map do
      Ractor.new(dom_src, RactorNativeFaces::STREAM_SRC) do |d, s|
        last = nil
        25.times { last = [RactorNativeFaces.dom_capture(d), RactorNativeFaces.stream_capture(s)] }
        last
      end
    end
    results = rs.map { |r| take_bounded(r) }.compact
    expect(results).to all(eq([expected_dom, expected_stream]))
  end

  # The Psych tag registries: mutable Hashes owned by the main Ractor.
  # A non-main Ractor may not read a class ivar holding an unshareable
  # value (Ractor::IsolationError) — the getters hand it a frozen
  # shareable snapshot instead, refreshed on main-side mutation and
  # access.
  it "exposes the Psych tag registries to Ractors as frozen snapshots" do
    Yeptris::Psych.add_tag("!ractor/tag", String)
    r = Ractor.new do
      [Yeptris::Psych.load_tags["!ractor/tag"], Yeptris::Psych.dump_tags[String],
       Yeptris::Psych.load_tags.frozen?]
    end
    expect(take_bounded(r)).to eq(["String", "!ractor/tag", true])
  ensure
    Yeptris::Psych.load_tags.delete("!ractor/tag")
    Yeptris::Psych.dump_tags.delete(String)
    Yeptris::Psych.load_tags # refresh the shareable snapshot
    Yeptris::Psych.dump_tags
  end

  it "refuses tag-registry mutation from a non-main Ractor with a clear error" do
    r = Ractor.new do
      begin
        Yeptris::Psych.add_tag("!ractor/x", String)
        :no_error
      rescue Yeptris::Error => err
        err.message
      end
    end
    expect(take_bounded(r)).to include("main Ractor")
  end

  it "answers Ractors the empty domain_types registry even with converters registered" do
    Yeptris::Psych.domain_types.clear
    r = Ractor.new do
      [Yeptris::Psych.domain_types,
       Yeptris::Psych.unsafe_load("a: 1\n")]
    end
    expect(take_bounded(r)).to eq([{}, { "a" => 1 }])

    Yeptris::Psych.add_domain_type("ractor", "thing") { |_tag, v| v }
    expect(Yeptris::Psych.domain_types).not_to be_empty
    r2 = Ractor.new do
      [Yeptris::Psych.domain_types,
       Yeptris::Psych.unsafe_load("a: 1\n")]
    end
    expect(take_bounded(r2)).to eq([{}, { "a" => 1 }])
  ensure
    Yeptris::Psych.domain_types.clear
  end

  # The remaining lazily-memoised module state: the boolean memos are
  # shareable and readable from Ractors; the write stays main-only.
  it "reads the lazy module state inside Ractors (debug?, schema headroom)" do
    expected = [Yeptris.debug?, Yeptris::Schema.headroom_supported?]
    r = Ractor.new { [Yeptris.debug?, Yeptris::Schema.headroom_supported?] }
    expect(take_bounded(r)).to eq(expected)
  end

  # The GC pause window shared by the native parse/decode/load paths:
  # rb_gc_disable/rb_gc_enable drive one process-wide flag, and parallel
  # Ractors toggling it lose updates (a balanced pair can leave GC off
  # for the whole process — the #259 symptom). Parallel native loads in
  # the :disable pause mode (the x86_64 default) must leave the main
  # Ractor's GC enabled, and a caller who had disabled GC keeps it off.
  it "leaves GC enabled after parallel native loads in the disable pause mode" do
    skip "native materializer not loaded (FFI ladder carries this run)" unless defined?(::Yeptris::Native)

    prev = ::Yeptris::Native.gc_mode
    ::Yeptris::Native.gc_mode = :disable
    was = GC.disable
    GC.enable unless was
    expect(was).to be(false) # the probe's baseline: GC on
    src = RactorNativeFaces::JSON_SRC
    rs = 4.times.map do
      Ractor.new(src) do |s|
        25.times do
          Yeptris::JSON.load(s)
          Yeptris::CBOR.load("\xA1\x61\x6B\x01")
          Yeptris::Native.load("a: [1, 2]\n", nil)
        end
        true
      end
    end
    expect(rs.map { |r| take_bounded(r) }).to all(eq(true))
    disabled = GC.disable
    GC.enable unless disabled
    expect(disabled).to be(false)

    GC.disable
    take_bounded(Ractor.new { Yeptris::CBOR.load("\xA1\x61\x6B\x01") })
    expect(GC.disable).to be(true) # a pre-disabled GC stays disabled
  ensure
    GC.enable
    ::Yeptris::Native.gc_mode = prev if defined?(prev) && prev && defined?(::Yeptris::Native)
  end

  # yeptris#1931 (the metanorma Ractor audit) — the conformance spec:
  # a non-main Ractor parses and dumps YAML end to end.
  it "parses and dumps YAML in a non-main Ractor (yeptris#1931)" do
    r = Ractor.new do
      obj = Yeptris::YAML.load("a: 1\nb: [x, z]\n")
      [obj, Yeptris::YAML.dump(obj), Yeptris::JSON.dump(obj)]
    end
    expect(take_bounded(r)).to eq([{ "a" => 1, "b" => %w[x z] },
                                   "a: 1\nb:\n- x\n- z\n",
                                   %q({"a":1,"b":["x","z"]})])
  end

  # yeptris#1931 — the audit's three flagged memos are per-object
  # state created with their owner: the readonly materialization memo
  # (Document#initialize), the tape kind caches (the tape the Ractor
  # parsed) and the revival root (ToRuby#initialize). Four parallel
  # Ractors exercise every one; the answers equal the main Ractor's.
  it "serves the readonly memo, tape kinds and revival root from Ractor-owned objects (yeptris#1931)" do
    yaml = "---\nname: &n x\nref: *n\n"
    tape_src = %q({"k":[1,2.5,"s",true,null]})
    expected_doc = Yeptris::Document.parse("a: 1").tap(&:readonly!).root.to_ruby
    tape = Yeptris::JSON::Tape.parse(tape_src)
    expected_tape = [tape.kinds, tape.columns.kinds, tape.columns.kinds_bytes.bytesize]
    tape.free
    expected_revival = Yeptris::Psych.unsafe_load(yaml)

    rs = 4.times.map do
      Ractor.new(yaml, tape_src) do |y, t_src|
        doc = nil
        t = nil
        begin
          doc = Yeptris::Document.parse("a: 1").readonly!
          t = Yeptris::JSON::Tape.parse(t_src)
          [doc.root.to_ruby, t.kinds, t.columns.kinds, t.columns.kinds_bytes.bytesize,
           Yeptris::Psych.unsafe_load(y)]
        ensure
          doc&.free
          t&.free
        end
      end
    end
    results = rs.map { |r| take_bounded(r) }
    results.each do |got|
      expect(got[0]).to eq(expected_doc)
      expect(got[1, 3]).to eq(expected_tape)
      expect(got[4]).to eq(expected_revival)
    end
  end
end
