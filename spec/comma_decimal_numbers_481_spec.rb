# frozen_string_literal: true

require "psych" # the style oracle is STDLIB Psych, never the drop-in

# yeptris-ruby#481: the YAML emitter left comma-decimal scalars unquoted
# — "81,2" emitted plain, and the YAML 1.1 compat resolver (and psych's
# own ScalarScanner) re-read it as the Integer 812, changing both the
# value and its type.  Psych's dumper quotes these strings.
#
# The root cause sat in BulkBuilder.plain_string?: it rejected the
# underscore-only number shapes and missed the legacy comma forms of
# psych's ScalarScanner::INTEGER_LEGACY / FLOAT (decimal ints with
# ^,^ separators, floats with ^,^ in the integer part, radix prefixes
# with [_,]* separators), and the compat resolver's own loose decimal
# grammar (a separator may lead, trail or repeat).
RSpec.describe "comma-decimal number forms quote so they reload as Strings (yeptris-ruby #481)" do
  # The reporter's exact repro: 81,2 / 82,0 reloaded as 812 / 820.
  it "round-trips the reported input through YAML.dump + YAML.load" do
    d = Yeptris::YAML.dump(["81,2", "13", "82,0"])
    reloaded = Yeptris::YAML.load(d, schema: :compat_11)
    expect(reloaded).to eq(["81,2", "13", "82,0"])
    expect(reloaded.map(&:class)).to eq([String, String, String])
    expect(d).to include("'81,2'")
    expect(d).to include("'82,0'")
  end

  it "round-trips the reported input through the Psych drop-in" do
    require "yeptris/psych"
    d = Yeptris::Psych.dump(["81,2", "13", "82,0"])
    expect(d).to include("'81,2'")
    expect(d).to include("'82,0'")
    reloaded = Yeptris::YAML.load(d, schema: :compat_11)
    expect(reloaded).to eq(["81,2", "13", "82,0"])
  end

  # psych's ScalarScanner::INTEGER_LEGACY / FLOAT comma shapes, the
  # compat resolver's loose decimal grammar, and the radix-prefix
  # separator forms.
  COMMA_FORMS = [
    # decimal int / float with commas
    "81,2", "82,0", "0,41", "1,000", "12,34,56", "1,2,3", "1,23,456",
    "0,1", "01,2", "1,2.5", "1,.5", "1,0.5", "1,5.5", "1,2.3e+4",
    "0,41.5", "1,000.25", "1_0,2", "1,0_2",
    # radix prefixes with [_,]* separators
    "0x1,2", "0xF,F", "0x,F", "0x1,_", "0b1,0", "0b,1", "0b1,0,1",
    "0,10", "0,7", "0,77", "0_,7", "0,77,7",
    # the compat resolver's loose decimal grammar: a separator may
    # lead, trail or repeat (the kernel strips [,_] then parses)
    "1,", "1,,2", "1,2,", "1.2,5", "1_,2", "1,_2", "_1", "_1.2",
    "0,", "_0", "1_.2",
  ].freeze

  it "quotes every comma form and reloads it as the same String" do
    COMMA_FORMS.each do |text|
      dumped = Yeptris::YAML.dump(text)
      expect(dumped).not_to eq("#{text}\n"),
                          "#{text.inspect} dumped PLAIN: #{dumped.inspect}"
      reloaded = Yeptris::YAML.load(dumped, schema: :compat_11)
      expect(reloaded).to eq(text),
                          "#{text.inspect} reloaded as #{reloaded.inspect}"
      expect(reloaded).to be_a(String)
    end
  end

  # the issue's premise: the compat resolver itself (before the fix)
  # would type these strings as numbers — prove the quoting is the
  # only thing keeping the round-trip honest.
  it "would reshape plain (the resolver's verdict), so quoting is load-bearing" do
    %w[81,2 82,0 1,000].each do |text|
      plain = Yeptris::YAML.load(text, schema: :compat_11)
      expect(plain).not_to be_a(String),
                            "#{text.inspect} should reshape under compat_11 (got #{plain.inspect})"
    end
  end

  # psych parity: psych's visit_String single-quotes these forms (its
  # ScalarScanner tokenizes them as numbers).
  it "matches stdlib Psych.dump's single-quote choice on the comma forms" do
    %w[81,2 82,0 0,41 1,000 12,34,56 1,2.5 1,.5 0x1,2 0b1,0 0,41.5].each do |text|
      expect(Psych.dump(text)).to include("'"), "psych oracle drifted on #{text.inspect}"
      expect(Yeptris::YAML::BulkBuilder.string_style(text)).to eq(:single)
    end
  end

  # controls: the leading-0 invalid-octal family stays a String in both
  # engines (the kernel's base-8 parse rejects 8/9) — it must NOT be
  # over-quoted, and the non-number controls keep their old styles.
  it "keeps the invalid-octal and plain-word controls plain" do
    ["0,8", "0,9", "1.2.3", "hello, world", "a,b"].each do |text|
      dumped = Yeptris::YAML.dump(text)
      expect(dumped).to eq("#{text}\n"), "#{text.inspect} dumped as #{dumped.inspect}"
      expect(Yeptris::YAML.load(dumped, schema: :compat_11)).to eq(text)
    end
  end

  it "round-trips the comma forms as mapping keys too" do
    h = { "81,2" => "x", "1,000" => "y" }
    dumped = Yeptris::YAML.dump(h)
    expect(dumped).to include("'81,2'")
    expect(dumped).to include("'1,000'")
    reloaded = Yeptris::YAML.load(dumped, schema: :compat_11)
    expect(reloaded).to eq(h)
  end
end
