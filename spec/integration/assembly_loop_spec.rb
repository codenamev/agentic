# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"

# ADR-025's success test, and ADR-024's definition of 0.5: two runs of the
# same seed produce a different, recorded selection on the second run
# because of the first run's evidence. Since ADR-027 a completed run that
# nothing judged moves no score, and only a verdict promotes.
#
# Fully offline: the real planner, assembly, orchestrator, RubyLLM chat and
# journal run, and only the provider's HTTP responses are stubbed (WebMock).
# Composition A runs on gpt-4o-mini, which answers every task with a 400;
# composition B runs on gpt-4.1-mini, which answers. Everything is proven by
# reading the journals.
RSpec.describe "The assembly loop (ADR-025)" do
  include WebMock::API

  let(:dir) { Dir.mktmpdir("agentic_assembly_loop") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:registry) { Agentic::AgentCapabilityRegistry.instance }
  let(:model_a) { "gpt-4o-mini" }
  let(:model_b) { "gpt-4.1-mini" }
  let(:goal) { "Summarize the release notes" }
  let(:requests) { [] }

  around do |example|
    ivars = %i[@agent_capability_registry @agent_store @agent_assembly_engine]
    saved = ivars.to_h { |ivar| [ivar, Agentic.instance_variable_get(ivar)] }
    ivars.each { |ivar| Agentic.instance_variable_set(ivar, nil) }
    registry.clear
    VCR.turned_off { example.run }
  ensure
    WebMock.reset!
    registry.clear
    saved.each { |ivar, value| Agentic.instance_variable_set(ivar, value) }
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

  it "selects differently on the second run because of the first run's evidence, and promotes nothing without a verdict" do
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
    expect(ledger.lookup(first[:signature])[a_id]).to have_attributes(runs: 1, failures: 1)
    expect(first[:composition][:capabilities].first[:sha256]).to match(/\A\h{64}\z/)

    # Run 2: evidence picks B, naming A's record, and B succeeds
    result, state = run(2)
    second = built(state)
    expect(result.status).to eq(:completed)
    b_id = second[:composition_id]
    expect(b_id).not_to eq(a_id)
    expect(second).to include(chosen_by: "evidence", reason: "#{a_id} lost 0/1; trying #{b_id} (untried)")
    expect(second[:composition]).to include(model: model_b)
    succeeded = state.events.find { |e| e[:event] == "task_succeeded" }
    expect(succeeded).to include(output: "- one\n- two\n- three", total_tokens: 250)
    expect(succeeded[:model]).to start_with(model_b)
    expect(succeeded[:cost]).to be_a(Float).and be > 0
    expect(succeeded).to include(completed: true, truncated: false)
    expect(succeeded[:llm_attempts]).to eq([{attempt: 1, outcome: "ok", error_type: nil, model: succeeded[:model], cost: succeeded[:cost]}])
    # B completed, but nothing judged it: unjudged, no score, no promotion
    expect(ledger.lookup(second[:signature])[b_id]).to have_attributes(runs: 0, unjudged: 1)
    expect(ledger.lookup(second[:signature]).promoted_id).to be_nil

    # Run 3: A lost, so B is picked again, on evidence but not promoted
    result, state = run(3)
    third = built(state)
    expect(result.status).to eq(:completed)
    expect(third).to include(chosen_by: "evidence", composition_id: b_id, reason: "#{a_id} lost 0/1; picking #{b_id} (0/0, scores 0.50)")
    expect(ledger.lookup(third[:signature])[b_id]).to have_attributes(runs: 0, unjudged: 2)

    # The task requests went to A once, then to B
    task_models = requests.reject { |_, format_name| format_name }.map(&:first)
    expect(task_models).to eq([model_a, model_b, model_b])
  end

  it "assembles nothing and learns nothing with assembly: false" do
    path = File.join(dir, "plain.jsonl")
    Agentic.run(goal, model: model_a, journal: path, ledger: ledger, assembly: false)

    state = Agentic::ExecutionJournal.replay(path: path)
    expect(state.attempts.map(&:build).compact).to be_empty
    expect(ledger.signatures).to be_empty
  end
end
