# frozen_string_literal: true

require "digest"
require "json"
require "rbconfig"

module Agentic
  # What a capability's implementation is, as data that changes when its
  # behaviour can (ADR-027 points 2 and 7). AgentCapabilityRegistry hashes
  # it into the capability's content hash, so changed code gets a new
  # composition identity instead of inheriting old evidence.
  #
  # It reads **source text**, normalized: parsed with Prism, comments
  # removed and whitespace collapsed. Moving code to another line or file,
  # reformatting it, or upgrading Ruby (3.3 to 4.1 give the same text)
  # changes nothing; changing what it says does. Each piece is:
  #
  # * a Proc: its own source, and the constants it names;
  # * a Class: every method defined in it and in its ancestors (mixins and
  #   superclasses, up to Object), its singleton methods and those of the
  #   modules it extends, each with the constants it names;
  # * a named constant: its value when it is plain data (a String, Symbol,
  #   number, true, false, nil, or an Array or Hash of those), or, for a
  #   module or class of your own, that module's code, followed the same
  #   way (a lambda delegating to `Service.call` hashes `Service`). A
  #   module from core, the standard library, an installed gem or agentic
  #   itself is named, not read: its version is the runtime's, recorded
  #   with each verdict's model identity.
  #
  # **What it can't see.** Behaviour reached only through runtime state:
  # values a closure captured (two lambdas built by the same code over
  # different locals hash alike), instance variables, a constant holding
  # an object that isn't plain data (named by its class only), methods
  # added by metaprogramming without source, and anything read from files,
  # the environment or the network. Definitions that share a line are read
  # together, so a change to either changes both. Code with no readable source (eval'd
  # strings) falls back to its compiled instructions, which do change with
  # the Ruby version; the piece says so ("unreadable"). Give such parts a
  # distinct name or version when their behaviour changes.
  module ContentIdentity
    # Version of this scheme, part of every hash: a change to it re-keys
    # every capability once, visibly
    SCHEME = "agentic-source-1"

    # How deep referenced modules are followed
    MAX_DEPTH = 3

    # Directories whose code is a library's, not yours
    LIBRARY_DIRS = [RbConfig::CONFIG["rubylibdir"], RbConfig::CONFIG["rubyarchdir"],
      File.expand_path("..", __dir__)].compact.map { |dir| File.expand_path(dir) }.freeze

    # A constant reference agentic will resolve
    CONSTANT = /\A(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*\z/

    @sources = {}
    @lock = Mutex.new

    class << self
      # @param implementation [Proc, Class, Object, nil]
      # @return [Hash] JSON-ready description of the implementation
      def of(implementation)
        piece = case implementation
        when nil then nil
        when Proc then callable(implementation, 0, {})
        when Module then module_code(implementation, 0, {})
        else {"object" => implementation.class.name, "class" => module_code(implementation.class, 0, {})}
        end
        {"scheme" => SCHEME, "implementation" => piece}
      end

      # @param callable [Proc, UnboundMethod, Method]
      # @return [Hash] the callable's normalized source and the constants it names
      def of_callable(callable)
        callable(callable, 0, {})
      end

      # @param value [Object] a rule, a Hash of rules, or plain data
      # @return [Object] JSON-ready; Procs become their code
      def plain(value)
        case value
        when Proc then callable(value, 0, {})
        when Hash then value.map { |k, v| [k.to_s, plain(v)] }.sort_by(&:first).to_h
        when Array then value.map { |v| plain(v) }
        when Symbol then ":#{value}"
        when String, Numeric, true, false, nil then value
        else {"object" => value.class.name}
        end
      end

      private

      def callable(callable, depth, seen)
        file, line = callable.source_location
        return {"generated" => name_of(callable)} unless file

        text, constants = source_of(callable, file, line)
        return unreadable(callable) unless text

        {"source" => text, "constants" => constants.to_h { |name| [name, constant(name, callable, depth, seen)] }}
      end

      def name_of(callable)
        callable.respond_to?(:name) ? callable.name.to_s : nil
      end

      # Every method of a module and its ancestors up to Object, and of its
      # singleton class and the modules it extends
      def module_code(mod, depth, seen)
        return {"module" => mod.name, "library" => true} if library?(mod)
        return {"module" => mod.name, "seen" => true} if seen[mod]
        return {"module" => mod.name, "depth" => "not followed"} if depth > MAX_DEPTH

        seen[mod] = true
        instance = (mod.ancestors - Object.ancestors).map { |m| methods_of(m, depth, seen) }
        # Whatever core, gems or agentic mix into every module or class
        # (Zeitwerk prepends to Module) is the runtime's, not this module's
        singleton = mod.singleton_class.ancestors - Object.singleton_class.ancestors - Module.ancestors - Class.ancestors
        {"module" => mod.name, "ancestors" => instance, "singleton" => singleton.map { |m| methods_of(m, depth, seen) }}
      end

      def methods_of(mod, depth, seen)
        return {"module" => mod.name, "library" => true} if library?(mod)

        names = mod.instance_methods(false) + mod.private_instance_methods(false) + mod.protected_instance_methods(false)
        {"module" => mod.singleton_class? ? nil : mod.name,
         "methods" => names.uniq.sort.to_h { |name| [name.to_s, callable(mod.instance_method(name), depth, seen)] }}
      end

      def constant(name, callable, depth, seen)
        value = resolve(name, callable)
        case value
        when :unresolved then {"unresolved" => true}
        when Module then module_code(value, depth + 1, seen)
        else plain(value)
        end
      end

      # A constant as the callable's code would see it
      def resolve(name, callable)
        return :unresolved unless CONSTANT.match?(name)

        if callable.is_a?(Proc)
          begin
            return callable.binding.eval(name)
          rescue ArgumentError
            # a Proc made from a method has no binding of its own
          end
        end
        scopes(callable).each do |scope|
          return scope.const_get(name.delete_prefix("::"))
        rescue NameError
          next
        end
        :unresolved
      rescue NameError
        :unresolved
      end

      # The method's owner, its namespaces (inner first), then Object
      def scopes(callable)
        owner = callable.respond_to?(:owner) ? callable.owner : nil
        owner = owner.attached_object if owner.respond_to?(:attached_object) && owner.singleton_class?
        parts = owner.is_a?(Module) ? owner.name.to_s.split("::") : []
        nesting = parts.size.downto(1).filter_map { |n| lookup(parts.first(n).join("::")) }
        [*([owner] if owner.is_a?(Module)), *nesting, Object].uniq
      end

      def lookup(name)
        Object.const_get(name)
      rescue NameError
        nil
      end

      # Whether a module is core's, the standard library's, a gem's or
      # agentic's: where its methods are defined (where the constant was
      # assigned only when it has none). A named module with no Ruby source
      # is core; an anonymous one with nothing to read is yours.
      def library?(mod)
        files = (mod.instance_methods(false) + mod.private_instance_methods(false)).filter_map { |m| mod.instance_method(m).source_location&.first }
        files += mod.singleton_methods(false).filter_map { |m| mod.method(m).source_location&.first } unless mod.singleton_class?
        files = [named_location(mod)].compact if files.empty?
        return !mod.name.nil? if files.empty?

        files.all? { |file| library_file?(file) }
      end

      def named_location(mod)
        location = mod.name && Object.const_source_location(mod.name)
        location&.first
      rescue NameError
        nil
      end

      def library_file?(file)
        path = File.expand_path(file)
        (LIBRARY_DIRS + Gem.path.map { |dir| File.expand_path(dir) }).any? { |dir| path.start_with?(dir + File::SEPARATOR) }
      end

      # [normalized text, constant names] of the definition at file:line;
      # the line itself when nothing on it defines the callable
      # (attr_reader, def_delegator and the like)
      def source_of(callable, file, line)
        source = line && parsed(file)
        return nil unless source

        nodes = definitions(source[:tree], line, callable)
        return line_of(source, line) if nodes.empty?

        texts = nodes.map { |node| normalize(source, node.location.start_offset, node.location.end_offset) }
        constants = nodes.flat_map { |node| constant_names(node) }.uniq.sort
        [texts.join(" ; "), constants]
      end

      def line_of(source, line)
        text = source[:bytes].lines[line - 1]
        text && [text.force_encoding(Encoding::UTF_8).scrub.gsub(/\s+/, " ").strip, []]
      end

      # The def, lambda or block the callable was defined by, at its line.
      # A method's is the def of its name; a lambda's, the outermost lambda
      # on the line (else the outermost block); a proc's, the outermost
      # block. Several on one line are taken together, in order.
      def definitions(tree, line, callable)
        nodes = []
        stack = [tree]
        while (node = stack.pop)
          location = node.location
          next unless line.between?(location.start_line, location.end_line)

          nodes << node if location.start_line == line
          stack.concat(node.compact_child_nodes)
        end
        name = callable.is_a?(Proc) ? nil : callable.name
        defs = nodes.select { |node| node.is_a?(Prism::DefNode) && node.name == name }
        lambdas = nodes.grep(Prism::LambdaNode)
        chosen = if !defs.empty? then defs
        elsif callable.is_a?(Proc) && callable.lambda? && !lambdas.empty? then lambdas
        else nodes.grep(Prism::BlockNode) + (callable.is_a?(Proc) ? [] : lambdas)
        end
        outermost(chosen.sort_by { |node| node.location.start_offset })
      end

      def outermost(nodes)
        nodes.reject do |node|
          nodes.any? { |other| !other.equal?(node) && other.location.start_offset <= node.location.start_offset && other.location.end_offset >= node.location.end_offset }
        end
      end

      # The source between two byte offsets, comments removed and
      # whitespace collapsed
      def normalize(source, from, to)
        kept = +""
        cursor = from
        source[:comments].each do |c_from, c_to|
          next if c_to <= cursor || c_from >= to

          kept << source[:bytes].byteslice(cursor, c_from - cursor) if c_from > cursor
          cursor = c_to
        end
        kept << source[:bytes].byteslice(cursor, to - cursor) if to > cursor
        kept.force_encoding(Encoding::UTF_8).scrub.gsub(/\s+/, " ").strip
      end

      def constant_names(node)
        names = []
        stack = [node]
        while (current = stack.pop)
          case current
          when Prism::ConstantPathNode then names << current.slice.gsub(/\s+/, "")
          when Prism::ConstantReadNode then names << current.name.to_s
          else stack.concat(current.compact_child_nodes)
          end
        end
        names
      end

      def parsed(file)
        return nil unless File.file?(file)

        require "prism"
        stamp = [File.mtime(file), File.size(file)]
        @lock.synchronize do
          cached = @sources[file]
          return cached if cached && cached[:stamp] == stamp

          bytes = File.binread(file)
          result = Prism.parse(bytes.dup.force_encoding(Encoding::UTF_8))
          @sources[file] = {stamp: stamp, bytes: bytes, tree: result.value,
                            comments: result.comments.map { |c| [c.location.start_offset, c.location.end_offset] }.sort}
        end
      rescue SystemCallError, LoadError
        nil
      end

      # No source to read (eval'd code): its compiled instructions, which
      # depend on the Ruby version (the piece names it), or just its name
      def unreadable(callable)
        iseq = defined?(RubyVM::InstructionSequence) && RubyVM::InstructionSequence.of(callable)
        return {"unreadable" => true, "name" => name_of(callable)} unless iseq

        code = iseq.disasm.lines.reject { |l| l.start_with?("== disasm") }
          .map { |l| l.gsub(/\(\s*\d+\)/, "").gsub(/\[[A-Za-z]+\]/, "").rstrip }.join("\n")
        {"unreadable" => true, "ruby" => "#{RUBY_ENGINE} #{RUBY_VERSION}", "iseq" => code}
      end
    end
  end
end
