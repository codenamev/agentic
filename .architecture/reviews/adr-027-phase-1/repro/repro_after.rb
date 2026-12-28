require "agentic"
Agentic.initialize_agent_assembly
spec = Agentic::CapabilitySpecification.new(name: "text_generation", description: "mine", version: "1.0.0",
  inputs: {prompt: {type: "string", required: true}}, outputs: {response: {type: "string"}})
prov = Agentic::CapabilityProvider.new(capability: spec, implementation: ->(i) { {response: "x"} })
begin
  Agentic.register_capability(spec, prov)
  puts "case B: ok"
rescue => e
  puts "case B: #{e.class} < #{e.class.superclass}: #{e.message}"
end
# Same code, closure over different value
mk = ->(v) { Agentic::CapabilityProvider.new(capability: Agentic::CapabilitySpecification.new(name: "greet", description: "g", version: "1.0.0", inputs: {}, outputs: {}), implementation: ->(i) { {v: v} }) }
s2 = Agentic::CapabilitySpecification.new(name: "greet", description: "g", version: "1.0.0", inputs: {}, outputs: {})
Agentic.register_capability(s2, mk.call("hello"))
Agentic.register_capability(s2, mk.call("goodbye"))
puts "case C: closure swap silently accepted; hash=#{Agentic::AgentCapabilityRegistry.instance.content_hash("greet")[0, 12]}"
p Agentic::Errors::CapabilityConflictError.ancestors.take(5)
