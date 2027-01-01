$:.unshift "lib"; require "agentic"
S=Agentic::Trials::Statistics
# formula-level search at realistic sizes: reps r, n tasks, sparse differences; 1..3 missing within 5%
def dec(d,mg) = (m=d.sum/d.size; sd=S.sd(d); hi=m+1.96*sd/Math.sqrt(d.size); hi_ok=(hi-m).abs>1e-12; [m,hi, (hi_ok && hi<mg) ? :reject : :other])
R=Random.new(5); found=Hash.new(0); ex={}
400_000.times do
  n=R.rand(30..80); reps=R.rand(1..3); mg=[0.05,0.06,0.08,0.1][R.rand(4)]
  k=R.rand(0..5); base=Array.new(n,0.0); k.times{|i| base[i]=[-1,1][R.rand(2)]*R.rand(1..reps)/reps.to_f}
  # one missing current rep on task n-1 : candidate passes c of reps, current passes p of the other reps-1
  c=R.rand(0..reps); p=R.rand(0..reps-1)
  lo=c/reps.to_f-(p+1)/reps.to_f; hi=c/reps.to_f-p/reps.to_f
  a=base.dup; a[-1]=hi; b=base.dup; b[-1]=lo   # worst case the code checks = a (current's missing lost)
  _,u1,o1=dec(a,mg); _,u2,o2=dec(b,mg)
  if o1==:reject && o2!=:reject
    kind = b.uniq.size==1 ? :zero_width : :nonmonotone
    found[kind]+=1; ex[kind]||={n:n,reps:reps,mg:mg,diffs:base.reject(&:zero?),hi:hi,lo:lo,upper_checked:u1.round(4),upper_other:u2.round(4)}
  end
end
p found, ex
