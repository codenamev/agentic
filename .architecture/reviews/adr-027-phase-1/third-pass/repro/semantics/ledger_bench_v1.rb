# frozen_string_literal: true
require "agentic"
require "benchmark"
require "json"
require "tmpdir"
require "objspace"

def rss_mb = `ps -o rss= -p #{Process.pid}`.to_i / 1024.0

def trial(i, sig, comp)
  {"completed" => true, "truncated" => false, "declined" => false, "finish_reason" => "stop", "passed" => i.even?, "failed" => i.odd?,
   "verdict_source" => "evaluation", "id" => SecureRandom.uuid, "plan_id" => "p#{i}", "task_id" => "task-#{i}", "attempt" => 1,
   "signature" => sig, "composition_id" => comp, "chosen_by" => "evidence", "parts_mismatch" => false,
   "model" => "gpt-4o-mini-2024-07-18", "cost" => 0.0001, "tokens" => 250,
   "llm_attempts" => [{"attempt" => 1, "outcome" => "ok", "error_type" => nil, "model" => "gpt-4o-mini", "cost" => 0.0001}],
   "started_at" => Time.now.utc.iso8601(3), "at" => Time.now.utc.iso8601(3), "journal" => "/Users/someone/.agentic/journals/run-#{i}.jsonl"}
end

def write_journal(path, sig)
  j = Agentic::ExecutionJournal.new(path: path)
  comp = Agentic::Composition.new(capabilities: [{name: "summarize", version: "1.0.0", sha256: "a" * 64}], model: "gpt-4o-mini")
  j.record(:agent_built, task_id: "t1", composition: comp.to_h, composition_id: comp.id, signature: sig, chosen_by: "default", reason: "x")
  j.record(:task_succeeded, task_id: "t1", description: "d", output: "o", completed: true, truncated: false, total_tokens: 10, cost: 0.001)
  j.record(:plan_completed, plan_id: "plan-#{SecureRandom.hex(4)}", status: "completed")
end

Dir.mktmpdir do |dir|
  [1_000, 10_000, 100_000].each do |n|
    sigs = (0...20).map { |s| "role#{s}:summarize+text_generation" }
    comps = (0...5).map { |c| format("%012x", c) }
    data = {"format" => 2, "compositions" => comps.to_h { |c| [c, {"capabilities" => [], "model" => "m#{c}"}] },
            "trials" => {}, "verdicts" => {}, "forgotten" => [], "legacy" => nil}
    n.times { |i| t = trial(i, sigs[i % 20], comps[i % 5]); data["trials"][t["id"]] = t }
    path = File.join(dir, "ledger-#{n}.json")
    File.write(path, JSON.pretty_generate(data))
    data = nil
    GC.start
    ledger = Agentic::CompositionLedger.new(path: path)
    size = File.size(path) / 1024.0 / 1024
    r0 = rss_mb
    alloc0 = GC.stat(:total_allocated_objects)
    lookup = Benchmark.realtime { ledger.lookup(sigs[0]) }
    alloc = GC.stat(:total_allocated_objects) - alloc0
    r1 = rss_mb
    lookups3 = Benchmark.realtime { 3.times { ledger.lookup(sigs[1]) } } / 3
    jp = File.join(dir, "j-#{n}.jsonl")
    write_journal(jp, sigs[0])
    state = Agentic::ExecutionJournal.replay(path: jp)
    File.write(path + ".v1", "{}") if ENV["V1"]; fold = Benchmark.realtime { ledger.fold(state) }
    refold = Benchmark.realtime { ledger.fold(state) }
    sigs_t = Benchmark.realtime { ledger.signatures }
    puts JSON.generate(trials: n, file_mb: size.round(1), lookup_s: lookup.round(3), lookup_avg_s: lookups3.round(3),
      lookup_alloc_objects: alloc, rss_growth_mb: (r1 - r0).round(1), rss_mb: r1.round(0),
      fold_one_new_trial_s: fold.round(3), refold_noop_s: refold.round(3), signatures_s: sigs_t.round(3))
  end
end
