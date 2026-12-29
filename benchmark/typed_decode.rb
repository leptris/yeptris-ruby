# frozen_string_literal: true

# benchmark/typed_decode.rb — the typed-decode referee (reason issue #524).
#
# Two routes over the same wide-record YAML document:
#   - plan : Yeptris::Document.load(yaml, as: Order) — parse + one C
#            plan pass, instance built straight from the typed columns;
#            keys outside the declared fields are never allocated
#   - hash : the object-graph route — YAML.load materializes the full
#            Hash/Array tree, then the instances are built from it
#
# Alternating interleaved pairs (order flips every pair), medians of
# the per-pair ratios, and the allocation counters (GC.stat
# :total_allocated_objects) per route.
#
#   ruby benchmark/typed_decode.rb

lib = ENV["YEPTRIS_LIB_PATH"] ||
      Dir[File.expand_path("../lib/yeptris/vendor/*/libyeptris.*", __dir__)].first
if lib.nil?
  sibling = File.expand_path("../../yeptris/build-shared/src/libyeptris.dylib", __dir__)
  lib = sibling if File.exist?(sibling)
end
ENV["YEPTRIS_LIB_PATH"] = lib unless lib.nil?
$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "yeptris"

class BenchOrder
  include Yeptris::Typed::Model
  field :id, :int
  field :name, :str
  field :total, :float, default: 0.0
  field :paid, :bool, default: false
end

def wide_doc(rows, extras)
  s = +""
  rows.times do |i|
    s << "- id: #{i}\n  name: row-#{i}\n  total: #{i}.5\n  paid: #{i.even?}\n"
    extras.times { |k| s << "  f#{k}: value-#{i}-#{k}\n" }
  end
  s
end

FIXTURES = {
  "wide-30x200" => wide_doc(200, 30),
  "wide-30x2000" => wide_doc(2000, 30),
}.freeze

def graph_route(yaml)
  BenchOrder.typed_descriptor.decode_materialized(yaml)
end

def median(xs)
  s = xs.sort
  s[s.size / 2]
end

def now
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

def bench(name, yaml, pairs: 15)
  plan = -> { Yeptris::Document.load(yaml, as: BenchOrder) }
  graph = -> { graph_route(yaml) }
  # warm both routes (descriptor compile, caches)
  2.times { plan.call; graph.call }

  ratios = []
  plan_t = []
  graph_t = []
  pairs.times do |i|
    if i.even?
      t0 = now; plan.call; pt = now - t0
      t0 = now; graph.call; gt = now - t0
    else
      t0 = now; graph.call; gt = now - t0
      t0 = now; plan.call; pt = now - t0
    end
    plan_t << pt
    graph_t << gt
    ratios << pt / gt
  end

  GC.start
  a0 = GC.stat(:total_allocated_objects)
  plan_alloc = plan.call.size && (GC.stat(:total_allocated_objects) - a0)
  GC.start
  a0 = GC.stat(:total_allocated_objects)
  graph_alloc = graph.call.size && (GC.stat(:total_allocated_objects) - a0)

  r = median(ratios)
  lo, hi = ratios.minmax
  format("%-14s plan %7.2f ms  hash %7.2f ms  ratio %.2fx [%.2f..%.2f]  " \
         "allocs plan %6d / hash %6d",
         name, median(plan_t) * 1e3, median(graph_t) * 1e3, r, lo, hi,
         plan_alloc, graph_alloc)
end

FIXTURES.each do |name, yaml|
  puts bench(name, yaml)
end

# the skipped-fields evidence: the same 200-row document with and
# without 30 extra keys allocates the same on the plan route
narrow = wide_doc(200, 0)
wide = FIXTURES["wide-30x200"]
3.times { Yeptris::Document.load(narrow, as: BenchOrder); Yeptris::Document.load(wide, as: BenchOrder) }
GC.start
a0 = GC.stat(:total_allocated_objects)
Yeptris::Document.load(narrow, as: BenchOrder)
narrow_alloc = GC.stat(:total_allocated_objects) - a0
GC.start
a0 = GC.stat(:total_allocated_objects)
Yeptris::Document.load(wide, as: BenchOrder)
wide_alloc = GC.stat(:total_allocated_objects) - a0
puts format("skipped fields: narrow %d allocs, wide(+30 keys/row) %d allocs (delta %+d)",
            narrow_alloc, wide_alloc, wide_alloc - narrow_alloc)
