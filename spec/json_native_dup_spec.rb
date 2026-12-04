# frozen_string_literal: true

# yeptris-ruby#445 — the native materializer's strict-duplicate-key
# verdict rides the bulk insert: rb_hash_bulk_insert is last-wins, so
# one RHASH_SIZE compare against the pairs that landed settles it in
# O(1) (json 3.1.0's own parser shape). Before, the strict route paid
# a rb_hash_aref probe on EVERY pair (0.19 ms of the 0.80 ms users-doc
# parse). The verdict must hold across every staging shape the
# materializer has: a small object (one bulk batch), an object past the
# 31-pair staging buffer (a flush, then rb_hash_aset), a duplicate that
# straddles the flush, and nested containers.

require "spec_helper"
require "json"

RSpec.describe "Yeptris::Native.load_json duplicate keys (yeptris-ruby#445)",
              if: defined?(Yeptris::Native) do
  def pairs(n, prefix: "k")
    (0...n).map { |i| %("#{prefix}#{i}":#{i}) }.join(",")
  end

  it "raises on a duplicate inside one bulk batch, naming the first repeated key" do
    expect { Yeptris::Native.load_json('{"a":1,"b":2,"a":3}', true) }
      .to raise_error(Yeptris::ParseError, 'duplicate key "a" in JSON object')
    expect { Yeptris::Native.load_json('{"x":1,"x":2,"x":3}', true) }
      .to raise_error(Yeptris::ParseError, 'duplicate key "x" in JSON object')
  end

  it "raises on a duplicate past the 31-pair staging buffer (flush + aset)" do
    src = "{" + pairs(40) + ',"k7":99}'
    expect { Yeptris::Native.load_json(src, true) }
      .to raise_error(Yeptris::ParseError, 'duplicate key "k7" in JSON object')
    # a duplicate INSIDE the flushed batch (32 pairs fit the buffer:
    # k0..k30, the repeated k5, then z0 forces the flush)
    src = "{" + pairs(31) + ',"k5":99,' + (0...20).map { |i| %("z#{i}":#{i}) }.join(",") + "}"
    expect { Yeptris::Native.load_json(src, true) }
      .to raise_error(Yeptris::ParseError, 'duplicate key "k5" in JSON object')
  end

  it "raises on a duplicate straddling the flush (first pair vs. an aset'd tail pair)" do
    src = "{" + pairs(40) + ',"k0":99}'
    expect { Yeptris::Native.load_json(src, true) }
      .to raise_error(Yeptris::ParseError, 'duplicate key "k0" in JSON object')
  end

  it "finds the duplicate in nested objects and after array-valued keys" do
    expect { Yeptris::Native.load_json('{"x":{"k":1,"k":2},"y":[{"z":1,"z":3}]}', true) }
      .to raise_error(Yeptris::ParseError, 'duplicate key "k" in JSON object')
    expect { Yeptris::Native.load_json('{"a":[1],"b":[2],"c":[3],"a":9}', true) }
      .to raise_error(Yeptris::ParseError, 'duplicate key "a" in JSON object')
  end

  it "names the first key seen twice when several repeat" do
    expect { Yeptris::Native.load_json('{"a":1,"b":1,"a":2,"b":2}', true) }
      .to raise_error(Yeptris::ParseError, 'duplicate key "a" in JSON object')
    expect { Yeptris::Native.load_json('{"b":1,"a":1,"a":2,"b":2}', true) }
      .to raise_error(Yeptris::ParseError, 'duplicate key "a" in JSON object')
  end

  it "stays last-wins with the strict flag clear, in every staging shape" do
    expect(Yeptris::Native.load_json('{"a":1,"b":2,"a":3}', false)).to eq("a" => 3, "b" => 2)
    src = "{" + pairs(40) + ',"k7":99}'
    expect(Yeptris::Native.load_json(src, false)["k7"]).to eq(99)
    expect(Yeptris::Native.load_json(src, false).keys.uniq.size).to eq(40)
    src = "{" + pairs(40) + ',"k39":99,"k2":1}'
    expect(Yeptris::Native.load_json(src, false)["k2"]).to eq(1)
  end

  it "keeps insertion order and exact contents on large objects (bulk, flush, aset)" do
    [5, 31, 32, 33, 64, 100, 1000].each do |n|
      src = "{" + pairs(n) + "}"
      expect(Yeptris::Native.load_json(src, true)).to eq(JSON.parse(src))
      expect(Yeptris::Native.load_json(src, true).keys).to eq((0...n).map { |i| "k#{i}" })
    end
  end

  it "hashes built from distinct String objects with equal content still collide (the size check)" do
    # the tape/engine cache may hand two occurrences of a key the same
    # VALUE; an escaped spelling of the same key must not slip past
    expect { Yeptris::Native.load_json('{"a":1,"\\u0061":2}', true) }
      .to raise_error(Yeptris::ParseError, /duplicate key "a" in JSON object/)
  end

  it "the strict verdict costs nothing measurable over last-wins (the users-shaped corpus)" do
    users = '{"users":[' + (1..1000).map { |i|
      %({"id":#{i},"name":"User #{i}","email":"u#{i}@e.com","created_at":"2023-01-02T10:00:00Z","profile":{"age":#{i % 50},"city":"City #{i % 100}","preferences":{"theme":"dark","notifications":false}}})
    }.join(",") + "]}"
    raise "corpus is not strict-parseable" unless Yeptris::Native.load_json(users, true)["users"].size == 1000

    measure = lambda do |strict|
      best = Float::INFINITY
      3.times { Yeptris::Native.load_json(users, strict) }
      20.times do
        t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        Yeptris::Native.load_json(users, strict)
        t1 = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        best = t1 - t0 if t1 - t0 < best
      end
      best / 1e6
    end
    strict_ms = measure.call(true)
    lax_ms = measure.call(false)
    warn format("  perf: strict %.3f ms vs last-wins %.3f ms (%.2fx)", strict_ms, lax_ms, strict_ms / lax_ms)
    # the old aref-per-pair route measured 1.31x; the size check is a
    # no-op on this corpus. Generous ceiling: the shape is the claim.
    expect(strict_ms / lax_ms).to be < 1.15
  end
end
