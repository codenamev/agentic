require "json"
require "agentic"
require "benchmark"
reg = Agentic::AgentCapabilityRegistry.instance
reg.clear
t = Benchmark.realtime { Agentic::Capabilities.register_standard_capabilities }
names = reg.list.keys
per = names.map do |n|
  spec = reg.get(n); prov = reg.get_provider(n)
  [n, Benchmark.realtime { 20.times { Agentic::AgentCapabilityRegistry.content_hash(spec, prov) } } / 20 * 1000]
end
puts JSON.generate(ruby: RUBY_VERSION, standard_caps: names.size, register_all_ms: (t * 1000).round(2),
  content_hash_ms: per.to_h { |n, ms| [n, ms.round(3)] },
  hashes: names.to_h { |n| [n, reg.content_hash(n)[0, 12]] })
# Per-assembly: strategy candidates + choose with a 10k ledger is measured elsewhere; here the composition work alone
strategy = Agentic::EvidenceCompositionStrategy.new(ledger: nil, role: "writer", model: "gpt-4o-mini", candidate_models: [{model: "gpt-4.1-mini", provider: "openai"}])
req = names.first(2).to_h { |n| [n, {}] }
ms = Benchmark.realtime { 1000.times { strategy.evidence?(req, reg); strategy.select_capabilities(req, reg) } }
puts "per assembly (no ledger) ms: #{(ms).round(3)}"
