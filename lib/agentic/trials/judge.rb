# frozen_string_literal: true

require "open3"
require "rbconfig"
require "tmpdir"

module Agentic
  module Trials
    # Scores a finished run, out of the candidate's reach (ADR-026 point 6).
    #
    # The judge runs after the task, in a separate process: never in a
    # prompt, never as a tool. That process starts in an empty scratch
    # directory with a bare environment (PATH only; HOME is the scratch
    # directory; GIT_DIR points nowhere and GIT_CEILING_DIRECTORIES stops
    # discovery), so it holds no provider keys and can't read git history.
    #
    # Built-in assertions run in a child Ruby. A task's scorer is a command
    # that reads {"task_id", "input", "output"} as JSON on stdin and prints
    # {"passed": true|false, "detail": ...}; without JSON, exit status 0
    # passes, 1 fails, and anything else leaves the run unscored.
    #
    # Each scorer's SHA-256 is taken when the judge is built (the trial's
    # start); a scorer that changes afterwards scores nothing.
    #
    # The judge and the hidden checks (assertions and scorers) are outside
    # items (ADR-027): the suite's author writes them, this class only reads
    # and runs them, and nothing in agentic's runtime writes them.
    class Judge
      # The built-in assertion judge, run with `ruby -e` in the child
      ASSERTIONS = <<~'RUBY'
        require "json"
        input = JSON.parse($stdin.read)
        output = input["output"].to_s
        failures = input["assertions"].reject do |a|
          value = a["value"].to_s
          case a["type"]
          when "contains" then output.include?(value)
          when "not_contains" then !output.include?(value)
          when "equals" then output.strip == value.strip
          when "matches" then Regexp.new(value).match?(output)
          end
        end
        puts JSON.generate("passed" => failures.empty?, "detail" => failures.map { |a| "#{a["type"]} #{a["value"]}" })
      RUBY

      # Seconds a judge process may take before it is killed and the run left unscored
      DEFAULT_TIMEOUT = 60

      # @return [Hash] the judge's identity for every trial record
      attr_reader :identity

      # @param suite [Suite]
      # @param started_commit [String, nil] the git commit the trial started from
      # @param timeout [Numeric] seconds per judge process
      def initialize(suite, started_commit: nil, timeout: DEFAULT_TIMEOUT)
        @timeout = timeout
        @scorer_hashes = suite.scorers.to_h { |path| [path, Digest::SHA256.file(path).hexdigest] }
        @identity = {
          "version" => suite.judge["version"]&.to_s,
          "error_rate" => suite.judge["error_rate"],
          "baseline" => suite.judge["baseline"],
          "model" => suite.judge["model"],
          "assertions_sha256" => Digest::SHA256.hexdigest(ASSERTIONS),
          "scorers" => @scorer_hashes.transform_keys { |path| File.basename(path) },
          "started_commit" => started_commit,
          "process" => "separate"
        }
      end

      # @return [Hash] the entry that lists this judge
      #   (LegacyConfiguration#judges)
      def entry
        identity.slice(*LegacyConfiguration::JUDGE_FIELDS)
      end

      # @param task [Suite::Task]
      # @param output [String, nil] the candidate's reply; nil when it didn't complete
      # @return [Hash] "passed" (true, false, or nil when unscored), "detail", "error"
      def score(task, output)
        return {"passed" => nil, "detail" => nil, "error" => "the run did not complete"} if output.nil?

        verdicts = []
        verdicts << run_assertions(task, output) unless task.assertions.empty?
        verdicts << run_scorer(task, output) if task.scorer
        combine(verdicts)
      end

      private

      def run_assertions(task, output)
        payload = {"assertions" => task.assertions, "output" => output}
        stdout, status, error = isolated([RbConfig.ruby, "--disable-gems", "-e", ASSERTIONS], payload)
        parse(stdout, status, error)
      end

      def run_scorer(task, output)
        hash = Digest::SHA256.file(task.scorer).hexdigest if File.file?(task.scorer)
        unless hash == @scorer_hashes[task.scorer]
          return {"passed" => nil, "detail" => nil, "error" => "scorer #{File.basename(task.scorer)} changed after the trial started"}
        end

        command = File.executable?(task.scorer) ? [task.scorer] : [RbConfig.ruby, task.scorer]
        stdout, status, error = isolated(command, {"task_id" => task.id, "input" => task.input, "output" => output})
        parse(stdout, status, error)
      end

      # Runs a command in an empty scratch directory with a bare environment
      # @return [Array] stdout, Process::Status (nil on timeout), error text
      def isolated(command, payload)
        Dir.mktmpdir("agentic-judge") do |dir|
          env = {"PATH" => ENV.fetch("PATH", "/usr/bin:/bin"), "HOME" => dir,
                 "GIT_DIR" => File.join(dir, "no-git"), "GIT_CEILING_DIRECTORIES" => dir}
          Open3.popen3(env, *command, chdir: dir, unsetenv_others: true) do |stdin, stdout, stderr, thread|
            stdin.write(JSON.generate(payload))
            stdin.close
            unless thread.join(@timeout)
              Process.kill("KILL", thread.pid)
              return [nil, nil, "judge timed out after #{@timeout}s"]
            end
            [stdout.read, thread.value, stderr.read.to_s[0, 500]]
          end
        end
      end

      def parse(stdout, status, error)
        return {"passed" => nil, "detail" => nil, "error" => error} if status.nil?

        parsed = begin
          JSON.parse(stdout.to_s.lines.last.to_s)
        rescue JSON::ParserError
          nil
        end
        if parsed.is_a?(Hash) && [true, false].include?(parsed["passed"])
          {"passed" => parsed["passed"], "detail" => parsed["detail"], "error" => nil}
        elsif [0, 1].include?(status.exitstatus)
          {"passed" => status.exitstatus.zero?, "detail" => stdout.to_s[0, 500], "error" => nil}
        else
          {"passed" => nil, "detail" => nil, "error" => "judge exited #{status.exitstatus}: #{error}"}
        end
      end

      # Passes only if every judge passed; unscored if any couldn't judge
      def combine(verdicts)
        return verdicts.find { |v| v["passed"].nil? } if verdicts.any? { |v| v["passed"].nil? }

        detail = (verdicts.size == 1) ? verdicts.first["detail"] : verdicts.map { |v| v["detail"] }
        {"passed" => verdicts.all? { |v| v["passed"] }, "detail" => detail, "error" => nil}
      end
    end
  end
end
