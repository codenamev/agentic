# Persistent 429 through the default path: Agent -> LlmClient#complete (fail_on_error: false) -> PlanOrchestrator
require "agentic"
require "webmock"
include WebMock::API

WebMock.enable!
ENV.delete_if { |k, _| k =~ /OPENAI|AGENTIC_API/ }
dir = ARGV[0]
Agentic.configure { |c|
  c.access_token = "test-key"
  c.api_base_url = "https://llm.example.test/v1"
  c.agent_store_path = File.join(dir, "agents")
}
Agentic.logger.level = Logger::FATAL
module Kernel; def sleep(*) = 0; end # no real backoff
Agentic::RetryHandler.prepend(Module.new { def sleep(*) = 0 })
calls = 0
stub_request(:post, %r{llm.example.test/v1/}).to_return do
  calls += 1
  {status: 429, headers: {"Content-Type" => "application/json"}, body: {error: {message: "slow down", type: "rate_limit"}}.to_json}
end
journal = Agentic::ExecutionJournal.new(path: File.join(dir, "j.jsonl"))
orch = Agentic::PlanOrchestrator.new(concurrency_limit: 1, lifecycle_hooks: journal.lifecycle_hooks, retry_policy: {backoff_strategy: :none})
spec = Agentic::AgentSpecification.new(name: "writer", description: "writes", instructions: "be brief")
orch.add_task(Agentic::Task.new(description: "t", agent_spec: spec, input: {}))
provider = defined?(Agentic::AssemblingAgentProvider) ? Agentic::AssemblingAgentProvider.new(Agentic::LlmConfig.new(model: "gpt-4o-mini", provider: :openai), ledger: nil) : nil
Time.now
result = orch.execute_plan(provider)
state = Agentic::ExecutionJournal.replay(path: File.join(dir, "j.jsonl"))
fails = state.events.select { |e| e[:event] == "task_failed" }
puts fails.map { |e| e[:error] }.uniq.inspect
puts "status=#{result.status} http_attempts=#{calls} task_attempts=#{fails.size} journaled_llm_attempts=#{fails.sum { |e| Array(e[:llm_attempts]).size }} error_types=#{fails.map { |e| e[:error_type] }.uniq}"
