# name, file, from, to
M = [
["breaker: pauses count again","composition_ledger.rb","recent.reject { |t| Outcome.pause?(t[\"error_type\"]) }.reverse","recent.reverse"],
["breaker: no cooldown","composition_ledger.rb","return nil if latest && Time.now - latest > configuration.breaker_cooldown","nil"],
["breaker: fold order","composition_ledger.rb","ordered = trials.each_with_index.sort_by { |t, index| [t[\"at\"] || t[\"recorded_at\"] || \"\", t[\"recorded_at\"] || \"\", index] }.map(&:first)","ordered = trials"],
["in_force: later disagreement ignored","composition_ledger.rb","verdict if later.all? { |v| v.outcome == \"promote\" }","verdict"],
["in_force: only the last later verdict decides","composition_ledger.rb","verdict if later.all? { |v| v.outcome == \"promote\" }","verdict if later.empty? || later.last.outcome == \"promote\""],
["registration: pre-registered guard off","composition_ledger.rb","return nil if held && held[\"run_id\"].nil? # it","nil # it"],
["registration: composition not compared","composition_ledger.rb","unless scheduled && scheduled[\"composition_id\"] == composition_id && scheduled","unless scheduled && scheduled"],
["registration: signature not compared","composition_ledger.rb"," && scheduled[\"signature\"] == attempt.build[:signature]",""],
["judge_verdict: closed run still judges","composition_ledger.rb","return nil if data[\"runs\"][run_id][\"closed_at\"] && data","return nil if false && data"],
["judge_verdict: run id not compared","composition_ledger.rb","verdict if verdict && verdict[:run_id] == run_id","verdict"],
["ledger: missing trials not re-tested","composition_ledger.rb","[Trials::Statistics.missing_problem(derived), few].compact","[few].compact"],
["ledger: max_errors not enforced","composition_ledger.rb","problems.concat(error_problems(held, stored[\"decision_rule\"].to_h[\"max_errors\"].to_f))","nil"],
["runner: missing trials not re-tested","trials/runner.rb","invalidate!(result[\"verdict\"], Statistics.missing_problem(result[\"verdict\"]))","nil"],
["ledger: min_tasks on actual tasks","composition_ledger.rb","if derived[\"tasks\"] + derived[\"missing\"].to_i < fewest","if false"],
["limits: validity days","composition_ledger.rb","problems.concat(configuration.proof_limits.validity_problems(time(verdict.validity[\"expires_at\"])))","nil"],
["limits: max_truncation floor","proof_limits.rb","over(\"max_truncation\", rule[\"max_truncation\"], max_truncation)","nil"],
["judge: old contract passes","trials/judge.rb","return unscored(OLD_CONTRACT) if finished.status.zero? && prints_no_pass?(finished.stdout)","nil"],
["judge: written pass then crash counts","trials/judge.rb","if parsed[\"passed\"] && finished.status != 0","if false"],
["errors: untyped 2xx not network","ruby_llm_error_map.rb","return :network if (200..299).cover?(status) # an","return :unknown if (200..299).cover?(status) # an"],
["errors: retry layer loses environment","retry_handler.rb",", environment: EnvironmentalCause.of(e)}","}"],
["errors: client loses of_reply","llm_client.rb"," || EnvironmentalCause.of_reply(e)",""],
["agent: refusal loses type","agent.rb","raise response.refusal_error if response.respond_to?(:refusal_error)","nil if response.respond_to?(:refusal_error)"],
["approved candidate: id not re-checked","evidence_composition_strategy.rb","rebuilt if rebuilt.id == verdict.candidate","rebuilt"],
["provider: stored agent bypasses approval","assembling_agent_provider.rb","unless choice.composition.id == strategy.choose(requirements, engine.registry).composition.id","unless true"],
["identity: installed? any dir under gem path","content_identity.rb","File.join(File.expand_path(home), \"gems\")","File.expand_path(home)"],
["identity: git gem = installed","content_identity.rb","if spec.name != \"agentic\" && installed?(dir)","if spec.name != \"agentic\""],
["identity: only innermost scope","content_identity.rb","([mod] + nesting + [Object]).uniq","[mod, Object].uniq"],
["identity: bare names followed as calls","content_identity.rb","[a-z_]\\w*[?!]?(?=\\()/","[a-z_]\\w*[?!]?/"],
["identity: definitions dropped","content_identity.rb","\"definitions\" => @definitions.uniq.sort_by(&:to_s), ",""],
["runner: dead run stays open","trials/runner.rb","close_run # a run that died leaves none of its trial ids open","nil"],
["cli: workspace over trials/ allowed","cli.rb","trials = File.expand_path(\"trials\") if Dir.glob(\"trials/*/manifest.json\").any?","trials = nil"],
["journal: library path not checked","execution_journal.rb","          refuse_records_in_workspace!(task, ledger)\n",""],
["plan_problems: runs scheduled under another plan","composition_ledger.rb","return problems << \"\#{other} of its trials weren't scheduled under its plan\" if held.empty? || other.positive?","nil"],
["reset_breaker: also covers future errors? drops covered filter","composition_ledger.rb","breaker(ordered.reject { |t| covered[t[\"id\"]] })","breaker(ordered)"],
]
slot = Integer(ARGV[0]); dir = "#{__dir__}/m#{slot}"; specs = %w[spec/regression/adr_027_third_pass_spec.rb]
wide = %w[spec/regression/adr_027_second_pass_spec.rb spec/regression/adr_027_review_spec.rb spec/agentic/composition_ledger_spec.rb spec/agentic/evidence_composition_strategy_spec.rb spec/agentic/content_identity_spec.rb spec/agentic/trials spec/agentic/assembling_agent_provider_spec.rb spec/integration/assembly_loop_spec.rb spec/agentic/cli_spec.rb].select { File.exist?("#{dir}/#{_1}") }
run = ->(s) { o = Dir.chdir(dir) { `rtk proxy bundle exec rspec --format progress --no-color #{s.join(" ")} < /dev/null 2>&1` }; [o[/\d+ examples?, \d+ failures?.*/] || "NO SUMMARY", o.scan(/^rspec \S+ # (.*)$/).flatten.map { _1.sub("ADR-027 Phase 1, third review pass ","")[0,95] }] }
M.each_with_index do |(name, file, from, to), i|
  next unless i % 4 == slot - 1
  path = "#{dir}/lib/agentic/#{file}"; src = File.read(path)
  n = src.scan(from).size
  (puts "#{name} | PATTERN x#{n}"; next) unless n == 1
  begin
    File.write(path, src.sub(from) { to })
    r, f = run.(specs)
    if f.empty? then r2, f2 = run.(wide); puts "#{name} | THIRD-PASS SPEC SURVIVES (#{r}) | other specs: #{r2} #{f2.first(2)}"
    else puts "#{name} | caught #{r} | #{f.first(2)}" end
  ensure File.write(path, src) end
  $stdout.flush
end
