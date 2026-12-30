# Usage: ruby r_resume.rb DIR pause|resume
require "agentic"
require "webmock"
include WebMock::API

WebMock.enable!
dir, phase = ARGV
ENV.delete_if { |k, _| k =~ /OPENAI|AGENTIC_API/ }
Agentic.configure { |c|
  c.access_token = "test-key"
  c.api_base_url = "https://llm.example.test/v1"
  c.agent_store_path = File.join(dir, "agents")
}
Agentic.logger.level = Logger::FATAL
calls = 0
stub_request(:post, %r{llm.example.test/v1/}).to_return do |req|
  calls += 1
  if phase == "pause"
    {status: 401, headers: {"Content-Type" => "application/json"}, body: {error: {message: "bad key", type: "invalid_request_error"}}.to_json}
  else
    {status: 200, headers: {"Content-Type" => "application/json"},
     body: {id: "r", object: "response", model: "m-2026", status: "completed",
            output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: "done"}]}],
            usage: {input_tokens: 3, output_tokens: 1, total_tokens: 4}}.to_json}
  end
end

journal_path = File.join(dir, "plan.journal.jsonl")
ledger = Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json"))
journal = Agentic::ExecutionJournal.new(path: journal_path)
llm = Agentic::LlmConfig.new(model: "gpt-4o-mini", provider: :openai, temperature: 0)
provider = Agentic::AssemblingAgentProvider.new(llm, ledger: ledger)
orch = Agentic::PlanOrchestrator.new(concurrency_limit: 1, lifecycle_hooks: journal.lifecycle_hooks(ledger: ledger),
  retry_policy: {backoff_strategy: :none})
spec = Agentic::AgentSpecification.new(name: "writer", description: "writes", instructions: "be brief")
fetch = Agentic::Task.new(description: "fetch orders", agent_spec: spec, input: {})
report = Agentic::Task.new(description: "report", agent_spec: spec, input: {})
orch.add_task(fetch)
orch.add_task(report, [fetch.id])

if phase == "pause"
  result = orch.execute_plan(provider)
else
  state = Agentic::ExecutionJournal.replay(path: journal_path)
  answers = state.awaiting_human.keys.to_h { |id| [id, "rotated the key"] }
  result = orch.execute_plan(provider, resume_from: state, answers: answers)
end
state = Agentic::ExecutionJournal.replay(path: journal_path)
puts "#{phase}: status=#{result.status} http_calls=#{calls} awaiting=#{state.awaiting_human.keys.size} answered=#{state.human_answers.keys.size} " \
  "completed=#{state.completed_task_ids.size} attempts=#{state.attempts.map { |a| [a.event, a.number, a.plan_id ? "plan" : "torn", a.build ? "built" : "nobuild"] }.inspect}"
puts "  events=#{state.events.map { |e| e[:event] }.inspect}"
puts "  ledger trials=#{ledger.trials.map { |t| t.slice("task_id", "attempt", "completed", "passed", "failed", "composition_id") }.inspect}"
