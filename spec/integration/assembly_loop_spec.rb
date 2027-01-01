# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require_relative "../support/ledger_helpers"

# ADR-025's success test, as ADR-027 amended it: evidence recommends, and a
# person's approval is what changes the next run's recorded selection.
# Until E7 passes, no score, failure or verdict changes it alone.
#
# Fully offline: the real planner, assembly, orchestrator, RubyLLM chat and
# journal run, and only the provider's HTTP responses are stubbed (WebMock).
# Composition A runs on gpt-4o-mini, which answers every task with a 400;
# composition B runs on gpt-4.1-mini, which answers. Everything is proven by
# reading the journals.
RSpec.describe "The assembly loop (ADR-025)" do
  include LedgerHelpers
  include WebMock::API

  let(:dir) { Dir.mktmpdir("agentic_assembly_loop") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:registry) { Agentic::AgentCapabilityRegistry.instance }
  let(:model_a) { "gpt-4o-mini" }
  let(:model_b) { "gpt-4.1-mini" }
  let(:goal) { "Summarize the release notes" }
  let(:requests) { [] }

  around do |example|
    Agentic.reset_assembly!
    VCR.turned_off { example.run }
  ensure
    WebMock.reset!
    Agentic.reset_assembly!
    FileUtils.remove_entry(dir)
  end

  def responses_body(model, text)
    {
      id: "resp_#{SecureRandom.hex(4)}", object: "response", model: model, status: "completed",
      output: [{type: "message", id: "msg_1", role: "assistant", content: [{type: "output_text", text: text}]}],
      usage: {input_tokens: 200, output_tokens: 50, total_tokens: 250}
    }.to_json
  end

  def json(body)
    {status: 200, body: body, headers: {"Content-Type" => "application/json"}}
  end

  let(:plan_reply) do
    {tasks: [{
      id: "summarize", description: "Summarize the release notes into three bullet points",
      agent: {name: "Summarizer", description: "Writes short summaries", instructions: "Three bullets, no more"},
      depends_on: [], needs: [], on_failure: "skip_dependents", capabilities: ["summarize"]
    }]}.to_json
  end

  let(:format_reply) { {format: "bullets", sections: ["Summary"], length: "short"}.to_json }

  before do
    allow(Agentic.configuration).to receive(:agent_store_path).and_return(File.join(dir, "agents"))
    allow(Agentic.configuration).to receive(:candidate_models).and_return([{model: model_b, provider: "openai"}])
    allow(Agentic::Capabilities).to receive(:register_standard_capabilities)
    summarize = Agentic::CapabilitySpecification.new(name: "summarize", description: "Summarizes text", version: "1.0.0")
    registry.register(summarize, Agentic::CapabilityProvider.new(capability: summarize, implementation: ->(_) { {} }))

    log = requests
    stub_request(:post, "https://api.openai.com/v1/responses").to_return do |request|
      body = JSON.parse(request.body)
      format_name = body.dig("text", "format", "name")
      log << [body["model"], format_name]

      if format_name == "tasks"
        json(responses_body(body["model"], plan_reply))
      elsif format_name == "answer_format"
        json(responses_body(body["model"], format_reply))
      elsif body["model"] == model_b
        json(responses_body(model_b, "- one\n- two\n- three"))
      else
        {status: 400, body: {error: {message: "#{body["model"]} can't do this", type: "invalid_request_error"}}.to_json,
         headers: {"Content-Type" => "application/json"}}
      end
    end
  end

  def run(number)
    path = File.join(dir, "run-#{number}.jsonl")
    result = Agentic.run(goal, model: model_a, journal: path, ledger: ledger)
    [result, Agentic::ExecutionJournal.replay(path: path, mode: :strict)]
  end

  def built(state)
    state.events.select { |e| e[:event] == "agent_built" }.tap { |lines| expect(lines.size).to eq(1) }.first
  end

  it "keeps the default through its failure and a verdict, and changes the selection once a person approves" do
    # Run 1: no evidence, so the default composition (A, the run's model) runs and fails
    result, state = run(1)
    first = built(state)
    expect(result.status).not_to eq(:completed)
    expect(state.failed_task_ids.size).to eq(1)
    expect(first).to include(chosen_by: "default", signature: "summarizer:summarize+text_generation")
    expect(first[:composition]).to include(model: model_a)
    expect(first[:composition][:capabilities]).to match([a_hash_including(name: "summarize", version: "1.0.0", mount: "capability")])
    a_id = first[:composition_id]
    expect(state.events.map { |e| e[:event] }).to include("agent_built", "task_failed")
    expect(state.events.find { |e| e[:event] == "task_failed" }).to include(model: model_a)

    # The journal was folded at plan_completed; folding it again counts nothing twice
    expect(ledger.fold(state)).to eq([])
    expect(ledger.lookup(first[:signature])[a_id]).to have_attributes(runs: 0, errored: 1)
    expect(first[:composition][:capabilities].first[:sha256]).to match(/\A\h{64}\z/)

    # Run 2: A's request was rejected, and it still runs: an error changes nothing by itself
    _result, state = run(2)
    expect(built(state)).to include(chosen_by: "default", composition_id: a_id, reason: "running the default #{a_id} (0/0, scores 0.50)")

    # B wins a trial. Its verdict recommends it, and A still runs
    a = Agentic::Composition.from_h(first[:composition])
    b = a.with_model(model_b, "openai", host: a.host)
    plan, ids = trial_run!(ledger, dir: dir, signature: first[:signature], results: {a => [false] * 8, b => [true] * 8})
    promote!(ledger, signature: first[:signature], candidate: b, current: a, plan: plan, trials: ids, model: model_identity(b, reported: model_b))
    _result, state = run(3)
    expect(built(state)).to include(chosen_by: "default", composition_id: a_id, reason: include("#{b.id} recommended by verdict", "not approved"))

    # Run 4: a person approved it, so B runs, and succeeds
    approve!(ledger, signature: first[:signature], candidate: b)
    result, state = run(4)
    expect(result.status).to eq(:completed)
    expect(built(state)).to include(chosen_by: "evidence", composition_id: b.id, reason: include("promoted by verdict"))
    expect(built(state)[:composition]).to include(model: model_b)
    succeeded = state.events.find { |e| e[:event] == "task_succeeded" }
    expect(succeeded).to include(output: "- one\n- two\n- three", total_tokens: 250, completed: true, truncated: false)
    expect(succeeded[:model]).to start_with(model_b)
    expect(succeeded[:cost]).to be_a(Float).and be > 0
    expect(succeeded[:llm_attempts]).to eq([{attempt: 1, outcome: "ok", error_type: nil, model: succeeded[:model], cost: succeeded[:cost]}])
    # Nothing judged the live run: it moves no score
    expect(ledger.lookup(first[:signature])[b.id]).to have_attributes(runs: 8, unjudged: 1)

    # The task requests went to A until the approval, then to B
    task_models = requests.reject { |_, format_name| format_name }.map(&:first)
    expect(task_models).to eq([model_a, model_a, model_a, model_b])
  end

  it "assembles nothing and learns nothing with assembly: false" do
    path = File.join(dir, "plain.jsonl")
    Agentic.run(goal, model: model_a, journal: path, ledger: ledger, assembly: false)

    state = Agentic::ExecutionJournal.replay(path: path)
    expect(state.attempts.map(&:build).compact).to be_empty
    expect(ledger.signatures).to be_empty
  end
end
