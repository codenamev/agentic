require "agentic"
# Uses CompositionLedger#breaker itself on simulated per-task outcomes
ledger = Agentic::CompositionLedger.new(path: "/nonexistent/l.json", configuration: Agentic::LegacyConfiguration.new)
T = ->(type) { type == :ok ? {"completed" => true, "errored" => false} : {"errored" => true, "error_type" => "Agentic::Errors::#{type}"} }
patterns = {
  "hard down: every task 5xx" => {LlmServerError: 1.0},
  "overload: 60% 5xx, 40% timeout" => {LlmServerError: 0.6, LlmTimeoutError: 0.4},
  "network: 50% refused, 50% timeout" => {LlmNetworkError: 0.5, LlmTimeoutError: 0.5},
  "429 storm + 5xx, 50/50" => {LlmRateLimitError: 0.5, LlmServerError: 0.5},
  "brownout: 50% ok, 50% 5xx" => {ok: 0.5, LlmServerError: 0.5},
  "brownout: 20% ok, 80% 5xx" => {ok: 0.2, LlmServerError: 0.8},
  "degraded: 34% each 5xx/timeout/network" => {LlmServerError: 0.34, LlmTimeoutError: 0.33, LlmNetworkError: 0.33}
}
rng = Random.new(1)
sims = 2000
patterns.each do |label, dist|
  res = [10, 20, 50].to_h do |len|
    tripped = 0
    first = []
    sims.times do
      trials = []
      hit = nil
      len.times do |i|
        r = rng.rand
        acc = 0
        type = dist.find { |_, p| (acc += p) >= r }&.first || dist.keys.last
        trials << T.call(type)
        if ledger.send(:breaker, trials)
          hit = i + 1
          break
        end
      end
      if hit
        tripped += 1
        first << hit
      end
    end
    [len, {"p_trip" => (tripped.to_f / sims).round(3), "median_tasks" => first.sort[first.size / 2]}]
  end
  puts format("%-42s %s", label, res.map { |l, v| "L=#{l}: #{(v["p_trip"] * 100).round(1)}% (median #{v["median_tasks"] || "-"})" }.join("  "))
end
