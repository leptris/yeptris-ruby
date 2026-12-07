# frozen_string_literal: true

require "spec_helper"

# The #466 Ractor boundary contract, pinned on every boot: the two
# handle classes that were FFI::AutoPointers (Yeptris::Plan::Plan and
# Yeptris::JSON::Descriptor::Handle) register their GC backstop through
# Yeptris.define_gc_finalizer — the MAIN Ractor only, the #460 law.
#
# Why that matters: ffi's AutoPointer calls
# ObjectSpace.define_finalizer(self, @releaser) in its CONSTRUCTOR, on
# whatever Ractor builds it (ffi-1.17.4 lib/ffi/autopointer.rb:88).
# MRI's process-wide finalizer table desynchronizes under
# parallel-Ractor define/undefine, and these two classes alone
# reproduce the #460 abort: 8 Ractors x 100 rounds of
# compile/build/walk/free with a GC between rounds kills ruby 3.4.13 at
# <internal:gc> with "[BUG] FL_FINALIZE flag is set, but finalizers are
# not found".
#
# The contract's teeth live in a CHILD process, so the suite's own
# finalizer traffic stays untouched (the ractor_boundary_463_spec
# pattern). A counting prepend on ObjectSpace turns any off-main
# define_finalizer into a raise INSIDE the Ractor — a child Ractor
# cannot write a shared counter (Ractor isolation), so the raise is the
# signal — while the main-Ractor defines are counted and must still
# happen: the law moves the backstop, it does not drop it.
RSpec.describe "Ractor boundary (#466)" do
  it "installs the handle backstop on the main Ractor only" do
    prog = <<~'RUBY'
      require "yeptris"
      $defines = []
      module MainRactorFinalizerCensus
        # Any off-main define is the #460/#466 defect: raise inside the
        # Ractor that made it (the take surfaces it as a RemoteError).
        def define_finalizer(obj, fin)
          unless ::Yeptris.main_ractor?
            raise "OFF-MAIN FINALIZER on #{obj.class} (the #460/#466 law)"
          end
          $defines << obj.class.name
          super
        end
      end
      ::ObjectSpace.singleton_class.prepend(MainRactorFinalizerCensus)

      spec = '{"kind":"seq","children":[{"name":"id","kind":"int"},' \
             '{"name":"name","kind":"str"}]}'
      leaves = ::Ractor.make_shareable(
        [{ name: "id", kind: :int }, { name: "name", kind: :str }]
      )
      json = '[{"id":1,"name":"one"},{"id":2,"name":"two"}]'
      yaml = "- id: 1\n  name: one\n- id: 2\n  name: two\n"

      # 1. the main-Ractor half: EVERY handle still installs its
      #    backstop (one per plan, one per descriptor).
      plan = Yeptris::Plan.compile(spec)
      json_desc = Yeptris::JSON::Descriptor.build(kind: :seq, children: leaves)
      yaml_desc = Yeptris::YAML::Descriptor.build(kind: :seq, children: leaves)
      classes = $defines.map { |n| n.split("::").last }
      unless classes.sort == %w[Handle Handle Plan]
        raise "main-Ractor backstops: #{$defines.inspect}"
      end
      $defines.clear
      json_desc.walk(json).to_a
      yaml_desc.walk(yaml).to_a
      plan.column_count
      [plan, json_desc, yaml_desc].each(&:free)
      ::GC.start

      # 2. the child-Ractor half: both handles built, walked and
      #    released INSIDE 4 parallel Ractors x 25 rounds, with a GC
      #    between rounds. An off-main define raises inside the Ractor.
      rs = 4.times.map do
        ::Ractor.new(spec, leaves, json, yaml) do |sp, lv, j, y|
          last = nil
          25.times do |i|
            p = Yeptris::Plan.compile(sp)
            n = p.column_count
            d = Yeptris::JSON::Descriptor.build(kind: :seq, children: lv)
            rows = d.walk(j).to_a
            d2 = Yeptris::YAML::Descriptor.build(kind: :seq, children: lv)
            yrows = d2.walk(y).to_a
            d.free
            d2.free
            p.free
            last = [n, rows, yrows, d.freed?, d2.freed?, p.freed?]
            ::GC.start if (i % 5).zero?
          end
          last
        end
      end
      answers = rs.map { |r| r.respond_to?(:value) ? r.value : r.take }
      raise "Ractor answers disagree: #{answers.inspect}" unless answers.all? { |a| a == answers.first }
      raise "the children's answers are wrong: #{answers.first.inspect}" unless answers.first == [
        2, [{ "id" => 1, "name" => "one" }, { "id" => 2, "name" => "two" }],
        [{ "id" => 1, "name" => "one" }, { "id" => 2, "name" => "two" }],
        true, true, true
      ]
      # the only main-Ractor define this phase makes is the YAML walk's
      # own Document (its backstop is main-Ractor-only too, #460); any
      # Plan/Handle entry here means a child's handle reached the table
      # — the tripwire above is the louder half of the same assertion.
      leaked = $defines.reject { |n| n == "Yeptris::Document" }
      raise "the children registered a finalizer: #{$defines.inspect}" unless leaked.empty?
      puts "OK #{classes.sort.join(',')}"
    RUBY
    lib = File.expand_path("../lib", __dir__)
    lib_path = ENV["YEPTRIS_LIB_PATH"] ||
               Dir[File.expand_path("../lib/yeptris/vendor/*/libyeptris.*", __dir__)].first
    env = { "YEPTRIS_LIB_PATH" => lib_path.to_s }
    expect(system(env, RbConfig.ruby, "-I", lib, "-e", prog)).to be(true)
  end

  # The law's static half: no handle the gem owns is an
  # FFI::AutoPointer any more — the class IS the defect's shape (a
  # constructor that defines a finalizer on any Ractor). Both handles
  # carry a plain FFI::Pointer, and the Descriptor surface is complete
  # (#free / #freed?, the idempotent release the child-Ractor contract
  # requires).
  it "owns no FFI::AutoPointer handle, and Descriptor#free completes the surface" do
    plan = ::Yeptris::Plan.compile('{"kind":"seq","children":[{"name":"id","kind":"int"}]}')
    desc = ::Yeptris::JSON::Descriptor.build(
      kind: :seq, children: [{ name: "id", kind: :int }]
    )
    begin
      expect(plan.class.ancestors).not_to include(::FFI::AutoPointer)
      expect(desc.class.ancestors).not_to include(::FFI::AutoPointer)
      expect(::Yeptris::JSON::Descriptor::Handle.ancestors)
        .not_to include(::FFI::AutoPointer)

      # the raw handles are plain pointers (AddressLike via #to_ptr)
      expect(plan.c_ptr).to be_a(::FFI::Pointer)
      expect(plan.c_ptr).not_to be_a(::FFI::AutoPointer)
      handle = desc.instance_variable_get(:@handle)
      expect(handle.to_ptr).to be_a(::FFI::Pointer)
      expect(handle.to_ptr).not_to be_a(::FFI::AutoPointer)
      expect(desc.column_count).to eq(1)

      expect(desc.freed?).to be(false)
      desc.free
      expect(desc.freed?).to be(true)
      expect { desc.free }.not_to raise_error # idempotent
    ensure
      desc.free
      plan.free
    end
  end
end
