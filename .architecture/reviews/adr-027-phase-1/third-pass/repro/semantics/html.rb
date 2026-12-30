require "agentic"
require "webmock"
include WebMock::API
WebMock.enable!
stub_request(:post, "https://api.openai.com/v1/responses").to_return(status: 200, body: "<html>Sign in to Hotel WiFi</html>", headers: {"Content-Type" => "text/html"})
Agentic.configure { |c| c.access_token = "test-token" }
c = Agentic::LlmClient.new(Agentic::LlmConfig.new(model: "gpt-4o-mini"), {max_retries: 0})
begin
  r = c.complete([{role: "user", content: "hi"}], fail_on_error: false)
  puts "response error: #{r.error.class} #{r.error.message[0, 160]} ctx=#{r.error.context.inspect[0,160]}" if r.respond_to?(:error) && r.error
rescue => e
  puts "raised #{e.class}: #{e.message[0,160]}"
end
