# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../support/ledger_helpers"
require_relative "../support/trials_helpers"

# #176: one rule for ordinary runs and trials. Only an attempt the model
# answered can fail; any other is errored, moves no score, and counts toward
# the health breaker. The real orchestrator, provider and journal run; only
# HTTP is stubbed.
RSpec.describe "Only an attempt the model answered can fail (#176)" do
  include LedgerHelpers
  include TrialsHelpers

  let(:dir) { Dir.mktmpdir("only_answers_fail") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:configuration) { offline_configuration }
  let(:task_spec) { Agentic::AgentSpecification.new(name: "Writer", description: "Writes", instructions: "Be brief") }

  around do |example|
    VCR.turned_off { example.run }
  ensure
    WebMock.reset!
    FileUtils.remove_entry(dir)
  end

  before do
    allow(Agentic).to receive(:configuration).and_return(configuration)
    configuration.agent_store_path = File.join(dir, "agents")
    allow(Agentic::Capabilities).to receive(:register_standard_capabilities)
    allow_any_instance_of(Agentic::RetryHandler).to receive(:sleep)
    %w[summarize text_generation].each do |name|
      spec = Agentic::CapabilitySpecification.new(name: name, description: name, version: "1.0.0")
      Agentic::AgentCapabilityRegistry.instance.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {} }))
    end
  end

  def message(text, **extra)
    {id: "r", object: "response", model: "test-model", status: "completed", usage: {input_tokens: 1, output_tokens: 1, total_tokens: 2},
     output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: text}]}]}.merge(extra)
  end

  # Runs one task; the block answers each request for a model with [status, body]
  def run_task
    stub_request(:post, TrialsHelpers::ENDPOINT).to_return do |request|
      status, body = yield(JSON.parse(request.body)["model"])
      {status: status, headers: {"Content-Type" => "application/json"}, body: body.to_json}
    end
    journal = Agentic::ExecutionJournal.new(path: File.join(dir, "run-#{SecureRandom.hex(4)}.jsonl"))
    orchestrator = Agentic::PlanOrchestrator.new(lifecycle_hooks: journal.lifecycle_hooks(ledger: ledger), retry_policy: {backoff_strategy: :none, max_retries: 0})
    orchestrator.add_task(Agentic::Task.new(description: "Summarize the notes", agent_spec: task_spec, input: {}, capabilities: ["summarize"]))
    orchestrator.execute_plan(provider)
    Agentic::ExecutionJournal.replay(path: journal.path).events
  end

  def provider
    Agentic::AssemblingAgentProvider.new(Agentic::LlmConfig.new(model: "test-model", provider: :openai), ledger: ledger,
      candidate_models: [{model: "test-model-b", provider: "openai"}])
  end

  def built(events) = events.find { |e| e[:event] == "agent_built" }

  def failed(events) = events.find { |e| e[:event] == "task_failed" }

  error = {error: {message: "model_not_found"}}
  {"a 404 for a retired model" => [404, error], "a 400" => [400, error], "a 422" => [422, error], "a 503" => [503, error],
   "a page of HTML" => [200, "<html>Log in</html>"]}.each do |name, answer|
    it "records #{name} as errored, moving no score" do
      events = run_task { answer }
      entry = ledger.lookup(built(events)[:signature])[built(events)[:composition_id]]

      expect(failed(events)).to include(answered: false)
      expect(entry).to have_attributes(errored: 1, failures: 0, runs: 0, score: 0.5)
    end
  end

  {"a refusal" => {output: [{type: "message", id: "m", role: "assistant", content: [{type: "refusal", refusal: "No."}]}]},
   "a reply cut off by the output limit" => {status: "incomplete", incomplete_details: {reason: "max_output_tokens"}}}.each do |name, extra|
    it "still records #{name} as a failure" do
      events = run_task { [200, message("half", **extra)] }

      expect(ledger.lookup(built(events)[:signature])[built(events)[:composition_id]]).to have_attributes(errored: 0, failures: 1)
    end
  end

  it "gives way to the default when an approved composition's model is retired" do
    ok = ->(model) { [200, message("fine", model: model)] }
    default = provider.get_agent_for_task(Agentic::Task.new(description: "Summarize the notes", agent_spec: task_spec, input: {}, capabilities: ["summarize"])).assembly
    a = default.composition
    b = a.with_model("test-model-b", "openai", host: a.host)
    plan, = trial_run!(ledger, dir: dir, signature: default.signature, results: {a => [false] * 8, b => [true] * 8})
    promote!(ledger, signature: default.signature, candidate: b, current: a, plan: plan, model: model_identity(b, reported: "test-model-b"))
    approve!(ledger, signature: default.signature, candidate: b)
    retired = ->(model) { (model == "test-model-b") ? [404, error] : ok.call(model) }

    3.times { expect(built(run_task(&retired))[:composition][:model]).to eq("test-model-b") }
    events = run_task(&retired)

    expect(built(events)).to include(chosen_by: "default", reason: include("#{b.id} approved but held back: 3 errors in a row"))
    expect(events.map { |e| e[:event] }).to include("task_succeeded")
  end

  it "reads a journal line that doesn't say whether the model answered by its error type" do
    classify = ->(type) { Agentic::Outcome.classify({event: "task_failed", error_type: type}) }

    expect(classify.call("Agentic::Errors::LlmParseError")).to include("failed" => true, "errored" => false)
    ["Agentic::Errors::LlmInvalidRequestError", "ArgumentError", nil].each do |type|
      expect(classify.call(type)).to include("failed" => false, "errored" => true), type.inspect
    end
  end
end
