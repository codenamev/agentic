src0 = File.read("/private/tmp/claude-501/s/898289451862/scratchpad/r4/identity/r4fix/mut.rb"); eval(src0[/^M = \[.*?^\]/m])
M.reject! { |m| ["breaker: no cooldown", "breaker: fold order", "errors: client loses of_reply", "reset_breaker: also covers future errors? drops covered filter", "in_force: only the last later verdict decides"].include?(m[0]) }
L = "composition_ledger.rb"; I = "content_identity.rb"; R = "trials/runner.rb"
M.concat([
["breaker: no cooldown", L, "return nil if Time.now - attempted_at(streak.first) > configuration.breaker_cooldown", "nil"],
["breaker: fold order", L, "sort_by { |t, index| [attempted_at(t), index] }", "sort_by { |t, index| index }"],
["breaker: trials count", L, " || t[\"chosen_by\"] == \"trial\" }", " }"],
["breaker: future date trusted", L, "[time(trial[\"at\"]) || received, received].min", "time(trial[\"at\"]) || received"],
["last_model from failures", L, " && (t[\"completed\"] || t[\"truncated\"]) }", " }"],
["promotion: older approval returns", L, "approvals.last && in_force(approvals.last, now)", "approvals.reverse.filter_map { |a| in_force(a, now) }.first"],
["approve accepts unplaceable parts", L, "unless placed.empty?", "if false"],
["ledger: unscored not missing", L, "trial[\"errored\"] || (trial[\"completed\"]", "trial[\"errored\"] || (false && trial[\"completed\"]"],
["finish reasons not checked", "trials/subject.rb", "!output.nil? && Subject::ANSWERED.include?(finish_reason)", "!output.nil?"],
["gemini block", "chat_turn.rb", "return \"prompt_blocked\" if", "nil if"],
["request hash without model", "trials/subject.rb", "\"model\" => @model, ", ""],
["identity not from the agent", "assembling_agent_provider.rb", "composition.with_instructions(told)", "composition"],
["tools not in identity", "assembling_agent_provider.rb", ", tools: Agentic.configuration.tools)", ")"],
["backstory again", "agent_assembly_engine.rb", "a.instructions = task.agent_spec.instructions", "a.backstory = task.agent_spec.instructions"],
["judge: group not killed", "trials/judge.rb", "            kill_group(thread.pid)\n", ""],
["runner: unscored not missing", R, "outcome[\"errored\"] || (outcome[\"completed\"] && verdict[\"passed\"].nil?)", "outcome[\"errored\"]"],
["runner: changed model", R, "changed_models(records, conditions).each", "[].each"],
["suite copies", "trials/suite.rb", "select { |same| same.size > 1 }", "select { |same| false }"],
["reject one way only", "trials/statistics.rb", "[0, 1].product([0, 1])", "[[0, 1]]"],
["identity: constant's file unread", I, "        file(path, name.include?(\"::\")", "        @x ||= (name.include?(\"::\")"],
["identity: values of any file", I, "if @home.include?(File.expand_path(path)) && steady?(value)", "if steady?(value)"],
["identity: unfrozen containers", I, "when Hash then value.frozen? && depth", "when Hash then depth"],
["identity: no values", I, "if @home.include?(File.expand_path(path)) && steady?(value)", "if false"],
["identity: definitions of all", I, "return unless owner.nil? || @own.include?(owner)", "nil"],
["registry: unidentifiable", "agent_capability_registry.rb", "if implementation.is_a?(Proc) && !ContentIdentity", "if false && !ContentIdentity"],
["journal: store unchecked", "execution_journal.rb", "\"agent store\" => Agentic.configuration.agent_store_path", "\"agent store\" => nil"]])
k, of = ARGV.map(&:to_i); dir = "/private/tmp/claude-501/s/898289451862/scratchpad/r4/mut#{k}"
FAST = %w[spec/regression/adr_027_fourth_pass_spec.rb spec/agentic/content_identity_spec.rb]
WIDE = %w[spec/regression/adr_027_second_pass_spec.rb spec/regression/adr_027_review_spec.rb spec/agentic/composition_ledger_spec.rb spec/agentic/evidence_composition_strategy_spec.rb spec/agentic/trials spec/agentic/assembling_agent_provider_spec.rb spec/agentic/agent_assembly_engine_spec.rb]
run = ->(s) { Dir.chdir(dir) { `rtk proxy bundle exec rspec --fail-fast --format progress --no-color #{s.join(" ")} < /dev/null 2>&1` }[/\d+ examples?, (\d+) failures?/, 1] }
M.each_with_index do |(name, file, from, to), i|
  next unless i % of == k
  path = "#{dir}/lib/agentic/#{file}"; src = File.read(path)
  (puts "?? #{name} PATTERN x#{src.scan(from).size}"; $stdout.flush; next) unless src.scan(from).size == 1
  File.write(path, src.sub(from) { to })
  hit = {"fourth" => FAST, "third" => %w[spec/regression/adr_027_third_pass_spec.rb], "older" => WIDE}.find { |_, s| (n = run.(s)).nil? || n.to_i > 0 }
  puts "#{hit ? "ok " : "!! SURVIVES"} #{name} (#{hit&.first})"; $stdout.flush
  File.write(path, src)
end
