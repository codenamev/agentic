# frozen_string_literal: true

module Agentic
  module Trials
    # Minimum detectable effects, computed before any live run (ADR-026
    # point 2, #154, #155). Two-sided 5% test at 80% power; z = 1.96 + 0.84.
    #
    # Factorial designs treat runs as independent, at baseline pass rate p
    # over N runs in all. A factor with L levels compares two levels of N/L
    # runs each; a pairwise interaction is a difference of differences over
    # four cells of N/(L1*L2) runs:
    #
    #   main        = z * sqrt(2 * L * p(1-p) / N)          (2 levels: z * 2 * sqrt(p(1-p)/N))
    #   interaction = z * sqrt(4 * L1 * L2 * p(1-p) / N)    (2x2: z * 4 * sqrt(p(1-p)/N))
    #
    # At p = 0.5 a 5-point main effect needs about 3,140 runs and a 5-point
    # interaction about 12,560, the figures in ADR-026 and #156.
    #
    # Verdicts use the planning formula from #155, with s the SD of the
    # per-task pass-rate differences:
    #
    #   tasks needed = 7.85 * s^2 / gain^2 * 1.33,  so  MDE = sqrt(7.85 * 1.33 * s^2 / tasks)
    module Power
      # z(0.975) + z(0.80)
      Z = 1.959964 + 0.841621

      # The planning constant of #155: 7.85 * 1.33
      VERDICT_FACTOR = 7.85 * 1.33

      module_function

      # @param matrix [Matrix]
      # @param conditions [Array<Design::Condition>]
      # @param tasks [Integer] tasks per condition
      # @param repetitions [Integer]
      # @return [Hash] "runs", "main", "interaction" (nil when not estimable),
      #   "effect_of_interest", "underpowered" and "reasons"
      def check(matrix, conditions:, tasks:, repetitions:)
        runs = conditions.size * tasks * repetitions
        report = if matrix.verdict?
          verdict(tasks: tasks, sd: matrix.difference_sd).merge("runs" => runs,
            "difference_sd_source" => matrix.difference_sd_declared? ? "declared" : "planning value (no pilot)")
        elsif matrix.design_type == "leave_one_out"
          {"runs" => runs, "main" => contrast(runs, conditions.size, matrix.baseline_pass_rate), "interaction" => nil}
        else
          factorial(matrix.factors.map { |f| f.levels.size }, runs: runs, baseline: matrix.baseline_pass_rate)
        end
        judge(report, matrix.effect_of_interest)
      end

      # @param levels [Array<Integer>] levels per factor
      # @param runs [Integer] total runs
      # @param baseline [Float] the assumed pass rate
      # @return [Hash] "runs", "main" and "interaction" (worst factor, worst pair)
      def factorial(levels, runs:, baseline:)
        variance = baseline * (1 - baseline)
        main = levels.map { |l| Z * Math.sqrt(2.0 * l * variance / runs) }.max
        pairs = levels.combination(2).map { |a, b| Z * Math.sqrt(4.0 * a * b * variance / runs) }
        {"runs" => runs, "main" => main, "interaction" => pairs.max}
      end

      # @param tasks [Integer]
      # @param sd [Float] SD of the per-task differences
      # @return [Hash] "tasks", "difference_sd", "main" (the MDE) and
      #   "tasks_needed" for 5, 10 and 20 points
      def verdict(tasks:, sd:)
        {"tasks" => tasks, "difference_sd" => sd, "main" => Math.sqrt(VERDICT_FACTOR * sd**2 / tasks), "interaction" => nil,
         "tasks_needed" => [0.05, 0.10, 0.20].to_h { |gain| [gain.to_s, tasks_needed(sd, gain)] }}
      end

      # @param sd [Float] SD of the per-task differences
      # @param gain [Float] the minimum gain to detect
      # @return [Integer] tasks = 7.85 * s^2 / gain^2 * 1.33, rounded up
      def tasks_needed(sd, gain)
        (VERDICT_FACTOR * sd**2 / gain**2).ceil
      end

      # Two conditions of runs / conditions each
      def contrast(runs, conditions, baseline)
        Z * Math.sqrt(2.0 * baseline * (1 - baseline) * conditions / runs)
      end

      def judge(report, effect)
        reasons = []
        if effect["main"].nil?
          reasons << "no effect of interest declared (effect_of_interest or decision.min_gain)"
        elsif report["main"] > effect["main"]
          reasons << format("the smallest detectable main effect is %.1f points, larger than the declared %.1f",
            report["main"] * 100, effect["main"] * 100)
        end
        if effect["interaction"] && (report["interaction"].nil? || report["interaction"] > effect["interaction"])
          detail = report["interaction"] ? format("%.1f points", report["interaction"] * 100) : "not estimable"
          reasons << format("the smallest detectable interaction is %s, larger than the declared %.1f",
            detail, effect["interaction"] * 100)
        end
        report.merge("effect_of_interest" => effect, "underpowered" => !reasons.empty?, "reasons" => reasons)
      end
    end
  end
end
