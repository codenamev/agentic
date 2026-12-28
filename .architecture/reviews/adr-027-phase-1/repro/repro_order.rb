require "agentic"
Agentic.logger.level = begin
  Logger::FATAL
rescue
  nil
end
# User registers their own text_generation 1.0.0 BEFORE assembly is initialized
spec = Agentic::CapabilitySpecification.new(name: "text_generation", description: "mine", version: "1.0.0",
  inputs: {prompt: {type: "string", required: true}}, outputs: {response: {type: "string"}})
prov = Agentic::CapabilityProvider.new(capability: spec, implementation: ->(i) { {response: "x"} })
Agentic::AgentCapabilityRegistry.instance.register(spec, prov)
begin
  Agentic.initialize_agent_assembly
  puts "case A: init ok"
rescue => e
  puts "case A: #{e.class}: #{e.message}"
end
p Agentic.instance_variable_get(:@agent_capability_registry).nil?
# Retry: half-initialized?
begin
  Agentic.register_capability(spec, prov)
  puts "case A2: ok"
rescue => e
  puts "case A2: #{e.class}: #{e.message}"
end
