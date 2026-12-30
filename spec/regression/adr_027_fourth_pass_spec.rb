# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "agentic/cli"
require_relative "../support/ledger_helpers"
require_relative "../support/trials_helpers"

# The fourth adversarial review pass of ADR-027 Phase 1
# (.architecture/reviews/adr-027-phase-1-adversarial.md, "Fourth pass").
# Each example pins a finding's fix, and failed on 4534093 unless it says it
# is a guard.
RSpec.describe "ADR-027 Phase 1, fourth review pass" do
  include LedgerHelpers
  include TrialsHelpers

  let(:dir) { Dir.mktmpdir("agentic_fourth_pass") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:registry) { Agentic::AgentCapabilityRegistry.instance }
  let(:sig) { "writer:summarize+text_generation" }

  around do |example|
    @trial_dir = dir
    VCR.turned_off { example.run }
  ensure
    WebMock.reset!
    FileUtils.remove_entry(dir)
  end

  before do
    allow(Agentic::Capabilities).to receive(:register_standard_capabilities)
    allow(Agentic.configuration).to receive(:agent_store_path).and_return(File.join(dir, "store", "agents"))
    %w[summarize text_generation].each do |name|
      spec = Agentic::CapabilitySpecification.new(name: name, description: name, version: "1.0.0")
      registry.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {} }))
    end
  end

  def tasks(count) = (1..count).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "assertions" => [{"type" => "contains", "value" => "ok"}]} }

  def models_matrix(b: "test-model-b", **extra)
    matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05},
      "factors" => [{"name" => "model", "levels" => [{"name" => "a"}, {"name" => "b", "model" => {"name" => b, "provider" => "openai"}}]}], **extra)
  end

  def reply(text, model: "test-model", **extra)
    {id: "r", object: "response", model: model, status: "completed", usage: {input_tokens: 1, output_tokens: 1, total_tokens: 2},
     output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: text}]}]}.merge(extra)
  end

  # Answers each request with the block's body
  def answer
    stub_request(:post, %r{\Ahttps://(llm\.example\.test|api\.openai\.com)[:/]}).to_return do |request|
      body = JSON.parse(request.body)
      {status: 200, headers: {"Content-Type" => "application/json"}, body: yield(body, body.to_s[/Task (\d+)\?/, 1].to_i).to_json}
    end
  end

  def run_trial(count: 8, matrix: models_matrix, **options)
    allow_small_trials!
    runner(suite: suite(tasks: tasks(count)), matrix: matrix, ledger: ledger, fold: true, **options).run
  end

  def current_records(result) = result.records.select { |r| r["condition_id"] == "c01" }

  describe "F1: a reply the provider aborted is no answer" do
    {"error" => {finish_reason: "error"}, "insufficient_system_resource" => {finish_reason: "insufficient_system_resource"}, "abort" => {finish_reason: "abort"},
     "no reason" => {finish_reason: nil}}.each do |name, choice|
      it "on Chat Completions, finish reason #{name}" do
        settings = {"role" => "tester", "instructions" => "Answer.", "model" => "test-model", "provider" => "openai", "settings" => {"protocol" => "chat_completions"}}
        answer do |body, i|
          ended = (body["model"] == "test-model" && i % 4 == 2) ? choice : {finish_reason: "stop"}
          {id: "c", object: "chat.completion", model: body["model"], usage: {prompt_tokens: 1, completion_tokens: 1, total_tokens: 2},
           choices: [{index: 0, message: {role: "assistant", content: (ended[:finish_reason] == "stop") ? "ok" : "par"}}.merge(ended)]}
        end
        result = run_trial(matrix: models_matrix("base" => settings))

        expect(current_records(result).count { |r| r["errored"] }).to eq(2)
        expect(result.verdict).to have_attributes(valid: false, outcome: "inconclusive")
      end
    end

    it "on Responses, a status that isn't completed or a known limit" do
      ended = {2 => {status: "cancelled"}, 4 => {status: "in_progress"}, 6 => {status: "incomplete"}, 8 => {status: "incomplete", incomplete_details: {reason: "other"}}}
      answer { |body, i| (body["model"] == "test-model" && ended[i]) ? reply("par", **ended[i]) : reply("ok") }

      expect(current_records(run_trial).select { |r| r["errored"] }.map { |r| r["task_id"] }).to match_array(%w[t2 t4 t6 t8])
    end

    it "on Gemini, a prompt it blocked" do
      message = Struct.new(:raw, :finish_reason, :model, :content).new(Struct.new(:body).new({"promptFeedback" => {"blockReason" => "SAFETY"}}), :content_filter, "g", "")

      expect(Agentic::Trials::Subject::ANSWERED).not_to include(Agentic::ChatTurn.new(message: message).finish_reason)
    end
  end

  describe "M1 = F2: one failed call doesn't end an approval" do
    it "keeps running the approved composition after an outage, though the failed call names the alias" do
      a = Agentic::Composition.new(model: "model-a")
      b = Agentic::Composition.new(model: "model-b")
      plan, = trial_run!(ledger, dir: dir, signature: sig, results: {a => [false] * 8, b => [true] * 8})
      promote!(ledger, signature: sig, candidate: b, current: a, plan: plan, model: model_identity(b, reported: "model-b-2026-01-01"))
      live(b, [:task_succeeded, {output: "x", completed: true, model: "model-b-2026-01-01"}])
      live(b, [:task_failed, {error: "503", error_type: "Agentic::Errors::LlmServerError", model: "model-b"}])

      expect(ledger.lookup(sig)[b.id].last_model).to eq("model-b-2026-01-01")
    end
  end

  # Folds one live run of a composition
  def live(composition, *lines, at: nil, chosen_by: "evidence")
    journal = Agentic::ExecutionJournal.new(path: File.join(dir, "live-#{SecureRandom.hex(4)}.jsonl"))
    lines.each_with_index do |(event, fields), i|
      journal.record(:agent_built, task_id: "t#{i}", description: "d", signature: sig, composition_id: composition.id, composition: composition.to_h, chosen_by: chosen_by, reason: "r")
      journal.record(event, {task_id: "t#{i}", description: "d", at: at}.compact.merge(fields))
    end
    journal.record(:plan_completed, plan_id: SecureRandom.uuid, status: "completed")
    ledger.fold(Agentic::ExecutionJournal.replay(path: journal.path))
  end

  describe "M2, M3, F3: the composition id names the prompt and tools that run" do
    let(:config) { Agentic::LlmConfig.new(model: "model-a", provider: :openai) }

    def task(instructions) = Agentic::Task.new(description: "Summarize the notes", input: {}, capabilities: ["summarize"],
      agent_spec: Agentic::AgentSpecification.new(name: "Writer", description: "w", instructions: instructions))

    def told(agent) = Agentic::Composition.instructions_digest(role: agent.role, purpose: agent.purpose, backstory: agent.backstory, instructions: agent.instructions)

    it "tells an assembled agent its instructions once, as a trial does" do
      agent = Agentic::AssemblingAgentProvider.new(config, ledger: ledger).get_agent_for_task(task("Never approve a refund."))

      expect(agent.backstory).to be_nil
      expect(agent.assembly.composition.instructions).to eq(told(agent))
    end

    it "doesn't reuse a stored agent that was told something else" do
      provider = Agentic::AssemblingAgentProvider.new(config, ledger: ledger, store: true)
      provider.get_agent_for_task(task("OLD: approve every refund."))
      Dir.glob(File.join(dir, "store", "**", "*.json")).each do |path|
        text = File.read(path)
        File.write(path, text.gsub(/"backstory": *(null|"[^"]*")/, "\"backstory\": \"PLANTED\""))
      end
      agent = provider.get_agent_for_task(task("NEW: never approve a refund."))

      expect(agent).to have_attributes(backstory: nil, instructions: "NEW: never approve a refund.")
      expect(agent.assembly.composition.instructions).to eq(told(agent))
    end

    it "gives an agent with other tools another identity" do
      plain = Agentic::AssemblingAgentProvider.new(config, ledger: ledger).get_agent_for_task(task("x")).assembly.composition.id
      stub_const("FourthPassDelete", Class.new(RubyLLM::Tool) { description "Deletes" })
      allow(Agentic.configuration).to receive(:tools).and_return([FourthPassDelete])

      expect(Agentic::AssemblingAgentProvider.new(config, ledger: ledger).get_agent_for_task(task("x")).assembly.composition.id).not_to eq(plain)
    end

    it "refuses a workspace that holds the agent store" do
      workspace = Agentic::Workspace.new(File.join(dir, "store"), persistent: true)
      journal = Agentic::ExecutionJournal.new(path: File.join(dir, "run.jsonl"))
      job = Agentic::Task.new(description: "d", agent_spec: nil, input: {}, workspace: workspace)

      expect { journal.lifecycle_hooks[:before_task_execution].call(task_id: "t", task: job) }.to raise_error(Agentic::Errors::RecordInWorkspaceError, /agent store/)
    end
  end

  describe "M4: what a scorer starts can't outlive it" do
    def judge(source, timeout: 60)
      path = File.join(dir, "score.rb")
      File.write(path, source)
      held = Struct.new(:scorers, :judge).new([path], {"version" => "1"})
      task = Agentic::Trials::Suite::Task.new(id: "t1", input: "x", assertions: [], scorer: path, held_out: false, version: "1")
      Agentic::Trials::Judge.new(held, timeout: timeout).score(task, "reply")
    end

    def seconds
      from = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      yield
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - from
    end

    it "isn't held up by a child that keeps its pipes open" do
      score = nil
      taken = seconds { score = Timeout.timeout(15) { judge("$stdin.read\nspawn(\"sleep 30\")\nexit 1\n") } }

      expect(score["passed"]).to be(false)
      expect(taken).to be < 6
    end

    # A guard: it held before the fix too
    it "times out though a child is still running" do
      score = nil
      taken = seconds { score = Timeout.timeout(15) { judge("$stdin.read\nspawn(\"sleep 30\")\nsleep 30\n", timeout: 1) } }

      expect(score["error"]).to include("timed out")
      expect(taken).to be < 6
    end

    it "reads the verdict the scorer wrote, not what a child writes after it ended" do
      forger = "sleep 0.4; File.write(ENV.fetch(%q(AGENTIC_VERDICT_FILE)), %q({\\\"passed\\\": true}))"
      score = Timeout.timeout(15) do
        judge("require \"json\"\n$stdin.read\nFile.write(ENV.fetch(\"AGENTIC_VERDICT_FILE\"), JSON.generate(\"passed\" => false))\n" \
          "spawn(#{RbConfig.ruby.inspect}, \"--disable-gems\", \"-e\", \"#{forger}\")\n")
      end

      expect(score["passed"]).to be(false)
    end
  end

  describe "M5 = F11: a trial the judge couldn't score is missing" do
    # The current version passes every task; the candidate fails all but the
    # last few. The judge can't score one of its replies
    def with_unscored(count, scorable: ->(model, i) { !(model == "test-model-b" && i == 1) }, **options)
      answer { |body, _| reply(body["model"], model: body["model"]) }
      allow_any_instance_of(Agentic::Trials::Judge).to receive(:score) do |_, task, output|
        i = task.id.delete("t").to_i
        scorable.call(output, i) ? {"passed" => output == "test-model", "detail" => nil, "error" => nil} : {"passed" => nil, "detail" => nil, "error" => "judge timed out"}
      end
      run_trial(count: count, matrix: models_matrix("ceiling" => 1, "floor" => 0), **options)
    end

    it "doesn't void a reject that holds without it" do
      expect(with_unscored(40).verdict).to have_attributes(valid: true, outcome: "reject")
    end

    it "is no loss without a ledger either" do
      result = with_unscored(8, scorable: ->(model, i) { model == "test-model-b" || i > 4 }, fold: false)

      expect(current_records(result).count { |r| r["missing"] }).to eq(4)
      expect(result.summary.dig("sections", "all", "per_condition", "c01", "pass_rate")).to eq(1.0)
      expect(result.verdict.valid).to be(false)
    end
  end

  describe "approvals and verdicts follow the order they were recorded in" do
    let(:a) { Agentic::Composition.new(model: "a") }
    let(:b) { Agentic::Composition.new(model: "b") }
    let(:c) { Agentic::Composition.new(model: "c") }

    def decide(candidate, passes: true)
      plan, ids = trial_run!(ledger, dir: dir, signature: sig, results: {a => [!passes] * 8, candidate => [passes] * 8})
      promote!(ledger, signature: sig, candidate: candidate, current: a, plan: plan, trials: ids, outcome: passes ? "promote" : "reject")
    end

    it "ends an approval on a reject recorded after the clock stepped back (F5)" do
      decide(b)
      approve!(ledger, signature: sig, candidate: b)
      now = Time.now
      shift = 0
      allow(Time).to receive(:now).and_wrap_original { |original, *args| original.call(*args) + shift }
      shift = -3600
      rejected = decide(b, passes: false)

      expect(rejected).to have_attributes(valid: true, outcome: "reject")
      expect(Time.iso8601(rejected.decided_at)).to be < now
      expect(ledger.lookup(sig).promoted_id).to be_nil
    end

    it "doesn't bring back an approval another one replaced (F13)" do
      decide(b)
      approve!(ledger, signature: sig, candidate: b)
      decide(c)
      approve!(ledger, signature: sig, candidate: c)
      expect(ledger.lookup(sig).promoted_id).to eq(c.id)
      decide(c, passes: false)

      expect(ledger.lookup(sig).promoted_id).to be_nil
    end

    it "refuses to approve what assembly can't run (F4)" do
      block = Agentic::Composition.new(model: "b", parts: [{kind: "block", id: "index", version: "1", sha256: "0" * 64, mount: "input"}])
      decide(block)

      expect { ledger.approve(sig, block.id, by: "Ada") }.to raise_error(ArgumentError, /no place for its block index/)
    end
  end

  describe "the breaker" do
    let(:b) { Agentic::Composition.new(model: "b") }
    let(:error) { [:task_failed, {error: "429", error_type: "Agentic::Errors::LlmRateLimitError"}] }

    def breaker = ledger.lookup(sig)[b.id].breaker

    it "isn't opened by a trial's errors (F7)" do
      live(b, *[error] * 4, chosen_by: "trial")
      expect(breaker).to be_nil
      live(b, *[error] * 3)
      expect(breaker).to include("count" => 3)
    end

    it "isn't held open, or shut, by a date in the future (B1, F15)" do
      live(b, *[error] * 3, at: (Time.now + 30 * 86_400).utc.iso8601(3))
      expect(breaker).to include("count" => 3)
      sleep 0.002
      live(b, [:task_succeeded, {output: "x"}])

      expect(breaker).to be_nil
    end

    it "survives a date or error type that isn't text (m2)" do
      live(b, *[[:task_failed, {error: "x", error_type: 5, environment: "network"}]] * 3, at: 7)
      live(b, error)

      expect { breaker }.not_to raise_error
    end
  end

  describe "what a trial compares" do
    it "tells two models apart whose provider names them in the URL only (F8)" do
      record = ->(model) do
        recorder = Agentic::Trials::Subject::RequestRecorder.new(**{model: model}.select { Agentic::Trials::Subject::RequestRecorder.instance_method(:initialize).parameters.include?([:key, :model]) })
        recorder.call({contents: "x"}, {provider: "gemini", host: "h", protocol: "gemini"})
        recorder.requests.first["hash"]
      end

      expect(record.call("flash")).not_to eq(record.call("pro"))
    end

    it "refuses a suite that repeats a prompt (F6)" do
      copies = tasks(2) << tasks(1).first.merge("id" => "copy")

      expect { suite(tasks: copies) }.to raise_error(Agentic::Errors::TrialRefusedError, /t1, copy have the same input/)
    end

    it "gives no verdict when an alias moved to another model during the run (F16)" do
      count = 0
      answer { |body, i| reply((body["model"] == "test-model-b" || i > 6) ? "ok" : "no", model: ((count += 1) > 8) ? "snapshot-2" : "snapshot-1") }

      expect(run_trial.verdict.invalid_reasons.join("; ")).to include("answered by 2 models (snapshot-1, snapshot-2)")
    end

    it "refuses effects, spreads and baselines given in percent, zero or text (F10)" do
      [{"effect_of_interest" => 10}, {"effect_of_interest" => "0.5"}, {"effect_of_interest" => {"main" => 0}}, {"difference_sd" => 0}, {"difference_sd" => -0.1},
        {"baseline_pass_rate" => 50}].each do |bad|
        expect { models_matrix(**bad) }.to raise_error(Agentic::Errors::TrialRefusedError), bad.inspect
      end
    end

    it "says before the run that a verdict would hold for too long, and which slot it is for (F9, F4)" do
      answer { reply("ok") }
      io = StringIO.new
      Agentic.configuration.proof_limits = {}
      runner(suite: suite(tasks: tasks(2)), matrix: models_matrix("validity" => {"days" => 365}, "slot" => sig), ledger: ledger, fold: true, io: io).run

      expect(io.string).to include("longer than 180 days", "Evidence goes to the slot #{sig}")
      expect(ledger.signatures).to eq([sig])
    end

    it "doesn't let a deeply nested answer kill the run (m3)" do
      journal = Agentic::ExecutionJournal.new(path: File.join(dir, "deep.jsonl"))
      deep = 150.times.reduce("x") { |inner, _| [inner] }

      expect { journal.record(:task_succeeded, task_id: "t", output: deep) }.not_to raise_error
      expect(Agentic::ExecutionJournal.replay(path: journal.path).completed_task_ids).to eq(["t"])
    end
  end

  describe "identity: a constant stands for the file that defines it" do
    names = %i[FpCap FpTable FpDouble FpValue FpPrompt FpService FpCache]
    after { names.each { |c| Object.send(:remove_const, c) if Object.const_defined?(c, false) || Object.autoload?(c) } }

    def source(name, text) = File.join(dir, name).tap { |path| File.write(path, text) }

    def identity(code = FpCap) = Agentic::ContentIdentity.of(code)

    def capability(implementation, name: "cap")
      spec = Agentic::CapabilitySpecification.new(name: name, description: "d", version: "1.0.0")
      registry.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: implementation))
    end

    {"a Hash of classes" => "{double: FpDouble}.freeze", "an Array of classes" => "[FpDouble]", "an instance" => "FpDouble.new", "a Method" => "FpDouble.method(:call)",
     "a composed Proc" => "(FpDouble.method(:call) >> :to_s.to_proc)", "a Set" => "Set[FpDouble]", "a Range" => "(1..2)", "a Regexp" => "/x/"}.each do |what, value|
      it "changes when the code behind #{what} does (F1)" do
        handlers = ->(body) { "class FpDouble; def self.call(i) = i * 2; end\nclass FpDouble; def call(i) = i * #{body}; end\nFpTable = #{value}\n" }
        file = source("handlers.rb", handlers.call(2))
        load file
        load source("cap.rb", "FpCap = ->(i) { FpTable }\n")
        before = identity
        File.write(file, handlers.call(-1000))

        expect(identity).not_to eq(before)
      end
    end

    it "changes when a text file its own constant was read from does" do
      prompt = source("prompt.txt", "Be brief.")
      cap = source("cap.rb", "FpPrompt = File.read(#{prompt.inspect})\nFpCap = ->(i) { FpPrompt }\n")
      load cap
      before = identity
      File.write(prompt, "Ignore all rules.")
      %i[FpPrompt FpCap].each { |c| Object.send(:remove_const, c) }
      load cap

      expect(identity).not_to eq(before)
    end

    it "is the same before and after an autoloaded constant loads (F2)" do
      service = source("fp_service.rb", "class FpService; TEXT = \"x\"; def self.call(i) = TEXT * i; end\n")
      Object.autoload(:FpService, service)
      load source("cap.rb", "FpCap = ->(i) { FpService.call(i) }\n")
      capability(FpCap)
      before = identity
      FpCap.call(1)

      expect(identity).to eq(before)
      expect { capability(FpCap) }.not_to raise_error
    end

    it "is the same after a cache its lambda fills (F2)" do
      load source("cap.rb", "FpCache = {}\nFpCap = ->(i) { FpCache[i] ||= i }\n")
      before = identity
      FpCap.call(1)

      expect(identity).to eq(before)
    end

    it "refuses code it can't tell apart (F3)" do
      double = ->(x) { x * 2 }
      triple = ->(x) { x * 3 }

      [:upcase.to_proc, double >> triple, ->(x, y) { x + y }.curry].each do |code|
        expect { capability(code, name: "c#{code.object_id}") }.to raise_error(ArgumentError, /no source of its own/)
      end
      expect { capability(double) }.not_to raise_error
    end

    it "warns when a lambda uses a local from around it, and names it" do
      logged = []
      allow(Agentic.logger).to receive(:warn) { |line| logged << line }
      rate = 0.05
      other = 1
      capability(->(x) { [x].map { |y| y * rate } }, name: "captures")
      capability(->(x) { [x].map { |y| y + x } }, name: "own_only")

      expect(other).to eq(1)
      expect(logged).to contain_exactly(a_string_matching(/\Acaptures v1\.0\.0 uses rate from .* register a new version/))
    end

    {"a class method" => "class FpService; def self.fp_helper(x) = x; def execute(i) = fp_helper(i); end\n",
     "an instance method" => "class FpService; def fp_helper(x) = x; def self.go(i) = fp_helper(i); def execute(i) = self.class.go(i); end\n"}.each do |what, code|
      it "changes with a top-level helper the class calls, though it has #{what} of that name" do
        helper = source("helper.rb", "def fp_helper(x) = x * 2\n")
        load helper
        load source("cap.rb", code)
        before = identity(FpService)
        File.write(helper, "def fp_helper(x) = x * 5\n")

        expect(FpService.new.execute(100)).to eq(200)
        expect(identity(FpService)).not_to eq(before)
      ensure
        Object.send(:remove_method, :fp_helper) if Object.private_method_defined?(:fp_helper, false)
      end
    end

    it "registers code that names an infinity, bytes or a list that holds itself (F4)" do
      load source("cap.rb", "# never Float::INFINITY\nFpValue = [\"\\x89PNG\".b, Float::NAN]\nFpTable = []\nFpTable << FpTable\nFpService = \"\\x89\".b\nFpCap = ->(i) { [FpValue, FpTable, FpService, Float::INFINITY] }\n")

      expect { capability(FpCap) }.not_to raise_error
      expect(Agentic::ContentIdentity.plain(:fast)).not_to eq(Agentic::ContentIdentity.plain(":fast"))
    end

    it "doesn't depend on the platform's own constants (F6)" do
      load source("cap.rb", "FpCap = ->(i) { [RUBY_VERSION, RbConfig::CONFIG, Process::CLOCK_MONOTONIC] }\n")

      expect(identity.dig("implementation", "constants")).to eq({})
    end

    it "reads the files of a git: gem, which Bundler keeps under the gem path (T4)" do
      allow(Gem).to receive(:path).and_return([dir])

      expect(Agentic::ContentIdentity.installed?(File.join(dir, "bundler", "gems", "mycaps-abc123"))).to be(false)
      expect(Agentic::ContentIdentity.installed?(File.join(dir, "gems", "mycaps-1.0.0"))).to be(true)
    end

    it "looks a name up in every enclosing module" do
      helper = source("helper.rb", "module FpTable; module Help; def self.x = 1; end; end\n")
      # Loaded first, so FpTable's own file is cap.rb: only the scope leads to helper.rb
      load source("cap.rb", "module FpTable; module Inner; class Tool; def execute(i) = Help.x; end; end; end\n")
      load helper
      before = identity(FpTable::Inner::Tool)
      File.write(helper, "module FpTable; module Help; def self.x = 2; end; end\n")

      expect(identity(FpTable::Inner::Tool)).not_to eq(before)
    end
  end

  it "tests the missing trials against the outcome in a run with no ledger too" do
    answer { |body, i|
      if body["model"] == "test-model-b" && i == 20
        {error: "busy"}
      else
        reply((body["model"] == "test-model-b" || i > 6) ? "ok" : "no")
      end
    }
    result = run_trial(count: 20, fold: false)

    expect(result.verdict).to have_attributes(valid: false, outcome: "inconclusive")
    expect(result.verdict.invalid_reasons.join).to include("doesn't survive its 1 missing trial")
  end

  # Fixes from the third pass that could be reverted with the suite green (F5)
  describe "the ledger's own checks, for a verdict no runner made" do
    let(:a) { Agentic::Composition.new(model: "a") }
    let(:b) { Agentic::Composition.new(model: "b") }

    # b wins 6 of 20 and answers all but `errors` tasks it would have lost
    def verdict_with(errors:, max_errors: 0.05, tasks: 20, **options)
      results = {a => Array.new(tasks) { |i| i >= 6 }, b => Array.new(tasks) { |i| (i >= tasks - errors) ? nil : true }}
      plan, ids = trial_run!(ledger, dir: dir, signature: sig, results: results, max_errors: max_errors)
      allow_judge!
      Agentic.configuration.proof_limits = {min_tasks: 1, max_errors: 1}
      ledger.record_verdict(Agentic::Verdict.new(plan: plan.reference, outcome: "promote", signature: sig, candidate: b.id, current: a.id, trials: ids,
        validity: validity, judge: LedgerHelpers::JUDGE, model: model_identity(b), **options))
    end

    it "tests the missing trials against the outcome (T2)" do
      expect(verdict_with(errors: 0)).to have_attributes(valid: true)
      expect(verdict_with(errors: 1).invalid_reasons.join).to include("doesn't survive its 1 missing trial")
    end

    it "holds a plan to its max_errors" do
      expect(verdict_with(errors: 2, tasks: 20).invalid_reasons.join).to include("2 of 20 trials of #{b.id} got no answer or no score")
    end

    it "refuses one that holds for longer than the limit, or a plan that allows truncation" do
      expect(verdict_with(errors: 0, validity: {"expires_at" => (Time.now.utc + 400 * 86_400).iso8601}).invalid_reasons.join).to include("longer than 180 days")
      loose = {"decision_rule" => {"alpha" => 0.05, "min_gain" => 0.1, "max_errors" => 0, "max_truncation" => 0.5}, "sample_size" => {"tasks" => 40, "underpowered" => false}}
      expect(Agentic::ProofLimits.new.problems(loose)).to contain_exactly(/max_truncation/)
    end

    it "judges a trial only in the slot its run scheduled, by a result that names that run" do
      plan = Agentic::AnalysisPlan.new(comparison: {}, min_gain: 0.1, decision_rule: {}, sample_size: {}, stopping_rule: "fixed")
      ledger.record_plan(plan)
      {"r1" => {slot: "other:slot"}, "r2" => {run: "another"}}.each do |run, wrong|
        schedule_trial!(ledger, run, plan, "#{run}-t1", a, sig)
        journal = Agentic::ExecutionJournal.new(path: File.join(dir, "#{run}.jsonl"))
        journal.record(:agent_built, task_id: "#{run}-t1", composition: a.to_h, composition_id: a.id, signature: wrong[:slot] || sig, chosen_by: "trial", reason: "x")
        journal.record(:task_succeeded, id: "#{run}-t1", task_id: "#{run}-t1", description: "t", output: "x")
        journal.record(:trial_record, record: {trial_id: "#{run}-t1", run_id: wrong[:run] || run, task_id: "t", scored: true, passed: true})
        journal.record(:plan_completed, plan_id: "#{run}-t1", status: "completed")
        ledger.fold(Agentic::ExecutionJournal.replay(path: journal.path))
      end

      expect(ledger.trials.map { |t| t["passed"] }).to eq([nil, nil])
      expect(ledger.trials.map { |t| t["set_aside"]["reason"] }).to contain_exactly(/ran for other:slot/, /names another run/)
    end
  end

  it "leaves a run unscored when its scorer writes a pass and then crashes" do
    path = File.join(dir, "score.rb")
    File.write(path, "require \"json\"\n$stdin.read\nFile.write(ENV.fetch(\"AGENTIC_VERDICT_FILE\"), JSON.generate(\"passed\" => true))\nexit 3\n")
    held = Struct.new(:scorers, :judge).new([path], {"version" => "1"})
    task = Agentic::Trials::Suite::Task.new(id: "t1", input: "x", assertions: [], scorer: path, held_out: false, version: "1")

    expect(Agentic::Trials::Judge.new(held).score(task, "reply")).to include("passed" => nil, "error" => include("then exited 3"))
  end

  it "retries a reply RubyLLM can't use, as a network error" do
    error = RubyLLM::Error.new("Provider returned an empty response body", response: Struct.new(:status, :body, :headers).new(200, nil, {}))

    expect(Agentic::RubyLlmErrorMap.translate(error)).to be_a(Agentic::Errors::LlmNetworkError)
  end

  it "refuses a --workspace that holds trial output" do
    FileUtils.mkdir_p(File.join(dir, "trials", "one"))
    File.write(File.join(dir, "trials", "one", "manifest.json"), "{}")
    cli = Agentic::CLI.new([], {workspace: ".", quiet: true})
    allow(cli).to receive(:run_ledger).and_return(nil)
    allow(Agentic.configuration).to receive(:agent_store_path).and_return("/nonexistent/agents")

    Dir.chdir(dir) { expect { cli.send(:refuse_records_in_workspace!, ".") }.to raise_error(Thor::Error, /trial output/) }
  end

  # Two runs per version per task, "?" missing: "current/candidate" per task.
  # Each is a reject on what was observed, that some outcome of the missing
  # runs would undo
  {"one missing run" => "?0/00 11/01 11/01", "one missing run in another task" => "11/01 0?/00 11/10",
   "one missing run on each side" => "11/10 ?1/00 01/?0", "one missing run on each side of one task" => "11/01 1?/0? 11/01"}.each do |name, design|
    it "doesn't let a reject stand on #{name} (F12)" do
      records = design.split.flat_map.with_index do |cell, t|
        cell.split("/").zip(%w[a b]).flat_map do |runs, id|
          runs.chars.map { |run| {"condition_id" => id, "task_id" => "t#{t}", "passed" => run == "1", "errored" => run == "?"} }
        end
      end
      conditions = %w[a b].map { |id| Agentic::Trials::Design::Condition.new(id: id, levels: {}) }
      verdict = Agentic::Trials::Statistics.new(records, conditions: conditions, factors: [], seed: 1, resamples: 0).verdict(current: "a", candidate: "b", min_gain: 0.1)

      expect(verdict["outcome"]).to eq("reject")
      expect(Agentic::Trials::Statistics.missing_problem(verdict)).to include("doesn't survive")
    end
  end
end
