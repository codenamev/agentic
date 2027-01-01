# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"

# Review repro: a provider outage on the default path
RSpec.describe "review: outage on the default path" do
  include WebMock::API

  let(:dir) { Dir.mktmpdir("review_outage") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:registry) { Agentic::AgentCapabilityRegistry.instance }
  let(:model_a) { "gpt-4o-mini" }
  let(:model_b) { "gpt-4.1-mini" }
  let(:goal) { "Summarize the release notes" }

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
    {id: "resp_#{SecureRandom.hex(4)}", object: "response", model: model, status: "completed",
     output: [{type: "message", id: "msg_1", role: "assistant", content: [{type: "output_text", text: text}]}],
     usage: {input_tokens: 200, output_tokens: 50, total_tokens: 250}}.to_json
  end

  def json(body) = {status: 200, body: body, headers: {"Content-Type" => "application/json"}}

  let(:plan_reply) do
    {tasks: [{id: "summarize", description: "Summarize the release notes into three bullet points",
              agent: {name: "Summarizer", description: "Writes short summaries", instructions: "Three bullets, no more"},
              depends_on: [], needs: [], on_failure: "skip_dependents", capabilities: ["summarize"]}]}.to_json
  end
  let(:format_reply) { {format: "bullets", sections: ["Summary"], length: "short"}.to_json }

  # status => how the task call answers; planner calls always succeed
  def stub_provider(task_status_for)
    log = []
    stub_request(:post, "https://api.openai.com/v1/responses").to_return do |request|
      body = JSON.parse(request.body)
      format_name = body.dig("text", "format", "name")
      if format_name == "tasks"
        json(responses_body(body["model"], plan_reply))
      elsif format_name == "answer_format"
        json(responses_body(body["model"], format_reply))
      else
        log << body["model"]
        status = task_status_for.call(body["model"], log.size)
        if status == 200
          json(responses_body(body["model"], "- one\n- two\n- three"))
        else
          {status: status, body: {error: {message: "status #{status}", type: "x"}}.to_json,
           headers: {"Content-Type" => "application/json"}}
        end
      end
    end
    log
  end

  before do
    allow(Agentic.configuration).to receive(:agent_store_path).and_return(File.join(dir, "agents"))
    allow(Agentic.configuration).to receive(:candidate_models).and_return([{model: model_b, provider: "openai"}])
    allow(Agentic::Capabilities).to receive(:register_standard_capabilities)
    summarize = Agentic::CapabilitySpecification.new(name: "summarize", description: "Summarizes text", version: "1.0.0")
    registry.register(summarize, Agentic::CapabilityProvider.new(capability: summarize, implementation: ->(_) { {} }))
    @sleeps = []
    sleeps = @sleeps
    allow_any_instance_of(Agentic::RetryHandler).to receive(:sleep) { |_, d| sleeps << [:retry_handler, d] }
    allow_any_instance_of(Agentic::PlanOrchestrator).to receive(:sleep) { |_, d| sleeps << [:orchestrator, d] }
    allow(Kernel).to receive(:sleep) { |d| sleeps << [:kernel, d] }
  end

  def run(number)
    path = File.join(dir, "run-#{number}.jsonl")
    result = Agentic.run(goal, model: model_a, journal: path, ledger: ledger)
    [result, Agentic::ExecutionJournal.replay(path: path, mode: :strict)]
  end

  [429, 503, 500, 401, 400].each do |status|
    it "persistent #{status}: counts HTTP attempts, backoff and ledger failures" do
      log = stub_provider(->(_m, _n) { status })
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result, state = run(1)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
      sig = state.events.find { |e| e[:event] == "agent_built" }&.dig(:signature)
      standing = sig && ledger.lookup(sig)
      outcomes = state.events.select { |e| %w[task_failed task_succeeded task_awaiting_human].include?(e[:event]) }
      out = {
        status: status, result: result.status, task_http_attempts: log.size,
        sleeps: @sleeps.map { |k, d| [k, d.round(2)] }, total_backoff_s: @sleeps.sum { |_, d| d }.round(2),
        outcome_lines: outcomes.map { |e| [e[:event], e[:error_type], e[:llm_attempts]&.size] },
        ledger: standing&.entries&.values&.map { |e| {id: e.composition_id, runs: e.runs, failures: e.failures, score: e.score.round(3)} },
        elapsed_s: elapsed.round(2)
      }
      puts "\nREVIEW #{JSON.generate(out)}"
    end
  end

  it "one 429 burst retires the default composition for good when nothing judges" do
    down = true
    log = stub_provider(->(m, _n) { down ? 429 : 200 })
    _, s1 = run(1)
    down = false
    picks = (2..5).map do |n|
      _, s = run(n)
      b = s.events.find { |e| e[:event] == "agent_built" }
      [b[:chosen_by], b[:composition][:model], b[:reason]]
    end
    sig = s1.events.find { |e| e[:event] == "agent_built" }[:signature]
    entries = ledger.lookup(sig).entries.values.map { |e| {model: e.composition.model, runs: e.runs, failures: e.failures, unjudged: e.unjudged, score: e.score.round(3)} }
    puts "\nREVIEW_RETIRE #{JSON.generate(picks: picks, entries: entries, task_models: log)}"
  end

  it "two 429s then success: attempts and cost journaled once" do
    log = stub_provider(->(_m, n) { (n <= 2) ? 429 : 200 })
    _, state = run(1)
    outcomes = state.events.select { |e| %w[task_failed task_succeeded].include?(e[:event]) }
    sig = state.events.find { |e| e[:event] == "agent_built" }[:signature]
    t = ledger.trials(signature: sig)
    puts "\nREVIEW_COST #{JSON.generate(http: log.size, lines: outcomes.map { |e| [e[:event], e[:cost], e[:llm_attempts]] }, replay_costs: state.costs, ledger_trials: t.map { |x| [x["cost"], x["llm_attempts"]&.size, x["passed"], x["failed"]] }, ledger_cost: ledger.lookup(sig).entries.values.first.cost)}"
  end
end
