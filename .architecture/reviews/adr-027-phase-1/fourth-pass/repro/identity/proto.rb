# Prototype: a constant's *file* stands for its value; definitions dropped except the entry
module Agentic::ContentIdentity
  class Walk
    def constant(reference, scopes)
      (reference.start_with?("::") ? [Object] : scopes).filter_map { |s| lookup(s, reference) }.uniq(&:first).each do |name, value, pending|
        if pending then file(pending, [Object]) if readable?(pending)
        elsif value.is_a?(Module) then module_files(value)
        else
          follow(value) if value.is_a?(Proc)
          path = Object.const_source_location(name)&.first
          @constants[name] = true
          file(path, scopes_of(name.include?("::") ? Object.const_get(name[/.*(?=::)/]) : Object)) if path && readable?(path)
        end
      end
    end
    # Definitions of the entry's own ancestry only: that is always loaded
    alias_method :define_any, :define
    def define(owner, name, callable)
      own = @entry_module && (@entry_module.ancestors | @entry_module.singleton_class.ancestors)
      define_any(owner, name, callable) if own&.include?(owner)
    end
    alias_method :init0, :initialize
    def initialize(entry) = (@entry_module = (entry if entry.is_a?(Module)); init0(entry))
    def to_h = {"definitions" => @definitions.uniq.sort_by(&:to_s), "entry" => @entry, "files" => @files.values.sort, "libraries" => @libraries.sort.to_h, "unreadable" => @unreadable.sort_by(&:to_s)}
  end
end
