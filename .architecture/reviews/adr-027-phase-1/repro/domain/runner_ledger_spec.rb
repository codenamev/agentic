# frozen_string_literal: true

require "spec_helper"
require_relative "../support/trials_helpers"

RSpec.describe "review: runner verdict vs ledger" do
  include TrialsHelpers

  around do |example|
    Dir.mktmpdir("review-trials") do |dir|
      @trial_dir = dir
      VCR.turned_off { example.run }
    end
  ensure
    WebMock.reset!
  end

  def reply(status:, text:, incomplete: false)
    body = {id: "r", object: "response", model: "test-model-2026-01-01", status: incomplete ? "incomplete" : "completed",
            output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: text}]}],
            usage: {input_tokens: 10, output_tokens: 800, total_tokens: 810}}
    body[:incomplete_details] = {reason: "max_output_tokens"} if incomplete
    {status: status, headers: {"Content-Type" => "application/json"}, body: body.to_json}
  end

  # current (no hint) answers; candidate (hint) is cut off or errors
  def stub(candidate)
    stub_request(:post, TrialsHelpers::ENDPOINT).to_return do |request|
      hint = request.body.include?("step by step")
      if !hint then reply(status: 200, text: "4 and 9")
      elsif candidate == :truncated then reply(status: 200, text: "4 and", incomplete: true)
      else {status: 503, headers: {"Content-Type" => "application/json"}, body: {error: {message: "overloaded"}}.to_json}
      end
    end
  end

  %i[truncated outage].each do |kind|
    it "candidate #{kind}: verdict vs ledger" do
      stub(kind)
      ledger = Agentic::CompositionLedger.new(path: File.join(@trial_dir, "ledger.json"))
      m = matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05}, "ceiling" => 1.0, "floor" => 0.0)
      result = runner(matrix: m, ledger: ledger, fold: true).run
      sec = result.summary["sections"].values.first
      standing = ledger.lookup(ledger.signatures.first)
      cand = result.records.select { |r| r["condition_id"] == "c02" }
      puts "\nREVIEW_RL #{JSON.generate(kind: kind,
        runner_records: cand.map { |r| r.slice("completed", "passed", "failed", "truncated", "scored") }.uniq,
        verdict: {outcome: result.verdict.outcome, valid: result.verdict.valid, reasons: result.verdict.invalid_reasons},
        per_condition: sec["per_condition"].transform_values { |c| c.slice("runs", "passes", "pass_rate") },
        ledger: standing.entries.values.map { |e| {id: e.composition_id, record: e.record, failures: e.failures, truncated: e.truncated, score: e.score.round(3)} })}"
    end
  end
end
