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
  # It reads **whole source files**, not parsed code:
  # * the bytes of every file of yours that defines the implementation: a
  #   Proc's file, or every file defining a method of a class, its mixins,
  #   superclasses up to Object, and its singleton methods;
  # * for each constant those files name (a scan of their text), its value
  #   when it is plain data (a String, Symbol, number, true, false, nil,
  #   or an Array or Hash of those), and for a module or Proc of yours, its
  #   files in turn, with no depth limit (a lambda that delegates to
  #   `Service.call` hashes `Service`'s file);
  # * for code that lives in a gem, the gem's name and version; for
  #   agentic's own code (its standard capabilities), agentic's version.
  #   Core and the standard library are left out.
  #
  # The same bytes give the same hash on every Ruby agentic supports. It is
  # over-sensitive by design: any edit to such a file, a comment included,
  # gives a new identity, which costs a re-proof and never inherits
  # evidence.
  #
  # **What it can't see.** It reads the files on disk when the capability
  # is registered, not the code already loaded: a file rewritten in place
  # before a lazy registration is read as rewritten. It can't see values a
  # closure captured (two lambdas built by the same code over different
  # locals hash alike), instance variables or other runtime state, a
  # constant holding an object that isn't plain data (named by its class
  # only), a constant not yet loaded (it never triggers autoload or
  # const_missing, so such a constant is named, not read), monkey patches
  # to classes the files don't name, or anything read from files, the
  # environment or the network. Code with no source file (eval'd strings)
  # falls back to its compiled instructions, which change with the Ruby
  # version; the identity says so ("unreadable"). Give such parts a
  # distinct name or version when their behaviour changes.
  module ContentIdentity
    # Version of this scheme, part of every hash: a change to it re-keys
    # every capability once, visibly
    SCHEME = "agentic-files-1"

    # Core and standard library directories: not hashed
    STDLIB_DIRS = [RbConfig::CONFIG["rubylibdir"], RbConfig::CONFIG["rubyarchdir"]].compact.map { |dir| File.expand_path(dir) }.freeze

    # agentic's own code, identified by agentic's version
    AGENTIC_LIB = File.expand_path("..", __dir__)

    # A constant reference in source text
    CONSTANT = /(?<![\w:@$])(?:::)?[A-Z][A-Za-z0-9_]*(?:::[A-Z][A-Za-z0-9_]*)*/

    class << self
      # @param implementation [Proc, Module, Object, nil]
      # @return [Hash] JSON-ready description of the implementation
      def of(implementation)
        return {"scheme" => SCHEME, "implementation" => nil} if implementation.nil?

        walk = Walk.new
        case implementation
        when Proc then walk.callable_files(implementation)
        when Module then walk.module_files(implementation)
        else walk.module_files(implementation.class)
        end
        {"scheme" => SCHEME, "implementation" => walk.to_h}
      end

      # @param callable [Proc, Method, UnboundMethod]
      # @return [Hash] the files, libraries and constant values it rests on
      def of_callable(callable)
        walk = Walk.new
        walk.callable_files(callable)
        walk.to_h
      end

      # @param value [Object] a rule, a Hash of rules, or plain data
      # @return [Object] JSON-ready; Procs become {of_callable}
      def plain(value)
        case value
        when Proc then of_callable(value)
        when Hash then value.map { |k, v| [k.to_s, plain(v)] }.sort_by(&:first).to_h
        when Array then value.map { |v| plain(v) }
        when Symbol then ":#{value}"
        when String, Numeric, true, false, nil then value
        else {"object" => value.class.name}
        end
      end

      # @param file [String]
      # @return [Array] [:user], [:stdlib], or [:gem, name, version] (agentic's
      #   own lib is the gem "agentic" at {VERSION})
      def owner_of(file)
        path = File.expand_path(file)
        return [:gem, "agentic", VERSION] if within?(path, AGENTIC_LIB)
        return [:stdlib] if STDLIB_DIRS.any? { |dir| within?(path, dir) }

        spec = Gem.loaded_specs.each_value.find { |s| s.name != "agentic" && within?(path, File.expand_path(s.full_gem_path)) }
        spec ? [:gem, spec.name, spec.version.to_s] : [:user]
      end

      private

      def within?(path, dir)
        path.start_with?(dir + File::SEPARATOR)
      end
    end

    # One identity being built: files of yours, libraries, constant values
    class Walk
      def initialize
        @definitions = []
        @files = {}
        @libraries = {}
        @constants = {}
        @unreadable = []
        @seen = {}
        @scopes = [Object]
      end

      # @param callable [Proc, Method, UnboundMethod]
      # @return [void]
      def callable_files(callable)
        file = callable.source_location&.first
        return @unreadable << unreadable(callable) unless file && File.file?(file)

        scope(callable.binding.receiver) if callable.is_a?(Proc) && callable.respond_to?(:binding) && safe_binding?(callable)
        file(file)
        define(nil, nil, callable)
      end

      # Every file defining a method of mod, its ancestors up to Object and
      # its singleton side
      # @param mod [Module]
      # @return [void]
      def module_files(mod)
        return if @seen[mod] || core?(mod)

        @seen[mod] = true
        scope(mod)
        singleton = mod.singleton_class.ancestors - Object.singleton_class.ancestors - Module.ancestors - Class.ancestors
        ((mod.ancestors - Object.ancestors) + singleton).each do |owner|
          methods = owner.instance_methods(false) + owner.private_instance_methods(false) + owner.protected_instance_methods(false)
          methods.uniq.each do |name|
            method = owner.instance_method(name)
            file = method.source_location&.first
            next unless file && File.file?(file)

            file(file)
            define(owner, name, method)
          end
        end
        named = mod.name && Object.const_source_location(mod.name)&.first
        file(named) if named && File.file?(named)
      rescue NameError
        nil
      end

      # @return [Hash]
      def to_h
        {"files" => @files.values.sort, "definitions" => @definitions.uniq.sort_by(&:to_s), "libraries" => @libraries.sort.to_h,
         "constants" => @constants.sort.to_h, "unreadable" => @unreadable.sort_by(&:to_s)}
      end

      private

      # Where in your files a callable or method is defined: its file's
      # digest and its line, so two definitions in one file are told apart
      # (two on one line are not). No paths: the same files give the same
      # identity wherever they live
      def define(owner, name, callable)
        digest = @files[File.expand_path(callable.source_location.first)]
        return unless digest

        @definitions << [owner&.singleton_class? ? "singleton" : owner&.name.to_s, name.to_s, digest, callable.source_location[1]]
      end

      def file(path)
        path = File.expand_path(path)
        return if @files.key?(path) || @seen[path]

        @seen[path] = true
        kind, name, version = ContentIdentity.owner_of(path)
        case kind
        when :gem then @libraries[name] = version
        when :user
          bytes = File.binread(path)
          @files[path] = Digest::SHA256.hexdigest(bytes)
          bytes.force_encoding(Encoding::UTF_8).scrub.scan(ContentIdentity::CONSTANT).uniq.sort.each { |ref| constant(ref) }
        end
      end

      # A constant the code names, resolved without loading anything
      def constant(ref)
        return if @constants.key?(ref)

        value = resolve(ref)
        case value
        when :unresolved then nil
        when Array then file(value.last) if File.file?(value.last.to_s) # not loaded yet: its autoload file
        when Module then module_files(value)
        when Proc then callable_files(value)
        else @constants[ref] = ContentIdentity.plain(value)
        end
      end

      def resolve(ref)
        @scopes.each do |scope|
          value = lookup(scope, ref)
          return value unless value == :unresolved
        end
        :unresolved
      end

      # Walks a constant path segment by segment, never triggering autoload
      # or const_missing
      def lookup(scope, ref)
        current = ref.start_with?("::") ? Object : scope
        ref.delete_prefix("::").split("::").each_with_index do |segment, index|
          return :unresolved unless current.is_a?(Module)

          inherit = index.zero?
          pending = current.autoload?(segment, inherit) || (inherit && Object.autoload?(segment))
          return [:autoload, pending] if pending
          return :unresolved unless current.const_defined?(segment, inherit)

          current = current.const_get(segment, inherit)
        end
        current
      rescue NameError
        :unresolved
      end

      def scope(object)
        mod = object.is_a?(Module) ? object : object.class
        parts = mod.name.to_s.split("::")
        nesting = parts.size.downto(1).filter_map { |n| lookup(Object, parts.first(n).join("::")) }.grep(Module)
        @scopes = ([mod] + nesting + @scopes).uniq
      end

      # A core class or module (String, Hash, Kernel): defined in C, with no
      # source location. Left out, so the identity doesn't depend on which
      # gems are loaded
      def core?(mod)
        mod.name && Object.const_source_location(mod.name)&.empty?
      rescue NameError
        false
      end

      def safe_binding?(callable)
        callable.binding
        true
      rescue ArgumentError
        false
      end

      # No source file: compiled instructions, which change with the Ruby
      # version (the identity names it), or just a name
      def unreadable(callable)
        iseq = defined?(RubyVM::InstructionSequence) && RubyVM::InstructionSequence.of(callable)
        name = callable.respond_to?(:name) ? callable.name.to_s : nil
        return {"unreadable" => true, "name" => name} unless iseq

        code = iseq.disasm.lines.reject { |l| l.start_with?("== disasm") }
          .map { |l| l.gsub(/\(\s*\d+\)/, "").gsub(/\[[A-Za-z]+\]/, "").rstrip }.join("\n")
        {"unreadable" => true, "ruby" => "#{RUBY_ENGINE} #{RUBY_VERSION}", "iseq" => Digest::SHA256.hexdigest(code)}
      end
    end
  end
end
