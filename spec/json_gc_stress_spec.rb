# frozen_string_literal: true

# yeptris-ruby#544 — the native JSON face under GC stress.
#
# The field crash (lutaml full suite, Ubuntu Ruby 3.4.13, 0.6.123.0)
# was a SIGSEGV inside `rb_gc_obj_free` reached from
# `yep_rb_gc_pause_enter -> rb_gc_disable -> gc_rest -> gc_sweep`:
# entering the pause window makes Ruby complete a pending incremental
# marking / lazy sweep, so the parse entry is a real GC point that runs
# sweep work (and arbitrary object dfrees) inside `Yeptris::JSON.load`.
# The faults that surfaced there are heap corruption of Ruby objects by
# the rest of the process (the same suite on the same Ruby shows VM-
# internal corruption after worker-Ractor specs), so the regression pin
# is a stress loop that drives the exact shape: many short-lived
# MatchData objects, a pending lazy sweep, forced allocations, a prior
# worker Ractor (which puts Ruby 3.4 in multi-ractor mode permanently),
# and native loads/dumps in every pause mode. It is bounded — seconds,
# not minutes — and must never gate on GC.stress (which re-collects on
# every allocation and takes minutes under the suite's allocation
# storm).

require "json"
require "timeout"
require "date"

RSpec.describe "native JSON load/dump under GC stress (yeptris-ruby#544)" do
  # The window's opener disables the GC outside the window's state lock
  # and publishes `open` only after rb_gc_disable() returns; a joiner
  # that arrives first must not assume the pause. These pins hold the
  # observable contract the fix rests on: GC polarity is restored, the
  # value is exact, and parallel Ractors neither wedge nor corrupt it.
  before do
    skip "the native materializer is not loaded (FFI ladder carries this run)" unless defined?(::Yeptris::Native)
  end

  def with_gc_mode(mode)
    prev = ::Yeptris::Native.gc_mode
    ::Yeptris::Native.gc_mode = mode
    yield
  ensure
    ::Yeptris::Native.gc_mode = prev if defined?(::Yeptris::Native) && prev
  end

  def gc_disabled?
    was = GC.disable
    GC.enable unless was
    was
  end

  def take_bounded(ractor, seconds)
    Timeout.timeout(seconds) { ractor.respond_to?(:value) ? ractor.value : ractor.take }
  end

  SAMPLE = %q({"name":"John Doe","age":30,"address":{"street":"123 Main St",) +
           %q("city":"Anytown","geo":{"lat":40.7128,"lng":-74.006}},) +
           %q("contactInfo":{"phoneNumber":"555-1234","email":"john@example.com"},) +
           %q("tags":["developer","musician"],"note":"caf\u00e9 \ud83c\udf89 \n\t \"q\" \\\\"}).freeze

  it "round-trips exactly while every parse entry completes a pending lazy sweep (:disable)" do
    expected = JSON.parse(SAMPLE)
    re = /(\w+)-(\d+)-(\w+)/
    with_gc_mode(:disable) do
      60.times do |i|
        # MatchData churn: a pending lazy sweep has T_MATCH slots (and
        # their lazily computed char-offset caches) to free at the next
        # gc_rest, which is the parse entry's own rb_gc_disable().
        matches = Array.new(200) do |k|
          m = re.match("abc-#{i}-#{k}-def")
          m.offset(1) if m && (k % 5).zero?
          m
        end
        matches = nil

        # A GC whose sweep is left lazy: the next rb_gc_disable() runs
        # gc_rest -> gc_sweep_rest wherever that lands (here: our load).
        GC.start(full_mark: false, immediate_sweep: false)
        Array.new(64) { |k| "churn-#{i}-#{k}" }

        expect(Yeptris::JSON.load(SAMPLE)).to eq(expected)
        expect(gc_disabled?).to be(false)
      end
    end
  end

  it "holds the round trip in every pause mode under GC.compact and allocation pressure" do
    expected = JSON.parse(SAMPLE)
    %i[disable none adaptive start].each do |mode|
      with_gc_mode(mode) do
        auto = GC.respond_to?(:auto_compact)
        prev_auto = GC.auto_compact if auto
        GC.auto_compact = true if auto
        begin
          8.times do |i|
            doc = { "i" => i, "s" => "v\u00e9-\u{1F389}", "a" => [i, i * 1.5, nil, true],
                    "h" => { "k" => "x" * (i % 40 + 1) } }
            out = Yeptris::JSON.dump(doc)
            expect(Yeptris::JSON.load(out)).to eq(doc)
            Array.new(50) { |k| "tmp-#{i}-#{k}" }
            GC.compact if GC.respond_to?(:compact) && i == 7
            expect(Yeptris::JSON.load(SAMPLE)).to eq(expected)
          end
        ensure
          GC.auto_compact = prev_auto if auto
        end
      end
    end
  ensure
    expect(gc_disabled?).to be(false)
  end

  it "keeps the C-cached class VALUEs valid across a full object move" do
    skip "GC.verify_compaction_references is unavailable" unless GC.respond_to?(:verify_compaction_references)

    # The extension caches class VALUEs in C globals (node.c: the
    # NativeNode class and its error/FFI classes; json_dump.c: the
    # Date/Time pair). They are reachable from constants, so a
    # compacting GC moves them and rewrites the constants — an
    # unregistered C copy would go stale (yeptris-ruby#544: after
    # GC.compact the NativeNode class slot held a String, so
    # TypedData_Make_Struct raised "wrong argument type String (expected
    # Class)" / SIGSEGV on every node mint). Warm both caches, force
    # every movable object to move, then use them again.
    Yeptris::Node
    native_node = Yeptris.const_defined?(:NativeNode, false)
    warm = Yeptris::JSON.dump({ "t" => Time.at(0).utc, "d" => Date.new(2026, 1, 2) })
    expect(warm).to include("2026-01-02")

    # Ruby 3.0/3.1 spell the heap-expansion keyword `double_heap`; 3.2
    # renamed it `expand_heap` (from 3.2 on the C method exposes no
    # keywords to introspection, so its parameter list is `[[:rest]]`).
    params = GC.method(:verify_compaction_references).parameters.map(&:last)
    begin
      if params.include?(:double_heap)
        GC.verify_compaction_references(double_heap: true, toward: :empty)
      else
        GC.verify_compaction_references(expand_heap: true, toward: :empty)
      end
    rescue ArgumentError
      GC.verify_compaction_references
    end

    # A fresh document after the move: a Document borrows its source
    # string's bytes, so its source must be created after the compaction.
    doc = Yeptris::Document.parse("a: 1\nb: [x, y]\n")
    root = doc.root
    if native_node
      expect(root).to be_a(Yeptris::NativeNode)
      expect(doc.root["b"].seq_at(0)).to be_a(Yeptris::NativeNode)
      expect(root["a"].to_i).to eq(1)
    end
    expect(root).not_to be_nil
    again = Yeptris::JSON.dump({ "t" => Time.at(0).utc, "d" => Date.new(2026, 1, 2) })
    expect(again).to eq(warm)
  ensure
    doc&.free
  end

  it "keeps parallel Ractor window joiners exact and leaves the GC enabled" do
    skip "Ractor is required" unless defined?(::Ractor) && ::Ractor.respond_to?(:new)
    if Gem.win_platform? && Gem::Version.new(RUBY_VERSION) < Gem::Version.new("4.1")
      skip "worker-Ractor GC hangs on Windows before Ruby 4.1"
    end

    # Load the JSON face in the main Ractor before any worker touches it.
    expect(Yeptris::JSON.load(SAMPLE)["name"]).to eq("John Doe")
    was = GC.disable
    GC.enable unless was
    expect(was).to be(false)
    with_gc_mode(:disable) do
      # First a worker Ractor so Ruby leaves single-ractor mode for good
      # (the shape of the full suite that reported the crash), then
      # parallel loaders racing for the window while the main Ractor
      # parses too — every joiner that arrives before the opener's
      # rb_gc_disable() returns runs the GC-live lane and must still
      # produce the exact value.
      probe = Ractor.new(SAMPLE) do |s|
        o = Yeptris::JSON.load(s)
        o["name"] == "John Doe" && o["tags"] == %w[developer musician] &&
          o["address"]["geo"]["lat"] == 40.7128
      end
      expect(take_bounded(probe, 30)).to be(true)
      rs = 3.times.map do
        Ractor.new(SAMPLE) do |s|
          15.times do
            o = Yeptris::JSON.load(s)
            raise "mismatch" unless o["name"] == "John Doe" && o["tags"] == %w[developer musician]
          end
          true
        end
      end
      15.times { expect(Yeptris::JSON.load(SAMPLE)).to eq(JSON.parse(SAMPLE)) }
      expect(rs.map { |r| take_bounded(r, 30) }).to all(eq(true))
    end
    expect(gc_disabled?).to be(false)
  ensure
    GC.enable
  end
end
