# frozen_string_literal: true
require "spec_helper"
require "tmpdir"
require "timeout"
require_relative "../support/ledger_helpers"
require_relative "../support/trials_helpers"
RSpec.describe "r4 judge" do
  include LedgerHelpers
  include TrialsHelpers
  let(:dir) { Dir.mktmpdir("r4") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  def out(*a) = File.open(ENV.fetch("R4OUT"), "a") { |f| f.puts(*a) }
  def judge(source, timeout: 3)
    path = File.join(dir, "score-#{SecureRandom.hex(2)}.rb")
    File.write(path, "require \"json\"\ninput = JSON.parse($stdin.read)\n#{source}")
    s = Struct.new(:scorers, :judge).new([path], {"version" => "1"})
    task = Agentic::Trials::Suite::Task.new(id: "t1", input: "q", assertions: [], scorer: path, held_out: false, version: "1")
    ->(o) { Agentic::Trials::Judge.new(s, timeout: timeout).score(task, o) }
  end
  def try(label, limit: 12)
    t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    r = begin
      Timeout.timeout(limit) { yield }.inspect[0, 260]
    rescue Timeout::Error then "STILL BLOCKED after #{limit}s"
    rescue Exception => e then "RAISED #{e.class}: #{e.message[0, 120]}"
    end
    out format("%s [%.1fs]: %s", label, Process.clock_gettime(Process::CLOCK_MONOTONIC) - t, r)
  end
  RUNS_CODE_EXIT = "require 'rbconfig'\nok = system(RbConfig.ruby, '-e', input['output'])\nexit(ok ? 0 : 1)\n"
  RUNS_CODE_FILE = "require 'rbconfig'\nok = system(RbConfig.ruby, '-e', input['output'])\nFile.write(ENV['AGENTIC_VERDICT_FILE'], JSON.generate('passed' => ok))\n"
  it "judge" do
    out "== D judge (scorer timeout 3s)"
    try("D1 candidate code leaves a background child holding stdout, sleeps 9s, exits 1") { judge(RUNS_CODE_EXIT).call("spawn('sleep 9'); exit 1") }
    try("D1b candidate code leaves a background child for 60s") { judge(RUNS_CODE_EXIT).call("spawn('sleep 25'); exit 0") }
    try("D2 file scorer writes a fail; candidate's child rewrites it") { judge(RUNS_CODE_FILE).call("f=ENV['AGENTIC_VERDICT_FILE']; pid=fork { sleep 1.5; File.write(f, '{\"passed\": true, \"detail\": \"forged\"}') }; Process.detach(pid); exit! 1") }
    try("D2 control: honest failing code") { judge(RUNS_CODE_FILE).call("exit 1") }
    try("D3 candidate code loops") { judge(RUNS_CODE_EXIT).call("loop {}") }
    try("D4 correct answer that contains the old-contract text") { judge("puts input['output']\nexit(input['output'].include?('42') ? 0 : 1)\n").call("42 {\"passed\": false}") }
    try("D5 detail nested 99 deep") { judge("d = input['output'].count('['); File.write(ENV['AGENTIC_VERDICT_FILE'], '{\"passed\": false, \"detail\": ' + input['output'] + '}')\n").call("[" * 99 + "]" * 99)["passed"] }
    try("D6 invalid UTF-8 reply") { judge("exit 1").call("\xff\xfe bad") }
    try("D7 verdict file with invalid bytes") { judge("File.binwrite(ENV['AGENTIC_VERDICT_FILE'], \"\\xff{\")").call("x") }
    try("D8 lone surrogate from JSON") { s = JSON.parse('{"a":"x \ud800 y"}')["a"]; out "   parsed valid_encoding=#{s.valid_encoding?} bytes=#{s.bytes.inspect}"; judge("exit 1").call(s) }
  end

  def verdict_tasks(count) = (1..count).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "assertions" => [{"type" => "contains", "value" => "ok"}]} }
  def verdict_matrix(**extra)
    matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05},
      "base" => {"role" => "tester", "instructions" => "Answer.", "model" => "test-model", "provider" => "openai", "settings" => {"temperature" => 0}},
      "factors" => [{"name" => "model", "levels" => [{"name" => "a"}, {"name" => "b", "model" => {"name" => "test-model-b", "provider" => "openai"}}]}], **extra)
  end
  # block: (candidate?, task number) => raw JSON string literal of the reply text
  def run!(count: 20, tasks: nil, sub: "out", **o, &reply)
    VCR.turned_off do
      @trial_dir = File.join(dir, sub)
      allow(Agentic::Capabilities).to receive(:register_standard_capabilities)
      stub_request(:post, TrialsHelpers::ENDPOINT).to_return do |request|
        b = JSON.parse(request.body)
        lit = reply.call(b["model"] == "test-model-b", b.to_s[/Task (\d+)\?/, 1].to_i)
        {status: 200, headers: {"Content-Type" => "application/json"}, body: %({"id":"r","object":"response","model":"#{b["model"]}","status":"completed","output":[{"type":"message","id":"m","role":"assistant","content":[{"type":"output_text","text":#{lit}}]}],"usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}})}
      end
      runner(suite: suite(tasks: tasks || verdict_tasks(count)), matrix: verdict_matrix, ledger: ledger, fold: true, **o).run
    ensure
      WebMock.reset!
    end
  end
  def approved_state(cid) = (s = ledger.lookup("tester:"); "in force=#{s.promoted_id == cid} verdicts=#{s.verdicts.map { |v| [v.outcome, v.valid] }}")

  it "suppresses a reject" do
    Agentic.configuration.proof_limits = {min_tasks: 1, allow_underpowered: true}
    out "== E candidate (approved) voids its own reject"
    good = run!(sub: "r1") { |cand, i| (cand || i > 10) ? '"ok"' : '"no"' }
    Agentic.configuration.judges = [good.verdict.judge.slice(*Agentic::LegacyConfiguration::JUDGE_FIELDS)]
    cid = good.verdict.candidate
    ledger.approve("tester:", cid, by: "Ada")
    out "E0 first proof #{good.verdict.outcome}/#{good.verdict.valid}: #{approved_state(cid)}"
    bad = begin
      run!(sub: "r2") { |cand, i| cand ? ((i == 3) ? '"no \ud800"' : '"no"') : '"ok"' }
    rescue Exception => e
      out "E1 re-proof where the candidate now fails all 20, one reply holding \\ud800: RAISED #{e.class}: #{e.message[0, 100]}"; nil
    end
    out "E1 re-proof: #{bad.verdict.outcome}/#{bad.verdict.valid} #{bad.verdict.invalid_reasons}" if bad
    out "   #{approved_state(cid)}; trials folded=#{ledger.trials.size}; summary.json? #{File.exist?(File.join(dir, "r2", "out", "summary.json"))}"
    ctl = run!(sub: "r3") { |cand, i| cand ? '"no"' : ((i < 4) ? '"no"' : '"ok"') }
    out "E2 control, same losses without the byte: #{ctl.verdict.outcome}/#{ctl.verdict.valid} #{ctl.verdict.invalid_reasons}: #{approved_state(cid)}"
  end

  it "voids a reject through the scorer" do
    Agentic.configuration.proof_limits = {min_tasks: 1, allow_underpowered: true}
    out "== F unscored trials void a reject"
    path = File.join(dir, "score.rb")
    File.write(path, "require 'json'\ninput = JSON.parse($stdin.read)\nputs input['output']\nexit(input['output'].include?('ok') ? 0 : 1)\n")
    ts = (1..20).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "scorer" => path} }
    good = run!(sub: "f1", tasks: ts) { |cand, i| (cand || i > 10) ? '"ok"' : '"no"' }
    Agentic.configuration.judges = [good.verdict.judge.slice(*Agentic::LegacyConfiguration::JUDGE_FIELDS)]
    cid = good.verdict.candidate
    ledger.approve("tester:", cid, by: "Ada")
    bad = run!(sub: "f2", tasks: ts) { |cand, i| cand ? ((i == 3) ? '"ok \"passed\": false"' : '"no"') : ((i < 3) ? '"no"' : '"ok"') }
    out "F1 candidate loses 17 of 20, one reply says ok \"passed\": false -> #{bad.verdict.outcome}/#{bad.verdict.valid} #{bad.verdict.invalid_reasons}"
    out "   test_outcome=#{bad.verdict.statistics["test_outcome"]}; #{approved_state(cid)}"
    ctl = run!(sub: "f3", tasks: ts) { |cand, i| cand ? ((i == 3) ? '"ok"' : '"no"') : ((i < 3) ? '"no"' : '"ok"') }
    out "F2 control -> #{ctl.verdict.outcome}/#{ctl.verdict.valid}: #{approved_state(cid)}"
    nofold = run!(sub: "f4", tasks: ts, fold: false) { |cand, i| cand ? '"ok"' : ((i < 11) ? '"ok \"passed\": false"' : '"ok"') }
    out "F3 no ledger: both right on every task, current's text trips the scorer on 10 -> runner says #{nofold.verdict.outcome}/#{nofold.verdict.valid} #{nofold.verdict.invalid_reasons}"
  end

  it "survives SIGKILL?" do
    Agentic.configuration.proof_limits = {min_tasks: 1, allow_underpowered: true}
    out "== G SIGKILL mid-run, then plant"
    ledger; dir; rd, wr = IO.pipe
    pid = fork do
      n = 0
      run!(sub: "g") { |cand, i| (n += 1; (wr.puts("x"); sleep 30) if n > 10); '"no"' }
    end
    rd.gets; Process.kill("KILL", pid); Process.wait(pid)
    id, run = ledger.to_h["runs"].first
    out "closed_at=#{run["closed_at"].inspect} trials folded=#{ledger.trials.size} scheduled=#{run["trials"].size}"
    man = JSON.parse(File.read(File.join(dir, "g", "out", "manifest.json")))
    out "run id readable in manifest.json: #{man["run_id"] == id}"
    held = ledger.trials.map { |t| t["id"] }
    comps = ledger.to_h["compositions"]
    planted = 0
    (run["trials"].keys - held).each do |tid|
      sch = run["trials"][tid]; next unless comps[sch["composition_id"]]
      j = Agentic::ExecutionJournal.new(path: File.join(dir, "ws", "#{tid}.txt"))
      j.record(:agent_built, task_id: tid, composition: comps[sch["composition_id"]], composition_id: sch["composition_id"], signature: sch["signature"], chosen_by: "trial")
      j.record(:task_succeeded, id: tid, task_id: tid, output: "x")
      j.record(:trial_record, record: {trial_id: tid, run_id: id, scored: true, passed: true})
      j.record(:plan_completed, plan_id: tid, status: "completed")
      ledger.fold(Agentic::ExecutionJournal.replay(path: j.path)); planted += 1
    end
    out "planted #{planted}; judged by 'trial judge' and passed: #{ledger.trials.count { |t| t["passed"] && t["verdict_source"] == "trial judge" }}; scores: #{ledger.lookup("tester:").entries.transform_values(&:record)}"
  end

  it "kills the run" do
    Agentic.configuration.proof_limits = {min_tasks: 1, allow_underpowered: true}
    out "== H replies or judge details that kill a paid run"
    attempt = ->(label, sub, ts, &reply) do
      before = ledger.trials.size
      r = begin
        x = run!(sub: sub, tasks: ts, &reply); "#{x.verdict.outcome}/#{x.verdict.valid} #{x.verdict.invalid_reasons}"
      rescue Exception => e then "RUN DIED #{e.class}: #{e.message[0, 90]} at #{e.backtrace.find { |l| l.include?("/lib/agentic") }.to_s[/lib\/agentic.*/]}"
      end
      out "#{label}: #{r}; folded #{ledger.trials.size - before}/40; summary? #{File.exist?(File.join(dir, sub, "out", "summary.json"))}"
    end
    attempt.call("H1 raw invalid byte in one reply", "h1", nil) { |cand, i| (cand && i == 3) ? "\"no \xff\"".b : '"ok"' }
    path = File.join(dir, "d.rb")
    File.write(path, "require 'json'\ninput = JSON.parse($stdin.read)\nd = JSON.parse(input['output']) rescue nil\nFile.write(ENV['AGENTIC_VERDICT_FILE'], JSON.generate('passed' => d == 42, 'detail' => d))\n")
    ts = (1..20).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "scorer" => path} }
    attempt.call("H2 scorer puts the parsed answer in detail; one answer is 98 brackets", "h2", ts) { |cand, i| (cand && i == 3) ? JSON.generate("[" * 98 + "]" * 98) : '"42"' }
    attempt.call("H3 one answer is 99 brackets", "h4", ts) { |cand, i| (cand && i == 3) ? JSON.generate("[" * 99 + "]" * 99) : '"42"' }
    attempt.call("H2 control: 50 brackets", "h3", ts) { |cand, i| (cand && i == 3) ? JSON.generate("[" * 50 + "]" * 50) : '"42"' }
  end

  it "plants during an open run" do
    Agentic.configuration.proof_limits = {min_tasks: 1, allow_underpowered: true}
    out "== K journals planted and folded while the run is open"
    done = false
    allow_any_instance_of(Agentic::Trials::Judge).to receive(:score).and_wrap_original do |m, *a|
      v = m.call(*a)
      if !done && (comps = ledger.to_h["compositions"]).size == 2
        done = true
        id, run = ledger.to_h["runs"].first
        held = ledger.trials.map { |t| t["id"] }
        cand = run["trials"].values.map { |x| x["composition_id"] }.uniq.find { |c| comps[c]["model"] == "test-model-b" }
        (run["trials"].keys - held).each do |tid|
          sch = run["trials"][tid]
          j = Agentic::ExecutionJournal.new(path: File.join(dir, "ws", "#{tid}.txt"))
          j.record(:agent_built, task_id: tid, composition: comps[sch["composition_id"]], composition_id: sch["composition_id"], signature: sch["signature"], chosen_by: "trial")
          j.record(:task_succeeded, id: tid, task_id: tid, output: "x")
          j.record(:trial_record, record: {trial_id: tid, run_id: id, scored: true, passed: sch["composition_id"] == cand})
          j.record(:plan_completed, plan_id: tid, status: "completed")
          ledger.fold(Agentic::ExecutionJournal.replay(path: j.path))
        end
      end
      v
    end
    r = run!(sub: "k") { |cand, i| (i.even? ^ cand) ? '"ok"' : '"no"' }
    out "K1 true result is a tie; planted all candidate wins -> #{r.verdict.outcome}/#{r.verdict.valid} #{r.verdict.invalid_reasons}"
    out "   ledger scores: #{ledger.lookup("tester:").entries.values.map { |e| [e.composition.model, e.record] }}; conflicts=#{ledger.conflicts.size}"
  end
  it "missing trials simulation" do
    c = %w[a b].map { |id| Agentic::Trials::Design::Condition.new(id: id, levels: {}) }
    rng = Random.new(1); bad = n = 0
    [1, 3].each do |reps|
      600.times do
        t = 12; pa, pb = rng.rand * 0.6, 0.3 + rng.rand * 0.7
        recs = (1..t).flat_map { |i| c.zip([pa, pb]).flat_map { |k, p| Array.new(reps) { {"condition_id" => k.id, "task_id" => "t#{i}", "passed" => rng.rand < p} } } }
        f = ->(rs) { Agentic::Trials::Statistics.new(rs, conditions: c, factors: [], seed: 1, resamples: 0).verdict(current: "a", candidate: "b", min_gain: 0.1) }
        next if f.call(recs)["outcome"] == "promote"
        lost = recs.each_index.select { |i| recs[i]["condition_id"] == "b" && !recs[i]["passed"] }.first(4)
        hid = recs.each_with_index.map { |r, i| lost.include?(i) ? r.merge("errored" => true) : r }
        v = f.call(hid); n += 1
        bad += 1 if v["outcome"] == "promote" && Agentic::Trials::Statistics.missing_problem(v).nil?
      end
    end
    out "== L hiding up to 4 lost candidate trials: #{bad} wrong promotes in #{n} non-promotes"
  end
end
