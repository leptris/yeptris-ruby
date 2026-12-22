# frozen_string_literal: true

require "date"
require "time"
require "set"

# Self-sufficient (the #95 yaml.rb fix, same class): the standalone
# require "yeptris/psych" must register the Document/FFI machinery —
# consumers load this face directly under the drop-in.
require "yeptris"

# The Psych drop-in namespace (TODO.impl/15 phase C).
#
# `require "yeptris/psych"` loads this namespace WITHOUT touching the
# top-level Psych constant (co-existence, issue #69); the process-
# exclusive drop-in rebind is `require "yeptris/psych/drop_in"` (the
# original stdlib, if loaded first, stays reachable as
# ::Psych::ORIGINAL). Semantics follow the Psych suite: load is
# SAFE by default (Psych 5 behavior — plain data only; anything
# tagged raises), unsafe_load materializes everything the yeptris
# loader understands, and parse returns the Nodes tree over the
# document without materializing.
module Yeptris
  module Psych
    autoload :ClassLoader, "yeptris/psych/class_loader"
    autoload :ScalarScanner, "yeptris/psych/scalar_scanner"

    # The tag registries (Psych's class-level API, #95 bug 4):
    # load_tags maps a serialized tag to the Class that revives it;
    # dump_tags overrides the emitted tag for a Class. Consulted by
    # the revival visitor (custom tags) and the dumper's tag choice.
    #
    # Ractor boundary: the registries are mutable Hashes owned by the
    # main Ractor (the tag APIs mutate them in place). A non-main
    # Ractor may not read a class/module ivar holding an unshareable
    # value (Ractor::IsolationError), so the getters keep a frozen,
    # deeply-shareable snapshot in a sibling ivar: the main Ractor
    # refreshes it on every getter call and through the mutators below
    # (a direct mutation of a returned hash is picked up at the next
    # main-Ractor getter call), and a non-main Ractor reads the
    # snapshot. domain_types' values are Procs — never shareable: a
    # non-main Ractor always answers the empty registry (it cannot
    # call the main Ractor's converter procs; the revival paths keep
    # working plain-data), and the mutators below raise a clear error
    # off the main Ractor.
    SHARED_EMPTY_TAGS = {}.freeze
    class << self
      def load_tags
        return @load_tags_shared || SHARED_EMPTY_TAGS unless Yeptris.main_ractor?

        tags = (@load_tags ||= {})
        @load_tags_shared = shareable_registry(tags)
        tags
      end

      def load_tags=(tags)
        require_main_ractor!("load_tags=")
        @load_tags = tags
        @load_tags_shared = shareable_registry(tags)
      end

      def dump_tags
        return @dump_tags_shared || SHARED_EMPTY_TAGS unless Yeptris.main_ractor?

        tags = (@dump_tags ||= {})
        @dump_tags_shared = shareable_registry(tags)
        tags
      end

      def dump_tags=(tags)
        require_main_ractor!("dump_tags=")
        @dump_tags = tags
        @dump_tags_shared = shareable_registry(tags)
      end

      # The third registry (stdlib psych carries all three; the rebind
      # broke relaton/lutaml callers that wrote it — the 26x
      # undefined-method report). Keys are normalized tag strings
      # ("tag:DOMAIN:TYPE"), values are [key, block] post-processors.
      def domain_types
        return SHARED_EMPTY_TAGS unless Yeptris.main_ractor?

        @domain_types ||= {}
      end

      def domain_types=(types)
        require_main_ractor!("domain_types=")
        @domain_types = types
      end

      def add_domain_type(domain, type_tag, &block)
        require_main_ractor!("add_domain_type")
        key = ["tag", domain, type_tag].join(":")
        domain_types[key] = [key, block]
        domain_types["tag:#{type_tag}"] = [key, block]
      end

      def add_builtin_type(type_tag, &block)
        require_main_ractor!("add_builtin_type")
        key = ["tag", "yaml.org,2002", type_tag].join(":")
        domain_types[key] = [key, block]
      end

      def remove_type(type_tag)
        require_main_ractor!("remove_type")
        domain_types.delete type_tag
      end

      def add_tag(tag, klass)
        require_main_ractor!("add_tag")
        load_tags[tag] = klass.name
        dump_tags[klass] = tag
        @load_tags_shared = shareable_registry(load_tags)
        @dump_tags_shared = shareable_registry(dump_tags)
      end

      private

      def require_main_ractor!(what)
        return if Yeptris.main_ractor?

        raise Yeptris::Error,
              "Yeptris::Psych.#{what} mutates the process-wide tag registry; " \
              "call it on the main Ractor"
      end

      # A frozen, deeply-shareable copy of a tag registry for non-main
      # Ractors to read: string keys and values are frozen (classes are
      # shareable already), the Hash itself frozen. A nil registry (the
      # setter accepted nil) is the empty one.
      def shareable_registry(reg)
        return SHARED_EMPTY_TAGS if reg.nil?

        snap = {}
        reg.each do |k, v|
          sk = k.is_a?(String) && !k.frozen? ? k.dup.freeze : k
          sv = v.is_a?(String) && !v.frozen? ? v.dup.freeze : v
          snap[sk] = sv
        end
        snap.freeze
      end
    end

    # Children load via autoload declared HERE — the immediate parent
    # namespace's file (never internal requires).
    autoload :Handler, "yeptris/psych/handler"
    # Handlers (the Recorder submodule) lives in handler.rb too — its
    # own entry so referencing Psych::Handlers triggers the load
    autoload :Handlers, "yeptris/psych/handler"
    autoload :Parser, "yeptris/psych/parser"
    # #179: the located tree builder (stdlib's class, ported)
    autoload :TreeBuilder, "yeptris/psych/tree_builder"
    autoload :CoderShim, "yeptris/psych/coder_shim"
    autoload :Visitors, "yeptris/psych/visitors"
    # The typed opt-in marker for arbitrary-object dump/load
    # (TODO.restructure/23). Eager by intent: classes include it at
    # declaration time, so the autoload must resolve before any
    # object instance exists.
    autoload :Encodable, "yeptris/psych/encodable"
    class Error < StandardError; end

    # stdlib psych 5: a *foo with no matching &foo anchor
    class AnchorNotDefined < Error; end
    # Psych's exact interface (issue #32): same constructor arity,
    # same reader set (file/line/column/offset/problem/context), same
    # message shape — drop-in consumers' rescues and constructors
    # keep working after the rebind.
    class SyntaxError < Error
      attr_reader :file, :line, :column, :offset, :problem, :context

      def initialize(file = nil, line = 0, column = 0, offset = 0, problem = nil, context = nil)
        @file = file
        @line = line
        @column = column
        @offset = offset
        @problem = problem
        @context = context
        where = file ? "(#{file})" : "(<unknown>)"
        detail = context ? "#{problem} #{context}" : problem.to_s
        super("#{where}: #{detail} at line #{line} column #{column}")
      end

      # Structured lift from the C parser's message (carries
      # "line L, column C" detail).
      def self.from_parse_error(error)
        md = /\bline (\d+),? column (\d+)/.match(error.message)
        new(nil, md ? md[1].to_i : 0, md ? md[2].to_i : 0, 0, error.message)
      end
    end
    class BadAlias < Error; end
    class DisallowedClass < Error
      attr_reader :name

      def initialize(name)
        super("Tried to load unspecified class: #{name}")
        @name = name
      end
    end
    # Psych spells it Psych::AliasesError; the older name stays as an
    # alias for existing rescues.
    class AliasesError < Error; end
    AliasNotEnabled = AliasesError

    class << self
      # Psych 5: load is safe — plain data structures only. Tagged
      # nodes raise DisallowedClass unless their class is permitted
      # (Date/Time/Symbol are built in; they are plain data here).
      def load(yaml, permitted_classes: [::Date, ::Time], aliases: false,
               symbolize_names: false, fallback: nil, filename: nil, **)
        res = safe_load(yaml, permitted_classes: permitted_classes, aliases: aliases,
                        symbolize_names: symbolize_names)
        if res.nil? && !fallback.nil?
          # stdlib's fallback: answers when the stream is empty or has
          # NO documents — a document whose content IS nil still loads
          # as nil. The safe path cannot tell those two apart, so the
          # corner re-checks the count (only when a fallback rides).
          doc = ::Yeptris::Document.parse(yaml, schema: :compat_11)
          empty = doc.nil? || doc.document_count.zero?
          doc&.free
          return fallback if empty
        end
        res
      end

      # Full revival over the Nodes tree: !ruby/object, !ruby/struct,
      # !ruby/set, encode_with/init_with, alias identity. Plain-data
      # loads should use load/safe_load (the Materializer fast path).
      def unsafe_load(yaml, **)
        # #178: the marshal fast path. Nodes::Builder's tree is per-node
        # FFI (kind/tag/anchor/value + a walk per container) — the whole
        # 11 MB relaton index paid ~9.6 s there. When the document is
        # plain data (no timestamps/merge keys/tagged revivals), ONE C
        # call materializes the tree as Marshal bytes and Marshal.load
        # builds the objects in C (~1 s end to end). Construct-heavy
        # documents keep the full revival walk below, byte for byte.
        if Yeptris::FFI::MARSHAL && ::Yeptris::Psych.domain_types.empty?
          begin
            doc = ::Yeptris::Document.parse(yaml, schema: :compat_11)
            return nil if doc.nil? || doc.document_count.zero?

            root = doc.root(0)
            fast = root&.marshal_fast
            unless fast.nil?
              doc.free
              return fast
            end
            tree = Nodes::Builder.document(doc) # ownership: the tree frees
            return Visitors::ToRuby.visit(tree.children.first)
          rescue ::Yeptris::ParseError => e
            doc&.free unless doc&.freed?
            translate_parse_error(e)
          end
        end
        tree = parse(yaml)
        return nil if tree.nil?

        Visitors::ToRuby.visit(tree.children.first)
      end

      def deep_symbolize_keys(obj)
        case obj
        when Hash
          obj.each_with_object({}) do |(k, v), out|
            out[k.is_a?(String) ? k.to_sym : k] = deep_symbolize_keys(v)
          end
        when Array then obj.map { |v| deep_symbolize_keys(v) }
        else obj
        end
      end

      def safe_load(yaml, permitted_classes: [::Date, ::Time], aliases: false,
                    symbolize_names: false, **)
        # ONE read at the boundary (read_input): IO-like input must be
        # consumed once — the string rides every lane below
        source = ::Yeptris.read_input(yaml)
        begin
          res = safe_load_source(source, permitted_classes, aliases)
          res = deep_symbolize_keys(res) if symbolize_names
          res
        rescue ::Yeptris::ParseError => e
          translate_parse_error(e)
        end
      end

      # The drain-lane dispatcher (#862). The gate walk IS the facade's
      # parse cost — per-node FFI reads paid twice (check + to_ruby).
      # Two byte facts retire it for clean sources: the parser cannot
      # build an alias without a `*` byte, cannot build an explicit tag
      # without a `!` byte — and the marshal builder refuses timestamps
      # and merge keys, so its SUCCESS proves the gate could not have
      # raised: ONE C call materializes the whole graph (the same lane
      # Yeptris::YAML rides). A refusal (timestamps, merge keys, quoted
      # symbols) or a gate byte drops onto the records lane — one
      # recorder drain feeds BOTH the permission check (over the flat
      # record array, pure Ruby) and the build.
      def safe_load_source(source, permitted, aliases_enabled)
        res =
          if ::Yeptris::FFI::MARSHAL && !source.include?("*") &&
             !source.include?("!") && ValueML.marshal_lane_ok?(source)
            docs = ValueML.load_all_marshal(source, schema: :compat_11, mode: :all)
            # nil = the marshal lane refused (its refusal IS the gate
            # probe): the records lane judges. An empty stream marshals
            # as [nil] — the first document, exactly the legal-empty nil.
            docs.nil? ? records_lane(source, permitted, aliases_enabled)
                      : (docs.empty? ? nil : docs.first)
          else
            records_lane(source, permitted, aliases_enabled)
          end
        # The Unicode re-tag (#135) provably does nothing for an
        # ASCII-only source: no scalar can carry a non-ASCII byte, so
        # no BINARY string can pass the valid-UTF-8 probe — the whole
        # result-tree walk is skipped.
        return res if res.nil? || source.ascii_only?

        force_utf8_scalars(res)
      end

      # The gated lane: ONE recorder drain, the permission check over
      # the flat record array (no per-node FFI), then the record stack
      # machine builds the graph — the same Materializer the direct
      # surface rides.
      def records_lane(source, permitted, aliases_enabled)
        flat, arena = ::Yeptris::Materializer.drain(source, schema: :compat_11)
        check_records(flat, arena, permitted, aliases_enabled)
        docs = ::Yeptris::Materializer.new.materialize_records(flat, arena)
        docs.empty? ? nil : docs.first
      end

      # A YAML stream is a Unicode character stream: stdlib psych tags
      # non-ASCII scalars UTF-8 even when the input String is BINARY
      # (#135). ASCII-only values keep their (binary) encoding — a
      # re-tag would be observable there and stdlib does not either.
      def force_utf8_scalars(obj)
        case obj
        when ::String
          # valid_encoding? on an ASCII-8BIT string is ALWAYS true
          # (it is bytes) — the discriminator is whether the bytes
          # READ as UTF-8: #135's case (UTF-8 scalars the C side
          # materialized as BINARY) re-tags; DECODED !binary bytes
          # that are not UTF-8 stay BINARY (#168). Binary content that
          # happens to be valid UTF-8 re-tags — noted divergence from
          # stdlib, which keeps BINARY; real payloads (zips, bodies)
          # never are.
          if obj.encoding == ::Encoding::ASCII_8BIT && !obj.ascii_only?
            probe = obj.dup.force_encoding(::Encoding::UTF_8)
            obj.force_encoding(::Encoding::UTF_8) if probe.valid_encoding?
          end
          obj
        when ::Hash
          obj.each { |k, v| force_utf8_scalars(k); force_utf8_scalars(v) }
        when ::Array
          obj.each { |v| force_utf8_scalars(v) }
        else
          obj
        end
      end

      # stdlib's file-level faces (#135): BOM-tolerant UTF-8 reads with
      # the fallback contract (load_file path, fallback: false default).
      def load_file(path, fallback: false, **kwargs)
        File.open(path, "r:bom|utf-8") { |f| load(f, **kwargs) }
      rescue Errno::ENOENT
        raise unless fallback

        false
      end

      def safe_load_file(path, fallback: false, **kwargs)
        File.open(path, "r:bom|utf-8") { |f| safe_load(f, **kwargs) }
      rescue Errno::ENOENT
        raise unless fallback

        false
      end

      def unsafe_load_file(path, fallback: false, **kwargs)
        File.open(path, "r:bom|utf-8") { |f| unsafe_load(f, **kwargs) }
      rescue Errno::ENOENT
        raise unless fallback

        false
      end

      def parse_file(path, **kwargs)
        File.open(path, "r:bom|utf-8") { |f| parse(f, **kwargs) }
      end



      # stdlib's deprecated safe/dump split — same output here (every
      # value this loader produces is safe data)
      def safe_dump(obj, io = nil, options = {})
        ::Yeptris::Psych.dump(obj, io, options)
      end

      # stdlib's load_stream (yeptris#881): every document of the
      # stream, in order — the block form yields each loaded document.
      # The engine's stream parse drives the boundaries (--- / ... /
      # implicit documents after a ...); empty documents are nil
      # elements, exactly what stdlib yields.
      #
      # errors: :raise (default) re-raises a bad document as stdlib's
      # family — Psych::SyntaxError (parse() translates the same way).
      # errors: :collect never raises for a bad document: the stream
      # re-walks at marker boundaries (Yeptris::YAML._stream_slices)
      # through this face's own DOM materialization, and the bad
      # document's position carries the SyntaxError marker.
      def load_stream(yaml, errors: :raise, **kwargs, &block)
        unless %i[raise collect].include?(errors)
          raise ArgumentError, "errors: must be :raise or :collect (got #{errors.inspect})"
        end

        # once, up front: the collect fallback re-parses this text and
        # an IO input would already be at EOF by then
        yaml = ::Yeptris.read_input(yaml).to_s
        docs =
          begin
            # materialize each document's root directly — the stream
            # children share one C document, so their handles would all
            # resolve to the first document's tree. stdlib's block form
            # yields each loaded document's object (#179 round 4).
            doc = ::Yeptris::Document.parse(yaml, schema: :compat_11)
            if doc.nil?
              # the legal empty stream: stdlib answers a stream object
              # with no children; the array face answers []
              []
            else
              begin
                (0...doc.document_count).map { |i| doc.root(i).to_ruby }
              ensure
                doc.free
              end
            end
          rescue ::Yeptris::ParseError => e
            # stdlib's family for a bad document (parse() translates
            # the same way); in collect mode the bad document's
            # position carries the SyntaxError marker instead
            raise SyntaxError.from_parse_error(e) if errors != :collect

            _collect_stream(yaml)
          end
        docs.each { |d| block.call(d) } if block
        docs
      end

      # The errors: :collect fallback: parse the marker-boundary
      # slices through this face's own DOM materialization; a failed
      # slice's position carries the SyntaxError marker.
      def _collect_stream(yaml)
        results = []
        ::Yeptris::YAML._stream_slices(yaml).each do |slice|
          begin
            doc = ::Yeptris::Document.parse(slice, schema: :compat_11)
            next if doc.nil?

            begin
              (0...doc.document_count).each { |i| results << doc.root(i).to_ruby }
            ensure
              doc.free
            end
          rescue ::Yeptris::ParseError => e
            results << SyntaxError.from_parse_error(e)
          end
        end
        results
      end

      # safe_load_stream: stdlib's surface — the stream form of
      # safe_load. Our load_stream is already safe-by-default
      # (Psych 5 semantics), so this is the yielding wrapper.
      def safe_load_stream(yaml, **kwargs, &block)
        load_stream(yaml, **kwargs, &block)
      end

      # The first document's node tree (no Ruby materialization).
      def translate_parse_error(e)
        # yeptris rejects *foo without &foo (the DOM parse at parse
        # time; the record walk at resolution — the SAME "undefined
        # anchor" phrase) — surface it as stdlib's class so consumers'
        # rescues keep working
        raise AnchorNotDefined, e.message if e.message.include?("undefined anchor")

        raise SyntaxError.from_parse_error(e)
      end

      def parse(yaml)
        doc = Yeptris::Document.parse(yaml, schema: :compat_11)
        return nil if doc.nil? || doc.document_count.zero?

        Nodes::Builder.document(doc)
      rescue Yeptris::ParseError => e
        raise SyntaxError.from_parse_error(e)
      end

      def parse_stream(yaml, &block)
        # stdlib yields each document to a block if one was given (and
        # the stream it returns holds the same children either way).
        # #182: the wrapper is the sole owner of the C memory — the
        # stream merely REFERENCES it; the wrapper's own finalizer
        # handles GC-free. (The block-yielding form is tracked under
        # #179: the current implementation materializes eagerly; the
        # block is only honored as a no-op convenience.)
        doc = Yeptris::Document.parse(yaml, schema: :compat_11)
        return nil if doc.nil? || doc.document_count.zero?

        stream = Nodes::Stream.new
        (0...doc.document_count).each do |i|
          child = Nodes::Builder.document_stream_child(doc, i)
          stream.children << child
          block.call(child) if block # stdlib's yielding form (#179 round 4)
        end
        # ownership: the DOCUMENT wrapper is the sole owner — its own
        # finalizer (pointer-only closure) frees the C memory; the
        # stream merely references it. A tree-side finalizer closing
        # over the wrapper raced the wrapper's sweep (#182's abort).
        stream.owner = doc
        stream
      rescue Yeptris::ParseError => e
        raise SyntaxError.from_parse_error(e)
      ensure
        # the returned stream OWNS the doc's lifetime (its free delegates
        # to the owner); only free here when the stream wasn't built
        doc&.free if doc && !stream
      end

      # Arbitrary object graphs through the YAMLTree visitor
      # (anchors, !ruby/ tags); plain data rides the fast builder.
      # options reach the engine's emitter: :line_width is psych's
      # fold-column knob — 0/nil rides the engine default (80; with the
      # engine's #1257 flip, block plain/single-quoted scalars fold
      # there too, matching stdlib Psych's stored-file bytes), a
      # negative value is the unwrap (the engine clamps it to
      # never-fold), :canonical switches the fixed form; :indentation
      # is accepted for Psych parity (the engine's YAML emitter has no
      # indentation knob). The audit round-2 finding — width accepted
      # and discarded — is closed here and in YAMLTree.create.
      def dump(obj, io = nil, options = {})
        # stdlib's Object#to_yaml calls Psych.dump(self, options) —
        # the options hash lands in the io slot positionally; treat a
        # Hash there as options
        if io.is_a?(::Hash)
          options = io
          io = nil
        end
        # scalars take the fast builder; plain-data containers take it
        # too (the #862 dump cut: ONE bulk build + ONE serialize — the
        # YAMLTree DOM build is per-node FFI and buried the engine's
        # speed on document-tree workloads); EVERYTHING else (custom
        # objects, Struct/Set, DateTime, shared containers) goes
        # through the visitor
        out =
          case obj
          # DateTime < Date in ruby's hierarchy — the fast scalar
          # path would emit it tag-less iso8601 (re-loading as Time);
          # the visitor carries stdlib's !ruby/object:DateTime tag
          when ::DateTime
            Visitors::YAMLTree.new(options: options).push(obj).finish
          when nil, true, false, ::String, ::Integer, ::Float, ::Symbol, ::Date, ::Time
            Yeptris::YAML.dump(obj, header: true, width: options[:line_width],
                                     canonical: options[:canonical] ? true : false)
          when ::Hash, ::Array
            if plain_graph?(obj, {})
              # merge_tag: the URI the engine's tag writer renders as
              # !!str (the shorthand rides the bulk build's URI escaper)
              Yeptris::YAML.dump(obj, header: true, width: options[:line_width],
                                       canonical: options[:canonical] ? true : false,
                                       merge_tag: Yeptris::YAML::BulkBuilder::MERGE_KEY_TAG)
            else
              Visitors::YAMLTree.new(options: options).push(obj).finish
            end
          else
            Visitors::YAMLTree.new(options: options).push(obj).finish
          end
        return out unless io

        io.write(out)
        io
      end

      private

      # The bulk lane's admission probe (#862): true when every node is
      # plain data AND no anchorable object repeats — the visitor
      # anchors a repeated Hash/Array (&1/*1, the stdlib law) and a
      # repeated Time/Date alike (visit_Time/visit_Date route through
      # anchored_scalar; test_alias_with_time), the bulk walk would
      # duplicate them instead, so those graphs keep the visitor.
      # Strings/symbols/numbers never anchor (immutable identity), so
      # they are leaves. Keys ride both builders' identical key law
      # (nil → `! ''`, "<<" → !!str, Strings → the visit_String rules,
      # Symbols → :sym, everything else → to_s plain), so only VALUES
      # are probed. Numeric beyond Integer/Float (BigDecimal) and
      # DateTime keep the visitor, matching what the visitor does with
      # them.
      BULK_LEAF = [::String, ::Symbol, ::Integer, ::Float, ::TrueClass,
                   ::FalseClass, ::NilClass].freeze
      private_constant :BULK_LEAF

      def plain_graph?(obj, seen)
        case obj
        when ::Hash
          return false if seen.key?(obj.object_id)

          seen[obj.object_id] = true
          obj.each_value { |v| return false unless plain_graph?(v, seen) }
          true
        when ::Array
          return false if seen.key?(obj.object_id)

          seen[obj.object_id] = true
          obj.each { |v| return false unless plain_graph?(v, seen) }
          true
        when ::Time, ::Date
          # DateTime < Date: the visitor carries its !ruby/object:DateTime tag
          return false if obj.is_a?(::DateTime)
          # identity-anchored per object (unlike the immutables)
          return false if seen.key?(obj.object_id)

          seen[obj.object_id] = true
          true
        else
          BULK_LEAF.any? { |k| obj.is_a?(k) }
        end
      end

      # yeptris materializes plain data only — there is nothing
      # unsafe it COULD load. The safety enforcement lives on the
      # drained records (check_records): aliases need opt-in, explicit
      # non-core tags raise DisallowedClass, and a scalar whose
      # RESOLVED typing yields a class outside the permitted set
      # raises too (issue #69: a compat_11 date must not become a
      # Date unless Date is permitted — Psych::DisallowedClass
      # semantics).

      PERMITTED_BY_DEFAULT = [TrueClass, FalseClass, NilClass, Integer, Float,
                              String, Array, Hash].freeze

      CORE_TAGS = %w[str int float bool null timestamp seq map merge value
                     binary].freeze

      # Both tag spellings to the "ruby/…" short form: the engine may
      # hand either the "!ruby/symbol" shorthand or the
      # "tag:ruby.yaml.org,2002:…" URI spelling.
      def ruby_tag_short(tag)
        t = tag.sub(/\A!/, "")
        return t if t.start_with?("ruby/")
        t.sub(/\Atag:ruby\.yaml\.org,2002:/, "ruby/")
      end

      # psych's scanner coercion path — always allowed, no class
      # loader involved (verified against stdlib: !ruby/string with no
      # permitted_classes loads fine)
      RUBY_TAG_PRIMITIVES = %w[ruby/string ruby/integer ruby/float].freeze

      # The class a !ruby/… tag names (psych's resolve_class face):
      # "ruby/symbol" → Symbol; "ruby/object:Foo" and the collection
      # forms "ruby/hash:Foo" name Foo. Nil = not a class-shaped ruby
      # tag (or unresolvable) — the caller raises DisallowedClass.
      RUBY_TAG_SINGLETONS = {
        "ruby/symbol" => ::Symbol,
      }.freeze

      def ruby_tag_class(short)
        return RUBY_TAG_SINGLETONS[short] if RUBY_TAG_SINGLETONS.key?(short)

        rest = short[/\Aruby\/(?:object|hash|array|struct|exception)(?::(.*))?\z/, 1]
        return nil if rest.nil? || rest.empty?
        rest.split("::").inject(Object) do |mod, part|
          return nil unless mod.const_defined?(part, false)
          mod.const_get(part, false)
        end
      end

      # The gate over drained records — the same law as the old
      # per-node DOM walk, read off the flat record array instead of
      # FFI handles: alias records need opt-in; an explicit tag
      # (tag_len != 0, any node kind) follows the core/ruby rules; and
      # a timestamp tag_id resolves through parse_timestamp and rides
      # the permitted set. Records are 14 fields, type first
      # (Materializer::FIELDS; the #179 layout puts end_line/end_col
      # at 6/7, the value at 8/9, the anchor at 10/11 and the tag
      # text at 12/13 — the walk() reads are the SSOT). Offsets are
      # bytes: byteslice, whatever the arena's encoding (#1359).
      def check_records(flat, arena, permitted, aliases_enabled)
        # The timestamp gate needs the RESOLVED class only when the
        # permitted set cannot absorb both answers (the facade default
        # permits Date AND Time — the resolution is skipped entirely).
        gate_ts = !(permitted.include?(::Date) && permitted.include?(::Time))
        m = ::Yeptris::Materializer
        i = 0
        n = flat.length
        while i < n
          type = flat[i]
          if type == m::ALIAS
            raise AliasesError, "Unknown alias" unless aliases_enabled
          else
            l = flat[i + 13]
            if l != 0
              tag = arena.byteslice(flat[i + 12], l)
              # the bare non-specific tag (`! ''` — the nil-key form,
              # #300): the DOM face normalized it away (node.tag nil),
              # the record keeps it verbatim — it names no class and is
              # always plain data
              unless tag == "!"
                # both tag spellings pass: the URI form's last segment and
                # the short "!binary" shorthand (#168's cassettes carry it)
                name = tag.split(":").last.sub(/\A!/, "")
                unless CORE_TAGS.include?(name)
                  # #258: !ruby/… tags follow psych's ClassLoader rules —
                  # the scalar primitives (string/integer/float) coerce
                  # through the scanner and are allowed as-is; !ruby/symbol
                  # passes exactly when Symbol is in permitted_classes;
                  # class-bearing forms (ruby/object:K, ruby/hash:K, …)
                  # pass when K is in permitted_classes
                  short = ruby_tag_short(tag)
                  unless RUBY_TAG_PRIMITIVES.include?(short)
                    klass = ruby_tag_class(short)
                    raise DisallowedClass, name if klass.nil?
                    raise DisallowedClass, name unless permitted.include?(klass)
                  end
                end
              end
            end
            # psych's safe law for the timestamp family (#1305): the
            # gate applies to the RESOLVED class, not the tag. A
            # timestamp resolves like psych's scanner — date-only to
            # Date, date+time to Time — via the ONE resolver the
            # materializer itself uses; a malformed timestamp text
            # resolves to String there and psych likewise yields a
            # String (no gate — plain data).
            if gate_ts && type == m::SCALAR && flat[i + 3] == m::TAG_TIMESTAMP
              resolved = m.parse_timestamp(arena.byteslice(flat[i + 8], flat[i + 9]))
              klass = resolved.class
              if (klass == ::Date || klass == ::Time) && !permitted.include?(klass)
                raise DisallowedClass, klass.name
              end
            end
          end
          i += m::FIELDS
        end
      end
    end

    # Psych::Nodes over the yeptris document: the tree IS the parsed
    # document (children are node handles, not copies) — parse cost
    # is the parse, and to_ruby reuses the Materializer.
    module Nodes
      class Node
        include Enumerable

        attr_reader :children
        # #179: the event marks (0-based), applied by TreeBuilder
        attr_accessor :start_line, :start_column, :end_line, :end_column
        attr_reader :handle # @api private — the Yeptris::Node
        # @api private — the tree builder attaches handles; a writer,
        # never instance_variable_set from outside
        attr_writer :handle
        # The Document owning this tree's C memory; a plain writer —
        # never instance_variable_set from outside (encapsulation law).
        attr_accessor :owner

        def initialize(handle = nil, children = [])
          @handle = handle
          @children = children
        end

        # Every node HAS an anchor concept (none by default) — the
        # anchored search needs no type probe, just the model.
        def anchor
          nil
        end

        def each(&block)
          @children.each(&block)
        end

        # The Ruby object for this subtree (Materializer semantics).
        def to_ruby
          @handle.to_ruby
        end
      end

      class Stream < Node
        def free
          @owner&.free
        end
      end

      # Owns the underlying Yeptris::Document: node handles in the
      # tree stay valid while the tree is reachable; a GC finalizer
      # releases the C memory when it is not.
      class Document < Node
          # The document's root as a Ruby object (the stream-yield face).
          def to_ruby
            children.first&.to_ruby
          end
        attr_reader :version, :tags

        def initialize(version = [], tags = {})
          super(nil)
          @version = version
          @tags = tags
        end

        # @api private — attach the document: the tree REFERENCES it
        # (keeping the C memory alive while the tree is reachable);
        # the wrapper's own finalizer is the sole freer (#182: a
        # tree-side finalizer closing over the wrapper raced the
        # wrapper's sweep — SIGABRT under document churn)
        def own(yeptris_doc)
          @owner = yeptris_doc
          self
        end

        def free
          @owner&.free
        end
      end

      class Scalar < Node
        attr_reader :value, :tag, :anchor, :plain, :quoted, :style

        def initialize(value = nil, anchor: nil, tag: nil, plain: true,
                       quoted: false, style: :plain)
          super(nil)
          @value = value
          @anchor = anchor
          @tag = tag
          @plain = plain
          @quoted = quoted
          @style = style
        end
      end

      class Sequence < Node
        attr_reader :anchor, :tag, :style

        def initialize(anchor: nil, tag: nil, style: :block)
          super(nil, [])
          @anchor = anchor
          @tag = tag
          @style = style
        end
      end

      class Mapping < Node
        attr_reader :anchor, :tag, :style

        def initialize(anchor: nil, tag: nil, style: :block)
          super(nil, [])
          @anchor = anchor
          @tag = tag
          @style = style
        end
      end

      class Alias < Node
        attr_reader :anchor

        def initialize(anchor)
          super(nil)
          @anchor = anchor
        end
      end

      # Builds the Nodes tree from a parsed document.
      module Builder
        module_function

        # parse(): one document, owning the yeptris document
        def document(doc, index = 0)
          document_stream_child(doc, index).own(doc)
        end

        # parse_stream(): a child document sharing one owner (the
        # stream owns the yeptris document)
        def document_stream_child(doc, index)
          root = doc.root(index)
          # #182's root cause: three per-stream Document wrappers all
          # capture the same c_ptr in their finalizers → three frees.
          # The stream-children WRAPPER owns nothing (the owner wrapper
          # is the real Document; this one just references it). Build
          # a non-owning wrapper with no finalizer.
          d = Document.send(:new, root&.document, false)
          d.children << node(root) if root
          d
        end

        def node(n)
          case n.kind
          when :mapping
            m = Mapping.new(anchor: n.anchor, tag: n.tag)
            n.each_pair do |k, v|
              m.children << node(k)
              m.children << node(v)
            end
            m.handle = n
            m
          when :sequence
            s = Sequence.new(anchor: n.anchor, tag: n.tag)
            n.each { |e| s.children << node(e) }
            s.handle = n
            s
          when :alias
            a = Alias.new(n.value)
            a.handle = n
            a
          else
            sc = Scalar.new(n.value, anchor: n.anchor, tag: n.tag,
                                  plain: n.style == :plain, style: n.style)
            sc.handle = n
            sc
          end
        end
      end
    end
  end
