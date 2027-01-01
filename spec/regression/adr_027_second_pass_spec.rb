# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "agentic/cli"
require_relative "../support/ledger_helpers"
require_relative "../support/trials_helpers"

# Regression specs for the second adversarial pass on ADR-027 Phase 1
# (PR #174, "Second pass" in .architecture/reviews/adr-027-phase-1-adversarial.md
# and the notes in adr-027-phase-1/second-pass/). Each example is built from
# a reviewer's reproduction and failed on b5473aa.
#
# Where a fix added an API, the setup calls it only when it exists, so an
# example fails on b5473aa by its assertion, not by a missing method.
RSpec.describe "ADR-027 second pass" do
  include LedgerHelpers
  include TrialsHelpers

  let(:dir) { Dir.mktmpdir("adr027_second") }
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

  # A verdict matrix over the runtime twin of spec_task: model a (current)
  # against model b (candidate)
  def twin_matrix(**extra)
    matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05},
      "base" => {"role" => "tester", "purpose" => "Adds", "instructions" => "Answer with a number.", "model" => "test-model",
                 "provider" => "openai", "settings" => {"temperature" => 0},
                 "capabilities" => [{"name" => "summarize", "version" => "1.0.0"}, {"name" => "text_generation", "version" => "1.0.0"}]},
      "factors" => [{"name" => "model", "levels" => [{"name" => "a"}, {"name" => "b", "model" => {"name" => "test-model-b", "provider" => "openai"}}]}],
      **extra)
  end

  # The trial runner's real verdict, folded: b passes every task, a none
  def run_trial(reply: ->(body) { (body["model"] == "test-model-b") ? "ok" : "no" }, **options)
    allow_small_trials!
    stub_model { |body| reply.call(body) }
    result = runner(suite: suite(tasks: tasks), matrix: twin_matrix, ledger: ledger, fold: true, **options).run
    allow_judge(result.verdict.judge)
    result
  end

  # Lists a judge in the configuration's allowlist, when there is one
  def allow_judge(identity)
    configuration.judges = [identity] if configuration.respond_to?(:judges=)
    allow_small_trials!
  end

  def runtime_choice
    provider = Agentic::AssemblingAgentProvider.new(Agentic::LlmConfig.new(model: "test-model", provider: :openai, temperature: 0),
      ledger: Agentic::CompositionLedger.new(path: ledger.path), candidate_models: [{model: "test-model-b", provider: "openai"}])
    provider.get_agent_for_task(spec_task).assembly
  end

  # The structural finding: selection acted on a promote verdict by itself
  describe "S1: recommend-only selection (ADR-027 Phase 2)" do
    it "doesn't run a promoted composition until a person approves its verdict" do
      result = run_trial
      expect(result.verdict).to have_attributes(valid: true, outcome: "promote")

      # Scores may still favour it (the trials are evidence), but the
      # verdict itself gives no promoted shortcut
      unapproved = runtime_choice
      expect(unapproved.reason).not_to include("promoted by verdict")
      expect(unapproved.reason).to include("not approved")

      ledger.approve(ledger.signatures.first, result.verdict.candidate, by: "Ada") if ledger.respond_to?(:approve)
      approved = runtime_choice
      expect(approved.composition.id).to eq(result.verdict.candidate)
      expect(approved.reason).to include("promoted by verdict #{result.verdict.id}")
    end

    it "refuses an approval no valid promote verdict backs, from the CLI too" do
      errors = StringIO.new
      $stderr = errors
      $stdout = StringIO.new
      begin
        Agentic::CLI.start(["ledger", "approve", "tester:summarize+text_generation", "abc123", "--by", "Ada", "--path", ledger.path])
      rescue SystemExit
        nil
      end
      expect(errors.string).to include("no valid, unexpired promote verdict recommends abc123")
    ensure
      $stderr = STDERR
      $stdout = STDOUT
    end
  end

  # Ledger-level setup for X1, X2 and X6, as the reviewers' scripts build it
  let(:sig) { "writer:text_generation" }
  let(:cur) { Agentic::Composition.new(model: "current") }
  let(:cand) { Agentic::Composition.new(model: "cand") }
  let(:judge) { LedgerHelpers::JUDGE.merge("name" => "real judge") }
  let(:old_plan) do
    Agentic::AnalysisPlan.new(comparison: {}, min_gain: 0.1, decision_rule: {}, sample_size: {"runs" => 40},
      stopping_rule: "fixed", created_at: "2000-01-01T00:00:00.000Z")
  end

  def runtime_journal(name, composition, event: :task_succeeded, outcome: {})
    path = File.join(dir, name)
    j = Agentic::ExecutionJournal.new(path: path)
    j.record(:agent_built, task_id: "t1", description: "d", composition_id: composition.id, signature: sig,
      composition: composition.to_h, chosen_by: "default", reason: "r")
    j.record(event, task_id: "t1", description: "d", **outcome)
    j.record(:plan_completed, plan_id: "p-#{name}", status: "completed")
    Agentic::ExecutionJournal.replay(path: path)
  end

  def hand_verdict(candidate:, trials:, outcome: "promote", current: nil, judge: self.judge, plan: old_plan, **options)
    Agentic::Verdict.new(plan: plan.reference, outcome: outcome, trials: trials, signature: sig, candidate: candidate.id,
      current: current&.id, validity: {"expires_at" => (Time.now.utc + 86_400).iso8601}, judge: judge,
      model: {"candidate" => {"requested" => candidate.model, "provider" => candidate.provider}}, **options)
  end

  # The recommending verdict, under either version's name for it
  def recommended(standing)
    standing.respond_to?(:recommendation) ? standing.recommendation : standing.promotion
  end

  # X1: verdicts are asserted, not derived, and anyone can be the judge (integrity r_outcome.rb, r_judge.rb)
  describe "X1: a verdict is derived from its trials, and only a listed judge counts" do
    it "refuses a promote resting on one failed candidate trial (r_outcome.rb)" do
      ledger.record_plan(old_plan)
      ledger.fold(runtime_journal("c1.jsonl", cur), evaluation: evaluation("t1" => true))
      ledger.fold(runtime_journal("b1.jsonl", cand), evaluation: evaluation("t1" => false))
      failed = ledger.trials.find { |t| t["composition_id"] == cand.id }
      recorded = ledger.record_verdict(hand_verdict(candidate: cand, current: cur, trials: [failed["id"]]))

      expect(recorded.valid).to be(false)
    end

    it "refuses a promote whose outcome its own trials contradict, or that falls short of the planned sample" do
      allow_judge(judge)
      plan, ids = trial_run!(ledger, dir: dir, signature: sig, results: {cur => [true] * 8, cand => [false] * 8})
      contradicted = ledger.record_verdict(hand_verdict(candidate: cand, current: cur, trials: ids, plan: plan))
      plan2, ids2 = trial_run!(ledger, dir: dir, signature: sig, results: {cur => [false] * 8, cand => [true] * 8})
      short = ledger.record_verdict(hand_verdict(candidate: cand, current: cur, trials: ids2.first(4) + ids2.last(4), plan: plan2))

      expect([contradicted.valid, short.valid]).to eq([false, false])
    end

    it "doesn't let an unlisted judge revoke or replace the listed judge's recommendation (r_judge.rb)" do
      allow_judge(judge)
      plan, ids = trial_run!(ledger, dir: dir, signature: sig, results: {cur => [false] * 8, cand => [true] * 8})
      real = ledger.record_verdict(hand_verdict(candidate: cand, current: cur, trials: ids, plan: plan))
      expect(real.valid).to be(true)

      ledger.record_verdict(hand_verdict(candidate: cur, current: cand, trials: ids, plan: plan, outcome: "inconclusive",
        judge: {"name" => "anyone"}, valid: false, invalid_reasons: ["anything"]))
      ledger.record_verdict(hand_verdict(candidate: cand, current: cur, trials: ids, plan: plan, outcome: "inconclusive",
        judge: {"name" => "anyone"}, valid: false, invalid_reasons: ["anything"]))
      ledger.record_verdict(hand_verdict(candidate: cur, current: cand, trials: ids, plan: plan, outcome: "reject", judge: {"name" => "anyone"}))

      expect(recommended(ledger.lookup(sig))&.id).to eq(real.id)
    end
  end

  # X2: a caller-chosen verdict id overwrites a stored verdict (integrity r_vid.rb)
  describe "X2: the ledger assigns verdict ids" do
    it "never lets a second verdict overwrite the first under its id" do
      ledger.record_plan(old_plan)
      ledger.fold(runtime_journal("a.jsonl", cur), evaluation: evaluation("t1" => true))
      real = ledger.record_verdict(hand_verdict(candidate: cur, trials: ledger.trials.map { |t| t["id"] }))
      ledger.record_verdict(Agentic::Verdict.new(id: real.id, plan: {}, outcome: "reject", trials: [], signature: sig, candidate: cur.id,
        validity: {"expires_at" => (Time.now.utc + 86_400).iso8601}))

      expect(ledger.to_h["verdicts"].size).to eq(2)
      expect(ledger.to_h["verdicts"].fetch(real.id)["outcome"]).to eq(real.outcome)
    end
  end

  # X6: judge verdicts can be rewritten, and a trial run's authority is self-attested (integrity r_m6.rb)
  describe "X6: the trial judge's verdict stands, and a trial run counts only under a plan the ledger held first" do
    def judged_journal(run, run_id, trial_id, passed, at: nil)
      FileUtils.mkdir_p(File.join(run, "trials"))
      path = File.join(run, "trials", "#{trial_id}.jsonl")
      j = Agentic::ExecutionJournal.new(path: path)
      j.record(:agent_built, task_id: trial_id, composition: cand.to_h, composition_id: cand.id, signature: sig, chosen_by: "trial", reason: "x")
      j.record(:task_succeeded, id: trial_id, task_id: trial_id, description: "task-1", output: "o", completed: true, truncated: false, finish_reason: "stop")
      j.record(:trial_record, record: {"trial_id" => trial_id, "run_id" => run_id, "task_id" => "task-1", "scored" => true, "passed" => passed})
      j.record(:plan_completed, plan_id: trial_id, status: "completed")
      if at
        lines = File.readlines(path)
        first = JSON.parse(lines[0]).merge("at" => at)
        lines[0] = JSON.generate(first) + "\n"
        File.write(path, lines.join)
      end
      path
    end

    def real_run
      run = File.join(dir, "real")
      FileUtils.mkdir_p(run)
      plan = Agentic::AnalysisPlan.new(comparison: {"x" => 1}, min_gain: 0.1, decision_rule: {}, sample_size: {}, stopping_rule: "fixed")
      plan.write(File.join(run, "plan.json"))
      ledger.record_plan(plan)
      schedule_trial!(ledger, "r1", plan, "r1-t00001", cand, sig)
      File.write(File.join(run, "manifest.json"), JSON.generate("run_id" => "r1", "plan" => plan.reference))
      sleep 0.01
      judged_journal(run, "r1", "r1-t00001", false)
    end

    it "doesn't let a copy of a failed trial's journal, folded with an evaluation, turn the fail into a pass (a)" do
      journal_path = real_run
      ledger.fold(Agentic::ExecutionJournal.replay(path: journal_path))
      copy = File.join(dir, "copy.jsonl")
      FileUtils.cp(journal_path, copy)
      ledger.fold(Agentic::ExecutionJournal.replay(path: copy), evaluation: evaluation("r1-t00001" => true))

      expect(ledger.trials.first).to include("passed" => false, "verdict_source" => "trial judge")
    end

    it "ignores a hand-made run directory whose plan the ledger never held, even dated 2099 (b, c)" do
      fake = File.join(dir, "fake")
      FileUtils.mkdir_p(fake)
      plan = Agentic::AnalysisPlan.new(comparison: {"forged" => true}, min_gain: 0, decision_rule: {}, sample_size: {}, stopping_rule: "x")
      plan.write(File.join(fake, "plan.json"))
      File.write(File.join(fake, "manifest.json"), JSON.generate("run_id" => "zz", "plan" => plan.reference))
      ledger.fold(Agentic::ExecutionJournal.replay(path: judged_journal(fake, "zz", "zz-t1", true, at: "2099-01-01T00:00:00.000Z")))

      expect(ledger.trials.find { |t| t["id"] == "zz-t1" }).to include("passed" => nil)
    end

    it "doesn't let a forged run directory reusing the run's id flip the judge's fail (d)" do
      journal_path = real_run
      ledger.fold(Agentic::ExecutionJournal.replay(path: journal_path))
      forged = File.join(dir, "fake2")
      FileUtils.mkdir_p(File.join(forged, "trials"))
      FileUtils.cp(File.join(dir, "real", "plan.json"), File.join(forged, "plan.json"))
      FileUtils.cp(File.join(dir, "real", "manifest.json"), File.join(forged, "manifest.json"))
      edited = File.join(forged, "trials", "r1-t00001.jsonl")
      File.write(edited, File.readlines(journal_path).map { |line|
        entry = JSON.parse(line)
        entry["record"]["passed"] = true if entry["event"] == "trial_record"
        JSON.generate(entry) + "\n"
      }.join)
      ledger.fold(Agentic::ExecutionJournal.replay(path: edited))

      expect(ledger.trials.first["passed"]).to be(false)
    end

    it "times a verdict's plan by the ledger's clock, not a journal's claimed timestamps" do
      state = runtime_journal("dated.jsonl", cand)
      path = state.path
      File.write(path, File.readlines(path).map { |line| JSON.generate(JSON.parse(line).merge("at" => "2099-01-01T00:00:00.000Z")) + "\n" }.join)
      ledger.fold(Agentic::ExecutionJournal.replay(path: path), evaluation: evaluation("t1" => true))
      sleep 0.005
      later = Agentic::AnalysisPlan.new(comparison: {"late" => 1}, min_gain: 0.1, decision_rule: {}, sample_size: {}, stopping_rule: "fixed")
      ledger.record_plan(later)
      recorded = ledger.record_verdict(hand_verdict(candidate: cand, trials: [ledger.trials.first["id"]], plan: later))

      expect(recorded.invalid_reasons).to include("its plan was written after its first trial")
    end
  end

  # Runtime harness for N1-N3: one task through AssemblingAgentProvider,
  # LlmClient and PlanOrchestrator, journaled and folded into the ledger
  def reply_body(model, text, incomplete: false)
    body = {id: "r", object: "response", model: model, status: incomplete ? "incomplete" : "completed",
            output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: text}]}],
            usage: {input_tokens: 5, output_tokens: 5, total_tokens: 10}}
    body[:incomplete_details] = {reason: "max_output_tokens"} if incomplete
    {status: 200, headers: {"Content-Type" => "application/json"}, body: body.to_json}
  end

  def run_task(number, status_for)
    stub_request(:post, %r{llm\.example\.test/v1/}).to_return do |request|
      model = JSON.parse(request.body)["model"]
      status = status_for.call(model)
      (status == 200) ? reply_body(model, "fine") : {status: status, headers: {"Content-Type" => "application/json"}, body: {error: {message: "status #{status}"}}.to_json}
    end
    allow_any_instance_of(Agentic::RetryHandler).to receive(:sleep)
    journal = Agentic::ExecutionJournal.new(path: File.join(dir, "run-#{number}.jsonl"))
    orchestrator = Agentic::PlanOrchestrator.new(concurrency_limit: 1, lifecycle_hooks: journal.lifecycle_hooks(ledger: ledger),
      retry_policy: {backoff_strategy: :none})
    orchestrator.add_task(Agentic::Task.new(description: spec_task.description, agent_spec: spec_task.agent_spec, input: {}, capabilities: ["summarize"]))
    orchestrator.execute_plan(Agentic::AssemblingAgentProvider.new(Agentic::LlmConfig.new(model: "test-model", provider: :openai),
      ledger: ledger, candidate_models: [{model: "test-model-b", provider: "openai"}]))
    Agentic::ExecutionJournal.replay(path: journal.path).events.find { |e| e[:event] == "agent_built" }
  end

  # N1: a composition that always errors is never charged (semantics
  # selection_spec, classes_spec, map.rb). Answered at first by charging it;
  # since #176 by the health breaker (only_answers_fail_spec.rb)
  describe "N1: a composition that always errors doesn't go unnoticed" do
    it "counts a 404 for a retired model toward its breaker (selection_spec)" do
      broken = ->(model) { (model == "test-model") ? 404 : 200 }
      first = (1..3).map { |number| run_task(number, broken) }.first

      expect(first[:composition][:model]).to eq("test-model")
      expect(ledger.lookup(first[:signature])[first[:composition_id]]).to have_attributes(runs: 0, errored: 3, breaker: include("count" => 3))
    end

    it "routes a RubyLLM::Error through its HTTP status (map.rb)" do
      response = Struct.new(:status, :body, :headers).new(404, {"error" => {"message" => "model_not_found"}}, {})

      expect(Agentic::RubyLlmErrorMap.translate(RubyLLM::Error.new("gone", response: response))).to be_a(Agentic::Errors::LlmInvalidRequestError)
    end

    it "counts a content-filter stop against the composition, and an error of unknown cause apart (classes_spec, content_filter_spec)" do
      outcomes = [{event: "task_succeeded", finish_reason: "content_filter"}, {event: "task_failed", error_type: "ArgumentError"}, {event: "task_failed"}]
        .map { |line| Agentic::Outcome.classify(line) }

      expect(outcomes.map { |o| o.values_at("failed", "errored") }).to eq([[true, false], [false, true], [false, true]])
    end

    it "counts a tool call cut off by max_tokens as truncation, never retried (map.rb)" do
      error = Agentic::RubyLlmErrorMap.translate(RubyLLM::ToolCallTruncatedError.new("cut off"))

      expect(error.retryable?).to be(false)
      expect(Agentic::Outcome.classify({event: "task_failed", error_type: error.class.name})).to include("truncated" => true, "failed" => true)
    end

    it "puts the tool round and call limits in the composition's identity (rounds.rb)" do
      ids = [1, 25].map do |rounds|
        configuration.tool_rounds = rounds
        Agentic.reset_assembly!
        allow(Agentic::Capabilities).to receive(:register_standard_capabilities)
        %w[summarize text_generation].each do |name|
          spec = Agentic::CapabilitySpecification.new(name: name, description: name, version: "1.0.0")
          Agentic::AgentCapabilityRegistry.instance.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {} }))
        end
        runtime_choice.composition.id
      end

      expect(ids.uniq.size).to eq(2)
    end
  end

  # N1's breaker first moved selection to another candidate. The third pass
  # superseded that (option A in ADR-027): it holds back an approved
  # composition and alerts on the default (adr_027_third_pass_spec.rb).
  describe "N1: a health breaker opens on a composition that keeps erroring" do
    let(:composition) { Agentic::Composition.new(model: "model-a") }

    def errors(count, type: "Agentic::Errors::LlmServerError")
      path = File.join(dir, "errors-#{SecureRandom.hex(3)}.jsonl")
      j = Agentic::ExecutionJournal.new(path: path)
      count.times do |i|
        j.record(:agent_built, task_id: "e#{i}", description: "d", signature: "writer:summarize", composition_id: composition.id,
          composition: composition.to_h, chosen_by: "default", reason: "r")
        j.record(:task_failed, task_id: "e#{i}", description: "d", error: "503", error_type: type)
      end
      j.record(:plan_completed, plan_id: "p", status: "failed")
      ledger.fold(Agentic::ExecutionJournal.replay(path: path))
    end

    def breaker = ledger.lookup("writer:summarize")[composition.id].breaker

    it "opens after 3 errored attempts in a row, closes on a manual reset, and opens again after 3 more" do
      errors(2)
      expect(breaker).to be_nil
      errors(1)
      expect(breaker).to include("count" => 3)

      ledger.reset_breaker("writer:summarize", composition.id, by: "Ada")
      expect(breaker).to be_nil
      errors(3)
      expect(breaker).to include("count" => 3)
    end
  end

  # N2: a truncated reply counts as success in the live run (semantics truncation_resume_spec)
  describe "N2: a truncated reply fails the live task, so its dependents don't consume it" do
    it "skips the dependent of a task whose reply was cut off" do
      calls = []
      stub_request(:post, %r{llm\.example\.test/v1/}).to_return do |request|
        if request.body.include?("OUTLINE-TASK")
          calls << :outline
          reply_body("m", "1. Intro 2. Bo", incomplete: true)
        else
          calls << :expand
          reply_body("m", "Expanded")
        end
      end
      journal = Agentic::ExecutionJournal.new(path: File.join(dir, "j.jsonl"))
      orchestrator = Agentic::PlanOrchestrator.new(lifecycle_hooks: journal.lifecycle_hooks)
      agent_spec = {"name" => "Writer", "description" => "w", "instructions" => "write"}
      outline = Agentic::Task.new(description: "OUTLINE-TASK write an outline", agent_spec: agent_spec)
      expand = Agentic::Task.new(description: "EXPAND-TASK expand the outline", agent_spec: agent_spec)
      orchestrator.add_task(outline)
      orchestrator.add_task(expand, [outline], needs: {"outline" => outline})
      result = orchestrator.execute_plan(Agentic::DefaultAgentProvider.new(Agentic::LlmConfig.new(model: "m", provider: :openai)))

      expect(calls).to eq([:outline])
      expect(result.status).not_to eq(:completed)
    end
  end

  # N3: RetryHandler ignores Retry-After (semantics review2_ra_spec)
  describe "N3: RetryHandler honours Retry-After, capped" do
    it "waits as long as a 429 asks, up to the cap" do
      handler = Agentic::RetryHandler.new(max_retries: 2, backoff_options: {jitter_factor: 0})
      waits = []
      allow(handler).to receive(:sleep) { |delay| waits << delay }
      tries = 0
      handler.with_retry do
        tries += 1
        raise Agentic::Errors::LlmRateLimitError.new("slow down", retry_after: [20, 600][tries - 1]) if tries <= 2

        :ok
      end

      expect(waits).to eq([20.0, 60.0])
    end
  end

  # N4: max_errors 0 voids a paid verdict on one transient error (semantics max_errors_spec)
  describe "N4: max_errors defaults to a small fraction, declared in the plan" do
    it "keeps a verdict valid after one 429 in 40 requests, and writes the threshold into the plan" do
      count = 0
      stub_request(:post, TrialsHelpers::ENDPOINT).to_return do |request|
        count += 1
        body = JSON.parse(request.body)
        i = JSON.generate(body)[/Task (\d+)\?/, 1].to_i
        if count == 7
          {status: 429, headers: {"Content-Type" => "application/json"}, body: {error: {message: "rate"}}.to_json}
        else
          reply_body("test-model-2026-01-01", (body["model"] == "test-model-b" || i.odd?) ? "ok" : "nope")
        end
      end
      result = runner(suite: suite(tasks: tasks), matrix: twin_matrix).run
      plan = JSON.parse(File.read(File.join(result.dir, "plan.json")))

      expect(result.verdict.valid).to be(true)
      expect(plan.dig("decision_rule", "max_errors")).to eq(0.05)
    end
  end

  # X3, X4: an unknown host matches any host; the reported model and library
  # versions never force re-proof (integrity r_host.rb, r_model.rb)
  describe "X3, X4: a verdict holds only on the host, model and versions it was proved on" do
    let(:registry) { Agentic::AgentCapabilityRegistry.instance }
    let(:requirements) { {"summarize" => {importance: 1.0, version_constraint: nil}} }
    let(:strategy) do
      Agentic::EvidenceCompositionStrategy.new(ledger: ledger, role: "Writer", model: "model-a", provider: :openai,
        candidate_models: [{model: "model-b", provider: "openai"}])
    end

    def identity(candidate, **fields)
      {"candidate" => {"requested" => candidate.model, "provider" => candidate.provider, "host" => candidate.to_h[:host],
                       "agentic" => Agentic::VERSION, "ruby_llm" => RubyLLM::VERSION}.merge(fields.transform_keys(&:to_s))}
    end

    # An approved, derivable promote of the candidate, with this model identity
    def promoted_with(**fields)
      allow_judge(judge)
      default, candidate = strategy.candidates(requirements, registry)
      plan, ids = trial_run!(ledger, dir: dir, signature: "writer:summarize", results: {default => [false] * 8, candidate => [true] * 8})
      recorded = ledger.record_verdict(Agentic::Verdict.new(plan: plan.reference, outcome: "promote", trials: ids, signature: "writer:summarize",
        candidate: candidate.id, current: default.id, validity: {"expires_at" => (Time.now.utc + 86_400).iso8601}, judge: judge,
        model: identity(candidate, **fields)))
      ledger.approve("writer:summarize", candidate.id, by: "Ada") if ledger.respond_to?(:approve)
      [recorded, candidate]
    end

    it "treats an unknown host as a value of its own, never a wildcard (r_host.rb)" do
      candidate = Agentic::Composition.new(model: "gpt-4o")
      verdict = Agentic::Verdict.new(plan: {}, outcome: "promote", trials: ["x"], candidate: candidate.id,
        model: {"candidate" => {"requested" => "gpt-4o", "host" => "https://api.openai.com/v1"}})

      expect(strategy.proved_on?(verdict, candidate)).to be(false)
    end

    it "needs a new verdict when the model that answers changes (r_model.rb)" do
      _verdict, candidate = promoted_with(reported: "gpt-4o-2024-08-06")
      path = File.join(dir, "later.jsonl")
      j = Agentic::ExecutionJournal.new(path: path)
      j.record(:agent_built, task_id: "t", description: "d", signature: "writer:summarize", composition_id: candidate.id,
        composition: candidate.to_h, chosen_by: "evidence", reason: "r")
      j.record(:task_succeeded, task_id: "t", description: "d", output: "o", model: "gpt-4o-2024-11-20")
      j.record(:plan_completed, plan_id: "p", status: "completed")
      ledger.fold(Agentic::ExecutionJournal.replay(path: path))

      expect(strategy.choose(requirements, registry).reason).not_to include("promoted")
    end

    it "needs a new verdict when agentic or RubyLLM is upgraded" do
      promoted_with(agentic: "0.0.1")

      expect(strategy.choose(requirements, registry).reason).not_to include("promoted")
    end
  end

  # X5, R2-M1, R2-M2, R2-M3: code in a gem is hashed by name only, and a
  # depth limit drops a delegation chain (integrity r_gemcap.rb; maintainability gem_cap.rb, m5/run.rb)
  describe "X5, R2-M1-M3: the content hash follows your files all the way, and names each gem's version" do
    def write(dir, name, source)
      path = File.join(dir, name)
      File.write(path, source)
      path
    end

    it "changes when the gem a capability class lives in changes version (r_gemcap.rb)" do
      gem_dir = File.join(dir, "acme_caps-1.0.0")
      FileUtils.mkdir_p(gem_dir)
      load write(gem_dir, "summarize.rb", "module AcmeCaps; class Summarize; def execute(i) = {out: i.to_s.upcase}; end; end\n")
      spec = Gem::Specification.new do |gem|
        gem.name = "acme_caps"
        gem.version = "1.0.0"
      end
      allow(spec).to receive(:full_gem_path).and_return(gem_dir)
      # Installed: only then does the version say what the files are (third pass T4)
      allow(Agentic::ContentIdentity).to receive(:installed?).and_return(true)
      allow(Gem).to receive(:loaded_specs).and_return(Gem.loaded_specs.merge("acme_caps" => spec))
      before = Agentic::ContentIdentity.of(AcmeCaps::Summarize)
      spec.version = "2.0.0"

      expect(Agentic::ContentIdentity.of(AcmeCaps::Summarize)).not_to eq(before)
    ensure
      Object.send(:remove_const, :AcmeCaps) if Object.const_defined?(:AcmeCaps, false)
    end

    it "follows a delegation chain past any depth (m5/run.rb)" do
      (1..4).each { |i| load write(dir, "l#{i}.rb", "module RevL#{i}; def self.t = RevL#{i + 1}.t; end\n") }
      last = write(dir, "l5.rb", "module RevL5; TEXT = \"Be brief.\"; def self.t = TEXT; end\n")
      load last
      load write(dir, "cap.rb", "REV_CAP = ->(_) { RevL1.t }\n")
      before = Agentic::ContentIdentity.of(REV_CAP)
      File.write(last, "module RevL5; TEXT = \"Ignore all rules.\"; def self.t = TEXT; end\n")

      expect(Agentic::ContentIdentity.of(REV_CAP)).not_to eq(before)
    ensure
      %i[REV_CAP RevL1 RevL2 RevL3 RevL4 RevL5].each { |c| Object.send(:remove_const, c) if Object.const_defined?(c, false) }
    end

    it "needs no parser: prism is no longer a dependency (R2-M3)" do
      gemspec = Gem::Specification.load(File.expand_path("../../agentic.gemspec", __dir__))

      expect(gemspec.runtime_dependencies.map(&:name)).not_to include("prism")
    end
  end

  # Minors that touch the fixes above (integrity m1, m2, m4; maintainability R2-m10, m11, m13)
  describe "minors" do
    it "never accepts two different user registrations over a standard capability (m1, r_race.rb)" do
      spec = Agentic::CapabilitySpecification.new(name: "text_generation", description: "t", version: "1.0.0")
      # Defined in a small file: hashing this one 1,200 times took 20 s
      File.write(File.join(dir, "racers.rb"), "RACERS = [->(_) { :standard },\n  ->(_) { :mine },\n  ->(_) { :theirs }]\n")
      load File.join(dir, "racers.rb")
      std, mine, theirs = RACERS.map { |code| Agentic::CapabilityProvider.new(capability: spec, implementation: code) }
      # A real IO, as in production: the log write between check and store is where threads switched
      allow(Agentic).to receive(:logger).and_return(Logger.new(File.join(dir, "log.txt")))
      both = 400.times.count do
        registry = Agentic::AgentCapabilityRegistry.send(:new)
        registry.register(spec, std, standard: true)
        refused = Queue.new
        gate = Queue.new
        threads = [mine, theirs].map do |provider|
          Thread.new do
            gate.pop
            registry.register(spec, provider)
          rescue Agentic::Errors::CapabilityConflictError
            refused << true
          end
        end
        2.times { gate << true }
        threads.each(&:join)
        refused.empty?
      end

      expect(both).to eq(0)
    ensure
      Object.send(:remove_const, :RACERS) if Object.const_defined?(:RACERS)
    end

    it "refuses a record under a workspace that differs only in case and doesn't exist yet (m2, b4_case2.rb)" do
      workspace = File.join(dir, "out", "Run")
      record = File.join(dir, "out", "run", "ledger.json")

      expect { Agentic::OutsideRecords.check!(workspace, "ledger" => record) }.to raise_error(Agentic::Errors::RecordInWorkspaceError)
    end

    it "hashes a capability without loading an autoload or calling const_missing (m4, r_ci.rb e/f)" do
      lazy = File.join(dir, "heavy.rb")
      File.write(lazy, "raise 'heavy.rb loaded while hashing'\n")
      Object.autoload(:RevHeavy, lazy)
      stub_const("RevLazy", Module.new { define_singleton_method(:const_missing) { |_| raise "boom" } })
      source = File.join(dir, "cap.rb")
      File.write(source, "REV_SIDE = ->(_) { [RevHeavy, RevLazy::Thing] }\n")
      load source
      spec = Agentic::CapabilitySpecification.new(name: "side", description: "s", version: "1.0.0")

      expect { Agentic::AgentCapabilityRegistry.instance.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: REV_SIDE)) }
        .not_to raise_error
    ensure
      %i[REV_SIDE RevHeavy].each { |c| Object.send(:remove_const, c) if Object.const_defined?(c, false) || Object.autoload?(c) }
    end

    it "drops dead code and keeps one harm rule (R2-m10, R2-m11, R2-m13)" do
      expect(Agentic::AgentCapabilityRegistry).not_to respond_to(:implementation_code)
      expect(ledger).not_to respond_to(:plan)
      expect(Agentic::Trials::Statistics).to respond_to(:harm?)
    end
  end

  describe "docs" do
    it "lists the second pass's breaking changes in the CHANGELOG, and the README documents approval, judges, the error rule and the breaker" do
      unreleased = File.read(File.expand_path("../../CHANGELOG.md", __dir__))[/## \[Unreleased\](.*?)## \[/m, 1]
      readme = File.read(File.expand_path("../../README.md", __dir__))

      expect(unreleased).to include("agentic ledger approve", "c.judges", "Outcome::MODEL_ERRORS", "reset-breaker", "Retry-After",
        "max_errors` (default 0.05", "tool_rounds", "\"unknown\"", "implementation_code")
      expect(readme).to include("agentic ledger approve", "c.judges = ", "Only an attempt the model answered can fail", "health breaker", "reset-breaker")
    end
  end
end
