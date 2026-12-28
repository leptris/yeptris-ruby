# frozen_string_literal: true

# benchmark/native_node_walk.rb — the NativeNode raw-walk referee (issue #522).
#
# Two routes over the same parsed document:
#   - FFI      : Yeptris::Node (every read crosses the FFI ladder)
#   - native   : Yeptris::NativeNode (the compiled bundle's direct-ABI
#                TypedData face; Yeptris::Document#wrap_node mints it
#                when the bundle is present)
#
# Each route runs in its own child process (the route is picked at load:
# YEPTRIS_NODE_ROUTE=ffi pins the FFI route in a bundle-present process).
# The driver interleaves the pair across rounds and compares per-child
# PROCESS CPU time (CLOCK_PROCESS_CPUTIME_ID): on a shared box wall time
# measures the scheduler's mood, CPU time measures the work.
#
# Usage:
#   ruby benchmark/native_node_walk.rb                # driver: 7 rounds
#   YEPTRIS_NODE_ROUTE=ffi ruby benchmark/native_node_walk.rb --child
#
# Output: per fixture (small / large) the route medians, the [min..max]
# band, and the median ratio FFI / native.

require "json"
require "rbconfig"
$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

FIXTURES = {
  "small" => lambda do
    (1..10).map { |i| "- id: #{i}\n  name: row-#{i}\n  tags: [a, b]\n" }.join
  end,
  "large" => lambda do
    (1..2500).map do |i|
      "- id: #{i}\n  name: row-#{i}\n  tags: [alpha, beta, gamma]\n  meta:\n" \
        "    score: #{i * 1.5}\n    active: #{i.even?}\n"
    end.join
  end,
}.freeze

# Iterations per fixture: the small walk is dominated by per-call cost,
# the large one by the full-tree traversal.
ITERATIONS = { "small" => 300, "large" => 5 }.freeze

# Iterate every node of the tree: sum scalar lengths, do map lookups.
# Uses only the documented Node API (kind/value/each/each_pair/[]/
# alias_target) so both routes run the same Ruby code.
def walk(root)
  len = 0
  lookups = 0
  stack = [root]
  until stack.empty?
    node = stack.pop
    case node.kind
    when :mapping
      node.each_pair do |k, v|
        kv = k.value
        len += kv.bytesize if kv
        stack << v
      end
      idn = node["id"]
      lookups += 1
      len += idn.value.bytesize if idn && idn.value
      lookups += 1 if node["name"]
      lookups += 1 unless node["no_such_key"]
    when :sequence
      node.each { |c| stack << c }
    when :alias
      t = node.alias_target
      stack << t if t
    else
      v = node.value
      len += v.bytesize if v
    end
  end
  (len * 1_000_000) + lookups
end

def child
  require "yeptris"
  out = {}
  route = nil
  FIXTURES.each do |name, build|
    doc = Yeptris::Document.parse(build.call)
    root = doc.root
    route ||= root.instance_of?(Yeptris::NativeNode) ? "native" : "ffi"
    walk(root) # warm (caches, arena handles, the wrapper cache)
    iters = ITERATIONS.fetch(name)
    t0 = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    checksum = 0
    iters.times { checksum = walk(root) }
    t1 = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    out[name] = {
      cpu: (t1 - t0) / iters, # seconds per walk
      checksum: checksum,
      klass: root.class.name,
    }
    doc.free
  end
  puts "NODE_ROUTE=#{route}"
  puts "RESULT=#{JSON.generate(out)}"
end

def median(xs)
  s = xs.sort
  mid = s.size / 2
  s.size.odd? ? s[mid] : (s[mid - 1] + s[mid]) / 2.0
end

def driver(rounds = 7)
  here = File.expand_path(__FILE__)
  ruby = RbConfig.ruby
  lib = File.expand_path("../lib", __dir__)
  env = { "YEPTRIS_LIB_PATH" => ENV["YEPTRIS_LIB_PATH"] }.compact
  records = { "small" => { "ffi" => [], "native" => [] },
              "large" => { "ffi" => [], "native" => [] } }
  checksums = { "small" => {}, "large" => {} }
  routes = %w[ffi native]
  rounds.times do |r|
    # alternate the pair order each round (interleaved pairs)
    order = r.even? ? routes : routes.reverse
    order.each do |route|
      child_env = env.dup
      child_env["YEPTRIS_NODE_ROUTE"] = "ffi" if route == "ffi"
      out = IO.popen(child_env, [ruby, "-I", lib, here, "--child"], err: [:child, :out], &:read)
      line = out.lines.find { |l| l.start_with?("RESULT=") }
      unless line
        warn "child (#{route}) failed:\n#{out}"
        exit 1
      end
      res = JSON.parse(line.sub("RESULT=", ""))
      res.each do |fixture, data|
        records[fixture][route] << data["cpu"]
        checksums[fixture][route] ||= data["checksum"]
      end
    end
  end

  puts format("%-6s %10s %10s %8s %s", "fixture", "ffi med", "native med", "ratio", "bands (ffi | native)")
  records.each do |fixture, by_route|
    f = by_route["ffi"]
    n = by_route["native"]
    f_med = median(f)
    n_med = median(n)
    same = checksums[fixture].values.uniq.size == 1
    puts format("%-6s %10.3fms %10.3fms %7.2fx  ffi [%.3f..%.3f] native [%.3f..%.3f] checksum=%s",
                fixture, f_med * 1000, n_med * 1000, f_med / n_med,
                f.min * 1000, f.max * 1000, n.min * 1000, n.max * 1000,
                same ? "equal" : "MISMATCH #{checksums[fixture].inspect}")
  end
end

if ARGV.include?("--child")
  child
else
  driver
end
