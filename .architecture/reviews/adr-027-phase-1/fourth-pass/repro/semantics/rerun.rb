$:.unshift "lib"; require "agentic"
S=Agentic::Trials::Statistics; C=Agentic::Trials::Design::Condition
CO=%w[a b].map{|i| C.new(id:i,levels:{})}; R=Random.new(3)
one=->{ rs=(1..40).flat_map{|t| %w[a b].map{|c| {"task_id"=>t,"condition_id"=>c,"passed"=>R.rand<0.5}}}; S.new(rs,conditions:CO,factors:[],seed:7,resamples:0).verdict(current:"a",candidate:"b",min_gain:0.1)["outcome"]=="promote"}
N=2000; h=[1,5,10,20].to_h{|k| [k,N.times.count{ k.times.any?{one.call}}.fdiv(N)]}; p h
