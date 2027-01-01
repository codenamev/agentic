require "agentic"
require "tmpdir"
Dir.mktmpdir do |dir|
  ledger = Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json"))
  sig = "writer:text_generation"
  # R1: a promote resting on zero trials, with no expiry, is recorded valid
  v = ledger.record_verdict(Agentic::Verdict.new(plan: {"created_at" => "2000-01-01T00:00:00Z"}, outcome: "promote",
    trials: [], candidate: "deadbeef0000", signature: sig))
  puts "R1 zero-trial promote: valid=#{v.valid} reasons=#{v.invalid_reasons.inspect} expired?=#{v.expired?(Time.now + 10 * 365 * 86400)}"
  puts "R1 standing.promoted_id=#{ledger.lookup(sig).promoted_id.inspect}"

  # R2: a later valid reject of the same candidate doesn't supersede the promote
  ledger.record_verdict(Agentic::Verdict.new(plan: {"created_at" => "2000-01-01T00:00:00Z"}, outcome: "reject",
    trials: [], candidate: "deadbeef0000", signature: sig, decided_at: (Time.now.utc + 60).iso8601(3)))
  st = ledger.lookup(sig)
  puts "R2 verdicts=#{st.verdicts.map(&:outcome).inspect} latest=#{st.verdicts.last.outcome} promoted_id=#{st.promoted_id.inspect}"
end
