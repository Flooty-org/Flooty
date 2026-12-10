# addAgentDeps.jl — add HTTP + JSON to the Flooty dev project
# (Ollama HTTP client needs both; JSON for defensive action parsing).
using Pkg
Pkg.activate("/Users/arhik/.julia/dev/Flooty")
Pkg.add("HTTP")
Pkg.add("JSON")
println("DEPS_UPDATED")
