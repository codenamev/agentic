# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/trials_helpers"

# The runner end to end through agentic's own Agent, LlmClient and a real
# RubyLLM chat. Only the HTTP endpoint is stubbed; no network, no real keys.
RSpec.describe Agentic::Trials::Runner do
  include TrialsHelpers

  around do |example|
    Dir.mktmpdir("agentic-trials") do |dir|
      @trial_dir = dir
      VCR.turned_off { example.run }
    end
  ensure
    WebMock.reset!
  end

  describe "a dry run" do
    it "builds every condition's request for every task and sends none" do
      bodies = stub_model
      result = runner(dry_run: true).run

      expect(result.status).to eq(:dry_run)
      expect(bodies).to be_empty
      expect(result.requests.keys).to eq(%w[c01 c02])
      expect(result.requests.values.flat_map(&:values).uniq.size).to eq(4)
    end

    it "refuses conditions that differ only in a capability's version (#160)" do
      registry = Agentic::AgentCapabilityRegistry.instance
      %w[1.0.0 2.0.0].each do |version|
        spec = Agentic::CapabilitySpecification.new(name: "trial_spec_lookup", description: "Looks things up", version: version)
        registry.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {} }))
      end
      versions = [{"name" => "lookup", "levels" => %w[1.0.0 2.0.0].map do |v|
        {"name" => "v#{v}", "capabilities" => [{"name" => "trial_spec_lookup", "version" => v}]}
      end}]
      bodies = stub_model

      expect { runner(matrix: matrix(factors: versions), dry_run: true).run }
        .to raise_error(Agentic::Errors::TrialRefusedError, /c01 \(lookup=v1\.0\.0\) and c02 \(lookup=v2\.0\.0\) send identical requests for add, mul/)
      expect { runner(matrix: matrix(factors: versions)).run }.to raise_error(Agentic::Errors::TrialRefusedError, /identical requests/)
      expect(bodies).to be_empty
    end
  end

  describe "the power check" do
    it "refuses an underpowered live run before sending anything" do
      bodies = stub_model
      small = matrix(effect_of_interest: 0.05)

      expect { runner(matrix: small, underpowered: false).run }
        .to raise_error(Agentic::Errors::TrialRefusedError, /underpowered: the smallest detectable main effect .* --underpowered/)
      expect(bodies).to be_empty
    end

    it "runs with --underpowered and records the override" do
      stub_model
      result = runner(matrix: matrix(effect_of_interest: 0.05), underpowered: true).run
      manifest = JSON.parse(File.read(File.join(result.dir, "manifest.json")))

      expect(result.status).to eq(:completed)
      expect(manifest["underpowered_override"]).to be(true)
      expect(manifest["power"]["underpowered"]).to be(true)
      expect(manifest["decision"]).to include("alpha" => 0.05)
    end
  end

  describe "the budget" do
    it "stops starting trials once the journaled cost reaches it, counting unknown cost at the estimate" do
      bodies = stub_model
      result = runner(budget: 0.025).run # 4 runs scheduled, each unpriced, estimated at $0.01

      expect(result.status).to eq(:budget_stopped)
      expect(result.records.size).to eq(3)
      expect(bodies.size).to eq(3)
      expect(result.records.map { |r| [r["cost"], r["budget_cost"]] }.uniq).to eq([[nil, 0.01]])
      expect(result.summary["usage"]).to include("budget_spent" => be_within(1e-9).of(0.03), "runs_cost_unknown" => 3)
      expect(result.summary["incomplete"]).to be(true)
    end

    it "refuses a live run without a budget or a suite cost estimate" do
      expect { runner(budget: nil).run }.to raise_error(Agentic::Errors::TrialRefusedError, /--budget/)
      expect { runner(suite: Agentic::Trials::Suite.new(suite_data.except("estimated_cost_per_run"))).run }
        .to raise_error(Agentic::Errors::TrialRefusedError, /estimated_cost_per_run/)
    end
  end

  describe "the judge" do
    it "never puts an assertion or a scorer into a request" do
      scorer = File.join(@trial_dir, "score.rb")
      File.write(scorer, "# SCORER-SENTINEL-77\nrequire 'json'\nputs JSON.generate('passed' => JSON.parse($stdin.read)['output'].include?('4'))\n")
      tasks = [{"id" => "add", "input" => "What is 2 + 2?", "scorer" => scorer,
                "assertions" => [{"type" => "contains", "value" => "SECRET-ASSERTION-42"}]},
        {"id" => "mul", "input" => "What is 3 * 3?", "scorer" => scorer}]
      bodies = stub_model
      result = runner(suite: Agentic::Trials::Suite.new(suite_data(tasks: tasks))).run

      expect(bodies).not_to be_empty
      bodies.each do |body|
        expect(body).not_to include("SECRET-ASSERTION-42", "SCORER-SENTINEL-77", "score.rb", "assertions")
      end
      add = result.records.find { |r| r["task_id"] == "add" }
      expect(add["failed"]).to be(true) # the reply has "4" but not the hidden assertion
      expect(result.records.find { |r| r["task_id"] == "mul" }["passed"]).to be(true)
      expect(add["judge"]).to include("version" => "j1", "error_rate" => 0.0, "process" => "separate")
      expect(add["judge"]["scorers"]).to have_key("score.rb")
    end
  end

  describe "outcomes and records" do
    it "records completed, passed and failed separately: completion is never a pass" do
      stub_model { "4" }
      result = runner.run
      add, mul = %w[add mul].map { |id| result.records.find { |r| r["task_id"] == id && r["condition_id"] == "c01" } }

      expect(add).to include("completed" => true, "passed" => true, "failed" => false, "scored" => true)
      expect(mul).to include("completed" => true, "passed" => false, "failed" => true, "scored" => true)
      expect(result.summary["outcomes"]).to eq("completed" => 4, "not_completed" => 0, "passed" => 2, "failed" => 2, "unscored" => 0,
        "truncated" => 0, "errored" => 0)
    end

    it "never retries a failed attempt: each request is one recorded trial the budget counts" do
      stub_request(:post, TrialsHelpers::ENDPOINT).to_return(status: 503, body: {error: {message: "overloaded"}}.to_json,
        headers: {"Content-Type" => "application/json"})
      result = runner.run

      requests = WebMock::RequestRegistry.instance.requested_signatures.hash.values.sum
      expect(requests).to eq(result.records.size)
      expect(result.records).to all(include("completed" => false))
    end

    # #166: a reply stopped by the output limit measures the limit, not the
    # change (the E2 pilot's Haiku arm)
    def stub_truncated(text)
      stub_request(:post, TrialsHelpers::ENDPOINT).to_return(status: 200, headers: {"Content-Type" => "application/json"},
        body: {id: "resp_t", object: "response", model: "test-model-2026-01-01", status: "incomplete",
               incomplete_details: {reason: "max_output_tokens"},
               output: [{type: "message", id: "msg_t", role: "assistant", content: [{type: "output_text", text: text}]}],
               usage: {input_tokens: 10, output_tokens: 800, total_tokens: 810}}.to_json)
    end

    it "records a reply cut off by the output limit as truncated: not completed, not scored, a failure as the ledger counts it" do
      stub_truncated("4 and")
      result = runner.run
      record = result.records.first

      expect(record).to include("finish_reason" => "max_tokens", "truncated" => true, "completed" => false,
        "passed" => false, "failed" => true, "errored" => false, "scored" => false)
      expect(result.summary["outcomes"]["truncated"]).to eq(result.records.size)
    end

    it "marks a verdict invalid when its conditions were truncated beyond max_truncation" do
      stub_truncated("4 and")
      verdict_matrix = matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05})
      section = runner(matrix: verdict_matrix).run.summary["sections"].values.first

      expect(section["truncation"].values).to all(include("rate" => 1.0))
      expect(section["verdict"]).to include("valid" => false)
      expect(section["verdict"]["invalid_reason"]).to include("cut off by the output limit")
    end

    it "keeps a verdict valid when nothing was truncated and no condition is at a bound" do
      stub_model
      verdict_matrix = matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05},
        "ceiling" => 1.0, "floor" => 0.0)
      section = runner(matrix: verdict_matrix).run.summary["sections"].values.first

      expect(section["verdict"]).to include("valid" => true)
      expect(section["verdict"]).not_to have_key("invalid_reason")
    end

    it "records a rejected request, like an outage, as errored: the model gave no answer" do
      stub_request(:post, TrialsHelpers::ENDPOINT).to_return(status: 400, body: {error: {message: "bad"}}.to_json,
        headers: {"Content-Type" => "application/json"})
      record = runner.run.records.first

      expect(record).to include("completed" => false, "passed" => false, "failed" => false, "errored" => true, "answered" => false, "scored" => false)
      expect(record["error"]["type"]).to start_with("Agentic::Errors::")
      expect(record["budget_cost"]).to eq(0.01)

      stub_request(:post, TrialsHelpers::ENDPOINT).to_return(status: 503, body: {error: {message: "overloaded"}}.to_json,
        headers: {"Content-Type" => "application/json"})
      outage = runner.run.records.first
      expect(outage).to include("completed" => false, "passed" => false, "failed" => false, "errored" => true)
    end

    it "records model identity, parts, exposure and the request hash the dry run predicted" do
      stub_model
      dry = runner(dry_run: true).run
      result = runner.run
      record = result.records.find { |r| r["condition_id"] == "c02" && r["task_id"] == "add" }

      expect(record["request_hash"]).to eq(dry.requests["c02"]["add"])
      expect(record["model"]).to include("requested" => "test-model", "reported" => "test-model-2026-01-01",
        "provider" => "openai", "host" => "https://llm.example.test/v1", "ruby_llm" => RubyLLM::VERSION)
      expect(record["model"]["settings"]).to include("temperature" => 0)
      expect(record["parts"]).to eq([{"kind" => "fragment", "id" => "steps", "version" => "2", "mount" => "instructions",
                                      "sha256" => Digest::SHA256.hexdigest("Think step by step."), "seen" => true, "opened" => nil}])
      expect(record["tokens"]).to eq("input" => 10, "output" => 2, "total" => 12)
      expect(record["output"]).to eq("4 and 9")
      expect(record["requests"].first["payload"]).to be_a(Hash)
      expect(record["validity"]).to include("expired_means" => "unknown")
    end

    it "writes one journal per trial that replays as the recording" do
      stub_model
      result = runner.run
      journals = Dir[File.join(result.dir, "trials", "*.jsonl")]
      record = Agentic::Trials::Replay.load(journals.min)

      expect(journals.size).to eq(4)
      expect(File).to exist(File.join(result.dir, "summary.json"))
      expect(Agentic::Trials::Replay.steps(record).map(&:recorded)).to eq(["4 and 9"])
      expect(Agentic::Trials::Replay.new(step: ->(_) { "4  and 9" }).run(record)).to include("departed_at" => nil)
      expect(Agentic::Trials::Replay.new(step: ->(_) { "5" }).run(record)).to include("departed_at" => 0)
      expect { Agentic::Trials::Replay.new.run(record) }.to raise_error(NotImplementedError)
    end
  end

  describe "a block mounted as a tool" do
    it "is offered in the request, and recorded as opened and seen once called" do
      tool_matrix = matrix(factors: [{"name" => "docs", "levels" => [{"name" => "none"},
        {"name" => "tool", "blocks" => [{"block" => "index", "mount" => "tool"}]}]}],
        blocks: {"index" => {"version" => "3", "content" => "INDEX: two plus two is four"}})
      calls = 0
      stub_request(:post, TrialsHelpers::ENDPOINT).to_return do |request|
        body = JSON.parse(request.body)
        calls += 1
        offered = Array(body["tools"]).any?
        answered = JSON.generate(body).include?("INDEX: two plus two")
        output = if offered && !answered
          [{type: "function_call", id: "fc_1", call_id: "call_1", name: "read_index", arguments: "{}"}]
        else
          [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: "4"}]}]
        end
        {status: 200, headers: {"Content-Type" => "application/json"},
         body: {id: "r#{calls}", object: "response", model: "test-model", status: "completed", output: output,
                usage: {input_tokens: 5, output_tokens: 1, total_tokens: 6}}.to_json}
      end
      result = runner(matrix: tool_matrix).run
      tool_runs = result.records.select { |r| r["levels"]["docs"] == "tool" }

      expect(tool_runs.map { |r| r["parts"].first.slice("mount", "seen", "opened") }.uniq)
        .to eq([{"mount" => "tool", "seen" => true, "opened" => true}])
      expect(tool_runs.first["request_hashes"].size).to eq(2)
    end
  end

  # ADR-027 points 4 and 8
  describe "the plan and the verdict" do
    let(:verdict_matrix) { matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05}) }

    it "writes the hashed plan before the first trial, and a verdict that points to it" do
      stub_model { |body| JSON.generate(body).include?("step by step") ? "4 and 9" : "no" }
      result = runner(matrix: verdict_matrix).run
      manifest = JSON.parse(File.read(File.join(result.dir, "manifest.json")))
      plan = Agentic::AnalysisPlan.read(File.join(result.dir, "plan.json"), expected_sha256: manifest.dig("plan", "sha256"))
      verdict = JSON.parse(File.read(File.join(result.dir, "verdict.json")))

      expect(plan).to have_attributes(min_gain: 0.1, sample_size: include("tasks" => 2, "repetitions" => 1))
      expect(plan.comparison).to include("current" => include("id" => "c01"), "candidate" => include("id" => "c02"))
      expect(Time.iso8601(plan.created_at)).to be <= Time.iso8601(result.records.map { |r| r["started_at"] }.min)
      expect(manifest).to include("run_id" => result.run_id, "plan" => plan.reference)
      expect(verdict).to include("plan" => plan.reference, "trials" => result.records.map { |r| r["trial_id"] },
        "judge" => include("version" => "j1"), "candidate" => result.verdict.candidate)
      expect(verdict["model"].values).to all(include("requested" => "test-model", "reported" => "test-model-2026-01-01"))
      expect(verdict["validity"]).to include("expired_means" => "unknown")
    end

    it "is recorded in the ledger with fold: true, next to the trials it rests on" do
      stub_model { |body| JSON.generate(body).include?("step by step") ? "4 and 9" : "no" }
      ledger = Agentic::CompositionLedger.new(path: File.join(@trial_dir, "ledger.json"))
      Agentic.configuration.proof_limits = {min_tasks: 1, allow_underpowered: true}
      result = runner(matrix: matrix(**verdict_matrix.data.transform_keys(&:to_sym).slice(:design), "decision" => {"min_gain" => 0.1, "alpha" => 0.05},
        "ceiling" => 1.0, "floor" => 0.0), ledger: ledger, fold: true).run
      standing = ledger.lookup(ledger.signatures.first)

      # Two tasks can't reach significance: a valid, inconclusive verdict promotes nothing
      expect(standing.verdicts.map(&:id)).to eq([result.verdict.id])
      expect(standing.verdicts.first).to have_attributes(valid: true, outcome: "inconclusive", trials: result.verdict.trials)
      expect(ledger.trials.map { |t| t["id"] }.size).to eq(result.records.size)
      expect(standing.promoted_id).to be_nil
    end

    it "warns that s is the no-pilot planning value unless the matrix declares one" do
      io = StringIO.new
      runner(matrix: verdict_matrix, dry_run: true, io: io).run

      expect(io.string).to include("planning value (no pilot)", "size the verdict from a pilot")
    end
  end

  describe "the ledger" do
    let(:ledger) { Agentic::CompositionLedger.new(path: File.join(@trial_dir, "ledger.json")) }

    it "is never folded into by default" do
      stub_model
      runner(ledger: ledger).run

      expect(File).not_to exist(ledger.path)
    end

    it "is folded into with fold: true, counting only judged passes as successes" do
      stub_model { "4" }
      runner(ledger: ledger, fold: true).run
      entries = ledger.lookup(ledger.signatures.first).entries.values

      expect(entries.sum(&:runs)).to eq(4)
      expect(entries.sum(&:successes)).to eq(2) # add passes, mul completes but fails
    end
  end
end
