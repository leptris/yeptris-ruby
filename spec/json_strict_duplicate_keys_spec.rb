# frozen_string_literal: true

# yeptris-ruby#500 — strict_duplicate_keys: opts INTO the duplicate-key
# refusal regardless of the resolved json gem's major. The default
# follows the json gem (issue #37: json >= 3 rejects, 2.x is last-wins),
# so a Ruby 3.4 process (json 2.x bundled) answered last-wins for a
# contract that refuses duplicates in its own right — RFC 8785 JCS
# (moxml/canon#389). The flag is read per call, so stubbing the constant
# models the json 2.x process exactly.

require "spec_helper"
require "stringio"

RSpec.describe "Yeptris::JSON.load strict_duplicate_keys (yeptris-ruby#500)" do
  before do
    stub_const("Yeptris::JSON::STRICT_DUPLICATE_KEYS", false)
  end

  it "follows the resolved json gem by default (json 2.x: last value wins)" do
    expect(Yeptris::JSON.load('{"a":1,"a":2}')).to eq("a" => 2)
  end

  it "refuses duplicates on request, whatever the json gem says (the String fast path)" do
    expect { Yeptris::JSON.load('{"a":1,"b":2,"a":3}', strict_duplicate_keys: true) }
      .to raise_error(Yeptris::JSON::ParseError, 'duplicate key "a" in JSON object')
    expect(Yeptris::JSON.load('{"a":1,"b":2}', strict_duplicate_keys: true)).to eq("a" => 1, "b" => 2)
  end

  it "refuses duplicates from a non-String source too (the coerced route)" do
    expect do
      Yeptris::JSON.load(StringIO.new('{"a":1,"a":2}'), strict_duplicate_keys: true)
    end.to raise_error(Yeptris::JSON::ParseError, 'duplicate key "a" in JSON object')
  end

  it "lets allow_duplicate_key win when both flags are given" do
    expect(
      Yeptris::JSON.load('{"a":1,"a":2}', allow_duplicate_key: true, strict_duplicate_keys: true),
    ).to eq("a" => 2)
  end
end
