# HANDOFF: Shadow model ↔ xterm alignment (A/B/C)

## Goal
Agent and human see the same viewport. Phases: A snapshot source, B shadow
fidelity, C renderer replacement.

## Repos touched (all committed)
- FlootyPTYLayer — shadow model, divergence probe, VT diff corpus, UI render coalescing
- Flooty — agent snapshot now reads `shadowTextFor(sess)` (was page report)
- FlootyStreams — OpenRouter provider (committed separately)
- FlootyCore — client-disconnect non-error classification (committed separately)

## DONE (A + B, committed)
A — Shadow model is the agent's source: `agentSnapshot` calls `shadowTextFor`
    first (server-side model fed the same PTY bytes), falling back to tail text.
    Page viewport report no longer races the agent's commands.
B — DECSET/DECRST (`?7`, `?25`, `?47/1047/1049`), BCE (erases fill current bg),
    DECOM origin mode, double-grid resize, alt screen save/restore.
    `scripts/vtDiffCorpus.txt` (40 sequences) matches `@xterm/headless`
    byte-for-byte (`scripts/vtDiffRun.sh`, NODE_PATH needed).
Probe: `test/divergenceProbe.jl` (headless-safe PASS), `test/shadowTerminalProbe.jl`
        (all PASS incl. alt/BCE/DECOM).

## KNOWN BLOCKED / NOT DONE
C — Replace xterm.js with a native canvas renderer driven by ShadowTerm.
    Requirements: visible window, verified painting + input/scrollback/selection.
    Cannot be done blind. Two paths below.

## Option 1 (Phase C): renderer flag
FLOOTY_SHADOW_RENDER=1 switches the paint path to a ShadowTerm-driven renderer,
xterm stays default until visual checks pass. Steps:
1. ShadowTerm exposes grid snapshots (`shadowLines(entry)`) to the page.
2. Page renders rows/cols on a <canvas> from a snapshot diff.
3. Keep xterm input path; only paint is swapped.
4. Verify by eye on zsh/vim/htop/less/broot. Flip to default later.
Risks: paint only — selection, scroll, clipboard, fonts are unverified.

## Option 2 (Phase C): builder-first
Before any renderer, extend ShadowTerm coverage with still-missing ops
(DECSTBM interplay with origin mode, DECSC/DECRC restore, DECSTR reset,
sixel/hyperlink/mouse stay ignored as today). Add tests that pin behavior.
Costs ~1-2 hrs headless; no visible change.

## OPTION 2 chosen
User interrupted Phase C question. No explicit choice recorded; the file
captures both for the next agent.

## Uncommitted work in tree (NOT MINE — do not commit/revert)
- FlootyPTYLayer/assets/index.html — glass/wallpaper rework
- FlootyPTYLayer/src/flootyWebUi.jl — settings persistence (flootySettingsLoad/Save)
Someone else is editing these in parallel.

## Verification state
- `julia --project=. test/shadowTerminalProbe.jl` PASS (all)
- `julia --project=. test/divergenceProbe.jl` DIVERGENCE_PROBE_OK
- `sh scripts/vtDiffRun.sh` VT_IDENTICAL (needs @xterm/headless via NODE_PATH)
- UI latency (`typingLatencyProbe.jl`) NOT measured headless; needs visible
  focused window.

## Key facts
- Shadow parse ~3 MiB/s; runs on its own task (enqueueShadow!/drainShadow!).
- Live push path (websocket frames) never blocked by shadow.
- page viewport report path is debounced 120 ms and is now only a fallback.

## Don't
- Don't commit `scripts/shadow.txt`, `scripts/xterm.txt` (artifacts; removed).
- Don't touch glass/wallpaper UI diffs or settings persistence.
- Don't switch agent snapshot back to the page report.
