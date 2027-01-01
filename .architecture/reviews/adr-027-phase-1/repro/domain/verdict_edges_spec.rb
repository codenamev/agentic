# frozen_string_literal: true

require "spec_helper"
require_relative "../support/trials_helpers"

RSpec.describe "review: verdict edges" do
  include TrialsHelpers

  around do |example|
    Dir.mktmpdir("review-trials") do |dir|
      @trial_dir = dir
      VCR.turned_off { example.run }
    end
  ensure
    WebMock.reset!
  end

  let(:tasks) { (1..20).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "assertions" => [{"type" => "contains", "value" => "ok"}]} } }

  def ok(text) = {status: 200, headers: {"Content-Type" => "application/json"},
                  body: {id: "r", object: "response", model: "test-model-2026-01-01", status: "completed",
                         output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: text}]}],
                         usage: {input_tokens: 10, output_tokens: 2, total_tokens: 12}}.to_json}

  # behaviour.call(hint, task_number) => :pass, :fail or :error
  def stub(behaviour)
    stub_request(:post, TrialsHelpers::ENDPOINT).to_return do |request|
      hint = request.body.include?("step by step")
      n = request.body[/Task (\d+)\?/, 1].to_i
      case behaviour.call(hint, n)
      when :pass then ok("ok")
      when :fail then ok("no")
      else {status: 503, headers: {"Content-Type" => "application/json"}, body: {error: {message: "overloaded"}}.to_json}
      end
    end
  end

  def run_case(name, behaviour, **matrix_extra)
    stub(behaviour)
    m = matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05}, **matrix_extra)
    result = runner(suite: suite(tasks: tasks), matrix: m).run
    sec = result.summary["sections"].values.first
    v = sec["verdict"]
    puts "\nREVIEW_V #{JSON.generate(case: name, rates: sec["per_condition"].transform_values { |c| [c["pass_rate"], c["bound"]] },
      errors: result.records.group_by { |r| r["condition_id"] }.transform_values { |rs| rs.count { |r| r["error"] } },
      mean: v["mean_difference"]&.round(3), p: v["p_value"]&.round(5), test_outcome: v["test_outcome"], outcome: v["outcome"],
      valid: v["valid"], reason: v["invalid_reason"], recorded: [result.verdict.outcome, result.verdict.valid])}"
  end

  it "candidate outage on half the tasks (current 85%)" do
    run_case("outage", ->(hint, n) {
      if n <= 3
        :fail
      else
        ((hint && n <= 13) ? :error : :pass)
      end
    })
  end

  it "current at ceiling, candidate clearly worse" do
    run_case("ceiling-regression", ->(hint, n) { (hint && n <= 12) ? :fail : :pass })
  end

  it "current at floor, candidate clearly better" do
    run_case("floor-improvement", ->(hint, n) { (!hint || n > 12) ? :fail : :pass })
  end

  it "both identical, middle" do
    run_case("identical", ->(_hint, n) { (n <= 10) ? :pass : :fail })
  end

  it "rate exactly at ceiling 0.9 vs 0.95" do
    run_case("edge-0.9", ->(hint, n) {
      if hint
        (n <= 1) ? :fail : :pass
      else
        ((n <= 2) ? :fail : :pass)
      end
    })
  end
end
