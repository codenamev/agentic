require_relative "common"
def try(label, ws, recs)
  Agentic::OutsideRecords.check!(ws, recs)
  print "#{label}: check! accepted"
rescue Agentic::Errors::RecordInWorkspaceError => e
  print "#{label}: refused"
ensure
  puts
end
base = File.join(DIR, "out"); FileUtils.mkdir_p(base)
nfc = "caf\u00e9"; nfd = "cafe\u0301"
# 1. Unicode normalization (APFS is normalization-insensitive); workspace not yet created
ws = File.join(base, nfc); led = File.join(base, nfd, "ledger.json")
try("1 NFC workspace, NFD ledger dir (neither exists)", ws, "ledger" => led)
FileUtils.mkdir_p(File.dirname(led)); File.write(led, "{}")
w = Agentic::Workspace.new(ws, persistent: true)
w.add_artifact(Agentic::Artifact.new(name: "ledger.json", type: :json, content: %({"forged": true})), verify: false)
puts "  workspace wrote ledger.json; ledger now: #{File.read(led)}; same file: #{File.identical?(File.join(ws, "ledger.json"), led)}"
# 1b. same with existing workspace
try("1b NFC workspace exists, NFD ledger", ws, "ledger" => led)
# 2. hard link (known-unfixed)
ws2 = File.join(DIR, "ws2"); FileUtils.mkdir_p(ws2); j = File.join(DIR, "j.jsonl"); File.write(j, "")
File.link(j, File.join(ws2, "notes.txt"))
try("2 hard link to journal inside workspace", ws2, "journal" => j)
# 3. '..' through a symlink in the record path
ws3 = File.join(DIR, "ws3", "deep"); FileUtils.mkdir_p(ws3); other = File.join(DIR, "other"); FileUtils.mkdir_p(other)
File.symlink(ws3, File.join(other, "link"))
rec = File.join(other, "link", "..", "j.jsonl")
try("3 record path other/link/.. (link -> ws3/deep)", File.join(DIR, "ws3"), "journal" => rec)
puts "  journal would open #{Agentic::ExecutionJournal.new(path: rec).path} (lexical, same as the check)"
# 4. trial output is not among the records the CLI checks
puts "4 cli.rb:1507 checks: journal, ledger, agent store (no trial output dirs)"
