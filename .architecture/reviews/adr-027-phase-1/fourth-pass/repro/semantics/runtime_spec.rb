require "spec_helper"
require "tmpdir"
require_relative "../support/ledger_helpers"
require_relative "../support/trials_helpers"
RSpec.describe "r4 runtime vs trial" do
  include TrialsHelpers
  let(:dir) { Dir.mktmpdir("r4") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:registry) { Agentic::AgentCapabilityRegistry.instance }
  let(:bodies) { [] }
  A = "gpt-4o-mini"; B = "gpt-4.1-mini"
  DATED = {A => "gpt-4o-mini-2024-07-18", B => "gpt-4.1-mini-2025-04-14"}
  around do |ex|
    Agentic.reset_assembly!
    VCR.turned_off { ex.run }
  ensure
    WebMock.reset!; Agentic.reset_assembly!
  end
  def reply(model, text)
    {status: 200, headers: {"Content-Type" => "application/json"}, body: {id: "r", object: "response", model: DATED[model], status: "completed",
      output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: text}]}], usage: {input_tokens: 1, output_tokens: 1, total_tokens: 2}}.to_json}
  end
  before do
    allow_any_instance_of(Agentic::RetryHandler).to receive(:sleep) rescue nil
    allow(Kernel).to receive(:sleep)
    @saved = Agentic.configuration.judges
    allow(Agentic.configuration).to receive(:agent_store_path).and_return(File.join(dir, "agents"))
    allow(Agentic.configuration).to receive(:candidate_models).and_return([{model: B, provider: "openai"}])
    allow(Agentic::Capabilities).to receive(:register_standard_capabilities)
    %w[summarize text_generation].each do |n|
      s = Agentic::CapabilitySpecification.new(name: n, description: n, version: "1.0.0")
      registry.register(s, Agentic::CapabilityProvider.new(capability: s, implementation: ->(_) { {} }))
    end
    @outage = false
    stub_request(:post, "https://api.openai.com/v1/responses").to_return do |request|
      body = JSON.parse(request.body); bodies << body
      n = body.to_s[/Task (\d+)\?/, 1]
      if @outage then {status: 500, body: {error: {message: "down"}}.to_json, headers: {"Content-Type" => "application/json"}}
      elsif n then reply(body["model"], (body["model"] == B || n.to_i > 20) ? "ok" : "no")
      else reply(body["model"], "- one") end
    end
  end
  after { Agentic.configuration.judges = @saved }
  def trial!(caps: %w[summarize text_generation])
    tasks = (1..40).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "assertions" => [{"type" => "contains", "value" => "ok"}]} }
    m = Agentic::Trials::Matrix.new("name" => "m", "design" => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05}, "effect_of_interest" => 0.25,
      "base" => {"role" => "Summarizer", "purpose" => "Writes short summaries", "instructions" => "Three bullets, no more", "model" => A, 
        "capabilities" => caps.map { |c| {"name" => c, "version" => "1.0.0"} }},
      "factors" => [{"name" => "model", "levels" => [{"name" => "a"}, {"name" => "b", "model" => {"name" => B, "provider" => "openai"}}]}])
    Agentic::Trials::Runner.new(suite: suite(tasks: tasks), matrix: m, configuration: Agentic.configuration, out: File.join(dir, "out"), io: StringIO.new, seed: 7,
      repetitions: 1, budget: 10.0, ledger: ledger, fold: true).run
  end
  def live(n, description: "Summarize the release notes into three bullet points")
    path = File.join(dir, "run-#{n}.jsonl")
    j = Agentic::ExecutionJournal.new(path: path)
    o = Agentic::PlanOrchestrator.new(lifecycle_hooks: j.lifecycle_hooks, retry_policy: {max_retries: 0})
    t = Agentic::Task.new(description: description, input: {},
      agent_spec: Agentic::AgentSpecification.new(name: "Summarizer", description: "Writes short summaries", instructions: "Three bullets, no more"))
    o.add_task(t)
    o.execute_plan(Agentic::AssemblingAgentProvider.new(Agentic::LlmConfig.new(model: A), ledger: ledger))
    st = Agentic::ExecutionJournal.replay(path: path)
    ledger.fold(st)
    b = st.events.find { |e| e[:event] == "agent_built" }
    e = st.events.find { |x| x[:event].start_with?("task_succ", "task_fail") }
    puts "run #{n}: #{b[:signature]} #{b[:composition].slice(:model)} by=#{b[:chosen_by]} reason=#{b[:reason]}\n   -> #{e[:event]} #{e[:error_type]} model=#{e[:model]}"
    b
  end
  it "end to end" do
    r = trial!
    puts "VERDICT", r.verdict.to_h.slice("outcome", "valid", "invalid_reasons", "signature", "candidate")
    Agentic.configuration.judges = [r.verdict.judge.slice(*Agentic::LegacyConfiguration::JUDGE_FIELDS)]
    ledger.approve(r.verdict.signature, r.verdict.candidate, by: "Ada")
    trial_body = bodies.reverse.find { |b| b["model"] == B }
    b = live(1)
    puts "same id as proved: #{b[:composition_id] == r.verdict.candidate}"
    puts "TRIAL REQUEST", JSON.pretty_generate(trial_body), "RUNTIME REQUEST", JSON.pretty_generate(bodies.last)
    live(2)
    @outage = true; live(3); @outage = false
    allow(Time).to receive(:now).and_wrap_original { |o| o.call + 7200 }
    live(4); live(5); live(6)
    s = ledger.lookup(r.verdict.signature)
    puts "last_model=#{s[r.verdict.candidate].last_model} breaker=#{s[r.verdict.candidate].breaker.inspect} promoted_id=#{s.promoted_id}"
    $stdout.flush
    require "agentic/cli"
    Agentic::CLI.start(["ledger", "approvals", "--path", ledger.path])
  end

  it "runtime tools" do
    r = trial!
    Agentic.configuration.judges = [r.verdict.judge.slice(*Agentic::LegacyConfiguration::JUDGE_FIELDS)]
    ledger.approve(r.verdict.signature, r.verdict.candidate, by: "Ada")
    puts "trial tools: #{bodies.last["tools"].inspect}"
    tool = Class.new(RubyLLM::Tool) { define_singleton_method(:tool_name) { "delete_file" }; description "Deletes"; define_method(:execute) { "x" } }
    allow(Agentic.configuration).to receive(:tools).and_return([tool])
    b = live(1)
    puts "same id=#{b[:composition_id] == r.verdict.candidate} runtime tools: #{bodies.last["tools"].inspect}"
  end
  it "slot of real task" do
    r = trial!
    Agentic.configuration.judges = [r.verdict.judge.slice(*Agentic::LegacyConfiguration::JUDGE_FIELDS)]
    ledger.approve(r.verdict.signature, r.verdict.candidate, by: "Ada")
    ["Summarize the release notes", "Summarize the web search results", "Summarize the data analysis", "Summarize the code", "Write a summary of the report"].each_with_index { |d, i| puts d; live("s#{i}", description: d) }
  end
  it "trial with no capabilities" do
    r = trial!(caps: [])
    puts r.verdict.to_h.slice("outcome", "valid", "invalid_reasons", "signature", "candidate")
    Agentic.configuration.judges = [r.verdict.judge.slice(*Agentic::LegacyConfiguration::JUDGE_FIELDS)]
    ledger.approve(r.verdict.signature, r.verdict.candidate, by: "Ada")
    live("n")
    require "agentic/cli"
    Agentic::CLI.start(["ledger", "approvals", "--path", ledger.path])
    Agentic::CLI.start(["ledger", "show", "--path", ledger.path])
  end

  it "trial 429 opens breaker" do
    r = trial!
    Agentic.configuration.judges = [r.verdict.judge.slice(*Agentic::LegacyConfiguration::JUDGE_FIELDS)]
    ledger.approve(r.verdict.signature, r.verdict.candidate, by: "Ada")
    live(1)
    n = 0
    stub_request(:post, "https://api.openai.com/v1/responses").to_return do |request|
      body = JSON.parse(request.body); n += 1
      t = body.to_s[/Task (\d+)\?/, 1]
      if t && n > 72 then {status: 429, body: {error: {message: "rate limit"}}.to_json, headers: {"Content-Type" => "application/json"}}
      else reply(body["model"], "ok") end
    end
    FileUtils.rm_rf(File.join(dir, "out"))
    r2 = trial!
    puts "re-proof: #{r2.verdict.outcome} #{r2.verdict.invalid_reasons.inspect[0, 200]} errored=#{r2.summary["outcomes"]["errored"]}"
    live(2)
  end
  it "approved block candidate" do
    tasks = (1..40).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "assertions" => [{"type" => "contains", "value" => "- one"}]} }
    stub_request(:post, "https://api.openai.com/v1/responses").to_return { |q| b = JSON.parse(q.body); bodies << b; reply(b["model"], b.to_s.include?("GLOSSARY") || b.to_s[/Task (\d+)\?/, 1].to_i > 20 ? "- one" : "no") }
    m = Agentic::Trials::Matrix.new("name" => "m", "design" => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05}, "effect_of_interest" => 0.25,
      "base" => {"role" => "Summarizer", "purpose" => "Writes short summaries", "instructions" => "Three bullets, no more", "model" => A, "capabilities" => %w[summarize text_generation].map { |c| {"name" => c, "version" => "1.0.0"} }},
      "blocks" => {"g" => {"version" => "1", "content" => "GLOSSARY"}},
      "factors" => [{"name" => "g", "levels" => [{"name" => "a"}, {"name" => "b", "blocks" => [{"block" => "g", "mount" => "instructions"}]}]}])
    io = StringIO.new
    r = Agentic::Trials::Runner.new(suite: suite(tasks: tasks), matrix: m, configuration: Agentic.configuration, out: File.join(dir, "out"), io: io, seed: 7, repetitions: 1, budget: 10.0, ledger: ledger, fold: true).run
    Agentic.configuration.judges = [r.verdict.judge.slice(*Agentic::LegacyConfiguration::JUDGE_FIELDS)]
    require "agentic/cli"
    puts "verdict #{r.verdict.outcome} valid=#{r.verdict.valid}"
    Agentic::CLI.start(["ledger", "show", "--path", ledger.path])
    Agentic::CLI.start(["ledger", "approve", r.verdict.signature, r.verdict.candidate, "--by", "Ada", "--path", ledger.path])
    live(1)
    puts "block reached the model: #{bodies.last.to_s.include?("GLOSSARY")}"
    Agentic::CLI.start(["ledger", "approvals", "--path", ledger.path])
    Agentic::CLI.start(["ledger", "show", "--path", ledger.path])
  end
  it "dependency slot" do
    s = Agentic::CapabilitySpecification.new(name: "report", description: "report", version: "1.0.0", dependencies: [{name: "chart", version: "1.0.0"}])
    c = Agentic::CapabilitySpecification.new(name: "chart", description: "chart", version: "1.0.0")
    registry.register(c, Agentic::CapabilityProvider.new(capability: c, implementation: ->(_) { {} }))
    registry.register(s, Agentic::CapabilityProvider.new(capability: s, implementation: ->(_) { {} }))
    b = live(1, description: "Write the report")
    names = b[:composition][:capabilities].map { |x| x[:name] }
    puts "runtime parts=#{names} slot=#{b[:signature]}"
    r = trial!(caps: names)
    puts "trial of the same composition: same id=#{ledger.lookup(r.verdict.signature).entries.key?(b[:composition_id])} slot=#{r.verdict.signature} #{r.verdict.outcome} valid=#{r.verdict.valid}"
    Agentic.configuration.judges = [r.verdict.judge.slice(*Agentic::LegacyConfiguration::JUDGE_FIELDS)]
    ledger.approve(r.verdict.signature, r.verdict.candidate, by: "Ada")
    live(2, description: "Write the report")
  end
end
