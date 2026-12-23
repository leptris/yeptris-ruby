# frozen_string_literal: true

require "spec_helper"

# yeptris#1931 (the metanorma Ractor audit) — the rule the audit
# states, enforced by CI: a CLASS or MODULE ivar may be written only
# on the main Ractor (`Ractor::IsolationError` is the runtime answer
# everywhere else). Every other `@x ||=` / `@x =` under lib/ is an
# instance ivar on an object the calling Ractor owns — a Document,
# a Tape, a revival visitor — which Ruby's isolation rules never
# refuse (spec/ractor_spec.rb runs those faces inside Ractors).
#
# The scan walks lib/**/*.rb with a block stack and reports every
# write that sits in a singleton method body (`def self.x`, or a
# method defined under `class << self`) or directly in a class/module
# body. A report is allowed when the write line checks `main_ractor?`,
# when its enclosing method checked `main_ractor?` earlier, or when it
# is the FFI attach ladder (require-time: a non-main Ractor cannot
# require). Anything else fails, so the next audit is clean by
# construction.
RSpec.describe "class/module ivar writes (yeptris#1931)" do
  ROOT = File.expand_path("..", __dir__)
  LIB_ROOT = File.join(ROOT, "lib")
  BOOT_TIME_FILES = %w[lib/yeptris/ffi.rb].freeze

  def class_level_writes(path)
    lines = File.readlines(path)
    reports = []
    stack = [] # [indent, kind, opener_index]
    lines.each_with_index do |line, idx|
      text = line.rstrip
      indent = text.length - text.lstrip.length
      st = text.strip
      if st.match?(/\A(?:class|module)\s+/) && !st.start_with?("class <<")
        stack << [indent, :class, idx]
      elsif st.start_with?("class << self")
        stack << [indent, :singleton, idx]
      elsif st.start_with?("def self.")
        stack << [indent, :selfmeth, idx]
      elsif st.match?(/\Adef\s/)
        inside_singleton = stack.any? { |_, kind, _| kind == :singleton }
        stack << [indent, inside_singleton ? :selfmeth : :instmeth, idx]
      elsif st == "end"
        j = stack.rindex { |open, _, _| open == indent }
        stack.slice!(j..) if j
      end
      next unless text.match?(/(?<![A-Za-z_@])@[a-z_][A-Za-z0-9_]*\s*(\|\|=|=)(?!=)/)

      innermost = stack.reverse.find { |_, kind, _| %i[selfmeth instmeth].include?(kind) }
      next if innermost && innermost[1] == :instmeth

      body = innermost ? lines[innermost[2]..idx].join : ""
      reports << [path.sub("#{ROOT}/", ""), idx + 1, st, body]
    end
    reports
  end

  # `Yeptris.main_ractor?` inline, or the Psych registry's
  # `require_main_ractor!` gate (it answers the same question).
  def main_ractor_guarded?(report)
    _, _, text, body = report
    text.include?("main_ractor?") || body.include?("main_ractor?") ||
      body.include?("require_main_ractor!")
  end

  it "finds the known guarded class-level writes (the scan sees them)" do
    raw = Dir[File.join(LIB_ROOT, "**", "*.rb")].sort.flat_map { |f| class_level_writes(f) }
    rendered = raw.map { |path, line, text, _| "#{path}:#{line}: #{text}" }
    expect(rendered).to include(a_string_matching(%r{\Alib/yeptris\.rb:\d+: @debug = result if main_ractor\?}))
    expect(rendered).to include(a_string_matching(%r{\Alib/yeptris/psych\.rb:\d+: @load_tags = tags}))
    expect(rendered).to include(a_string_matching(%r{\Alib/yeptris/schema\.rb:\d+: @headroom_supported}))
  end

  it "writes no class or module ivar outside the main Ractor" do
    raw = Dir[File.join(LIB_ROOT, "**", "*.rb")].sort.flat_map { |f| class_level_writes(f) }
    disallowed = raw.reject do |path, _, _, _|
      BOOT_TIME_FILES.include?(path)
    end.reject do |report|
      main_ractor_guarded?(report)
    end
    detail = disallowed.map { |path, line, text, _| "  #{path}:#{line}: #{text}" }.join("\n")
    expect(disallowed).to be_empty,
           "class/module ivar writes that a worker Ractor could reach:\n#{detail}"
  end
end
