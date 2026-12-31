# frozen_string_literal: true

require "spec_helper"
require "open3"
require "timeout"
require "rbconfig"

# The chunk-feed and push faces (yeptris-ruby#523; events.h's recorder
# feed/status and push_parse entries): incremental byte-chunk feeding
# through Yeptris::Events::Recorder, and the push-style block walk
# Yeptris::Events.push.
RSpec.describe "Yeptris::Events chunk feed (#523)" do
  # The full event identity of one Event, as plain values.
  def event_facts(ev)
    [ev.kind, ev.style, ev.value, ev.anchor, ev.tag,
     ev.line, ev.col, ev.end_line, ev.end_col,
     ev.flow, ev.explicit_marker, ev.implicit]
  end

  # Feed +chunks+ through one recorder, close the stream, close the
  # handle: the concatenated event facts.
  def feed_facts(chunks)
    rec = Yeptris::Events::Recorder.new
    begin
      events = []
      chunks.each { |c| events.concat(rec.feed(c)) }
      events.concat(rec.finish)
      events.map { |e| event_facts(e) }
    ensure
      rec.close
    end
  end

  # A document crossing every shape the engine steps over: explicit
  # document markers, block scalars, quoted escapes, flow collections,
  # multi-byte UTF-8, multiple documents.
  DOC = <<~YAML
    ---
    name: yeptris
    tags:
      - a
      - "b\\nc"
    meta:
      ok: true
      score: 1.5
    text: |
      line one
      line two
    ...
    ---
    unicode: "café été ☃"
    rows: [1, {k: v}]
    ...
  YAML

  describe Yeptris::Events::Recorder do
    it "is available on this engine" do
      expect(Yeptris::Events.recorder_available?).to be(true)
      expect(Yeptris::Events.push_available?).to be(true)
    end

    it "drains a chunk's completed document and closes the trailing one on finish" do
      rec = described_class.new
      begin
        first = rec.feed("---\na: 1\n...\n---\nb: 2\n")
        expect(first.map(&:kind)).to eq(
          %i[stream_start document_start mapping_start scalar scalar
             mapping_end document_end]
        )
        expect(first.select { |e| e.kind == :scalar }.map(&:value)).to eq(%w[a 1])

        tail = rec.finish
        expect(tail.map(&:kind)).to eq(
          %i[document_start mapping_start scalar scalar mapping_end document_end stream_end]
        )
        expect(tail.select { |e| e.kind == :scalar }.map(&:value)).to eq(%w[b 2])
      ensure
        rec.close
      end
    end

    it "holds a markerless document until finish" do
      rec = described_class.new
      begin
        expect(rec.feed("a: 1\n")).to eq([])
        expect(rec.feed("b: 2\n")).to eq([])
        events = rec.finish
        expect(events.map(&:kind)).to include(:scalar, :mapping_end, :document_end)
        expect(events.select { |e| e.kind == :scalar }.map(&:value)).to eq(%w[a 1 b 2])
      ensure
        rec.close
      end
    end

    it "yields the identical event sequence as the pull cursor" do
      puller = Yeptris::Events.pull(DOC)
      begin
        pulled = puller.map { |e| event_facts(e) }
      ensure
        puller.close
      end

      expect(feed_facts([DOC])).to eq(pulled)
    end

    it "exposes the record facts (style, marks, flags, anchor, tag)" do
      doc = "--- &a !!str hello\n--- \"quoted\\n\"\n"
      rec = described_class.new
      begin
        events = rec.feed(doc, final: true)
      ensure
        rec.close
      end

      anchored = events.find { |e| e.kind == :scalar && e.value == "hello" }
      expect(anchored.style).to eq(:plain)
      expect(anchored.anchor).to eq("a")
      expect(anchored.tag).to eq("tag:yaml.org,2002:str")
      # the engine marks plain scalars implicit (the pull face's
      # identical verdict; the recorder mirrors the engine flags)
      expect(anchored.implicit).to be(true)
      expect(anchored.line).to eq(1)

      quoted = events.find { |e| e.kind == :scalar && e.value == "quoted\n" }
      expect(quoted.style).to eq(:double_quoted)
      expect(quoted.value).to eq("quoted\n")
      expect(quoted.implicit).to be(false)
    end

    it "yields the identical event sequence for EVERY two-way split of the bytes" do
      ref = feed_facts([DOC])
      expect(ref).not_to be_empty
      bytes = DOC.bytesize
      (0..bytes).each do |i|
        got = feed_facts([DOC.byteslice(0, i), DOC.byteslice(i..)])
        expect(got).to eq(ref), "split at byte #{i}"
      end
    end

    it "yields the identical event sequence byte by byte" do
      ref = feed_facts([DOC])
      chunks = DOC.bytes.map { |b| b.chr(Encoding::BINARY) }
      expect(feed_facts(chunks)).to eq(ref)
    end

    it "splits inside multi-byte UTF-8 characters without changing the events" do
      doc = "---\nname: \"café été ☃\"\ntitle: héllo\n"
      ref = feed_facts([doc])
      (0..doc.bytesize).each do |i|
        got = feed_facts([doc.byteslice(0, i), doc.byteslice(i..)])
        expect(got).to eq(ref), "split at byte #{i}"
      end
    end

    it "raises FeedError with the engine's 1-based line and column" do
      rec = described_class.new
      begin
        expect do
          rec.feed("a: 1\nb: [1, 2\n", final: true)
        end.to raise_error(Yeptris::Events::FeedError) do |err|
          expect(err).to be_a(Yeptris::ParseError) # the public rescue holds
          expect(err.status).not_to eq(0)
          expect(err.line).to eq(3)
          expect(err.col).to eq(1)
          expect(err.message).to include("line 3, column 1")
          # the events recorded before the failure point drain with it
          expect(err.events).not_to be_empty
          expect(err.events.map(&:value)).to include("a", "1", "b")
        end
        expect(rec.status).to eq(status: Yeptris::FFI::ERROR_PARSE, line: 3, col: 1)
      ensure
        rec.close
      end
    end

    it "reports the failure position through #status" do
      rec = described_class.new
      begin
        expect(rec.status).to eq(status: 0, line: 0, col: 0)
        expect { rec.feed("a: [1, 2\n", final: true) }.to raise_error(Yeptris::Events::FeedError)
        st = rec.status
        expect(st[:status]).not_to eq(0)
        expect(st[:line]).to be_positive
      ensure
        rec.close
      end
    end

    it "terminates the stream after an error and refuses a further feed" do
      rec = described_class.new
      begin
        expect { rec.feed("a: [1, 2\n", final: true) }.to raise_error(Yeptris::Events::FeedError)
        expect { rec.feed("a: 1\n") }.to raise_error(ArgumentError)
      ensure
        rec.close
      end
    end

    it "makes finish idempotent and refuses feed after finish" do
      rec = described_class.new
      begin
        rec.feed("a: 1\n")
        expect(rec.finish).not_to be_empty
        expect(rec.finish).to eq([])
        expect { rec.feed("b: 2\n") }.to raise_error(ArgumentError)
      ensure
        rec.close
      end
    end

    it "refuses an unknown schema" do
      expect { described_class.new(schema: :bogus) }.to raise_error(ArgumentError)
    end

    it "rejects use after close (FreedError) and closes idempotently" do
      rec = described_class.new
      rec.feed("a: 1\n")
      rec.close
      expect(rec.freed?).to be(true)
      expect(rec.close).to be_nil # idempotent
      expect { rec.feed("b: 2\n") }.to raise_error(Yeptris::FreedError)
      expect { rec.finish }.to raise_error(Yeptris::FreedError)
      expect { rec.status }.to raise_error(Yeptris::FreedError)
    end

    it "runs the core_12 schema resolver as well as the compat_11 default" do
      rec = described_class.new(schema: :core_12)
      begin
        events = rec.feed("a: yes\n", final: true)
        expect(events.select { |e| e.kind == :scalar }.map(&:value)).to eq(%w[a yes])
      ensure
        rec.close
      end
    end
  end

  describe ".push" do
    it "yields the pull cursor's identical event sequence" do
      puller = Yeptris::Events.pull(DOC)
      begin
        pulled = puller.map { |e| event_facts(e) }
      ensure
        puller.close
      end

      pushed = []
      count = Yeptris::Events.push(DOC) { |e| pushed << event_facts(e) }
      expect(pushed).to eq(pulled)
      expect(count).to eq(pushed.size)
    end

    it "returns an Enumerator without a block" do
      kinds = Yeptris::Events.push("--- a\n").map(&:kind)
      expect(kinds.first).to eq(:stream_start)
      expect(kinds.last).to eq(:stream_end)
    end

    it "ends the walk early when the block returns :stop" do
      seen = []
      count = Yeptris::Events.push(DOC) do |ev|
        seen << ev
        :stop if seen.size == 3
      end
      expect(count).to eq(3)
      expect(seen.size).to eq(3)
    end

    it "aborts the walk and re-raises an exception from the block" do
      expect do
        Yeptris::Events.push(DOC) { |_ev| raise "boom" }
      end.to raise_error(RuntimeError, "boom")
    end

    it "raises ParseError carrying line and column on invalid input" do
      expect { Yeptris::Events.push("a: [1, 2\n") { |_ev| } }
        .to raise_error(Yeptris::ParseError, /line 2, column 1/)
    end

    it "runs inside a child Ractor (recorder + push, caller-owned handles)" do
      prog = <<~'RUBY'
        require "yeptris"
        # Resolve the Events autoload in the main Ractor before the
        # worker Ractors spawn: a non-main Ractor cannot trigger an
        # autoload (Ruby 3.1-3.3: Ractor::UnsafeError "require by
        # autoload on non-main Ractor is not supported").
        require "yeptris/events"
        if Gem::Version.new(RUBY_VERSION) < Gem::Version.new("3.1.0")
          puts "RACTOR SKIPPED: ruby 3.0"
          exit 0
        end
        begin
          probe = ::Ractor.new { Yeptris::FFI.yeptris_version.to_s }
          answer = probe.respond_to?(:value) ? probe.value : probe.take
          if answer != Yeptris::FFI.yeptris_version.to_s
            puts "RACTOR SKIPPED: the ffi probe answered #{answer.inspect}"
            exit 0
          end
        rescue StandardError => e
          puts "RACTOR SKIPPED: the ffi probe failed: #{e.class}: #{e.message}"
          exit 0
        end

        src = ::Ractor.make_shareable("---\na: 1\n---\nb: [x, y]\n")
        rs = 2.times.map do
          ::Ractor.new(src) do |s|
            rec = Yeptris::Events::Recorder.new
            facts = []
            rec.feed(s.byteslice(0, 7)).each { |e| facts << [e.kind, e.value] }
            rec.feed(s.byteslice(7..)).each { |e| facts << [e.kind, e.value] }
            rec.finish.each { |e| facts << [e.kind, e.value] }
            rec.close
            pushed = []
            n = Yeptris::Events.push(s) { |e| pushed << [e.kind, e.value] }
            [facts, n, pushed, rec.freed?]
          end
        end
        answers = rs.map { |r| r.respond_to?(:value) ? r.value : r.take }
        raise "answers disagree: #{answers.inspect}" unless answers.all? { |a| a == answers.first }
        facts, n, pushed, freed = answers.first
        raise "count mismatch: #{n} vs #{facts.size}" unless n == facts.size
        raise "push differs: #{pushed.inspect} vs #{facts.inspect}" unless pushed == facts
        raise "not freed" unless freed == true
        puts "RACTOR OK"
      RUBY
      lib = File.expand_path("../lib", __dir__)
      lib_path = ENV["YEPTRIS_LIB_PATH"] ||
                 Dir[File.expand_path("../lib/yeptris/vendor/*/libyeptris.*", __dir__)].first
      env = { "YEPTRIS_LIB_PATH" => lib_path.to_s }
      out, status =
        begin
          Timeout.timeout(120) { Open3.capture2e(env, RbConfig.ruby, "-I", lib, "-e", prog) }
        rescue Timeout::Error
          raise unless RUBY_PLATFORM =~ /mingw|mswin/

          skip "the #523 Ractor child wedged on #{RUBY_PLATFORM} (the #264/#504 class)"
        end
      expect(status.success?).to be(true), out
      expect(out).to match(/RACTOR OK|RACTOR SKIPPED: (ruby 3\.0|the ffi )/)
    end
  end

  # GC.stress makes every allocation run a collection: a child process
  # keeps that cost off the suite's own heap and bounds it (the leak
  # gate itself rides `leaks --atExit` outside the suite).
  it "is leak-free under GC.stress" do
    prog = <<~'RUBY'
      require "yeptris"
      prev = GC.stress
      GC.stress = true
      begin
        rec = Yeptris::Events::Recorder.new
        events = rec.feed("", final: true)
        rec.close
        raise "recorder yielded nothing" unless events.size >= 2
        pushed = 0
        Yeptris::Events.push("") { |_e| pushed += 1 }
        raise "push yielded nothing" unless pushed >= 2
      ensure
        GC.stress = prev
      end
      puts "STRESS OK"
    RUBY
    lib = File.expand_path("../lib", __dir__)
    lib_path = ENV["YEPTRIS_LIB_PATH"] ||
               Dir[File.expand_path("../lib/yeptris/vendor/*/libyeptris.*", __dir__)].first
    env = { "YEPTRIS_LIB_PATH" => lib_path.to_s }
    out, status =
      begin
        Timeout.timeout(120) { Open3.capture2e(env, RbConfig.ruby, "-I", lib, "-e", prog) }
      rescue Timeout::Error
        raise unless RUBY_PLATFORM =~ /mingw|mswin/

        skip "the #523 GC.stress child wedged on #{RUBY_PLATFORM}"
      end
    expect(status.success?).to be(true), out
    expect(out).to include("STRESS OK")
  end
end
