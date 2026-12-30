require "agentic"
require "benchmark"
require "tmpdir"
require "json"
Agentic.configure { |c| c.access_token = "test-token" }
reg = Agentic::AgentCapabilityRegistry.instance
reg.clear
Agentic::Capabilities.register_standard_capabilities
req = {"text_generation" => {importance: 1.0}, "summarization" => {importance: 0.5}}
mk = ->(ledger) {
  Agentic::EvidenceCompositionStrategy.new(ledger: ledger, role: "writer", model: "gpt-4o-mini", provider: nil,
    candidate_models: [{model: "gpt-4.1-mini", provider: "openai"}], instructions: "x" * 64, settings: {})
}
Dir.mktmpdir do |dir|
  n = 200
  t = Benchmark.realtime { n.times { s = mk.(nil); s.evidence?(req, reg); s.select_capabilities(req, reg) } }
  puts "no ledger: #{(t / n * 1000).round(3)} ms per assembly"
  host = (Benchmark.realtime { n.times { Agentic::Composition.host_for(Agentic.configuration, "openai") } } rescue 0)
  puts "host_for(openai) cold: #{(host / n * 1000).round(3)} ms"
  [10_000, 100_000].each do |size|
    s0 = mk.(nil)
    sig = s0.signature_for(req)
    comp = s0.candidates(req, reg).first
    data = {"format" => 2, "compositions" => {comp.id => JSON.parse(JSON.generate(comp.to_h))}, "trials" => {}, "plans" => {}, "verdicts" => {}, "forgotten" => [], "conflicts" => [], "legacy" => nil}
    size.times { |i| data["trials"]["t#{i}"] = {"id" => "t#{i}", "signature" => (i % 20).zero? ? sig : "other#{i % 20}", "composition_id" => comp.id, "completed" => true, "passed" => i.even?, "failed" => i.odd?, "at" => "2026-12-01T00:00:00Z", "journal" => "/x/run-#{i}.jsonl"} }
    path = File.join(dir, "l#{size}.json")
    File.write(path, JSON.pretty_generate(data))
    ledger = Agentic::CompositionLedger.new(path: path)
    k = 10
    t = Benchmark.realtime { k.times { s = mk.(ledger); s.evidence?(req, reg); s.select_capabilities(req, reg) } }
    puts "ledger #{size} trials: #{(t / k * 1000).round(1)} ms per assembly (#{mk.(ledger).last_choice.inspect[0, 0]})"
  end
end
