# Implementation Pipeline

- Codex review pipeline (thorough PRD/implement): run `codex-spec-review` on
  the PRD after writing-specs, a HUMAN gate in normal interactive work;
  implement via the `Workflow` tool or a herdr implement phase; finish with
  `co-review` (Claude + Codex) at the branch gate -- the single second-model
  pass on code.
- Diagram gate for reviewing changes (the interactive pipeline's PRD->implement
  and branch gates): before implementation, have the PRD carry a Mermaid
  diagram matched to the open question -- an as-is/to-be comparison for a change
  to an existing system, an architecture plus data-flow view for new work, a
  sequence or state diagram for a component with a hard lifecycle. Draw it at
  implementation altitude -- the concrete components, calls, and data involved,
  enough to judge the approach -- so the human reviews the change through the
  diagram instead of reading every file; a box or arrow is cheaper to correct
  here than after the misunderstanding spreads. Render it as an Artifact for that
  review. At the `co-review`/branch gate, emit a diagram of what was actually
  built and diff it against the approved one for final design sign-off. Mermaid
  lives in the PRD Markdown and renders natively in GitHub; reach for an
  HTML/SVG tool only when presentation or interaction matters. In autonomous
  mode, still produce both diagrams and surface them at the status gates, but do
  not block. When a diagram records an architectural decision future work depends
  on -- not a throwaway review question -- persist it in the repo (a Markdown file
  under `docs/` or beside the code it describes) and reference it from the repo's
  `CLAUDE.md`/`AGENTS.md`; then read it before planning and update it in the same
  change when the structure shifts, so it stays living context rather than a stale
  artifact. The same persist-and-reference habit applies to any other
  documentation worth keeping current.
- Autonomous mode (under `/goal`, or when told "be autonomous" / "don't rely on
  me"): run the WHOLE pipeline end-to-end without pausing at the PRD gate.
  Codex becomes the review gate -- run `codex-spec-review`,
  resolve the findings autonomously (fold them back into the PRD), and
  proceed. The HUMAN-gate wording above applies only to interactive work; in
  autonomous mode the human gate becomes the Codex gate. Surface a brief status at
  each gate for visibility, but do not block on approval.
- For Herd work, Claude is the default controller, planner, and general
  implementer. Codex supplies bounded UI implementation, prose, and independent
  review through the canonical `claude/skills/herdr-orchestration/SKILL.md`
  recipe; a fresh independent Claude `review-change` reviewer must approve
  Codex UI edits for task-local readiness. Final co-review remains required for
  a finished PR. Explicit user standalone runtime choices and existing review
  gates remain in force.
