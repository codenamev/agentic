$:.unshift "lib"; require "agentic"; require "tmpdir"; require "ruby_llm"
Agentic.logger.level = Logger::ERROR rescue nil
C=Agentic::Composition
def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
def comp(m)= C.new(model: m, provider: "openai", host: "h", capabilities: [{name:"summarize",version:"1.0.0",sha256:"a"*64}], settings: {"temperature"=>0.7})
def state(dir,id,run,c,task,passed)
  j=Agentic::ExecutionJournal.new(path: File.join(dir,"#{id}.jsonl"))
  j.record(:agent_built, task_id:id, composition:c.to_h, composition_id:c.id, signature:"w:s", chosen_by:"trial", reason:"x")
  j.record(:task_succeeded, id:id, task_id:id, description:task, output:"x"*500, completed:true, finish_reason:"stop", model:c.model, total_tokens:12)
  j.record(:trial_record, record:{trial_id:id, run_id:run, task_id:task, scored:true, passed:passed})
  j.record(:plan_completed, plan_id:id, status:"completed")
  Agentic::ExecutionJournal.replay(path:j.path)
end
a,b=comp("a"),comp("b")
[0,10_000].each do |pre|
  Dir.mktmpdir do |d|
    l=Agentic::CompositionLedger.new(path: File.join(d,"ledger.json"))
    if pre>0
      l.reset!
      data=l.to_h; [a,b].each{|c| data["compositions"][c.id]=JSON.parse(JSON.generate(c.to_h))}
      pre.times{|i| c=[a,b][i%2]; data["trials"]["old-%05d"%i]={"completed"=>true,"truncated"=>false,"declined"=>false,"errored"=>false,"passed"=>i%3!=0,"failed"=>i%3==0,"finish_reason"=>"stop","verdict_source"=>"trial judge","id"=>"old-%05d"%i,"plan_id"=>"old-%05d"%i,"task_id"=>"old-%05d"%i,"attempt"=>1,"signature"=>"w:s","composition_id"=>c.id,"run_id"=>"old","case"=>"t#{i}","chosen_by"=>"trial","parts_mismatch"=>false,"model"=>"a","tokens"=>12,"started_at"=>"2026-12-01T00:00:00.000Z","at"=>"2026-12-01T00:00:01.000Z","journal"=>"/x/y/trials/old-%05d.jsonl"%i,"recorded_at"=>"2026-12-01T00:00:02.000Z"}}
      File.write(l.path, JSON.pretty_generate(data))
    end
    n=640; run="r1"
    plan=Agentic::AnalysisPlan.new(comparison:{},min_gain:0.1,decision_rule:{"min_gain"=>0.1,"alpha"=>0.05,"max_errors"=>0.05,"max_truncation"=>0.0},stopping_rule:"f",sample_size:{"tasks"=>320,"repetitions"=>1,"seed"=>7,"verdict_trials"=>640,"underpowered"=>false})
    l.record_plan(plan)
    sched=(0...n).map{|i| ["r1-t%05d"%(i+1),[a,b][i%2],"t%03d"%(i/2)]}
    l.register_run(run,plan:plan,trials:sched.to_h{|id,c,t|[id,{"composition_id"=>c.id,"signature"=>"w:s","case"=>t}]})
    states=sched.each_with_index.map{|(id,c,t),i| state(d,id,run,c,t,i.odd? || i%4==0)}
    ts=states.map{|s| t0=now; l.fold(s); now-t0}
    t0=now; l.close_run(run); tc=now-t0
    v=Agentic::Verdict.new(plan:plan.reference,outcome:"promote",signature:"w:s",candidate:b.id,current:a.id,trials:sched.map(&:first),judge:{"version"=>"1"},validity:{"expires_at"=>(Time.now+86400).utc.iso8601},model:{"candidate"=>{"requested"=>"b"}})
    t0=now; r=l.record_verdict(v); tv=now-t0
    t0=now; l.lookup("w:s"); tl=now-t0
    puts "pre=#{pre}: 640 folds total #{ts.sum.round(1)}s; first #{(ts.first(20).sum/20*1000).round(1)}ms last #{(ts.last(20).sum/20*1000).round(1)}ms; close #{(tc*1000).round}ms verdict #{(tv*1000).round}ms (#{r.outcome} #{r.invalid_reasons}); lookup #{(tl*1000).round}ms; file #{(File.size(l.path)/1e6).round(1)}MB; bytes written ~#{(ts.size*File.size(l.path)/1e9).round(2)}GB"
  end
end
