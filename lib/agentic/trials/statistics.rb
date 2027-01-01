# frozen_string_literal: true

module Agentic
  module Trials
    # The summary math (ADR-026 point 2 and 6, #154). A run passes only when
    # its judge said so: a completed but unscored or failed run counts as
    # not passed, never as a pass. An errored run (no answer) isn't counted.
    #
    # Intervals come from a bootstrap that resamples tasks, not runs
    # (repeated seeds aren't new tasks), and whole sources when tasks name one
    # (tasks from one source aren't separate evidence: with five to a source,
    # a test that ignores it finds a difference between equal versions up to
    # 25% of the time instead of 5%). One set of resamples, drawn from
    # the seed, serves every statistic, so the summary is reproducible.
    # Effects are reported in percentage points and in log-odds (with a 0.5
    # continuity correction), since the scale can change whether parts look
    # additive. They hold only for this composition set, these models and
    # this suite.
    class Statistics
      # Resamples per bootstrap interval
      DEFAULT_RESAMPLES = 2000

      # Sign-flip permutation draws when exact enumeration is too large
      PERMUTATIONS = 10_000

      # Tasks up to which the sign-flip test enumerates every sign pattern
      EXACT_LIMIT = 16

      # The decision rules a plan may name
      RULES = %w[default significant].freeze

      # @param records [Array<Hash>] "condition_id", "task_id", "passed" and,
      #   when tasks come in groups, "source" (a task with none is its own)
      # @param conditions [Array<Design::Condition>]
      # @param factors [Array<Matrix::Factor>]
      # @param seed [Integer]
      # @param resamples [Integer]
      def initialize(records, conditions:, factors:, seed:, resamples: DEFAULT_RESAMPLES)
        @conditions = conditions
        @factors = factors
        @seed = seed
        @counts = Hash.new { |h, task| h[task] = Hash.new { |c, cid| c[cid] = [0, 0] } }
        # An errored run gave no answer to judge: it is left out, not
        # counted as a fail (Outcome). Too many make the verdict invalid
        # (Runner, max_errors), and a verdict has to survive them (#verdict).
        @missing = Hash.new { |h, task| h[task] = Hash.new(0) }
        @sources = {}
        records.each do |r|
          @sources[r["task_id"]] = r["source"] || [r["task_id"]]
          next @missing[r["task_id"]][r["condition_id"]] += 1 if r["missing"] || r["errored"]

          cell = @counts[r["task_id"]][r["condition_id"]]
          cell[0] += 1 if r["passed"] == true
          cell[1] += 1
        end
        @tasks = @counts.keys.sort
        @planned = (@counts.keys | @missing.keys).sort
        random = Random.new(seed)
        groups = @tasks.group_by { |task| @sources[task] }.values
        @resamples = Array.new(groups.empty? ? 0 : resamples) { Array.new(groups.size) { groups[random.rand(groups.size)] }.flatten(1) }
      end

      # @return [Hash{String=>Hash}] condition id => "runs", "passes",
      #   "pass_rate" and "ci" (95%, resampling tasks)
      def per_condition
        totals = aggregate(@tasks)
        @conditions.to_h do |c|
          passes, runs = totals[c.id]
          [c.id, {"label" => c.label, "runs" => runs, "passes" => passes, "pass_rate" => ratio(passes, runs),
                  "ci" => interval { |agg| ratio(*agg[c.id]) }}]
        end
      end

      # Main effects of each non-reference level against its factor's first
      # level, and pairwise interactions (difference of differences), each
      # in points and log-odds with a 95% task-bootstrap interval
      # @return [Hash] "main" and "interactions"
      def effects
        main = @factors.flat_map do |f|
          f.level_names.drop(1).map do |level|
            on = ids(f.name => level)
            off = ids(f.name => f.level_names.first)
            {"factor" => f.name, "level" => level, "reference" => f.level_names.first,
             "points" => estimate { |agg| diff(rate(agg, on), rate(agg, off)) },
             "log_odds" => estimate { |agg| diff(logit(agg, on), logit(agg, off)) }}
          end
        end
        {"main" => main, "interactions" => interactions}
      end

      # Leave-one-assembly-out error of three models of the condition pass
      # rates: additive (main effects), pairwise (plus interactions) and the
      # dominant part only (the factor with the largest main effect). Each
      # condition is predicted from a fit to the others; nil when the
      # remaining conditions can't identify the model.
      # @return [Hash] "additive", "pairwise", "dominant_only" (RMSE), "dominant_factor"
      def model_comparison
        dominant = dominant_factor
        {"additive" => loao(@factors), "pairwise" => loao(@factors, pairs: true),
         "dominant_only" => dominant && loao([dominant]), "dominant_factor" => dominant&.name}
      end

      # Two-version verdict: the per-task pass-rate difference (candidate
      # minus current) averaged over tasks, its SE across tasks, and a
      # two-sided task-level sign-flip permutation test; with one run per
      # task per version, an exact McNemar test. When a source has several
      # tasks, the SE and the sign flips are by source.
      #
      # Rules ({decide}), named in the plan:
      # * "default": promote when p <= alpha and the mean gain reaches
      #   min_gain; reject when p <= alpha and the change hurts, or when the
      #   interval's upper end falls short of min_gain; otherwise
      #   inconclusive. A change whose true gain is exactly min_gain fails
      #   about half the time, however many tasks there are.
      # * "significant": promote when p <= alpha and the change helps, reject
      #   when p <= alpha and it hurts; otherwise inconclusive. min_gain
      #   decides nothing: "reaches_min_gain" says whether the mean does.
      #
      # A trial the model didn't answer, or the judge couldn't score, is
      # missing, not lost, and a version that times out on the task it would
      # lose must not gain by it. When trials are missing, the test runs again
      # with each of them against the outcome: for a promote, the candidate's
      # as fails and the current version's as passes; for a reject, each
      # version's as passes and as fails (its interval can widen either way). "worst_case_outcome" is what that
      # says; a verdict that differs from it rests on its missing trials
      # ({missing_problem}).
      #
      # @param current [String] condition id of the current version
      # @param candidate [String] condition id of the candidate
      # @param min_gain [Float] the minimum worthwhile gain, declared before the run
      # @param alpha [Float]
      # @param rule [String] one of {RULES}
      # @return [Hash]
      def verdict(current:, candidate:, min_gain:, alpha: 0.05, rule: "default")
        @rule = rule
        observed = compare(current, candidate, min_gain, alpha)
        missing = @planned.sum { |t| @missing[t][current] + @missing[t][candidate] }
        return observed if missing.zero?

        observed.merge("missing" => missing, "worst_case_outcome" => worst_case(observed["outcome"], current, candidate, min_gain, alpha))
      end

      # The one rule for a verdict with missing trials: the runner's summary
      # and the ledger's own derivation both use it
      # @param verdict [Hash] {#verdict}'s result
      # @return [String, nil] why its outcome can't stand; nil when it can
      def self.missing_problem(verdict)
        return nil unless verdict["missing"] && verdict["worst_case_outcome"] != verdict["outcome"]

        "its outcome (#{verdict["outcome"]}) doesn't survive its #{verdict["missing"]} missing trial#{"s" if verdict["missing"] > 1} " \
          "(no answer, or no score): at worst it is #{verdict["worst_case_outcome"]}"
      end

      # An interval of zero width (every task gave the same difference, as
      # at a ceiling or floor) says nothing about the gain, so it can't
      # reject one (#168).
      #
      # These rules are rules of proof, an outside item (ADR-027): they are
      # fixed in the matrix before the run, and nothing in the runtime
      # changes them.
      #
      # @param mean [Float] the mean gain
      # @param upper [Float, nil] the interval's upper end
      # @param p [Float] two-sided p-value
      # @param min_gain [Float]
      # @param alpha [Float]
      # @param rule [String] one of {RULES}
      # @return [String] promote, reject or inconclusive
      def self.decide(mean, upper, p, min_gain, alpha, rule = "default")
        if rule == "significant"
          return "inconclusive" if p > alpha || mean.zero?

          return mean.positive? ? "promote" : "reject"
        end

        informative = upper && (upper - mean).abs > 1e-12
        if p <= alpha && mean >= min_gain
          "promote"
        elsif harm?(mean, p, alpha) || (informative && upper < min_gain)
          "reject"
        else
          "inconclusive"
        end
      end

      # The one rule for a reject for significant harm (as opposed to one
      # for falling short of min_gain): {decide} and the runner's bounds
      # both use it
      # @param mean [Float]
      # @param p [Float]
      # @param alpha [Float]
      # @return [Boolean]
      def self.harm?(mean, p, alpha)
        p <= alpha && mean.negative?
      end

      # The SE of a mean over tasks that come in groups: each source's total
      # deviation is one observation
      # @param groups [Array<Array<Float>>] the differences, per source
      # @param mean [Float] over every task
      # @return [Float, nil] nil for a single source
      def self.grouped_se(groups, mean)
        return nil if groups.size < 2

        squares = groups.sum { |values| values.sum { |v| v - mean }**2 }
        Math.sqrt(squares * groups.size / (groups.size - 1)) / groups.sum(&:size)
      end

      # Exact two-sided McNemar test on the discordant pairs
      # @param b [Integer] tasks the current version passed and the candidate failed
      # @param c [Integer] tasks the candidate passed and the current version failed
      # @return [Float]
      def self.mcnemar(b, c)
        n = b + c
        return 1.0 if n.zero?

        tail = (0..[b, c].min).sum { |k| binomial(n, k) }
        [1.0, Rational(2 * tail, 2**n).to_f].min
      end

      # @return [Integer] n choose k
      def self.binomial(n, k)
        (1..k).reduce(1) { |acc, i| acc * (n - k + i) / i }
      end

      # @param values [Array<Float>]
      # @return [Float, nil] the sample SD; nil for fewer than two values
      def self.sd(values)
        return nil if values.size < 2

        mean = values.sum / values.size
        Math.sqrt(values.sum { |v| (v - mean)**2 } / (values.size - 1))
      end

      # @return [Float, nil] Pearson correlation; nil when either side is constant
      def self.correlation(xs, ys)
        return nil if xs.size < 2

        mx = xs.sum / xs.size
        my = ys.sum / ys.size
        cov = xs.zip(ys).sum { |x, y| (x - mx) * (y - my) }
        vx = xs.sum { |x| (x - mx)**2 }
        vy = ys.sum { |y| (y - my)**2 }
        (vx.zero? || vy.zero?) ? nil : cov / Math.sqrt(vx * vy)
      end

      # Ordinary least squares by the normal equations
      # @param x [Array<Array<Float>>] rows of features
      # @param y [Array<Float>]
      # @return [Array<Float>, nil] coefficients; nil when x can't identify them
      def self.least_squares(x, y)
        k = x.first&.size.to_i
        return nil if k.zero? || x.size < k

        a = Array.new(k) { |i| Array.new(k) { |j| x.sum { |row| row[i] * row[j] } } + [x.zip(y).sum { |row, v| row[i] * v }] }
        k.times do |col|
          pivot = (col...k).max_by { |r| a[r][col].abs }
          return nil if a[pivot][col].abs < 1e-9

          a[col], a[pivot] = a[pivot], a[col]
          (0...k).each do |r|
            next if r == col

            factor = a[r][col] / a[col][col]
            a[r] = a[r].zip(a[col]).map { |v, p| v - factor * p }
          end
        end
        (0...k).map { |i| a[i][k] / a[i][i] }
      end

      private

      def worst_case(outcome, current, candidate, min_gain, alpha)
        case outcome
        when "promote" then compare(current, candidate, min_gain, alpha, {current => 1, candidate => 0})["outcome"]
        when "reject"
          [0, 1].product([0, 1]).map { |a, b| compare(current, candidate, min_gain, alpha, {current => a, candidate => b})["outcome"] }
            .find { |other| other != outcome } || outcome
        else outcome
        end
      end

      # A task's [passes, runs] for a condition. With imputed, its missing
      # runs count too, each as that many passes
      def cell(task, condition, imputed)
        passes, runs = @counts.key?(task) ? @counts[task][condition] : [0, 0]
        return [passes, runs] unless imputed

        lost = @missing[task][condition]
        [passes + lost * imputed[condition], runs + lost]
      end

      def compare(current, candidate, min_gain, alpha, imputed = nil)
        ran = @planned.map { |t| [cell(t, current, imputed), cell(t, candidate, imputed), @sources[t]] }.select { |a, b, _| a[1].positive? && b[1].positive? }
        cells = ran.map { |a, b, _| [a, b] }
        a = cells.map { |c, _| ratio(*c) }
        b = cells.map { |_, c| ratio(*c) }
        d = b.zip(a).map { |x, y| x - y }
        return {"tasks" => 0, "outcome" => "inconclusive", "reason" => "no task ran both versions"} if d.empty?

        mean = d.sum / d.size
        sd = Statistics.sd(d)
        groups = d.zip(ran).group_by { |_, (_, _, source)| source }.values.map { |members| members.map(&:first) }
        grouped = groups.size < d.size
        se = grouped ? Statistics.grouped_se(groups, mean) : sd && sd / Math.sqrt(d.size)
        test, p = if grouped
          ["sign-flip permutation by source", sign_flip(groups.map(&:sum))]
        elsif cells.all? { |x, y| x[1] == 1 && y[1] == 1 }
          ["exact McNemar", Statistics.mcnemar(d.count { |x| x.negative? }, d.count(&:positive?))]
        else
          ["sign-flip permutation", sign_flip(d)]
        end
        low, high = se ? [mean - 1.96 * se, mean + 1.96 * se] : [nil, nil]
        {"tasks" => d.size, "sources" => groups.size, "current" => current, "candidate" => candidate, "mean_difference" => mean,
         "sd" => sd, "se" => se, "ci" => [low, high], "test" => test, "p_value" => p,
         "difficulty_correlation" => Statistics.correlation(a, b),
         "tasks_needed" => sd ? [0.05, 0.10, 0.20].to_h { |g| [g.to_s, Power.tasks_needed(sd, g)] } : nil,
         "min_gain" => min_gain, "reaches_min_gain" => mean >= min_gain, "alpha" => alpha, "rule" => @rule,
         "outcome" => Statistics.decide(mean, high, p, min_gain, alpha, @rule)}
      end

      def interactions
        @factors.combination(2).flat_map do |f, g|
          f.level_names.drop(1).product(g.level_names.drop(1)).map do |fl, gl|
            cells = [[fl, gl], [fl, g.level_names.first], [f.level_names.first, gl], [f.level_names.first, g.level_names.first]]
              .map { |a, b| ids(f.name => a, g.name => b) }
            {"factors" => [f.name, g.name], "levels" => [fl, gl],
             "points" => estimate { |agg| contrast(cells.map { |c| rate(agg, c) }) },
             "log_odds" => estimate { |agg| contrast(cells.map { |c| logit(agg, c) }) }}
          end
        end
      end

      # @return [Hash] "estimate" on all tasks and "ci" over the resamples
      def estimate(&stat)
        {"estimate" => stat.call(aggregate(@tasks)), "ci" => interval(&stat)}
      end

      def interval
        values = @resamples.filter_map { |sample| yield aggregate(sample) }.sort
        return [nil, nil] if values.empty?

        [quantile(values, 0.025), quantile(values, 0.975)]
      end

      def quantile(sorted, q)
        position = (sorted.size - 1) * q
        low = sorted[position.floor]
        high = sorted[position.ceil]
        low + (high - low) * (position - position.floor)
      end

      # condition id => [passes, runs], summed over the (resampled) tasks
      def aggregate(tasks)
        totals = Hash.new { |h, k| h[k] = [0, 0] }
        tasks.each do |t|
          @counts[t].each do |cid, (passes, runs)|
            totals[cid][0] += passes
            totals[cid][1] += runs
          end
        end
        totals
      end

      def ids(levels)
        @conditions.select { |c| levels.all? { |f, l| c.levels[f] == l } }.map(&:id)
      end

      def pooled(agg, cids)
        cids.map { |cid| agg.key?(cid) ? agg[cid] : [0, 0] }.reduce([0, 0]) { |(p, n), (x, m)| [p + x, n + m] }
      end

      def rate(agg, cids)
        ratio(*pooled(agg, cids))
      end

      def logit(agg, cids)
        passes, runs = pooled(agg, cids)
        return nil if runs.zero?

        Math.log((passes + 0.5) / (runs - passes + 0.5))
      end

      def ratio(passes, runs)
        runs.to_i.zero? ? nil : passes.to_f / runs
      end

      def diff(a, b)
        (a.nil? || b.nil?) ? nil : a - b
      end

      def contrast(values)
        return nil if values.any?(&:nil?)

        values[0] - values[1] - values[2] + values[3]
      end

      def sign_flip(d)
        observed = d.sum.abs - 1e-12
        if d.size <= EXACT_LIMIT
          hits = [-1, 1].repeated_permutation(d.size).count { |signs| d.zip(signs).sum { |x, s| x * s }.abs >= observed }
          hits.to_f / 2**d.size
        else
          random = Random.new(@seed)
          hits = PERMUTATIONS.times.count { d.sum { |x| random.rand(2).zero? ? x : -x }.abs >= observed }
          (hits + 1.0) / (PERMUTATIONS + 1)
        end
      end

      def dominant_factor
        main = effects["main"].select { |e| e["points"]["estimate"] }
        best = main.max_by { |e| e["points"]["estimate"].abs }
        best && @factors.find { |f| f.name == best["factor"] }
      end

      # Root mean squared error of each condition's rate predicted from the others
      def loao(factors, pairs: false)
        rows = @conditions.filter_map do |c|
          r = rate(aggregate(@tasks), [c.id])
          r && [features(c, factors, pairs), r]
        end
        errors = rows.each_index.map do |i|
          train = rows.reject.with_index { |_, j| j == i }
          beta = Statistics.least_squares(train.map(&:first), train.map(&:last))
          return nil unless beta

          rows[i][0].zip(beta).sum { |x, b| x * b } - rows[i][1]
        end
        errors.empty? ? nil : Math.sqrt(errors.sum { |e| e**2 } / errors.size)
      end

      def features(condition, factors, pairs)
        dummies = factors.map { |f| f.level_names.drop(1).map { |l| (condition.levels[f.name] == l) ? 1.0 : 0.0 } }
        row = [1.0] + dummies.flatten
        row += dummies.combination(2).flat_map { |a, b| a.product(b).map { |x, y| x * y } } if pairs
        row
      end
    end
  end
end
