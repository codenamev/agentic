# frozen_string_literal: true

require "open3"
require "rbconfig"
require "securerandom"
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
    # that reads {"task_id", "input", "output"} as JSON on stdin. It passes
    # with exit status 0 and fails with 1, or writes {"passed": true|false,
    # "detail": ...} to the file AGENTIC_VERDICT_FILE names. Anything else
    # leaves the run unscored: another status, a file that isn't that JSON,
    # or a pass written by a scorer that then failed.
    #
    # Stdout is never a verdict, only detail: a scorer may print what it
    # checked, and that is the candidate's own text. A scorer written for
    # the old contract, which prints {"passed": false} and exits 0, is left
    # unscored rather than passed.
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
        File.write(ENV.fetch("AGENTIC_VERDICT_FILE"),
          JSON.generate("passed" => failures.empty?, "detail" => failures.map { |a| "#{a["type"]} #{a["value"]}" }))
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

        output = output.dup.force_encoding(Encoding::UTF_8).scrub("?")

        verdicts = []
        verdicts << run_assertions(task, output) unless task.assertions.empty?
        verdicts << run_scorer(task, output) if task.scorer
        combine(verdicts)
      end

      private

      def run_assertions(task, output)
        payload = {"assertions" => task.assertions, "output" => output}
        verdict(isolated([RbConfig.ruby, "--disable-gems", "-e", ASSERTIONS], payload))
      end

      def run_scorer(task, output)
        hash = Digest::SHA256.file(task.scorer).hexdigest if File.file?(task.scorer)
        unless hash == @scorer_hashes[task.scorer]
          return {"passed" => nil, "detail" => nil, "error" => "scorer #{File.basename(task.scorer)} changed after the trial started"}
        end

        command = File.executable?(task.scorer) ? [task.scorer] : [RbConfig.ruby, task.scorer]
        verdict(isolated(command, {"task_id" => task.id, "input" => task.input, "output" => output}))
      end

      # What a judge process left behind
      Finished = Data.define(:stdout, :stderr, :status, :written)
      private_constant :Finished

      # Runs a command in an empty scratch directory with a bare environment
      # @return [Finished, nil] nil when it ran out of time and was killed
      def isolated(command, payload)
        Dir.mktmpdir("agentic-judge") do |dir|
          file = File.join(dir, "verdict-#{SecureRandom.hex(8)}.json")
          env = {"PATH" => ENV.fetch("PATH", "/usr/bin:/bin"), "HOME" => dir, "AGENTIC_VERDICT_FILE" => file,
                 "GIT_DIR" => File.join(dir, "no-git"), "GIT_CEILING_DIRECTORIES" => dir}
          # Its own process group, so nothing it starts outlives it: a leftover
          # child could hold the pipes open past the timeout, or rewrite the
          # verdict. (Code that leaves the group, run as this user, could
          # still; a scorer that runs a candidate's code should contain it.)
          Open3.popen3(env, *command, chdir: dir, unsetenv_others: true, pgroup: true) do |stdin, stdout, stderr, thread|
            # Both ways while it runs: a full pipe would block it, or us
            writer = Thread.new { feed(stdin, payload) }
            readers = [stdout, stderr].map { |io| Thread.new { io.read } }
            finished = thread.join(@timeout)
            kill_group(thread.pid)
            texts = readers.map { |reader| reader.join(PIPE_GRACE) ? reader.value : "" }
            [writer, *readers].each(&:kill)
            return nil unless finished

            Finished.new(stdout: texts[0], stderr: texts[1][0, 500], status: thread.value.exitstatus, written: (File.read(file) if File.file?(file)))
          end
        end
      end

      # Seconds to wait for a finished judge's pipes to close
      PIPE_GRACE = 1
      private_constant :PIPE_GRACE

      def feed(stdin, payload)
        stdin.write(JSON.generate(payload))
        stdin.close
      rescue Errno::EPIPE, IOError
        nil # it didn't read its input; its status still counts
      end

      def kill_group(pid)
        Process.kill("KILL", -pid)
      rescue Errno::ESRCH, Errno::EPERM
        nil # nothing left in it
      end

      def verdict(finished)
        return unscored("judge timed out after #{@timeout}s") unless finished
        return written_verdict(finished) if finished.written
        return unscored("judge exited #{finished.status}: #{finished.stderr}") unless [0, 1].include?(finished.status)
        return unscored(OLD_CONTRACT) if finished.status.zero? && prints_no_pass?(finished.stdout)

        {"passed" => finished.status.zero?, "detail" => finished.stdout[0, 500], "error" => nil}
      end

      # Why a scorer written for the old contract is left unscored
      OLD_CONTRACT = "the scorer printed \"passed\": false (or null) and exited 0. Stdout is no longer read as a verdict: " \
        "write it to the file AGENTIC_VERDICT_FILE names, or exit 1"
      private_constant :OLD_CONTRACT

      def written_verdict(finished)
        parsed = begin
          JSON.parse(finished.written)
        rescue JSON::ParserError
          nil
        end
        return unscored("the scorer's verdict file isn't {\"passed\": true|false}") unless parsed.is_a?(Hash) && [true, false].include?(parsed["passed"])
        return unscored("the scorer wrote a pass, then exited #{finished.status.inspect}: #{finished.stderr}") if parsed["passed"] && finished.status != 0

        {"passed" => parsed["passed"], "detail" => parsed["detail"], "error" => nil}
      end

      # Looked for anywhere, however it was printed. The candidate's own text
      # can match it too, which can only cost it a pass
      def prints_no_pass?(stdout)
        stdout.scrub.match?(/"passed"\s*:\s*(false|null)/)
      end

      def unscored(reason)
        {"passed" => nil, "detail" => nil, "error" => reason}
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
