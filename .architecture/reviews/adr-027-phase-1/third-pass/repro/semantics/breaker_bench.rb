require "agentic"
require "benchmark"
require "tmpdir"
require "json"
# Lookup cost when every trial is in the looked-up signature (worst case for the breaker sort),
# with and without the breaker, and with many approvals and verdicts
Dir.mktmpdir do |dir|
  sig = "writer:summarize"
  comps = 3.times.map { |c| format("%012x", c) }
  [10_000, 100_000].each do |n|
    data = {"format" => 2, "compositions" => comps.to_h { |c| [c, {"capabilities" => [], "model" => "m#{c}"}] },
            "trials" => {}, "plans" => {}, "verdicts" => {}, "approvals" => {}, "breaker_resets" => [], "forgotten" => [], "conflicts" => [], "legacy" => nil}
    n.times do |i|
      at = (Time.utc(2026, 1, 1) + i).iso8601(3)
      data["trials"]["t#{i}"] = {"id" => "t#{i}", "signature" => sig, "composition_id" => comps[i % 3], "completed" => i % 7 != 0,
        "errored" => i % 7 == 0, "error_type" => (i % 7 == 0 ? "Agentic::Errors::LlmServerError" : nil),
        "passed" => (i % 7 == 0 ? nil : i.even?), "at" => at, "recorded_at" => at}
    end
    path = File.join(dir, "l#{n}.json")
    File.write(path, JSON.pretty_generate(data))
    ledger = Agentic::CompositionLedger.new(path: path)
    with = Benchmark.realtime { 3.times { ledger.lookup(sig) } } / 3
    Agentic::CompositionLedger.class_eval { alias_method :__breaker, :breaker; define_method(:breaker) { |_| nil } }
    without = Benchmark.realtime { 3.times { ledger.lookup(sig) } } / 3
    Agentic::CompositionLedger.class_eval { alias_method :breaker, :__breaker }
    # 1000 approvals and verdicts in another signature
    1000.times { |i| data["approvals"]["a#{i}"] = {"id" => "a#{i}", "signature" => "other", "composition_id" => "x", "verdict_id" => "v#{i}", "by" => "x", "approved_at" => "2026-01-01T00:00:00Z"} }
    File.write(path, JSON.pretty_generate(data))
    approvals = Benchmark.realtime { 3.times { ledger.lookup(sig) } } / 3
    parse = Benchmark.realtime { 3.times { JSON.parse(File.read(path)) } } / 3
    puts JSON.generate(trials_in_signature: n, lookup_s: with.round(3), lookup_without_breaker_s: without.round(3),
      lookup_with_1000_approvals_s: approvals.round(3), json_parse_only_s: parse.round(3))
  end
end
