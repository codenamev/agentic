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
  # * for each constant those files name (a scan of their text, looked up
  #   from where the file defines things), its value when it is plain data
  #   (a String, Symbol, number, true, false, nil, or an Array or Hash of
  #   those), and for a module or Proc of yours, its files in turn, with no
  #   depth limit (a lambda that delegates to `Service.call` hashes
  #   `Service`'s file). A name that several places define is read in each;
  # * the file of each top-level method of yours those files call with
  #   parentheses (`helper(x)`);
  # * for code in an installed gem, the gem's name and version. A gem loaded
  #   with `path:` or `git:`, and your own project's `gemspec`, is your code:
  #   its version stays the same while you edit it, so its files are read;
  # * for agentic's own code, agentic's version, with a digest of its files
  #   when it isn't an installed gem.
  #
  # Core and the standard library are left out. So is code loaded by the
  # process that the capability doesn't name: an identity must not depend
  # on what else is loaded, or a trial and the run it proves something for
  # would give one composition two ids.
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
  # const_missing, so such a constant is named, not read), a constant or
  # method reached by a name built at run time (`const_get("S" + x)`, `send`),
  # a top-level method called without parentheses (it reads like a variable),
  # methods of objects passed in, monkey patches to classes the files don't
  # name, or anything read from files, the
  # environment or the network. Code with no source file (eval'd strings)
  # falls back to its compiled instructions, which change with the Ruby
  # version; the identity says so ("unreadable"). Give such parts a
  # distinct name or version when their behaviour changes.
  module ContentIdentity
    # Version of this scheme, part of every hash: a change to it re-keys
    # every capability once, visibly
    SCHEME = "agentic-files-2"

    # Core and standard library directories: not hashed
    STDLIB_DIRS = [RbConfig::CONFIG["rubylibdir"], RbConfig::CONFIG["rubyarchdir"]].compact.map { |dir| File.expand_path(dir) }.freeze

    # agentic's own code, identified by agentic's version
    AGENTIC_LIB = File.expand_path("..", __dir__)

    # A call with parentheses and no receiver in source text: a bare name
    # could be a variable, and following those would make an identity depend
    # on which methods happen to be loaded
    CALL = /(?<![\w.@$:])(?<!def )[a-z_]\w*[?!]?(?=\()/

    # A constant reference in source text
    CONSTANT = /(?<![\w:@$])(?:::)?[A-Z][A-Za-z0-9_]*(?:::[A-Z][A-Za-z0-9_]*)*/

    class << self
      # @param implementation [Proc, Class, nil]
      # @return [Hash] JSON-ready description of the implementation
      def of(implementation)
        return {"scheme" => SCHEME, "implementation" => nil} if implementation.nil?

        walk = Walk.new(implementation)
        {"scheme" => SCHEME, "implementation" => walk.to_h}
      end

      # @param callable [Proc, Method, UnboundMethod]
      # @return [Hash] the files, libraries and constant values it rests on
      def of_callable(callable)
        Walk.new(callable).to_h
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
      # @param gems [Array<Array>] {installed_gems}, when already read
      # @return [Array] [:user], [:stdlib], or [:gem, name, version] for an
      #   installed gem (agentic's own lib is the gem "agentic" at
      #   {agentic_version})
      def owner_of(file, gems = installed_gems)
        path = File.expand_path(file)
        return [:gem, "agentic", agentic_version] if within?(path, AGENTIC_LIB)
        return [:stdlib] if STDLIB_DIRS.any? { |dir| within?(path, dir) }

        _, name, version = gems.find { |dir, _, _| within?(path, dir) }
        name ? [:gem, name, version] : [:user]
      end

      # @return [Array<Array(String, String, String)>] directory, name and
      #   version of each loaded gem that is installed
      def installed_gems
        Gem.loaded_specs.each_value.filter_map do |spec|
          dir = File.expand_path(spec.full_gem_path)
          [dir, spec.name, spec.version.to_s] if spec.name != "agentic" && installed?(dir)
        end
      end

      # @return [String] agentic's version, plus a digest of its files when
      #   it was loaded from a checkout (`path:`, `git:`), where the version
      #   stays the same while the code changes
      def agentic_version
        @agentic_version ||= if installed?(File.dirname(AGENTIC_LIB))
          VERSION
        else
          digest = Dir.glob("**/*.rb", base: AGENTIC_LIB).sort.each_with_object(Digest::SHA256.new) do |file, sha|
            sha << file << "\0" << File.binread(File.join(AGENTIC_LIB, file))
          end
          "#{VERSION}+#{digest.hexdigest[0, 12]}"
        end
      end

      # @param dir [String] a gem's directory
      # @return [Boolean] whether it is in an installation (<gem path>/gems),
      #   where a version's files don't change
      def installed?(dir)
        dir = File.expand_path(dir)
        Gem.path.any? { |home| within?(dir, File.join(File.expand_path(home), "gems")) }
      end

      private

      def within?(path, dir)
        path.start_with?(dir + File::SEPARATOR)
      end
    end

    # One identity being built: files of yours, libraries, constant values
    class Walk
      # @param entry [Proc, Method, UnboundMethod, Module] where it starts
      def initialize(entry)
        @definitions = []
        @files = {}
        @texts = {}
        @owners = {}
        @gems = ContentIdentity.installed_gems
        @read = {}
        @libraries = {}
        @constants = {}
        @unreadable = []
        @modules = {}
        @exist = {}
        entry.is_a?(Module) ? module_files(entry) : follow(entry)
        @entry = entry_of(entry)
      end

      # @param callable [Proc, Method, UnboundMethod]
      # @return [void]
      def callable_files(callable)
        path = callable.source_location&.first
        return @unreadable << unreadable(callable) unless path && readable?(path)

        file(path, scopes_of(receiver_of(callable)))
        define(nil, nil, callable)
      end

      # Every file defining a method of mod, its ancestors up to Object and
      # its singleton side
      # @param mod [Module]
      # @return [void]
      def module_files(mod)
        return if @modules[mod] || core?(mod)

        @modules[mod] = true
        scopes = scopes_of(mod)
        singleton = mod.singleton_class.ancestors - Object.singleton_class.ancestors - Module.ancestors - Class.ancestors
        ((mod.ancestors - Object.ancestors) + singleton).each do |owner|
          within = owner.singleton_class? ? scopes : (scopes_of(owner) | scopes)
          methods = owner.instance_methods(false) + owner.private_instance_methods(false) + owner.protected_instance_methods(false)
          methods.uniq.each do |name|
            method = owner.instance_method(name)
            path = method.source_location&.first
            next unless path && readable?(path)

            file(path, within)
            define(owner, name, method)
          end
        end
        named = mod.name && Object.const_source_location(mod.name)&.first
        file(named, scopes) if named && readable?(named)
      rescue NameError
        nil
      end

      # @return [Hash]
      def to_h
        {"entry" => @entry, "files" => @files.values.sort, "definitions" => @definitions.uniq.sort_by(&:to_s), "libraries" => @libraries.sort.to_h,
         "constants" => @constants.sort.to_h, "unreadable" => @unreadable.sort_by(&:to_s)}
      end

      private

      # Which of the things the files define this identity is of: two
      # lambdas in one file read the same files
      def entry_of(entry)
        return entry.name.to_s if entry.is_a?(Module)

        path, line = entry.source_location
        [@files[File.expand_path(path)], line] if path
      end

      # Where in your files a callable or method is defined: its file's
      # digest and its line, so two definitions in one file are told apart
      # (two on one line are not). No paths: the same files give the same
      # identity wherever they live
      def define(owner, name, callable)
        digest = @files[File.expand_path(callable.source_location.first)]
        return unless digest

        @definitions << [owner&.singleton_class? ? "singleton" : owner&.name.to_s, name.to_s, digest, callable.source_location[1]]
      end

      # Reads a file once, and looks up what it names from each place that
      # defines something in it
      def file(path, scopes)
        path = File.expand_path(path)
        kind, name, version = owner_of(path)
        @libraries[name] = version if kind == :gem
        return if kind != :user || @read[[path, scopes]]

        @read[[path, scopes]] = true
        text = @texts[path] ||= File.binread(path).then do |bytes|
          @files[path] = Digest::SHA256.hexdigest(bytes)
          bytes.force_encoding(Encoding::UTF_8).scrub
        end
        text.scan(ContentIdentity::CONSTANT).uniq.sort.each { |reference| constant(reference, scopes) }
        top_level_methods(text)
      end

      # Whether a path is a file, asked of the disk once per path
      def readable?(path)
        @exist.fetch(path) { @exist[path] = File.file?(path) }
      end

      def owner_of(path)
        @owners[path] ||= ContentIdentity.owner_of(path, @gems)
      end

      # A constant the code names, resolved without loading anything. Every
      # scope that has one of that name counts: reading one too many only
      # costs a re-proof, reading the wrong one would hide an edit
      def constant(reference, scopes)
        (reference.start_with?("::") ? [Object] : scopes).filter_map { |scope| lookup(scope, reference) }.uniq(&:first).each do |name, value, pending|
          if pending
            file(pending, [Object]) if readable?(pending) # not loaded yet: its autoload file
          elsif value.is_a?(Module)
            module_files(value)
          elsif value.is_a?(Proc)
            follow(value)
          else
            @constants[name] = data(value)
          end
        end
      end

      # A constant's value as JSON-ready data. Lambdas inside it (a table of
      # handlers) are read in this walk: one of their own would come back to
      # the same constant without end
      def data(value)
        case value
        when Hash then value.map { |k, v| [k.to_s, data(v)] }.sort_by(&:first).to_h
        when Array then value.map { |v| data(v) }
        when Proc then follow(value) || {"proc" => value.source_location&.last}
        else ContentIdentity.plain(value)
        end
      end

      def follow(callable)
        return if @modules[callable]

        @modules[callable] = true
        callable_files(callable)
        nil
      end

      # Walks a constant path segment by segment, never triggering autoload
      # or const_missing
      # @return [Array(String, Object, String), nil] its full name, its value,
      #   and its autoload file when it isn't loaded
      def lookup(scope, reference)
        current = scope
        name = nil
        reference.delete_prefix("::").split("::").each_with_index do |segment, index|
          return nil unless current.is_a?(Module)

          places = index.zero? ? current.ancestors | [Object] : [current, *(current.ancestors - Object.ancestors)]
          holder = places.find { |place| place.const_defined?(segment, false) }
          return nil unless holder

          name = (holder == Object) ? segment : "#{holder.name}::#{segment}"
          pending = holder.autoload?(segment, false)
          return [name, nil, pending] if pending

          current = holder.const_get(segment, false)
        end
        [name, current, nil]
      rescue NameError
        nil
      end

      # A `def` outside any class is a private method of Object
      def top_level_methods(text)
        @top_level ||= Object.private_instance_methods(false).to_h { |name| [name.to_s, Object.instance_method(name)] }
          .select { |_, method| (path = method.source_location&.first) && readable?(path) }
        return if @top_level.empty?

        (text.scan(ContentIdentity::CALL).uniq & @top_level.keys).sort.each do |name|
          path = @top_level[name].source_location.first
          next unless owner_of(path).first == :user

          file(path, [Object])
          define(nil, name, @top_level[name])
        end
      end

      # A module and the modules it is nested in, innermost first
      def scopes_of(object)
        mod = object.is_a?(Module) ? object : object.class
        parts = mod.name.to_s.split("::")
        nesting = parts.size.downto(1).filter_map { |n| lookup(Object, parts.first(n).join("::"))&.at(1) }.grep(Module)
        ([mod] + nesting + [Object]).uniq
      end

      def receiver_of(callable)
        return callable.receiver if callable.is_a?(Method)
        return callable.owner if callable.is_a?(UnboundMethod)

        callable.binding.receiver
      rescue ArgumentError # a Proc with no binding (Symbol#to_proc, a curried method)
        Object
      end

      # A core class or module (String, Hash, Kernel): defined in C, with no
      # source location. Left out, so the identity doesn't depend on which
      # gems are loaded
      def core?(mod)
        mod.name && Object.const_source_location(mod.name)&.empty?
      rescue NameError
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
    private_constant :Walk
  end
end
