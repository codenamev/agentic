# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# The capability examples in the README and docs/agent_capabilities_api.md
# must run as written (B5 in the ADR-027 Phase 1 review): they register
# their own text_generation 1.0.0, which the gem's standard capabilities
# also hold, so each is run both before and after assembly starts.
RSpec.describe "Documented capability examples" do
  root = File.expand_path("../..", __dir__)

  # The ```ruby fence under each heading, in order
  def self.fences(path, headings)
    text = File.read(path)
    headings.map do |heading|
      section = text[/^\#{2,6} #{Regexp.escape(heading)}\n(.*?)(?=^\#{2,6} |\z)/m, 1] or raise "no section #{heading} in #{path}"
      [heading, section[/```ruby\n(.*?)```/m, 1] || raise("no ruby fence under #{heading}")]
    end
  end

  # A fresh top-level-like binding, so snippets share locals with each other only
  def fresh_binding
    binding
  end

  let(:dir) { Dir.mktmpdir("doc_examples") }

  before { allow(Agentic.configuration).to receive(:agent_store_path).and_return(File.join(dir, "agents")) }
  after { FileUtils.remove_entry(dir) }

  {
    "README.md" => fences(File.join(root, "README.md"), ["Capability Registry", "Capability Composition"]),
    "docs/agent_capabilities_api.md" => fences(File.join(root, "docs/agent_capabilities_api.md"),
      ["Registering a Capability", "Adding a Capability to an Agent", "Executing a Capability"])
  }.each do |file, snippets|
    [[:before, "before assembly starts"], [:after, "after assembly started"]].each do |moment, label|
      it "runs #{file}'s capability examples #{label}" do
        Agentic.initialize_agent_assembly if moment == :after
        context = fresh_binding
        output = StringIO.new
        $stdout = output
        snippets.each { |heading, code| expect { context.eval(code, "#{file} (#{heading})") }.not_to raise_error }
      ensure
        $stdout = STDOUT
      end
    end
  end

  it "uses the documented text_generation, not the standard one" do
    _, code = self.class.fences(File.join(root, "docs/agent_capabilities_api.md"), ["Registering a Capability"]).first
    Agentic.initialize_agent_assembly
    fresh_binding.eval(code)

    provider = Agentic.agent_capability_registry.get_provider("text_generation", "1.0.0")
    expect(provider.execute(prompt: "AI")).to eq(response: "Generated text for: AI")
    expect(Agentic.agent_capability_registry.standard?("text_generation", "1.0.0")).to be(false)
  end
end
