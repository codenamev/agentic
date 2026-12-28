# frozen_string_literal: true

module Agentic
  module Trials
    # What one condition puts in front of the model: the system
    # instructions, the content blocks and where each is mounted, the
    # capabilities, and the model with its settings. Built from the
    # matrix's base plus the condition's levels, in factor order.
    #
    # Blocks are placed byte for byte: mounted at "instructions" they join
    # the system instructions, at "input" they precede the task input, and
    # at "tool" they are offered as a tool (read_<block>) that returns the
    # content when called.
    class Assembly
      # @return [Design::Condition]
      attr_reader :condition

      # @return [String, nil] the agent's role
      attr_reader :role

      # @return [String] the model name requested
      attr_reader :model

      # @return [String, nil] the provider slug requested
      attr_reader :provider

      # @return [Hash] settings (temperature, max_tokens, protocol, ...)
      attr_reader :settings

      # @return [Array<Hash>] capabilities ("name", "version")
      attr_reader :capabilities

      # @return [String, nil] the agent's purpose (the matrix base's
      #   "purpose"), as an agent_spec's description sets it at runtime
      attr_reader :purpose

      # @param matrix [Matrix]
      # @param condition [Design::Condition]
      def initialize(matrix, condition)
        @matrix = matrix
        @condition = condition
        base = matrix.base
        @role = base["role"]
        @purpose = base["purpose"]
        @model = base["model"].to_s
        @provider = base["provider"]&.to_s
        @settings = base["settings"] || {}
        @fragments = []
        @placements = []
        @capabilities = Array(base["capabilities"]).map { |c| capability(c) }
        matrix.factors.each { |factor| apply(factor, factor.level(condition.levels.fetch(factor.name))) }
      end

      # @return [String] the system instructions
      def instructions
        texts = [@matrix.base["instructions"]] + @fragments.map { |f| f["text"] } + mounted("instructions").map { |b| b["content"] }
        texts.compact.map(&:to_s).reject(&:empty?).join("\n\n")
      end

      # @param task [Suite::Task]
      # @return [String] the user prompt: input-mounted blocks, then the task input
      def prompt(task)
        (mounted("input").map { |b| b["content"].to_s } + [task.input]).join("\n\n")
      end

      # @return [Array<Hash>] blocks mounted as tools ("id", "content", "description")
      def tool_blocks
        mounted("tool")
      end

      # @return [LlmConfig]
      def llm_config
        known = %w[temperature max_tokens top_p frequency_penalty presence_penalty protocol]
        options = @settings.slice(*known).transform_keys(&:to_sym)
        extra = @settings.except(*known).transform_keys(&:to_sym)
        LlmConfig.new(model: @model, provider: @provider, additional_options: extra, **options)
      end

      # Every part, with its version and mount point, for the trial record
      # @return [Array<Hash>] "kind", "id", "version", "mount", "sha256"
      def parts
        fragments = @fragments.map { |f| part("fragment", f["id"], f["version"], "instructions", f["text"]) }
        blocks = @placements.map { |b| part("block", b["id"], b["version"], b["mount"], b["content"]) }
        capabilities = @capabilities.map { |c| part("capability", c["name"], c["version"], "capability", c["name"]) }
        fragments + blocks + capabilities
      end

      # What each of {#parts} puts in a request when seen, in the same order:
      # a fragment's text, a block's content, a capability's name
      # @return [Array<String>]
      def part_contents
        @fragments.map { |f| f["text"] } + @placements.map { |b| b["content"] } + @capabilities.map { |c| c["name"] }
      end

      # The condition as the ledger sees it: every part with its content
      # hash and mount, the instructions, the settings, the model requested
      # and its host (ADR-027 point 2), so two conditions that differ in any
      # of them never share an identity. Built the way runtime assembly
      # builds one (instructions digested as the agent is told them,
      # Composition.instructions_digest), so a condition with no fragments
      # or blocks has the id of its runtime twin: same role, purpose,
      # instructions, capabilities, model, settings and host.
      # @param registry [AgentCapabilityRegistry] for capability content hashes
      # @param configuration [LegacyConfiguration] for the provider's host
      # @return [Composition]
      def composition(registry = AgentCapabilityRegistry.instance, configuration: Agentic.configuration)
        others = parts.reject { |p| p["kind"] == "capability" }
          .map { |p| {kind: p["kind"], id: p["id"], version: p["version"], sha256: p["sha256"], mount: p["mount"]} }
        Composition.new(capabilities: @capabilities.map { |c| Composition.capability_part(registry, c["name"], c["version"]) },
          parts: others, model: @model, provider: @provider,
          instructions: Composition.instructions_digest(role: @role, purpose: @purpose, instructions: instructions),
          settings: Composition.settings_of(llm_config, configuration), host: Composition.host_for(configuration, @provider, @model))
      end

      private

      def apply(factor, level)
        Array(level["instructions"]).each_with_index do |fragment, i|
          fragment = {"text" => fragment} unless fragment.is_a?(Hash)
          @fragments << {"id" => fragment["id"] || "#{factor.name}.#{level["name"]}.#{i}",
                         "version" => (fragment["version"] || "1").to_s, "text" => fragment["text"].to_s}
        end
        Array(level["blocks"]).each do |placement|
          block = @matrix.blocks.fetch(placement["block"].to_s)
          @placements << {"id" => placement["block"].to_s, "version" => (block["version"] || "1").to_s,
                          "mount" => placement["mount"].to_s, "content" => block["content"].to_s,
                          "description" => block["description"]}
        end
        @capabilities.concat(Array(level["capabilities"]).map { |c| capability(c) })
        apply_model(level["model"]) if level["model"]
      end

      def apply_model(model)
        model = {"name" => model} unless model.is_a?(Hash)
        @model = model["name"].to_s
        @provider = model["provider"]&.to_s
        @settings = @settings.merge(model["settings"] || {})
      end

      def capability(spec)
        spec = {"name" => spec} unless spec.is_a?(Hash)
        {"name" => spec["name"].to_s, "version" => spec["version"]&.to_s}
      end

      def mounted(mount)
        @placements.select { |b| b["mount"] == mount }
      end

      def part(kind, id, version, mount, content)
        {"kind" => kind, "id" => id.to_s, "version" => version, "mount" => mount,
         "sha256" => Digest::SHA256.hexdigest(content.to_s)}
      end
    end
  end
end
