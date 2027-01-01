module Agentic::ContentIdentity
  def self.installed?(spec)
    Gem.path.any? { |dir| within?(File.expand_path(spec.full_gem_path), File.join(File.expand_path(dir), "gems")) }
  end
  def self.owner_of(file)
    path = File.expand_path(file)
    return [:gem, "agentic", Agentic::VERSION] if within?(path, AGENTIC_LIB)
    return [:stdlib] if STDLIB_DIRS.any? { |dir| within?(path, dir) }
    spec = Gem.loaded_specs.each_value.find { |s| s.name != "agentic" && installed?(s) && within?(path, File.expand_path(s.full_gem_path)) }
    spec ? [:gem, spec.name, spec.version.to_s] : [:user]
  end
end
