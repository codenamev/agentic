require "agentic"; require "agentic/trials/runner" rescue nil
$n=0;$bad=0
Agentic::Trials::Runner.prepend(Module.new { def trial_record(*) = super.tap { |r| $n+=1; $bad+=1 if r["answered"] == r["errored"] } })
at_exit { warn "INVARIANT answered == !errored: #{$n} records, #{$bad} exceptions" }
