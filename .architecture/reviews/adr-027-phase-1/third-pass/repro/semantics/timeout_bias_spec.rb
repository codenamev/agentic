# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../support/ledger_helpers"
require_relative "../support/trials_helpers"

# An errored trial drops its task from the paired comparison. A candidate
# that times out exactly where it would lose (a slow composition on its
# hardest task) has its loss removed.
RSpec.describe "review3: timeouts drop losses" do
  include LedgerHelpers
  include TrialsHelpers

  let(:dir) { Dir.mktmpdir("r3tb") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }

  around do |example|
    @trial_dir = dir
    VCR.turned_off { example.run }
  ensure
    WebMock.reset!
    FileUtils.remove_entry(dir)
  end

  before do
    allow(Agentic::Capabilities).to receive(:register_standard_capabilities)
  end

  def tasks(count = 20)
    (1..count).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "assertions" => [{"type" => "contains", "value" => "ok"}]} }
  end

  def twin(**extra)
    matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05},
      "base" => {"role" => "tester", "instructions" => "Answer.", "model" => "test-model", "provider" => "openai", "settings" => {"temperature" => 0}},
      "factors" => [{"name" => "model", "levels" => [{"name" => "a"}, {"name" => "b", "model" => {"name" => "test-model-b", "provider" => "openai"}}]}], **extra)
  end

  def go(last: :fail)
    stub_request(:post, TrialsHelpers::ENDPOINT).to_return do |req|
      body = JSON.parse(req.body)
      n = body.to_s[/Task (\d+)\?/, 1].to_i
      b = body["model"] == "test-model-b"
      raise Faraday::TimeoutError, "Net::ReadTimeout" if b && n == 20 && last == :timeout
      pass = b ? n != 20 : n > 6 # current fails 1-6; candidate passes all but 20
      {status: 200, headers: {"Content-Type" => "application/json"},
       body: {id: "r", object: "response", model: body["model"], status: "completed",
              output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: pass ? "ok" : "no"}]}],
              usage: {input_tokens: 1, output_tokens: 1, total_tokens: 2}}.to_json}
    end
    r = runner(suite: suite(tasks: tasks), matrix: twin, ledger: ledger, fold: true).run
    v = r.verdict
    {outcome: v.outcome, valid: v.valid, p: v.statistics["p_value"]&.round(4), tasks: v.statistics["tasks"], reasons: v.invalid_reasons}
  end

  it "compares" do
    a = go(last: :fail)
    WebMock.reset!
    ledger.reset!
    b = go(last: :timeout)
    puts "\nR3_TIMEOUT_BIAS #{JSON.generate(loses_task_20: a, times_out_on_task_20: b)}"
  end
end
