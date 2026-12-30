# frozen_string_literal: true

module Agentic
  module Trials
    # Runs one condition's assembly on one task, through agentic's own
    # path: an Agent with the condition's instructions and capabilities,
    # an LlmClient, and a RubyLlmChat whose opt-in on_request observer
    # sees every payload RubyLLM renders, after all formatting, just
    # before it would be sent (RubyLLM::Chat#before_request).
    #
    # Each request is hashed as Trials.digest({provider, host, model, payload}).
    # #render stops at the first request, before anything is sent, so a
    # dry run builds every condition's request without calling the model.
    class Subject
      # What a run produced
      # @!attribute [r] output
      #   @return [String, nil] the candidate's reply; nil when it didn't complete
      # @!attribute [r] error
      #   @return [Hash, nil] "type", "message" and, for a fault of the
      #     machine or network, "environment" when the run failed
      # @!attribute [r] requests
      #   @return [Array<Hash>] every request sent: "hash", "provider", "host", "protocol", "payload"
      # @!attribute [r] parts
      #   @return [Array<Hash>] the assembly's parts with "seen" and "opened"
      # @!attribute [r] stats
      #   @return [GenerationStats, nil]
      # @!attribute [r] duration
      #   @return [Float] seconds
      # @!attribute [r] model_failed
      #   @return [Boolean] whether the error is something the model's own
      #     reply did ({Subject.model_error?})
      Attempt = Data.define(:output, :error, :requests, :parts, :stats, :duration, :model_failed) do
        # Whether the model gave a usable reply: only then can a trial be won
        # or lost (ADR-027). A rejected request, an outage, a part that
        # failed to load, a reply that isn't the provider's or an exception
        # on the way are none, whatever caused them: the version wasn't
        # tested. A reply that was cut off, filtered, refused or malformed is
        # the model's own, and so is a blank one the provider says is finished.
        # A reply that ended for any reason not in {ANSWERED}, or for none
        # (the provider aborted it, ran out of resources, cancelled it), isn't.
        # @return [Boolean]
        def answered?
          return model_failed || truncated? if error

          !output.nil? && Subject::ANSWERED.include?(finish_reason)
        end

        # @return [Boolean] whether the candidate returned a whole reply. A
        #   reply cut off by the output limit (#166), or stopped by a content
        #   filter, is not complete
        def completed?
          error.nil? && answered? && !Outcome.unusable?(finish_reason)
        end

        # @return [Boolean] whether the reply stopped at the output limit
        #   ({Outcome.truncated?})
        def truncated?
          Outcome.truncated?(finish_reason, nil, error&.fetch("type", nil))
        end

        # The journal line's outcome fields for this run, which
        # {Outcome.classify} reads: the runner records a trial by the same
        # rule the ledger folds it with
        # @return [Hash{Symbol=>Object}] :event, :error_type, :environment, :answered, :finish_reason, :truncated
        def outcome_line
          {event: completed? ? "task_succeeded" : "task_failed", error_type: error&.fetch("type", nil),
           environment: error&.fetch("environment", nil), answered: answered?, finish_reason: finish_reason, truncated: truncated?}
        end

        # @return [Boolean] whether any request reached the point of being
        #   sent (not when a part failed to load, or building it raised)
        def sent?
          !requests.empty?
        end

        # @return [String, nil] why the reply ended, nil when unknown
        def finish_reason
          stats.respond_to?(:finish_reason) ? stats.finish_reason : nil
        end
      end

      # Finish reasons, as RubyLLM normalizes them on every protocol, of a
      # reply the model ended itself or a limit or filter cut short
      ANSWERED = %w[stop max_tokens tool_calls content_filter].freeze

      # Errors the model's own reply causes, by class. Every other error means
      # no usable reply came back, unknown causes included: a cause missing
      # here can only make a verdict harder to reach, never decide one
      MODEL_ERRORS = [Errors::LlmRefusalError, Errors::LlmTruncatedError, Errors::LlmParseError, Errors::ToolRoundLimitError].freeze

      # @param error [Exception]
      # @return [Boolean] whether the model replied, and its reply is what
      #   failed. A provider's content policy rejecting the request is not that
      def self.model_error?(error)
        return false if error.is_a?(Errors::LlmRefusalError) && error.context[:source] == "RubyLLM::ContentFilterError"

        MODEL_ERRORS.any? { |klass| error.is_a?(klass) }
      end

      # Collects rendered payloads; in dry mode, stops the chat at the first
      class RequestRecorder
        # Thrown (never raised) to stop a dry run before anything is sent
        DRY_RUN = :agentic_trial_dry_run

        # @return [Array<Hash>]
        attr_reader :requests

        # @param dry [Boolean] stop at the first request
        # @param model [String, nil] the model asked for: some providers name
        #   it in the URL, not in the payload
        def initialize(dry: false, model: nil)
          @dry = dry
          @model = model
          @requests = []
        end

        # @param payload [Hash] the rendered provider payload
        # @param info [Hash] :provider, :host, :protocol
        # @return [void]
        def call(payload, info)
          payload = JSON.parse(JSON.generate(payload))
          identity = {"provider" => info[:provider], "host" => info[:host], "model" => @model, "payload" => payload}
          @requests << {"hash" => Trials.digest(identity), "provider" => info[:provider], "host" => info[:host],
                        "protocol" => info[:protocol], "payload" => payload}
          throw DRY_RUN if @dry
        end
      end

      # @return [Assembly]
      attr_reader :assembly

      # @param assembly [Assembly]
      # @param configuration [LegacyConfiguration] credentials and context
      def initialize(assembly, configuration: Agentic.configuration)
        @assembly = assembly
        @configuration = configuration
      end

      # Builds the first request for the task without sending it
      # @param task [Suite::Task]
      # @return [Hash] the request ("hash", "provider", "host", "payload", ...)
      # @raise [Errors::TrialRefusedError] when no request was rendered
      def render(task)
        recorder = RequestRecorder.new(dry: true, model: @assembly.model)
        agent = build_agent(recorder, tools)
        catch(RequestRecorder::DRY_RUN) { agent.execute(@assembly.prompt(task)) }
        recorder.requests.first || raise(Errors::TrialRefusedError, "#{@assembly.condition.label}: no request was rendered for #{task.id}")
      end

      # Runs the task for real
      # @param task [Suite::Task]
      # @return [Attempt]
      def run(task)
        recorder = RequestRecorder.new(model: @assembly.model)
        opened = Hash.new(0)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        agent = nil
        model_failed = false
        # A part that fails to load must not take the rest of a paid run with it
        output, error = begin
          agent = build_agent(recorder, tools(opened))
          [agent.execute(@assembly.prompt(task)).to_s, nil]
        rescue => e
          model_failed = Subject.model_error?(e)
          [nil, {"type" => e.class.name, "message" => e.message.to_s[0, 500], "environment" => EnvironmentalCause.of(e)}.compact]
        end
        Attempt.new(output: output, error: error, requests: recorder.requests,
          parts: exposure(recorder.requests, opened), stats: agent&.last_stats, model_failed: model_failed,
          duration: Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
      end

      private

      def build_agent(recorder, tool_list)
        assembly = @assembly
        agent = Agent.build do |a|
          a.role = assembly.role
          a.purpose = assembly.purpose
          a.instructions = assembly.instructions
        end
        assembly.capabilities.each { |c| agent.add_capability(c["name"], c["version"]) }
        # No retries, at either layer: every attempt is a trial the journal
        # records and the budget counts. A hidden retry (agentic's
        # RetryHandler, or RubyLLM's own max_retries, 3 by default) would be
        # an unrecorded extra run whose cost escapes --budget.
        context = @configuration.ruby_llm_context
        context.config.max_retries = 0
        transport = RubyLlmChat.from_configuration(@configuration, context: context, tools: tool_list, on_request: recorder)
        agent.llm_client = LlmClient.new(assembly.llm_config, {max_retries: 0}, transport: transport)
        agent
      end

      # The tool-mounted blocks, offered for dry runs too so the rendered
      # request lists them; the counter records which were opened
      def tools(opened = Hash.new(0))
        @assembly.tool_blocks.map { |block| content_tool(block, opened) }
      end

      def content_tool(block, opened)
        tool_name = "read_#{block["id"]}"
        content = block["content"]
        id = block["id"]
        Class.new(RubyLLM::Tool) do
          define_singleton_method(:tool_name) { tool_name }
          description(block["description"] || "Returns the #{id} document.")
          define_method(:execute) do
            opened[id] += 1
            content
          end
        end.new
      end

      # Seen: the part's bytes (a capability's name) are in a request sent.
      # Opened: its tool was called (nil for parts that can't be opened).
      def exposure(requests, opened)
        sent = requests.map { |r| JSON.generate(r["payload"]) }
        @assembly.parts.zip(@assembly.part_contents).map do |part, content|
          escaped = JSON.generate(content.to_s)[1...-1]
          tool = part["kind"] == "block" && part["mount"] == "tool"
          part.merge("seen" => !escaped.empty? && sent.any? { |body| body.include?(escaped) },
            "opened" => tool ? opened[part["id"]].positive? : nil)
        end
      end
    end
  end
end
