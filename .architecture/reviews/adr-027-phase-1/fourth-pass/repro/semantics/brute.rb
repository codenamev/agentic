$:.unshift "lib"; require "agentic"; require "agentic/trials/statistics" rescue nil
S=Agentic::Trials::Statistics; C=Agentic::Trials::Design::Condition
CONDS=%w[a b].map{|i| C.new(id:i,levels:{})}
def v(recs,mg,al=0.05) = S.new(recs,conditions:CONDS,factors:[],seed:7,resamples:0).verdict(current:"a",candidate:"b",min_gain:mg,alpha:al)
seed=(ARGV[0]||1).to_i; big=ARGV[1]=="big"; R=Random.new(seed); t0=Time.now
stat=Hash.new(0); ex=Hash.new{|h,k|h[k]=[]}
while Time.now-t0<50
  n= big ? R.rand(30..45) : R.rand(4..9); reps=R.rand(1..3); mg=[0.05,0.1,0.2][R.rand(3)]
  al = big ? 0.05 : [0.05,0.3][R.rand(2)]
  base=R.rand; gain=big ? [0,0,0.02,-0.2,0.4,-0.5][R.rand(6)] : R.rand*2-1
  base=[0.02,0.5,0.95,base][R.rand(4)]
  recs=[]
  n.times{|t| %w[a b].each{|c| reps.times{ p=(c=="a" ? base : base+gain); recs << {"task_id"=>"t%02d"%t,"condition_id"=>c,"passed"=>R.rand<p}}}}
  m=R.rand(1..(big ? 4 : 4)); idx=recs.each_index.to_a.sample(m,random:R)
  idx.each{|i| recs[i]=recs[i].merge("errored"=>true,"passed"=>false)}
  o=v(recs,mg,al); next if o["outcome"]=="inconclusive"
  stands=S.missing_problem(o).nil?
  outs=[0,1].repeated_permutation(m).map{|bits| q=recs.dup; idx.zip(bits){|i,b| q[i]=recs[i].reject{|k,_|k=="errored"}.merge("passed"=>b==1)}; v(q,mg,al)["outcome"]}
  holds=outs.all?(o["outcome"])
  stat[[o["outcome"],reps==1 ? "1rep":"reps",stands ? "stands":"refused", holds ? "holds":"breaks"]]+=1
  if stands && !holds
    ex[[o["outcome"],outs.uniq.sort]] << {n:n,reps:reps,mg:mg,al:al,m:m,obs:o.slice("mean_difference","ci","p_value"),outs:outs.tally,recs:recs}
  end
end
stat.sort.each{|k,c| puts "#{k.join(" ")}: #{c}"}
ex.each{|k,l| e=l.min_by{|x|[x[:n],x[:reps]]}; puts "BREAK #{k} x#{l.size}: #{e.except(:recs)}"
 g=e[:recs].group_by{|r|r["task_id"]}.map{|t,rs| rs.group_by{|r|r["condition_id"]}.map{|c,q| q.map{|r| r["errored"] ? "?" : (r["passed"] ? 1:0)}.join}.join("/")}; puts "   "+g.tally.inspect }
