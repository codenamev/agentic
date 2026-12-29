# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "openssl"
require "socket"
require_relative "../support/trials_helpers"

# Review 3: how environmental exceptions are classified on the trial path
# (Subject -> LlmClient -> RubyLlmChat -> Faraday), raised at the transport
RSpec.describe "review3: environmental errors at the transport" do
  include TrialsHelpers

  around do |example|
    @trial_dir = Dir.mktmpdir("r3env")
    VCR.turned_off { example.run }
  ensure
    WebMock.reset!
    FileUtils.remove_entry(@trial_dir)
  end

  before do
    allow_any_instance_of(Agentic::RetryHandler).to receive(:sleep)
  end

  def classify_raise(exc)
    calls = 0
    stub_request(:post, TrialsHelpers::ENDPOINT).to_return do |_req|
      calls += 1
      raise exc.is_a?(Proc) ? exc.call : exc
    end
    m = matrix
    cond = Agentic::Trials::Design.conditions(m).first
    assembly = Agentic::Trials::Assembly.new(m, cond)
    attempt = Agentic::Trials::Subject.new(assembly, configuration: offline_configuration).run(suite.tasks.first)
    o = Agentic::Outcome.classify(attempt.outcome_line)
    [attempt.error&.fetch("type", nil), o["errored"] ? "errored" : (o["failed"] ? "FAILED (charged)" : "?"), calls]
  end

  def classify_status(code, body: {error: {message: "status #{code}"}}.to_json, ctype: "application/json")
    calls = 0
    stub_request(:post, TrialsHelpers::ENDPOINT).to_return { |_r| calls += 1; {status: code, body: body, headers: {"Content-Type" => ctype}} }
    m = matrix
    cond = Agentic::Trials::Design.conditions(m).first
    assembly = Agentic::Trials::Assembly.new(m, cond)
    attempt = Agentic::Trials::Subject.new(assembly, configuration: offline_configuration).run(suite.tasks.first)
    o = Agentic::Outcome.classify(attempt.outcome_line)
    [attempt.error&.fetch("type", nil), o["errored"] ? "errored" : (o["failed"] ? "FAILED (charged)" : (o["completed"] ? "completed" : "?")), calls]
  end

  it "prints the table" do
    rows = {
      "Errno::ECONNRESET" => Errno::ECONNRESET,
      "Errno::ECONNREFUSED" => Errno::ECONNREFUSED,
      "Errno::EPIPE" => Errno::EPIPE,
      "Errno::ETIMEDOUT" => Errno::ETIMEDOUT,
      "Errno::EHOSTUNREACH" => Errno::EHOSTUNREACH,
      "Errno::ENETUNREACH" => Errno::ENETUNREACH,
      "Errno::ENOSPC" => Errno::ENOSPC,
      "SocketError (DNS)" => SocketError.new("getaddrinfo: nodename nor servname provided, or not known"),
      "Socket::ResolutionError" => (defined?(Socket::ResolutionError) ? Socket::ResolutionError.new("Failed to open TCP connection (getaddrinfo)") : SocketError.new("x")),
      "OpenSSL::SSL::SSLError" => OpenSSL::SSL::SSLError.new("SSL_connect returned=1 errno=0 state=error: certificate verify failed"),
      "Timeout::Error" => Timeout::Error,
      "Net::OpenTimeout" => Net::OpenTimeout,
      "Net::ReadTimeout" => Net::ReadTimeout,
      "Net::WriteTimeout" => Net::WriteTimeout,
      "EOFError" => EOFError,
      "IOError" => IOError.new("closed stream"),
      "Zlib::BufError" => Zlib::BufError.new("buffer error")
    }
    out = rows.map { |label, exc| [label, *classify_raise(exc)] }
    statuses = [408, 409, 425, 499, 500, 502, 503, 504, 520, 522, 524, 529, 400, 404, 413, 422]
    out += statuses.map { |code| ["HTTP #{code}", *classify_status(code)] }
    out << ["HTTP 200 HTML body (captive portal)", *classify_status(200, body: "<html>login</html>", ctype: "text/html")]
    out << ["HTTP 502 HTML body (proxy)", *classify_status(502, body: "<html>Bad gateway</html>", ctype: "text/html")]
    out << ["HTTP 400 'overloaded' message", *classify_status(400, body: {error: {message: "The server is overloaded, please try later"}}.to_json)]
    out << ["HTTP 400 Gemini 'User location is not supported'", *classify_status(400, body: {error: {message: "User location is not supported for the API use.", status: "FAILED_PRECONDITION"}}.to_json)]
    puts "\nR3_ENV_TABLE"
    out.each { |row| puts format("%-48s | %-42s | %-17s | http=%d", *row) }
  end
end
