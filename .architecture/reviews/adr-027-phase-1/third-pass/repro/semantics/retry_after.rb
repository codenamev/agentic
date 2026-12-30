require "agentic"
require "time"
require "ruby_llm"
E = Agentic::Errors
Agentic.logger.level = Logger::FATAL rescue nil
def run(err, attempts_ok: 99)
  h = Agentic::RetryHandler.new(max_retries: 3)
  sleeps = []
  h.define_singleton_method(:sleep) { |d| sleeps << d.round(2) }
  n = 0
  begin
    h.with_retry { n += 1; raise err if n < attempts_ok; :ok }
  rescue => e
    e
  end
  [n, sleeps]
end
[["429 retry-after 20", E::LlmRateLimitError.new("r", retry_after: 20)],
 ["429 retry-after 3600", E::LlmRateLimitError.new("r", retry_after: 3600)],
 ["429 retry-after 61", E::LlmRateLimitError.new("r", retry_after: 61)],
 ["503 (Retry-After 30 ignored: not parsed)", E::LlmServerError.new("s")]].each do |label, err|
  n, s = run(err)
  puts format("%-44s attempts=%d sleeps=%s total=%.0fs", label, n, s.inspect, s.sum)
end
resp = Struct.new(:status, :body, :headers)
%w[20 1.5 -5 0 99999999999].push("Wed, 21 Oct 2015 07:28:00 GMT", (Time.now + 120).httpdate).each do |v|
  err = RubyLLM::RateLimitError.new(nil, response: resp.new(429, {}, {"retry-after" => v}))
  puts format("Retry-After %-32s -> %s", v.inspect, Agentic::RubyLlmErrorMap.translate(err).retry_after.inspect)
end
# OpenAI also sends retry-after-ms; Anthropic sends retry-after (seconds)
err = RubyLLM::RateLimitError.new(nil, response: resp.new(429, {}, {"retry-after-ms" => "1500"}))
puts "retry-after-ms only -> #{Agentic::RubyLlmErrorMap.translate(err).retry_after.inspect}"
