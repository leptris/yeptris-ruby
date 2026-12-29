# frozen_string_literal: true

require "yeptris"
require "json"

module Yeptris
  # Typed decode over the plan face (yeptris-ruby#524; the engine
  # plan-generalization issue yeptris#1947): a Ruby descriptor DSL
  # maps a class's fields to plan slots, and load builds instances
  # straight from the plan walk's typed columns — no intermediate
  # Hash/Array tree is materialized and keys outside the declared
  # fields are never allocated as Ruby objects.
  #
  #     class Order
  #       include Yeptris::Typed::Model
  #       field :id, :int
  #       field :name, :str
  #       field :total, :float, default: 0.0
  #       field :paid, :bool, default: false
  #     end
  #
  #     orders = Yeptris::Document.load(yaml, as: Order)
  #     orders = Yeptris::YAML.load(yaml, as: Order) # same decode
  #
  # A root sequence of mappings decodes to an Array of instances; a
  # single mapping decodes to one instance; an empty stream to nil.
  #
  # The field kinds the plan face expresses are :int, :float, :str and
  # :bool (integer/string/boolean accepted as aliases). Their column
  # contract (plan.h): an int slot takes an int64-tagged integer; a
  # float slot takes a float or int; a bool slot takes a bool; a str
  # slot takes any scalar as its text (`name: yes` reads "yes",
  # `name: 123` reads "123" — the plan's column contract; the
  # materialization fallback mirrors it for canonical spellings, while
  # a materialized non-string scalar carries no source text and
  # canonicalizes via to_s). A missing, null, mistyped, or
  # container-valued leaf is a null slot — the field's default when
  # declared, else nil.
  #
  # A field of any other type (e.g. :timestamp, :list, :map, a nested
  # class, :any) cannot be expressed by the plan; the whole model then
  # decodes through materialization (YAML.load + the same field
  # normalization), and the field receives the materialized Ruby value.
  # A document whose shape disagrees with the plan (e.g. a root
  # mapping, the single-record form) falls back the same way. Both
  # routes produce identical instances for the field coverage matrix
  # pinned in spec/typed_decode_spec.rb.
  module Typed
    class Error < ::Yeptris::Error; end
    # Raised when the decoded document's overall shape is not a mapping
    # or a sequence of mappings.
    class DecodeError < Error; end

    # The plan face's leaf kinds (plan.h's YEP_PLAN_* names).
    PLAN_KINDS = { int: "int", float: "float", str: "str", bool: "bool" }.freeze
    # Friendly spellings for the canonical kinds.
    TYPE_ALIASES = { integer: :int, string: :str, boolean: :bool }.freeze
    private_constant :PLAN_KINDS, :TYPE_ALIASES

    # The plan's int lane is int64 (plan.h's yeptris_plan_result_ints);
    # an integer outside it is a null slot (the object-graph route
    # normalizes it the same way).
    INT64_MIN = -(2**63)
    INT64_MAX = (2**63) - 1
    private_constant :INT64_MIN, :INT64_MAX

    UNSET = Object.new.freeze
    private_constant :UNSET

    EMPTY_FIELDS = [].freeze
    private_constant :EMPTY_FIELDS

    # One declared field: +name+ (the reader/writer), +type+ (the
    # decode kind, canonicalized), +key+ (the wire key — defaults to
    # name.to_s), +default+, +has_default+.
    Field = Struct.new(:name, :type, :key, :default, :has_default) do
      def writer
        :"#{name}="
      end
    end

    # The descriptor DSL: include it, declare fields with .field.
    module Model
      def self.included(base)
        base.extend(ClassMethods)
        base.typed_fields_init
      end

      module ClassMethods
        # @api private — reset the field table (the installed hook)
        def typed_fields_init
          @typed_fields = EMPTY_FIELDS
          @typed_descriptor = nil
        end

        # Declares one field. name: the reader/writer; type: :int,
        # :float, :str, :bool (plan-expressible) or any other type
        # (the model then decodes through the materialization route);
        # key: the wire key when it differs from the field name;
        # default: the value a null/missing slot takes.
        #
        # The field table is frozen so a Model class is shareable by
        # child Ractors (the class-ivar isolation law): the wire key
        # is frozen and a default is made shareable when it can be
        # (a plain literal is deeply frozen; an unshareable default
        # leaves the class usable on the main Ractor only).
        def field(name, type, key: nil, default: UNSET)
          name = name.to_sym
          type = TYPE_ALIASES.fetch(type, type)
          key = (key.nil? ? name.to_s : key.to_s).freeze
          if typed_fields.any? { |f| f.name == name }
            raise ArgumentError, "field #{name.inspect} is already declared on #{self}"
          end
          has_default = !default.equal?(UNSET)
          if has_default && defined?(::Ractor)
            begin
              default = ::Ractor.make_shareable(default)
            rescue StandardError
              # leave an unshareable default as given: the main Ractor
              # still decodes; the class ivar stays process-local
            end
          end

          field = Field.new(name, type, key, default, has_default).freeze
          @typed_fields = (typed_fields + [field]).freeze
          @typed_descriptor = nil
          attr_reader name unless method_defined?(name)
          attr_writer name unless method_defined?(:"#{name}=")
          name
        end

        # The declared fields, in declaration order (frozen).
        def typed_fields
          @typed_fields || EMPTY_FIELDS
        end

        # @api private — the compile-once descriptor. Cached on the
        # main Ractor; a child Ractor builds a fresh caller-owned one
        # (the #460 handle law: the cached plan's backstop lives on
        # the main Ractor only).
        def typed_descriptor
          if ::Yeptris.main_ractor?
            @typed_descriptor ||= Descriptor.new(self)
          else
            Descriptor.new(self)
          end
        end

        # @api private — positional constructor used by the decoders:
        # +values+ in typed_fields order. Writes through the generated
        # writers (no instance_variable_set, no send).
        def typed_build(values)
          obj = allocate
          fields = typed_fields
          i = 0
          while i < fields.size
            obj.public_send(fields[i].writer, values[i])
            i += 1
          end
          obj
        end
      end

      # Keyword constructor: unspecified fields take their default
      # (or nil). Unknown attribute names raise ArgumentError.
      def initialize(**attrs)
        fields = self.class.typed_fields
        unknown = attrs.keys - fields.map(&:name)
        unless unknown.empty?
          raise ArgumentError,
                "unknown attribute#{unknown.size == 1 ? '' : 's'} " \
                "#{unknown.map(&:inspect).join(', ')} for #{self.class}"
        end

        fields.each do |f|
          v = attrs.key?(f.name) ? attrs[f.name] : nil
          v = f.default if v.nil? && f.has_default
          public_send(f.writer, v)
        end
        self
      end

      # Field-wise equality: same class and identical attribute values.
      def ==(other)
        return false unless other.instance_of?(self.class)

        fields = self.class.typed_fields
        i = 0
        while i < fields.size
          name = fields[i].name
          return false unless public_send(name) == other.public_send(name)

          i += 1
        end
        true
      end
      alias eql? ==

      def hash
        h = [self.class]
        self.class.typed_fields.each { |f| h << public_send(f.name) }
        h.hash
      end

      # The declared fields as a Hash (name => value).
      def attributes
        out = {}
        self.class.typed_fields.each { |f| out[f.name] = public_send(f.name) }
        out
      end

      def inspect
        pairs = attributes.map { |k, v| "#{k}=#{v.inspect}" }.join(" ")
        "#<#{self.class.name}#{pairs.empty? ? '' : " #{pairs}"}>"
      end
    end

    # The compiled decode descriptor for one Model class: the plan for
    # the plan-expressible kinds plus the materialization route.
    class Descriptor
      attr_reader :klass, :fields

      def initialize(klass)
        @klass = klass
        @fields = klass.typed_fields
        @freed = false
        @plan = plan_expressible? ? compile_plan : nil
      end

      # Whether every declared field is a scalar plan slot (and there
      # is at least one). False means the model decodes through the
      # materialization route.
      def plan_expressible?
        !@fields.empty? && @fields.all? { |f| PLAN_KINDS.key?(f.type) }
      end

      # Releases the compiled plan (idempotent). Required for a
      # descriptor built inside a child Ractor (caller-owned there).
      def free
        return if @freed

        @freed = true
        @plan&.free
        nil
      end

      def freed?
        @freed
      end

      # The plan route: parse the DOM, walk the compiled plan in one C
      # pass, build the instances from the typed columns. Returns
      # [true, decoded] when the plan served the document; [false, nil]
      # when the document's shape disagrees with the plan (a root
      # mapping, non-sequence root) — the caller materializes.
      def decode_plan(yaml, schema = :compat_11)
        doc = ::Yeptris::Document.parse(yaml, schema: schema)
        return [true, nil] if doc.nil?

        begin
          result = doc.plan_walk(@plan)
          begin
            [true, build_from_columns(result)]
          ensure
            result.free
          end
        ensure
          doc.free
        end
      rescue ::Yeptris::Plan::Error
        [false, nil]
      end

      # The object-graph route: materialize through YAML.load and build
      # the same instances from the resolved Ruby values. Used for
      # models with a non-plan field and for shapes the plan cannot
      # walk. The row rule is the plan's (plan.h): a sequence rows its
      # mapping children (non-mapping elements skip); a single mapping
      # is one row.
      def decode_materialized(yaml, schema = :compat_11)
        value = ::Yeptris::YAML.load(yaml, schema: schema)
        case value
        when nil then nil
        when Array
          rows = []
          value.each { |row| rows << build_from_graph(row) if row.is_a?(Hash) }
          rows
        when Hash then build_from_graph(value)
        else
          raise DecodeError,
                "typed decode expects a mapping or a sequence of mappings, got #{value.class}"
        end
      end

      private

      def compile_plan
        spec = {
          "kind" => "seq",
          "children" => @fields.map do |f|
            { "name" => f.key, "kind" => PLAN_KINDS.fetch(f.type) }
          end,
        }
        ::Yeptris::Plan.compile(::JSON.generate(spec))
      end

      def build_from_columns(result)
        rows = result.rows
        return [] if rows.zero?

        fields = @fields
        cols = Array.new(fields.size)
        c = 0
        while c < fields.size
          f = fields[c]
          col = case f.type
                when :int then result.ints(c)
                when :float then result.floats(c)
                when :str then result.strs(c)
                when :bool then result.bools(c)
                end
          if f.has_default && col.include?(nil)
            d = f.default
            col = col.map { |v| v.nil? ? d : v }
          end
          cols[c] = col
          c += 1
        end

        values = Array.new(fields.size)
        Array.new(rows) do |i|
          k = 0
          while k < fields.size
            values[k] = cols[k][i]
            k += 1
          end
          @klass.typed_build(values)
        end
      end

      def build_from_graph(row)
        unless row.is_a?(Hash)
          raise DecodeError, "typed decode expects mapping rows, got #{row.class}"
        end

        fields = @fields
        values = Array.new(fields.size)
        i = 0
        while i < fields.size
          f = fields[i]
          v = normalize(f, row[f.key])
          v = f.default if v.nil? && f.has_default
          values[i] = v
          i += 1
        end
        @klass.typed_build(values)
      end

      # The object-graph route's normalization — the mirror of the
      # plan's column contract (see the Typed module docs).
      def normalize(field, value)
        return nil if value.nil?

        case field.type
        when :int
          if value.is_a?(Integer) && value >= INT64_MIN && value <= INT64_MAX
            value
          end
        when :float
          if value.is_a?(Float)
            value
          elsif value.is_a?(Integer) && value >= INT64_MIN && value <= INT64_MAX
            value.to_f
          end
        when :bool
          value if value == true || value == false
        when :str
          case value
          when String then value
          when Symbol then ":#{value}"
          when Hash, Array then nil
          else value.to_s
          end
        else
          value # a field the plan cannot express: the materialized value
        end
      end
    end

    module_function

    # Typed decode of +yaml+ (String or IO) into +as+ instances.
    # +as+ must include {Yeptris::Typed::Model}.
    #
    # When every declared field is a plan-expressible scalar slot the
    # document is parsed into the DOM and projected in one C plan
    # pass — no Hash tree, and keys outside the declared fields are
    # never allocated. A non-plan field or a shape the plan cannot
    # walk falls back to materialization with identical instances.
    def load(yaml, as:, schema: :compat_11)
      unless as.is_a?(Class) && as.ancestors.include?(Model)
        raise ArgumentError,
              "as: must be a class including Yeptris::Typed::Model, got #{as.inspect}"
      end

      src = ::Yeptris.read_input(yaml).to_s
      descriptor = as.typed_descriptor
      begin
        if descriptor.plan_expressible?
          ok, value = descriptor.decode_plan(src, schema)
          return value if ok
        end
        descriptor.decode_materialized(src, schema)
      ensure
        # a child Ractor's descriptor is caller-owned (the #460 law);
        # the main Ractor's is cached on the class
        descriptor.free unless ::Yeptris.main_ractor?
      end
    end
  end
end
