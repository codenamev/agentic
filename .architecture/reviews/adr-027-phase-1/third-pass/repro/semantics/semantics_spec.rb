# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "agentic/cli"
require_relative "../support/ledger_helpers"
require_relative "../support/trials_helpers"

# Review 3 repros: plan floors, judges, approvals, breaker, plan timing
RSpec.describe "review3: semantics" do
  include LedgerHelpers
  include TrialsHelpers

  let(:dir) { Dir.mktmpdir("r3sem") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:configuration) { offline_configuration }
  let(:spec_task) do
    Agentic::Task.new(description: "Add the numbers", input: {}, capabilities: ["summarize"],
      agent_spec: Agentic::AgentSpecification.new(name: "tester", description: "Adds", instructions: "Answer with a number."))
  end

  around do |example|
    @trial_dir = dir
    VCR.turned_off { example.run }
  ensure
    WebMock.reset!
    FileUtils.remove_entry(dir)
  end

  before do
    allow(Agentic).to receive(:configuration).and_return(configuration)
    allow(Agentic.configuration).to receive(:agent_store_path).and_return(File.join(dir, "agents"))
    allow(Agentic::Capabilities).to receive(:register_standard_capabilities)
    %w[summarize text_generation].each do |name|
      spec = Agentic::CapabilitySpecification.new(name: name, description: name, version: "1.0.0")
      Agentic::AgentCapabilityRegistry.instance.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {} }))
    end
  end

  def tasks(count = 20)
    (1..count).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "assertions" => [{"type" => "contains", "value" => "ok"}]} }
  end

  def twin_matrix(decision: {"min_gain" => 0.1, "alpha" => 0.05}, **extra)
    matrix(:design => {"type" => "verdict"}, "decision" => decision,
      "base" => {"role" => "tester", "purpose" => "Adds", "instructions" => "Answer with a number.", "model" => "test-model",
                 "provider" => "openai", "settings" => {"temperature" => 0},
                 "capabilities" => [{"name" => "summarize", "version" => "1.0.0"}, {"name" => "text_generation", "version" => "1.0.0"}]},
      "factors" => [{"name" => "model", "levels" => [{"name" => "a"}, {"name" => "b", "model" => {"name" => "test-model-b", "provider" => "openai"}}]}],
      **extra)
  end

  def run_trial(reply: ->(body) { (body["model"] == "test-model-b") ? "ok" : "no" }, list_judge: true, io: StringIO.new, count: 20, decision: {"min_gain" => 0.1, "alpha" => 0.05}, **options)
    WebMock.reset!
    stub_model { |body| reply.call(body) }
    result = runner(suite: suite(tasks: tasks(count)), matrix: twin_matrix(decision: decision), ledger: ledger, fold: true, io: io, **options).run
    configuration.judges = [result.verdict.judge] if list_judge
    result
  end

  def provider
    Agentic::AssemblingAgentProvider.new(Agentic::LlmConfig.new(model: "test-model", provider: :openai, temperature: 0),
      ledger: Agentic::CompositionLedger.new(path: ledger.path), candidate_models: [{model: "test-model-b", provider: "openai"}])
  end

  def runtime_choice = provider.get_agent_for_task(spec_task).assembly

  def cli(*args)
    out = StringIO.new
    err = StringIO.new
    $stdout = out
    $stderr = err
    begin
      Agentic::CLI.start(args)
    rescue SystemExit
      nil
    end
    out.string + err.string
  ensure
    $stdout = STDOUT
    $stderr = STDERR
  end

  # runtime journal of errored / completed attempts for one composition
  def fold_runtime(composition, signature, outcomes, at: nil)
    path = File.join(dir, "rt-#{SecureRandom.hex(4)}.jsonl")
    j = Agentic::ExecutionJournal.new(path: path)
    outcomes.each_with_index do |o, i|
      j.record(:agent_built, task_id: "x#{i}", description: "d", signature: signature, composition_id: composition.id,
        composition: composition.to_h, chosen_by: "evidence", reason: "r")
      if o == :ok
        j.record(:task_succeeded, task_id: "x#{i}", description: "d", output: "ok", completed: true)
      else
        j.record(:task_failed, task_id: "x#{i}", description: "d", error: "e", error_type: "Agentic::Errors::#{o}")
      end
    end
    j.record(:plan_completed, plan_id: "p-#{SecureRandom.hex(3)}", status: "completed")
    if at
      # rewrite the journal's own times, as another machine's clock wrote them
      lines = File.readlines(path).map { |l| h = JSON.parse(l); h["at"] = at; JSON.generate(h) }
      File.write(path, lines.join("\n") + "\n")
    end
    ledger.fold(Agentic::ExecutionJournal.replay(path: path))
    path
  end

  describe "4a: plan floors" do
    it "alpha 1 and min_gain 0: identical versions get a valid, approvable promote" do
      # both versions answer the same: right on odd tasks, wrong on even
      same = ->(body) { (body.to_s =~ /Task (\d+)\?/ && $1.to_i.odd?) ? "ok" : "no" }
      result = run_trial(reply: same, decision: {"min_gain" => 0.0, "alpha" => 1.0})
      v = result.verdict
      approved = begin
        ledger.approve(v.signature, v.candidate, by: "ops")["verdict_id"]
      rescue ArgumentError => e
        e.message
      end
      puts "\nR3_FLOOR_ALPHA1 #{JSON.generate(outcome: v.outcome, valid: v.valid, reasons: v.invalid_reasons, mean: v.statistics["mean_difference"], p: v.statistics["p_value"], approved: approved, picks: runtime_choice.composition.id == v.candidate)}"
    end

    it "one task, alpha 1: a verdict on 2 trials is valid" do
      result = run_trial(count: 1, decision: {"min_gain" => 0.0, "alpha" => 1.0})
      v = result.verdict
      plan = ledger.to_h["plans"].values.first
      puts "\nR3_FLOOR_ONE_TASK #{JSON.generate(outcome: v.outcome, valid: v.valid, reasons: v.invalid_reasons, verdict_trials: plan.dig("sample_size", "verdict_trials"), trials: v.trials.size)}"
    end

    it "matrices with nonsense rules are accepted" do
      rows = {"alpha 1" => {"decision" => {"min_gain" => 0.1, "alpha" => 1.0}},
              "alpha 0" => {"decision" => {"min_gain" => 0.1, "alpha" => 0.0}},
              "min_gain 0" => {"decision" => {"min_gain" => 0.0}},
              "min_gain -0.5" => {"decision" => {"min_gain" => -0.5}},
              "max_errors 1.0" => {"max_errors" => 1.0},
              "max_errors 2" => {"max_errors" => 2},
              "max_truncation 1" => {"max_truncation" => 1.0},
              "ceiling 0 floor 1" => {"ceiling" => 0.0, "floor" => 1.0},
              "validity.days 100000" => {"validity" => {"days" => 100_000}}}
      out = rows.to_h do |label, extra|
        decision = extra.delete("decision") || {"min_gain" => 0.1}
        [label, begin
          twin_matrix(decision: decision, **extra.transform_keys(&:to_s)); "accepted"
        rescue Agentic::Errors::TrialRefusedError => e
          "refused: #{e.message[0, 80]}"
        end]
      end
      puts "\nR3_MATRIX_ACCEPTS #{JSON.generate(out)}"
    end

    it "max_errors 0.9 lets a verdict stand on a tenth of its plan" do
      # candidate errors (HTTP 503) on 18 of 20 tasks
      WebMock.reset!
      stub_request(:post, TrialsHelpers::ENDPOINT).to_return do |req|
        body = JSON.parse(req.body)
        n = body.to_s[/Task (\d+)\?/, 1].to_i
        if body["model"] == "test-model-b" && n > 2
          {status: 503, body: {error: {message: "down"}}.to_json, headers: {"Content-Type" => "application/json"}}
        else
          text = (body["model"] == "test-model-b") ? "ok" : "no"
          {status: 200, headers: {"Content-Type" => "application/json"},
           body: {id: "r", object: "response", model: body["model"], status: "completed",
                  output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: text}]}],
                  usage: {input_tokens: 1, output_tokens: 1, total_tokens: 2}}.to_json}
        end
      end
      result = runner(suite: suite(tasks: tasks(20)), matrix: twin_matrix(decision: {"min_gain" => 0.1, "alpha" => 1.0}, "max_errors" => 0.9), ledger: ledger, fold: true).run
      v = result.verdict
      puts "\nR3_MAXERR09 #{JSON.generate(outcome: v.outcome, valid: v.valid, reasons: v.invalid_reasons, trials: v.trials.size, tasks_paired: v.statistics["tasks"])}"
    end
  end

  describe "4b/4c: judges" do
    it "a one-field entry matches any judge with that version" do
      configuration.judges = [{"version" => "j1"}]
      real = {"version" => "j1", "scorers" => {"exact.rb" => "a" * 64}, "assertions_sha256" => "b" * 64, "process" => "separate"}
      other = {"version" => "j1", "scorers" => {"always_pass.rb" => "c" * 64}, "assertions_sha256" => "d" * 64, "model" => "gpt-4o-mini"}
      puts "\nR3_LOOSE_JUDGE #{JSON.generate(real: configuration.judge_listed?(real), other: configuration.judge_listed?(other), process_only: (configuration.judges = [{"process" => "separate"}]; configuration.judge_listed?(other.merge("process" => "separate"))))}"
    end

    it "no judges configured: what the operator sees" do
      io = StringIO.new
      result = run_trial(list_judge: false, io: io)
      v = result.verdict
      show = cli("ledger", "show", "--path", ledger.path)
      approve = cli("ledger", "approve", v.signature, v.candidate, "--by", "ops", "--path", ledger.path)
      choice = runtime_choice
      puts "\nR3_NO_JUDGES runner_io=#{io.string.lines.grep(/[Jj]udge|verdict/).map(&:strip).inspect}"
      puts "R3_NO_JUDGES show=#{show.inspect}"
      puts "R3_NO_JUDGES approve=#{approve.inspect}"
      puts "R3_NO_JUDGES choice=#{choice.reason.inspect}"
    end
  end

  describe "4d: an approval dropped by a newer verdict" do
    it "re-proving the same promotion silently drops the approval" do
      first = run_trial
      ledger.approve(first.verdict.signature, first.verdict.candidate, by: "ops")
      before = runtime_choice
      io = StringIO.new
      second = run_trial(io: io) # the same proof, re-run (e.g. to renew before expiry)
      after = runtime_choice
      puts "\nR3_APPROVAL_DROP #{JSON.generate(before: before.reason, second_outcome: second.verdict.outcome, after: after.reason, after_is_candidate: after.composition.id == second.verdict.candidate)}"
      puts "R3_APPROVAL_DROP runner_mentions_approval=#{io.string.include?("approv")}"
      puts "R3_APPROVAL_DROP approvals=#{cli("ledger", "approvals", "--path", ledger.path).inspect}"
    end
  end

  describe "3: breaker" do
    it "alternating error types never trip it, and a promoted composition keeps being picked" do
      first = run_trial
      ledger.approve(first.verdict.signature, first.verdict.candidate, by: "ops")
      b = Agentic::Composition.from_h(ledger.to_h["compositions"][first.verdict.candidate])
      sig = first.verdict.signature
      fold_runtime(b, sig, %w[LlmServerError LlmTimeoutError] * 10)
      entry = ledger.lookup(sig)[b.id]
      c = runtime_choice
      puts "\nR3_BREAKER_ALT #{JSON.generate(errored: entry.errored, breaker: entry.breaker, picked_b: c.composition.id == b.id, reason: c.reason[0, 120])}"
    end

    it "a promoted composition held back by a 3-task outage never returns while the other one is open" do
      first = run_trial
      ledger.approve(first.verdict.signature, first.verdict.candidate, by: "ops")
      sig = first.verdict.signature
      b = Agentic::Composition.from_h(ledger.to_h["compositions"][first.verdict.candidate])
      a = Agentic::Composition.from_h(ledger.to_h["compositions"][first.verdict.current])
      fold_runtime(b, sig, %w[LlmServerError] * 3)
      picks = []
      30.times do
        c = runtime_choice
        picks << (c.composition.id == b.id ? "b" : "a")
        # the outage is over: whatever ran succeeds
        fold_runtime(c.composition.id == b.id ? b : a, sig, [:ok])
      end
      approvals = cli("ledger", "approvals", "--path", ledger.path)
      puts "\nR3_BREAKER_STUCK #{JSON.generate(picks: picks.tally, last_reason: runtime_choice.reason[0, 160], approvals: approvals.strip)}"
    end

    it "fold order across machines decides it, not when attempts happened" do
      first = run_trial
      sig = first.verdict.signature
      b = Agentic::Composition.from_h(ledger.to_h["compositions"][first.verdict.candidate])
      # machine A: outage 10:00-10:05, three 503s; machine B: a success at 11:00, after recovery
      # B's journal is synced and folded first, A's later
      fold_runtime(b, sig, [:ok], at: "2026-12-29T11:00:00.000Z")
      sleep 0.002
      fold_runtime(b, sig, %w[LlmServerError] * 3, at: "2026-12-29T10:00:00.000Z")
      open_after_recovery = ledger.lookup(sig)[b.id].breaker
      # reverse: errors at 10:00 folded first, an older success from 09:00 folded later
      ledger.reset!
      run_trial
      fold_runtime(b, sig, %w[LlmServerError] * 3, at: "2026-12-29T10:00:00.000Z")
      sleep 0.002
      fold_runtime(b, sig, [:ok], at: "2026-12-29T09:00:00.000Z")
      closed_during_outage = ledger.lookup(sig)[b.id].breaker
      puts "\nR3_BREAKER_ORDER #{JSON.generate(open_after_recovery: open_after_recovery, closed_by_older_success: closed_during_outage.nil?)}"
    end
  end

  describe "5: plan timing" do
    it "gap between the plan's and the first trial's recorded_at in a fast run" do
      gaps = 5.times.map do
        ledger.reset!
        run_trial(count: 1)
        data = ledger.to_h
        plan = data["plans"].values.map { |p| Time.iso8601(p["recorded_at"]) }.max
        first = data["trials"].values.map { |t| Time.iso8601(t["recorded_at"]) }.min
        ((first - plan) * 1000).round(1)
      end
      puts "\nR3_PLAN_GAP_MS #{gaps.inspect}"
    end

    it "a clock stepped back during the run voids the verdict" do
      real = Time.method(:now)
      offset = 0
      allow(Time).to receive(:now) { real.call - offset }
      stub_model { |body| (body["model"] == "test-model-b") ? "ok" : "no" }
      r = runner(suite: suite(tasks: tasks(20)), matrix: twin_matrix, ledger: ledger, fold: true)
      # NTP steps the clock back 2 s after the plan is recorded
      allow(ledger).to receive(:record_plan).and_wrap_original { |m, *a| res = m.call(*a); offset = 2; res }
      v = r.run.verdict
      puts "\nR3_CLOCK_STEP #{JSON.generate(outcome: v.outcome, valid: v.valid, reasons: v.invalid_reasons)}"
    end
  end
end
