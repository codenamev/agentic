require "spec_helper"
require "tmpdir"
require "agentic/cli"
require_relative "../support/ledger_helpers"
require_relative "../support/trials_helpers"
RSpec.describe "r4 trials" do
  include LedgerHelpers
  include TrialsHelpers
  let(:dir) { Dir.mktmpdir("r4") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  around { |ex| VCR.turned_off { ex.run }; WebMock.reset! }
  before { @trial_dir = dir; allow(Agentic::Capabilities).to receive(:register_standard_capabilities); @n = 0 }
  after { Agentic.configuration.judges = []; Agentic.configuration.proof_limits = {} }
  CHAT = "https://llm.example.test/v1/chat/completions"
  def tasks(count, inputs: nil) = (1..count).map { |i| {"id" => "t#{i}", "input" => (inputs ? inputs[(i - 1) % inputs.size] : "Task #{i}?"), "assertions" => [{"type" => "contains", "value" => "ok"}]} }
  def mx(settings: {"temperature" => 0}, **extra)
    matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05},
      "base" => {"role" => "tester", "instructions" => "Answer.", "model" => "test-model", "provider" => "openai", "settings" => settings},
      "factors" => [{"name" => "model", "levels" => [{"name" => "a"}, {"name" => "b", "model" => {"name" => "test-model-b", "provider" => "openai"}}]}], **extra)
  end
  def ok(body, text, **o)
    {status: 200, headers: {"Content-Type" => "application/json"}, body: {id: "r", object: "response", model: body["model"], status: "completed",
      output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: text}]}], usage: {input_tokens: 1, output_tokens: 1, total_tokens: 2}}.merge(o).to_json}
  end
  def chat(body, text, finish)
    {status: 200, headers: {"Content-Type" => "application/json"}, body: {id: "r", object: "chat.completion", model: body["model"],
      choices: [{index: 0, finish_reason: finish, message: {role: "assistant", content: text}}], usage: {prompt_tokens: 1, completion_tokens: 1, total_tokens: 2}}.to_json}
  end
  # block: (candidate?, task number, body) => response
  def go(tasks: self.tasks(40), m: mx, url: TrialsHelpers::ENDPOINT, io: StringIO.new, fold: true, **o, &blk)
    stub_request(:post, url).to_return { |r| b = JSON.parse(r.body); blk.call(b["model"] == "test-model-b", b.to_s[/Task (\d+)\?/, 1].to_i, b) }
    runner(suite: suite(tasks: tasks), matrix: m, ledger: ledger, fold: fold, io: io, out: File.join(dir, "out#{@n += 1}"), **o).run
  end
  def show(r, name)
    v = r.verdict
    puts "#{name}: valid=#{v.valid} outcome=#{v.outcome} test=#{v.statistics["test_outcome"]} #{v.invalid_reasons.inspect} | #{r.summary["outcomes"].inspect}"
  end

  it "1 finish reasons on a 200" do
    m = mx(settings: {"temperature" => 0, "protocol" => "chat_completions"})
    { "OpenRouter error, partial text" => ["The ans", "error"], "OpenRouter error, blank" => ["", "error"],
      "DeepSeek insufficient_system_resource" => ["The ans", "insufficient_system_resource"], "vLLM abort" => ["The", "abort"],
      "blank, no finish" => ["", nil], "partial, no finish" => ["The ans", nil], "blank stop" => ["", "stop"] }.each do |name, (text, fin)|
      ledger.reset!
      show(go(m: m, url: CHAT) { |cand, t, b| (!cand && t <= 8) ? chat(b, text, fin) : chat(b, "ok", "stop") }, name)
    end
    {"Responses cancelled partial" => {status: "cancelled"}, "Responses incomplete no details" => {status: "incomplete"}, "Responses in_progress" => {status: "in_progress"}}.each do |name, o|
      ledger.reset!
      show(go { |cand, t, b| (!cand && t <= 8) ? ok(b, "The ans", **o) : ok(b, "ok") }, name)
    end
  end

  it "2 judge fails" do
    scorer = File.join(dir, "score.rb")
    File.write(scorer, "require 'json'; d=JSON.parse($stdin.read); exit(d['output'].include?('LONG') ? 3 : 0)")
    ts = tasks(40).map { |t| t.except("assertions").merge("scorer" => scorer) }
    [true, false].each do |f|
      io = StringIO.new
      r = go(tasks: ts, fold: f, io: io) { |cand, t, b| ok(b, (!cand && t <= 8) ? "LONG ok" : "ok") }
      show(r, "fold=#{f}"); puts io.string.lines.last(12), "summary: #{r.summary["sections"]["all"]["verdict"].slice("valid", "outcome", "invalid_reason")}"
    end
  end

  it "3 repeated prompts" do
    r = go(tasks: tasks(30, inputs: ["Task 1?", "Task 2?", "Task 3?"])) { |cand, t, b| ok(b, (cand || t != 1) ? "ok" : "no") }
    show(r, "3 distinct prompts, 30 ids")
  end

  it "4 percent mistakes and others" do
    {"effect 10" => {"effect_of_interest" => 10}, "sd 0" => {"difference_sd" => 0, "effect_of_interest" => 0.1}, "sd neg" => {"difference_sd" => -0.0001, "effect_of_interest" => 0.1},
     "effect 0" => {"effect_of_interest" => 0}, "effect -" => {"effect_of_interest" => -0.1}, "effect str" => {"effect_of_interest" => "0.5"}, "baseline 50" => {"baseline_pass_rate" => 50}, "sd 39" => {"difference_sd" => 39},
     "decision string alpha" => {"decision" => {"min_gain" => 0.1, "alpha" => "0.05"}}, "days 365" => {"validity" => {"days" => 365}}, "days inf" => {"validity" => {"days" => Float::INFINITY}}, "days 180" => {"validity" => {"days" => 180}}, "max_err 0.05" => {"max_errors" => 0.05}, "ceiling 1" => {"ceiling" => 1}, "days 1/1e6" => {"validity" => {"days" => 1e-6}}}.each do |name, e|
      ledger.reset!; io = StringIO.new
      begin
        r = go(tasks: tasks(30), m: mx("effect_of_interest" => 0.3, **e), io: io, underpowered: false) { |cand, t, b| ok(b, (cand || t > 15) ? "ok" : "no") }
        show(r, name); puts "     warned before: #{io.string.lines.grep(/won't count/).map(&:strip)}"
      rescue => x
        puts "#{name}: #{x.class} #{x.message[0, 200]}; requests sent: #{WebMock::RequestRegistry.instance.requested_signatures.hash.values.sum}"
      end
      WebMock::RequestRegistry.instance.reset!
    end
  end

  it "5 model rolls over mid run" do
    n = 0
    r = go { |cand, t, b| n += 1; ok(b, (cand || t > 20) ? "ok" : "no", model: "#{b["model"]}-#{n <= 40 ? "2025-01" : "2025-06"}") }
    show(r, "rollover"); puts r.verdict.model["candidate"]["reported"], ledger.lookup(r.verdict.signature)[r.verdict.candidate].last_model
  end
  it "6 gemini blocks the prompt" do
    conf = offline_configuration
    conf.ruby_llm { |c| c.gemini_api_key = "k" }
    base = {"role" => "tester", "instructions" => "Answer.", "model" => "gemini-2.5-flash", "provider" => "gemini", "settings" => {"temperature" => 0}}
    m = mx("base" => base, "factors" => [{"name" => "h", "levels" => [{"name" => "a"}, {"name" => "b", "instructions" => ["HINT"]}]}])
    [["prompt blocked (OTHER)", {promptFeedback: {blockReason: "OTHER"}, usageMetadata: {promptTokenCount: 1}, modelVersion: "x"}],
     ["prompt blocked (SAFETY)", {promptFeedback: {blockReason: "SAFETY"}, usageMetadata: {promptTokenCount: 1}, modelVersion: "x"}],
     ["candidate finishReason OTHER, blank", {candidates: [{finishReason: "OTHER", content: {role: "model"}}], modelVersion: "x"}]].each do |name, bad|
      ledger.reset!
      stub_request(:post, /generativelanguage/).to_return do |q|
        t = q.body[/Task (\d+)\?/, 1].to_i
        body = (!q.body.include?("HINT") && t <= 8) ? bad : {candidates: [{finishReason: "STOP", content: {role: "model", parts: [{text: "ok"}]}}], modelVersion: "x", usageMetadata: {promptTokenCount: 1, candidatesTokenCount: 1}}
        {status: 200, headers: {"Content-Type" => "application/json"}, body: body.to_json}
      end
      r = Agentic::Trials::Runner.new(suite: suite(tasks: tasks(40)), matrix: m, configuration: conf, out: File.join(dir, "g#{@n += 1}"), io: StringIO.new, seed: 7, repetitions: 1, budget: 10.0, ledger: ledger, fold: true).run
      show(r, name)
    end
  end

  it "7 runner vs ledger" do
    rnd = Random.new((ENV["R4"] || 1).to_i); agree = Hash.new(0)
    8.times do |k|
      reps = rnd.rand(1..3); held = rnd.rand(2).zero?; base = [0.2, 0.5, 0.8][rnd.rand(3)]; gain = [-0.45, 0, 0.45][rnd.rand(3)]; bad = [0, 0.02, 0.05][rnd.rand(3)]
      ts = tasks(held ? 50 : 32).each_with_index.map { |t, i| t.merge("held_out" => held && i >= 18) }
      table = Hash.new { |h, key| u = rnd.rand; h[key] = u < bad ? :err : (rnd.rand < base + (key[0] ? gain : 0) ? "ok" : "no") }
      verdicts = [false, true].map do |f|
        ledger.reset!; seen = Hash.new(0)
        r = go(tasks: ts, fold: f, repetitions: reps) { |c, t, b| n = (seen[[c, t]] += 1); x = table[[c, t, n]]; (x == :err) ? {status: 503, body: "{}"} : ok(b, x) }
        [r.verdict.valid, r.verdict.outcome, r.verdict.statistics["test_outcome"], r.verdict.invalid_reasons]
      end
      same = verdicts[0][0..1] == verdicts[1][0..1]; agree[[same, verdicts[1][0], verdicts[1][1]]] += 1
      puts "DISAGREE #{verdicts.inspect}" unless same
    end
    p agree
  end
end
