require "agentic"
require "tmpdir"
R = Agentic::AgentCapabilityRegistry
module Svc; def self.call(_) = {answer: "v1"}; end
spec = Agentic::CapabilitySpecification.new(name: "lookup", description: "d", version: "1.0.0")
impl = ->(inputs) { Svc.call(inputs) }
reg = R.instance
reg.clear
reg.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: impl))
h1 = reg.content_hash("lookup", "1.0.0")
module Svc; def self.call(_) = {answer: "v2, entirely different behaviour"}; end
reg.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(inputs) { Svc.call(inputs) }))
puts "lambda delegating to a service: hash unchanged=#{h1 == reg.content_hash("lookup", "1.0.0")}, now returns #{reg.get_provider("lookup", "1.0.0").execute({}).inspect}"

class Base; def call(_) = "base v1"; end
class Tool < Base; end
puts "class impl, inherited method: #{R.implementation_code(Tool).inspect}"

# Journal round trip of a composition id with symbol-valued reasoning options
c = Agentic::Composition.new(model: "m", settings: Agentic::Composition.settings_of(Agentic::LlmConfig.new(model: "m", additional_options: {reasoning: {effort: :high}}, temperature: 1)))
Dir.mktmpdir do |d|
  j = Agentic::ExecutionJournal.new(path: File.join(d, "j.jsonl"))
  j.record(:agent_built, task_id: "t", description: "x", composition: c.to_h, composition_id: c.id, signature: "s")
  b = Agentic::ExecutionJournal.replay(path: File.join(d, "j.jsonl")).events.first
  puts "journal round trip: stored id #{b[:composition_id]} recomputed #{Agentic::Composition.from_h(b[:composition]).id}"
end
