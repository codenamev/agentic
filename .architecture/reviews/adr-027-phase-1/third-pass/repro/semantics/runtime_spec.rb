# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "openssl"
require "async"
require_relative "../support/ledger_helpers"

# Review repro: a provider outage on the default path
RSpec.describe "review3: environmental errors on the runtime path" do
  include LedgerHelpers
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
              depends_on: [], needs: [], on_failure: (@on_failure || "skip_dependents"), capabilities: ["summarize"]}]}.to_json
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
        if status == :timeout
          raise Faraday::TimeoutError, "execution expired"
        elsif status == :refused
          raise Faraday::ConnectionFailed, "Connection refused - connect(2)"
        elsif status == :readtimeout
          raise Net::ReadTimeout
        elsif status == 200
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


  def picks_over(range)
    range.map do |n|
      r, s = run(n)
      b = s.events.find { |e| e[:event] == "agent_built" }
      [n, r.status, b[:composition][:model], b[:chosen_by], b[:reason][0, 90]]
    end
  end

  def sig = Agentic::ExecutionJournal.replay(path: File.join(dir, "run-1.jsonl")).events.find { |e| e[:event] == "agent_built" }[:signature]

  def entries = ledger.lookup(sig).entries.values.map { |e| {model: e.composition.model, record: e.record, score: e.score.round(3), errored: e.errored, failures: e.failures} }

  # judge every completed attempt of runs 1..n as passed, as an evaluation report would
  def judge_runs!(range, passed: true)
    range.each do |n|
      st = Agentic::ExecutionJournal.replay(path: File.join(dir, "run-#{n}.jsonl"))
      ledger.fold(st, evaluation: evaluation(st.attempts.to_h { |a| [a.task_id, passed] }))
    end
  end


  [["Errno::ENOSPC (disk full writing output)", -> { Errno::ENOSPC.new("write") }],
   ["Timeout::Error (user code)", -> { Timeout::Error.new("execution expired") }],
   ["Errno::ECONNRESET (outside Faraday)", -> { Errno::ECONNRESET.new }],
   ["SocketError (DNS, outside Faraday)", -> { SocketError.new("getaddrinfo: nodename nor servname provided") }],
   ["OpenSSL::SSL::SSLError (outside Faraday)", -> { OpenSSL::SSL::SSLError.new("certificate verify failed") }],
   ["Async::TimeoutError", -> { Async::TimeoutError.new("timed out") }],
   ["Errno::EMFILE", -> { Errno::EMFILE.new }]].each do |label, make|
    it "one #{label} on the first run of the default" do
      log = stub_provider(->(_m, _n) { 200 })
      fired = false
      allow_any_instance_of(Agentic::Agent).to receive(:execute).and_wrap_original do |orig, *args, **kw|
        unless fired
          fired = true
          raise make.call
        end
        orig.call(*args, **kw)
      end
      p = picks_over(1..6)
      t = ledger.trials.first
      puts "\nR3_RT #{label} #{JSON.generate(error_type: t["error_type"], errored: t["errored"], failed: t["failed"], picks: p.map { |r| r[2] }, entries: entries)}"
    end
  end

  it "with 3 judged passes first, how many env errors displace the default" do
    log = stub_provider(->(_m, _n) { 200 })
    picks_over(1..3); judge_runs!(1..3)
    count = 0
    allow_any_instance_of(Agentic::Agent).to receive(:execute).and_wrap_original do |orig, *args, **kw|
      agent = orig.receiver
      model = agent.instance_variable_get(:@llm_client)&.config&.model
      if model == model_a && count < 3
        count += 1
        raise Errno::ENOSPC, "write"
      end
      orig.call(*args, **kw)
    end
    p = picks_over(4..12)
    puts "\nR3_RT_DISPLACE #{JSON.generate(picks: p.map { |r| r[2] }, entries: entries)}"
  end
end