end

# The drop-in is OPT-IN (issue #69): `require "yeptris/psych"` loads
# the namespace only and coexists with stdlib psych in ANY load
# order (this file never touches ::Psych). The rebind lives in
# yeptris/psych/drop_in — process-exclusive by nature, since the
# stdlib cannot be prevented from re-opening whatever ::Psych points
# at once IT loads.
# The core extension (stdlib psych/core_ext parity): Object#to_yaml
# and Object.yaml_tag exist whether the consumer came through stdlib
# psych first or pure drop-in. Both definitions are compatible —
# whoever loads last wins, and both call the rebound Psych.dump.
class Object
  def self.yaml_tag(url)
    ::Yeptris::Psych.add_tag(url, self)
  end

  def to_yaml(options = {})
    ::Yeptris::Psych.dump(self, options)
  end
end

# 0.4-contract migration signal (issue #95): this require used to
# rebind ::Psych. It does not anymore, and re-binding it here would
# regress #69 (any stdlib psych loaded afterwards would explode with
# a superclass mismatch), so the old path warns instead of acting.
if defined?(::Psych) && !::Psych.equal?(Yeptris::Psych) && Yeptris.debug?
  warn "yeptris: \"yeptris/psych\" defines the namespace only — it no " \
       "longer rebinds ::Psych. Require \"yeptris/psych/drop_in\" for the " \
       "drop-in rebind, or call Yeptris::Psych explicitly."
end
