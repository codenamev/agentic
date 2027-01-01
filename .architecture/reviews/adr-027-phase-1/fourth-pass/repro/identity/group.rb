src = File.read("#{__dir__}/mut.rb"); eval(src[/^M = \[.*?^\]/m])
dir="#{__dir__}/#{ARGV[0]}"; names=ARGV[1..]
M.each { |n,f,a,b| next unless names.any? { |x| n.include?(x) }; p=File.join(dir,"lib/agentic",f); s=File.read(p); abort n unless s.scan(a).size==1; File.write(p,s.sub(a){b}); puts "applied #{n}" }
