# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"

# Review 3, U1: one run whose input carries untrusted text the provider
# rejects (a 400, here context_length_exceeded) is charged to the default
# composition as its failure; at 0/1 it is retired, and every later run --
# with benign input -- switches to another candidate. No verdict, no approval.
RSpec.describe "review3 U1: untrusted input retires the default without approval" do
  include WebMock::API

  let(:dir) { Dir.mktmpdir("r3u1") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:registry) { Agentic::AgentCapabilityRegistry.instance }

  around do |example|
    Agentic.reset_assembly!
    VCR.turned_off { example.run }
  ensure
    WebMock.reset!
    Agentic.reset_assembly!
    FileUtils.remove_entry(dir)
  end

  def body(model, text)
    {id: "resp_1", object: "response", model: model, status: "completed",
     output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: text}]}],
     usage: {input_tokens: 10, output_tokens: 5, total_tokens: 15}}.to_json
  end

  def ok(b) = {status: 200, body: b, headers: {"Content-Type" => "application/json"}}

  before do
    allow(Agentic.configuration).to receive(:agent_store_path).and_return(File.join(dir, "agents"))
    allow(Agentic.configuration).to receive(:candidate_models).and_return([{model: "gpt-4.1-mini", provider: "openai"}])
    allow(Agentic::Capabilities).to receive(:register_standard_capabilities)
    spec = Agentic::CapabilitySpecification.new(name: "summarize", description: "Summarizes", version: "1.0.0")
    registry.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {} }))
    @desc = "Summarize the document"
    plan = -> { {tasks: [{id: "s", description: @desc, agent: {name: "Summarizer", description: "d", instructions: "Three bullets"},
                     depends_on: [], needs: [], on_failure: "skip_dependents", capabilities: ["summarize"]}]}.to_json }
    stub_request(:post, "https://api.openai.com/v1/responses").to_return do |request|
      b = JSON.parse(request.body)
      name = b.dig("text", "format", "name")
      if name == "tasks" then ok(body(b["model"], plan.call))
      elsif name == "answer_format" then ok(body(b["model"], {format: "bullets", sections: ["S"], length: "short"}.to_json))
      elsif request.body.include?("UNTRUSTED-HUGE-DOC")
        {status: 400, body: {error: {message: "context_length_exceeded", type: "invalid_request_error"}}.to_json,
         headers: {"Content-Type" => "application/json"}}
      else ok(body(b["model"], "- a\n- b\n- c"))
      end
    end
  end

  def run(n, goal)
    path = File.join(dir, "run-#{n}.jsonl")
    Agentic.run(goal, model: "gpt-4o-mini", journal: path, ledger: ledger)
    Agentic::ExecutionJournal.replay(path: path).events.find { |e| e[:event] == "agent_built" }
  end

  it "switches away from the default after one untrusted-triggered failure" do
    # the planner (model output, untrusted) copies the pasted page into the task
    @desc = "Summarize the document: UNTRUSTED-HUGE-DOC"
    first = run(1, "Summarize this pasted page: UNTRUSTED-HUGE-DOC")
    @desc = "Summarize the document"
    second = run(2, "Summarize the release notes")
    third = run(3, "Summarize the release notes")
    puts "run 1: #{first[:chosen_by]} #{first[:composition][:model]}"
    puts "run 2: #{second[:chosen_by]} #{second[:composition][:model]} -- #{second[:reason]}"
    puts "run 3: #{third[:chosen_by]} #{third[:composition][:model]} -- #{third[:reason]}"
    standing = ledger.lookup(first[:signature])
    puts "verdicts=#{standing.verdicts.size} approvals=#{standing.approvals.size} default=#{standing[first[:composition_id]].record}"
    expect(second[:composition][:model]).to eq("gpt-4.1-mini")
  end
end
