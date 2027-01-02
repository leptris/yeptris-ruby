# frozen_string_literal: true

# The Descriptor plan walk (yeptris#293 slice two, over the C plan
# ABI of libyeptris v0.6.3): compile a row shape once, then apply it
# to a JSON document in ONE native pass producing typed COLUMNS —
# the engine never materializes the intermediate Ruby Hash/Array
# tree (lutaml-model's hydration reads columns, not trees).
#
#     descriptor = Yeptris::JSON::Descriptor.build(
#       kind: :seq, # or :map with path: — the rows container
#       children: [
#         { name: "id", kind: :int },
#         { name: "name", kind: :str },
#       ])
#     result = descriptor.walk(json)
#     result.column("id") # => [1, 2, ...] (nil where null/missing)
#     result.to_a        # => [{ "id" => 1, "name" => "x" }, ...]
#
# Vocabulary alignment with Leptris::XML::Descriptor (the shape
# vocabulary lutaml-model shares across engines): :collection at the
# root is the rows container (the seq form), :scalar is the string
# leaf. Slice one covers rows of scalar leaves — nested plans, the
# YAML leg, and partial descriptors ride the board item
# (TODO.restructure/87).
#
# OWNERSHIP (yeptris-ruby#466, the #460 finalizer law): a descriptor
# owns ONE compiled plan behind its Handle. On the main Ractor the GC
# backstop releases it when the descriptor is dropped (#free is
# optional — the behavior the AutoPointer had); inside a child Ractor
# no finalizer is installed, because MRI's process-wide finalizer table
# desyncs under parallel-Ractor define/undefine, so the handle is
# CALLER-OWNED and #free is required there (a leak otherwise, never a
# VM abort).
class Yeptris::JSON::Descriptor
  class Error < ::Yeptris::JSON::Error; end

  # spec leaf kinds → the C column kind codes (plan.h)
  LEAF_KINDS = {
    int: 0,
    float: 1,
    str: 2,
    bool: 3,
    scalar: 2, # leptris's string-value row kind
  }.freeze
  private_constant :LEAF_KINDS

  # root forms: the rows container's shape (:collection is leptris's
  # name for a repeated-rows container)
  ROOT_KINDS = %i[seq map collection].freeze
  private_constant :ROOT_KINDS

  LEAF_SPEC_NAMES = %w[int float str bool].freeze
  private_constant :LEAF_SPEC_NAMES

  # The compiled-plan handle (engine plan.h). It is a PLAIN FFI::Pointer
  # plus the #460 GC backstop — never an FFI::AutoPointer, whose
  # constructor calls ObjectSpace.define_finalizer on WHATEVER Ractor
  # builds it (yeptris-ruby#466). MRI's process-wide finalizer table
  # desyncs under parallel-Ractor define/undefine — a later GC aborts
  # with "FL_FINALIZE flag is set, but finalizers are not found" — so
  # the backstop registers through Yeptris.define_gc_finalizer, the
  # MAIN Ractor only.
  #
  # OWNERSHIP: built on the main Ractor (the ordinary .build), the
  # handle frees itself at GC exactly as the AutoPointer did; built
  # inside a child Ractor it is CALLER-OWNED — Descriptor#free is
  # required, and a descriptor dropped without it leaks its C block (a
  # leak, never a VM abort).
  #
  # #to_ptr keeps the AddressLike convenience the AutoPointer carried:
  # the handle still crosses every FFI plan call directly.
  class Handle
    # Shared between the instance and its GC finalizer (Procs close
    # over variables by reference — the Document pattern): #free and
    # the finalizer flip the SAME flag, so no handle is freed twice.
    Freed = Struct.new(:flag)

    # @api private — minted by .compile_handle
    def initialize(ptr)
      unless ptr.is_a?(::FFI::Pointer)
        raise ArgumentError,
              "a plan FFI pointer is required — build descriptors with " \
              "Yeptris::JSON::Descriptor.build"
      end
      @ptr = ptr
      @freed = Freed.new(false)
      # #460/#466: the backstop is main-Ractor-only.
      Yeptris.define_gc_finalizer(self, self.class.finalize(ptr, @freed)) unless ptr.null?
    end

    # Pointer-only finalizer (Document's law): no Ruby objects, no
    # wrapper — a finalizer closing over the wrapper races its sweep.
    def self.finalize(ptr, freed)
      proc do
        next if freed.flag

        freed.flag = true
        ::Yeptris::FFI.yeptris_plan_free(ptr)
      end
    end

    # The raw pointer — the handle crosses the FFI plan calls directly.
    def to_ptr
      @ptr
    end

    # Releases the compiled plan. Idempotent, and safe after the
    # descriptor's walks: every walk's C result is freed on return
    # (nothing borrows the handle).
    def free
      return if @freed.flag

      @freed.flag = true
      # retire the backstop BEFORE the C free — it captures the same
      # pointer (the Document law)
      Yeptris.undefine_gc_finalizer(self)
      ::Yeptris::FFI.yeptris_plan_free(@ptr)
      nil
    end

    def freed?
      @freed.flag
    end
  end

  # +kind+: :seq (rows are the root array) or :map (rows live under
  # +path:+'s value). +path+: a String, or an Array of Strings for a
  # segmented (nested) path. +children+: the leaf columns; each row
  # is a mapping, every child names one typed column.
  def self.build(kind:, path: nil, children:)
    handle, names = compile_handle(kind, path, children)
    new(handle, names)
  end

  # The compile half of .build (shared with the YAML subclass's
  # build — ONE owner of the spec grammar). Returns the owned handle
  # and the leaf names.
  def self.compile_handle(kind, path, children)
    unless ROOT_KINDS.include?(kind)
      raise ArgumentError, "kind must be one of #{ROOT_KINDS.inspect}, got #{kind.inspect}"
    end
    unless children.is_a?(::Array) && !children.empty?
      raise ArgumentError, "children must be a non-empty Array"
    end

    leaves = children.map do |child|
      name = child[:name]
      code = LEAF_KINDS[child[:kind]]
      if code.nil?
        raise ArgumentError,
              "leaf kind must be one of #{LEAF_KINDS.keys.inspect}, got #{child[:kind].inspect}"
      end
      unless name.is_a?(::String) && !name.empty?
        raise ArgumentError, "leaf name must be a non-empty String, got #{name.inspect}"
      end

      { "name" => name, "kind" => LEAF_SPEC_NAMES[code] }
    end

    case path
    when nil then nil
    when ::String then spec_path = path
    when ::Array
      unless path.all? { |seg| seg.is_a?(::String) && !seg.empty? }
        raise ArgumentError, "path segments must be non-empty Strings"
      end
      spec_path = path
    else
      raise ArgumentError, "path must be a String or an Array of Strings"
    end

    spec = { "kind" => kind == :map ? "map" : "seq", "children" => leaves }
    spec["path"] = spec_path unless spec_path.nil?

    # the spec is strict JSON (the C compiler parses it through the
    # strict JSON DOM); compile once, the engine owns the copy
    spec_json = ::JSON.generate(spec)
    st = ::FFI::MemoryPointer.new(:int)
    raw = ::Yeptris::FFI.yeptris_plan_compile(spec_json, spec_json.bytesize, st)
    if raw.null?
      raise Error, "plan compile failed (status=#{st.read_int}): #{spec_json}"
    end

    [Handle.new(raw), leaves.map { |leaf| leaf["name"] }]
  end
  private_class_method :compile_handle

  attr_reader :names # the planned leaf names, in spec order

  # @api private — handles come from .build
  def initialize(handle, names)
    @handle = handle
    @names = names.dup.freeze
  end

  # Releases the compiled plan behind this descriptor (the ownership
  # surface the AutoPointer handle used to hide — yeptris-ruby#466).
  # Idempotent, and safe once the walks are done: every walk's C result
  # is freed before it returns, so nothing borrows the handle.
  #
  # A descriptor built on the MAIN Ractor still frees itself at GC when
  # #free is never called (the backstop the Handle registers); built
  # inside a child Ractor it is caller-owned — #free is required there,
  # or the compiled plan leaks.
  def free
    @handle.free
  end

  # Whether the compiled plan was released (by #free, or by the GC
  # backstop).
  def freed?
    @handle.freed?
  end

  # Applies the plan to +json+ (String or IO): parse the tape, one C
  # plan pass, bulk-read the typed columns. The returned PlanResult
  # is standalone Ruby (nothing borrowed from the document).
  def walk(json)
    src = ::Yeptris.read_input(json).to_s
    tape = ::Yeptris::FFI::JsonTape.new
    rc = ::Yeptris::FFI.yeptris_parse_json_tape(src, src.bytesize, tape)
    raise ::Yeptris::JSON::ParseError, ::Yeptris::FFI.last_error_message if rc != ::Yeptris::FFI::OK

    begin
      st = ::FFI::MemoryPointer.new(:int)
      raw = ::Yeptris::FFI.yeptris_tape_plan_walk(tape, @handle, st)
      if raw.null?
        raise Error,
              "plan walk failed (status=#{st.read_int}) — the document shape " \
              "disagrees with the plan"
      end

      begin
        PlanResult.read(raw, src, @names)
      ensure
        ::Yeptris::FFI.yeptris_plan_result_free(raw)
      end
    ensure
      ::Yeptris::FFI.yeptris_tape_free(tape)
    end
  end

  def column_count
    ::Yeptris::FFI.yeptris_plan_column_count(@handle)
  end

  # The eager columnar result of Descriptor#walk: typed Ruby columns
  # keyed by leaf name, plus the row-hash conveniences. Nothing here
  # borrows C memory.
  class PlanResult
    # @api private — one bulk read per column; the C result is freed
    # on return (PlanResult owns plain Ruby data)
    def self.read(raw, src, names)
      rows = ::Yeptris::FFI.yeptris_plan_result_rows(raw)
      columns = {}
      names.each_with_index do |name, c|
        kind = ::Yeptris::FFI.yeptris_plan_result_kind(raw, c)
        columns[name] = read_column(raw, c, kind, rows, src)
      end
      new(rows, names, columns)
    end

    def self.read_column(raw, c, kind, rows, src)
      return [] if rows.zero?

      nulls = ::Yeptris::FFI.yeptris_plan_result_nulls(raw, c).read_bytes(rows).unpack("C*")
      has_nulls = nulls.include?(1)
      case kind
      when 0 # int: the unpacked lane IS the column when no nulls
        ints = ::Yeptris::FFI.yeptris_plan_result_ints(raw, c).read_bytes(rows * 8)
                 .unpack("#{::Yeptris::FFI::NATIVE_I64}*")
        return ints unless has_nulls

        Array.new(rows) { |i| nulls[i] == 1 ? nil : ints[i] }
      when 1
        floats = ::Yeptris::FFI.yeptris_plan_result_floats(raw, c).read_bytes(rows * 8)
                   .unpack("#{::Yeptris::FFI::NATIVE_F64}*")
        return floats unless has_nulls

        Array.new(rows) { |i| nulls[i] == 1 ? nil : floats[i] }
      when 3 # bool: 0/1 → false/true (always maps)
        ints = ::Yeptris::FFI.yeptris_plan_result_ints(raw, c).read_bytes(rows * 8)
                 .unpack("#{::Yeptris::FFI::NATIVE_I64}*")
        Array.new(rows) { |i| nulls[i] == 1 ? nil : ints[i] == 1 }
      else # str: spans into the source, escapes decoded on the Ruby side
        offs = ::Yeptris::FFI.yeptris_plan_result_str_offs(raw, c).read_bytes(rows * 4)
                 .unpack("#{::Yeptris::FFI::NATIVE_U32}*")
        lens = ::Yeptris::FFI.yeptris_plan_result_str_lens(raw, c).read_bytes(rows * 4)
                 .unpack("#{::Yeptris::FFI::NATIVE_U32}*")
        decode = ::Yeptris::JSON.method(:decode_span)
        Array.new(rows) { |i| nulls[i] == 1 ? nil : decode.call(src, offs[i], lens[i]) }
      end
    end
    private_class_method :read_column

    # @api private — the DOM leg's read: typed lanes as above; str
    # columns materialize from the (ptr,len) views into the document
    def self.read_dom(raw, names)
      rows = ::Yeptris::FFI.yeptris_plan_result_rows(raw)
      columns = {}
      names.each_with_index do |name, c|
        kind = ::Yeptris::FFI.yeptris_plan_result_kind(raw, c)
        if kind == 2
          nulls = ::Yeptris::FFI.yeptris_plan_result_nulls(raw, c).read_bytes(rows).unpack("C*")
          base = ::FFI::Pointer.new(::Yeptris::FFI.yeptris_plan_result_strs(raw, c))
          stride = ::Yeptris::FFI::PlanStr.size
          # Ractor boundary (#463, the #456 law): the per-row (p,len)
          # read goes by the frozen offsets — never Struct#[], whose
          # per-layout field cache tears under parallel Ractors.
          soff = ::Yeptris::FFI::PLAN_STR_OFFSET
          columns[name] = Array.new(rows) do |i|
            next nil if nulls[i] == 1

            rec = base + i * stride
            rec.get_pointer(soff[:p])
               .read_bytes(::Yeptris::FFI.read_c_size_t(rec, soff[:len]))
               .force_encoding(Encoding::UTF_8)
          end
        else
          columns[name] = read_column(raw, c, kind, rows, nil)
        end
      end
      new(rows, names, columns)
    end

    def initialize(rows, names, columns)
      @rows = rows
      @names = names
      @columns = columns
    end

    def rows
      @rows
    end
    alias count rows

    # The planned leaf names, in spec order.
    def names
      @names.dup
    end

    # One typed column: an Array of rows values (nil where the leaf
    # was null, missing, or shape-mismatched).
    def column(name)
      @columns.fetch(name) { raise ArgumentError, "no planned column #{name.inspect}" }
    end

    # Row +i+ as a Hash of the planned leaves (nil out of range).
    def at(i)
      return nil if i >= @rows || i.negative?

      row = {}
      @names.each { |n| row[n] = @columns[n][i] }
      row
    end

    # Rows as Hashes — the tree-shaped convenience; column readers
    # are the allocation-lean path.
    def to_a
      Array.new(@rows) { |i| at(i) }
    end
    alias to_ruby to_a # leptris's eager-tree vocabulary

    def each_row(&block)
      return enum_for(:each_row) unless block

      @rows.times { |i| block.call(at(i)) }
    end
  end
end
