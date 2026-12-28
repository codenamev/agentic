require "agentic"
v = Agentic::Verdict.new(plan: {"created_at" => "2000-01-01T00:00:00Z"}, outcome: "promote", trials: ["x"],
  validity: {"expires_at" => (Time.now.utc + 86400).iso8601, "uses" => 0})
puts "uses: 0 -> promotes?=#{v.promotes?}"
begin; Agentic::CompositionLedger.new(path: "/tmp/nonexistent-ledger.json", min_runs: 2); rescue ArgumentError => e; puts "min_runs: #{e.message}"; end
