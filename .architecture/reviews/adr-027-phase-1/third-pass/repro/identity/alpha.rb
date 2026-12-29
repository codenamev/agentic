require "agentic"
m = {"name" => "m", "factors" => [{"name" => "p", "levels" => ["a", "b"]}], "design" => {"type" => "verdict"}, "decision" => {"alpha" => 0.9, "min_gain" => 0.0}}
begin
  x = Agentic::Trials::Matrix.new(m); p accepted_decision: x.decision
rescue => e
  p refused: e.message[0,200]
end
Agentic.configure { |c| c.judges = [{"version" => nil}] }; p nil_version_entry_listed_for_any_judge: Agentic.configuration.judge_listed?({"version" => nil, "name" => "anything"})
