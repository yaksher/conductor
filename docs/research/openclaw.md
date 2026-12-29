# OpenClaw prompt practices for Conductor

Reviewed 2026-12-29. The linked live documentation and main branch can change. The historical heartbeat example is pinned to a release.

**Start by measuring what each role receives.** A worker can need less conversation history and still need the complete task, ownership boundary and latest correction. OpenClaw makes these choices partly in prompt assembly and partly in the runtime. Copying its persona text would leave the important behavior unspecified.

## What OpenClaw supplies

| Concern | Documented behavior and source | Implication for Conductor |
| --- | --- | --- |
| Identity | The [workspace guide](https://docs.openclaw.ai/concepts/agent-workspace) separates operating priorities (`AGENTS.md`), voice and behavioral boundaries (`SOUL.md`), display attributes (`IDENTITY.md`) and user preferences (`USER.md`). Local tool notes describe conventions. | Keep names and presentation in the UI. Give each role a short description of decisions it owns, when to escalate and who receives its result. Enforce permissions in dispatch and tools. |
| Prompt assembly | The [builder](https://github.com/openclaw/openclaw/blob/main/src/agents/system-prompt.ts#L300-L403) checks prompt mode and available tools. Minimal mode omits owner and memory guidance. The [system prompt guide](https://docs.openclaw.ai/concepts/system-prompt) describes only `AGENTS.md` as default subagent bootstrap content. On Codex, thread instructions can also carry `SOUL.md`, `IDENTITY.md` and workspace `USER.md` into children. | Test actual provider requests for inherited personal data and duplicate instructions. A shorter role template alone cannot establish isolation. |
| Context limits | The same guide gives bootstrap defaults of 20,000 characters per file and 60,000 total. Shortened files remain intact on disk and the agent gets a read hint. [Context diagnostics](https://docs.openclaw.ai/concepts/context) expose injected sizes, skill entries and tool schemas separately. | Report omitted content and a usable retrieval path. Keep current constraints outside truncatable reference material. Character limits do not predict token cost across models. |
| Tool loading | The [context guide](https://docs.openclaw.ai/concepts/context) describes a skill catalog with names, descriptions and paths. The agent reads the selected instructions on demand. Callable JSON schemas consume context separately from visible tool descriptions. Code Mode can substitute search for the skill list. | Measure schemas even if the visible prompt shrinks. Before deferring anything, verify each role can discover and read it. Otherwise a worker can silently miss a required workflow. |

## Delegation and mid-turn changes

[Subagents](https://docs.openclaw.ai/tools/subagents) normally start separate sessions without the parent chat history, use their own tokens and return findings for review. A helper finishing and the parent delivering a combined answer are separate events. The [delegation setting](https://docs.openclaw.ai/concepts/system-prompt) influences when to spawn without granting tool access.

For Conductor, send a bounded assignment with the ticket, owned paths, dependencies, relevant user constraints, checks and intended reviewer. For example, a reviewer assigned to inspect a migration needs its revision and compatibility requirement, even if the parent already discussed both. Route completion to the designated lead, who checks revision and evidence before closing. Two leads receiving the same report should be able to identify the same assignment and avoid dispatching it twice.

[Queue steering](https://docs.openclaw.ai/concepts/queue-steering) delivers corrections at step boundaries. Already started calls can finish, including parallel calls. The model can see results alongside the correction. A separate follow-up requests another turn. Stop has different semantics, and runtime support varies.

Preserve the user's position among report batches. When a user says to leave a file untouched during a write, record what already ran, reconcile the resulting diff and stop dependent edits before issuing another call. Forward changed scope to affected workers. A queued message is insufficient evidence that a worker applied it. Extend [steering continuity tests](../../Tests/ConductorCoreTests/SteeringContinuityTests.swift) with a delayed worker result from before the correction and a provider that declines live steering. Verify one delivery of the correction and no stale completion closing the revised task.

## Heartbeats changed across releases

The [v2026.3.2 heartbeat implementation](https://github.com/openclaw/openclaw/blob/v2026.3.2/src/auto-reply/heartbeat.ts) directed the agent to consult a workspace checklist, avoid reviving past chat tasks and acknowledge quiet checks. The [current migration guide](https://docs.openclaw.ai/gateway/heartbeat) says the runtime no longer reads `HEARTBEAT.md`. A new installation has a disabled Proactive check job. Once enabled, its default schedule is every 30 minutes, waits for idle time and skips empty notes. A quiet result can suppress delivery. The guide also warns of duplicate delivery.

Use readiness and completion events for normal scheduling. If recovery checks are needed, inspect current ticket state, dependencies, pause state and live ownership before waking anyone. Deduplicate by ticket and assignment revision. Record an unchanged check internally and avoid a user update. Test a missed completion followed by two recovery checks and a paused ticket. Expect one eligible dispatch and zero paused dispatches. Repeated model calls on empty queues would spend tokens and could revive cancelled work.

## Field reports and limits of the evidence

- [Abhi Saha's homelab account](https://abhisaha.com/blog/openclaw-personal-assistant-homelab) describes two Telegram agents, technical troubleshooting and a midnight job that sorts a scratch notebook and pushes changes. This illustrates how an operator separates roles and recurring work. Publishing changes depends on that operator's authorization.
- [Adhish Thite's account](https://www.adhishthite.com/blog/continual-learning-agents/) describes error capture, local search and periodic review of accumulated notes. A useful adaptation is to surface repeated failures for review. Automatically promoting a tool error or peer suggestion into standing instructions risks preserving a mistaken rule.
- [Issue 27732](https://github.com/openclaw/openclaw/issues/27732) reports roughly 65 prompt tokens per second on one local MLX setup and proposes moving dynamic sections later. The projected latency improvement is an estimate. The report provides no controlled before-and-after comparison for Conductor.

## First experiment

[PromptContext.swift](../../Sources/ConductorCore/PromptContext.swift) already fingerprints delivered sections and previews additional model choices. Instrument the assembled request by role and provider, logging sizes and omission reasons without storing prompt bodies. Compare current delivery against a variant that defers long reference lists while retaining task constraints. Replay the same tickets on fresh, resumed and compacted threads with model and tool access held fixed.

Track input tokens across parent and children, cache reads where reported, time to first useful action, extra retrieval calls and verified task completion. Include changed and cleared project notes. Reject a variant that loses corrections, exposes private context, duplicates work or reduces completion quality. No Conductor benchmark was run for this research, and the field reports do not establish a productivity gain.
