# cwdCommandProbe.jl — only a COMPLETED `cd …` line updates the workspace root.
#
# Reported live: typing `cd .ju` created a workspace folder per keystroke
# (.ju, .jul, .juli …). The monitor read the partially typed command line out of
# the terminal tail. cwdPathFromTail now ignores the trailing line when the tail
# does not end in a newline, so only a submitted command line can match.
#
# Run: julia --startup-file=no --project=. test/cwdCommandProbe.jl
using Flooty

failures = String[]
function check(name::String, ok::Bool, detail = "")
    shown = detail === "" || detail === nothing ? "" : string(detail)
    println(ok ? "PASS  " : "FAIL  ", name, isempty(shown) ? "" : "  [" * shown * "]")
    ok || push!(failures, name)
end

f = Flooty.cwdPathFromTail
D = "\$ "   # a shell prompt sigil, built without literal $ in source

# Partial current input line (no trailing newline) must be IGNORED.
check("a partially typed cd is ignored", f("user@host:~" * D * "cd .ju") == "",
      repr(f("user@host:~" * D * "cd .ju")))
check("a partially typed absolute cd is ignored", f("julia> cd /home/arhik/.jul") == "",
      repr(f("julia> cd /home/arhik/.jul")))

# A submitted line (followed by a newline) must be detected.
check("a completed cd is detected", f("user@host:~" * D * "cd /srv/app\n") == "/srv/app",
      repr(f("user@host:~" * D * "cd /srv/app\n")))
check("a completed cd with CRLF is detected", f("old line\n" * D * "cd /var/log\r\n") == "/var/log",
      repr(f("old line\n" * D * "cd /var/log\r\n")))
check("a lone trailing CR counts as submitted", f(D * "cd /opt/x\r") == "/opt/x",
      repr(f(D * "cd /opt/x\r")))

# The NEWEST completed cd wins; an older one is not resurrected by a partial tail.
check("the newest completed cd wins",
      f("~/a" * D * "cd /one\n~/b" * D * "cd /two\n~/b" * D * "cd /thr") == "/two",
      repr(f("~/a" * D * "cd /one\n~/b" * D * "cd /two\n~/b" * D * "cd /thr")))

# `cd -` and empty are not real targets.
check("cd - is ignored", f(D * "cd -\n") == "", repr(f(D * "cd -\n")))
check("empty tail yields no path", f("") == "", repr(f("")))

# A trailing prompt line after the command does not hide the command.
check("a trailing prompt line does not hide the cd",
      f(D * "cd /work\nuser@host:/work" * D) == "/work",
      repr(f(D * "cd /work\nuser@host:/work" * D)))

if isempty(failures)
    println("CWD_COMMAND_PROBE_OK")
else
    println("FAILED CHECKS: ", join(failures, ", "))
    exit(1)
end