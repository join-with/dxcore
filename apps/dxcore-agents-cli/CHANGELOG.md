# @repo/dxcore-agents-cli

## 0.12.3

### Patch Changes

- Updated dependencies [49d74bf]
  - @repo/dxcore-contract@0.3.2

## 0.12.2

### Patch Changes

- 7a93c3f: An agent whose channel crashed and could not rejoin now retries the join and exits after the reconnect window, instead of waiting idle until the job's time limit; a dispatcher's run timeout keeps counting while its channel retries the join.

## 0.12.1

### Patch Changes

- a2e8098: The repo-cli pin is now a package, `@repo/toolchain` (`packages/toolchain/repo-cli.toml`, which mise reads through the `.config/mise/conf.d/repo-cli.toml` symlink), instead of a file every task names by path (#17873 part 10). Each package with a script that runs repo-cli lists `@repo/toolchain` in devDependencies, and its repo-cli tasks reach the pin through `^toolchain` (or an existing `^build` chain), so the `$TURBO_ROOT$/.config/mise/conf.d/repo-cli.toml` inputs are gone from every turbo.json and from the brainstretch-gen templates. A pin bump still reruns every task that runs repo-cli. The root `toolchain` task now hashes only a package's manifest and reaches only the toolchains a package lists itself, so the contract packages and the Brainstretch self-check helpers drop their own `toolchain` overrides, and the JDK, Ruby and Zig toolchain packages state their inputs in their own turbo.json.
- Updated dependencies [a2e8098]
  - @repo/dxcore-contract@0.3.1
  - @repo/toolchain-zig@0.0.1

## 0.12.0

### Minor Changes

- 5296cea: The plan step sends dxcore's own task graph, converted once (#19431). The new `@repo/dxcore-turbo-graph` is dxcore's one turbo-to-dxcore converter: from a turbo dry run it writes tasks with only the agent protocol's `taskFields`, each `<NONEXISTENT>` placeholder contracted out of its dependents' `dependencies` (cycle-safe, each id once), the turbo command, `cacheable`, the cache status alone and the package's dxcore requirements. `taskFields` drops `dependents`: `DxCore.Core.TaskGraph.parse/1` derives them from `dependencies`, and now only validates (closed field set, unique non-empty ids, dependencies present and distinct, no cycle, bounded sizes), returning one message per refusal. The DTE and both dispatcher channels read through it (the coordinator's `DteRunner.TurboGraph` is deleted; a refused graph fails the DTE's read, or answers `invalid_graph` to the dispatcher). The agents CLI's turbo adapter, `resolve_requirements/1` and `wire_task/1` are deleted: `dxcore dispatch` defaults to `--build-system=generic`, dxcore's own graph sent as given, and `turbo` is refused with the converter to pipe through. ci.yml's plan job converts the dry run once; the sizer and the dispatch graph read the converted graph. PR #19394's affected graph goes from 8,008,871 bytes to about 1 MB.
  The dispatch action's `build-system` defaults to `generic`, dxcore's own task graph; a turbo dry run is piped through `@repo/dxcore-turbo-graph` first. `TaskGraph.parse/1` also refuses a task without `task`, `package` or `command`.

### Patch Changes

- Updated dependencies [5296cea]
  - @repo/dxcore-contract@0.3.0

## 0.11.14

### Patch Changes

- Updated dependencies [cbcfd90]
  - @repo/dxcore-contract@0.2.0

## 0.11.13

### Patch Changes

- 350d0bd: dxcore's product limits are written once, as data in the new `@repo/dxcore-contract` (#18951): the window limits and the planner's agents per run (`limits.json`), the fit report's finding kinds (`fit-report.json`), the runner price table (`prices.json`), and the agent protocol, moved here from dxcore-core, whose `taskFields` are the fields the dispatcher and the DTE's graph keep (`agent-protocol.json`). The coordinator and the agents CLI read them at compile time through their pnpm link (`@external_resource`), CI's dispatch graph imports them, and the agents CLI no longer needs dxcore-core as a test-only Mix dep. repo-cli's CD agent maxima, our organization's policy rather than dxcore's, live in the new `@repo/repo-cli-contract` (`agents.json`), which repo-cli bundles. Each consumer waits for the contract's one task (`^compile-js`, hashing its JSON), so a changed value reruns exactly the consumers, and the root checks import the files instead of regex-reading dxcore and repo-cli source.
- Updated dependencies [350d0bd]
  - @repo/dxcore-contract@0.1.0

## 0.11.12

### Patch Changes

- c963776: A CI agent can leave its run as soon as the run has no more work for it
  (#18809). `DxCore.Core.Scheduler.LeaveRule` decides, as a pure function the
  scheduler calls inside `request_task/4` (`may_leave: true`); a released agent
  gets `"shutdown"` `no_more_work`. The SaaS coordinator turns it on per
  organization (`organization_settings.early_leave`, off by default). The agent
  protocol contract lists every shutdown reason, and every coordinator builds
  its shutdown payload from `DxCore.Core.AgentProtocol`. The agents CLI only
  gains a test that it stops normally on each listed reason.

## 0.11.11

### Patch Changes

- 886409c: Lint runs as four tasks (format, code, types, deps); `lint` itself is a group with no script.

## 0.11.10

### Patch Changes

- 45a5bed: A package's `test` no longer waits for its own `build` (#18964): the root `test` task dropped its `test:binary` dependency. review-engine's `test` lists `test:binary` (its Burrito binary smoke test, which waits for `build`) in its own turbo.json, so that check still runs with its tests. simplecompi-ui's and the Brainstretch shell tests' test parts match the root task's new dependencies; the coordinator's turbo.json description and the dxcore CLI's graph-contraction comment say how the edge now works. agentbase-hub's and studypath-hub's `test` keep waiting for their `build`: their `mix gettext.extract` compiles into \_build/dev, which the hub build caches. The lingo-place and typing-place e2e wiring tasks' descriptions no longer name the root `test:binary` edge.

## 0.11.9

### Patch Changes

- a8a15a6: Finch moves from 0.21 to 0.24 and Req from 0.5.17 to 0.7.5. With Mint 1.11, an older Finch put a connection back in its pool after a receive timeout with the old request still in flight, so the next request to that host could read the old answer and crash with a `CaseClauseError`. Req 0.7 turns Finch 0.22+'s own transport errors back into `Req.TransportError`, so Req's retry of timeouts and refused connections keeps working (#18821).

## 0.11.8

### Patch Changes

- b2d4a31: The wire-fields and lease-hold tests read dxcore-core's published
  `contract/agent-protocol.json` through a test-only Mix path dependency (which
  never compiles dxcore-core's code) and a `@repo/dxcore-core` devDependency,
  instead of regex-parsing dxcore-core's `task_graph.ex` and `scheduler.ex`. The
  two `$TURBO_ROOT$/packages/dxcore-core/lib/...` test inputs are gone (#18698).

## 0.11.7

### Patch Changes

- 5bbc65b: A task the agent stops itself after losing the coordinator (SIGTERM, then SIGKILL) is reported with `stopped: true`, so the coordinator counts it as left instead of failed (#17605).

## 0.11.6

### Patch Changes

- 5b65241: Every package with a `mix.exs` and no JavaScript, TypeScript or CSS file now extends one shared Turbo config, `@repo/turbo-config-elixir-only`, instead of carrying its own `compile-js` and `check-types` copies (#17847): the 42 hand-copied overrides go, and the other Elixir-only packages get the same package.json-only tasks, so an edit to their Elixir no longer reaches a JS task through `^compile-js` or `^check-types`. Glide's hint fixture moves into its own package, `@repo/brainstretch-glide-fixtures`, which Glide's tests and browser tests list. The generator writes the shared `extends` for a new game's game and tests packages.

## 0.11.5

### Patch Changes

- 718fb51: The agent tests' sleeping task port prints a ready line and the tests wait for it before signalling the task, so the SIGTERM test no longer races the port's start (#16315).
- fc72535: A task the agent kills because it was told to stop (its session ended, the run's hard stop) is reported as stopped, not failed: the coordinator puts it back in the run, so the verdict counts it as left (`unfinished`) instead of naming it as a failed task (#15868).

## 0.11.4

### Patch Changes

- bc9e08c: The release hash covers the repo-cli pin, so a repo-cli release rebuilds this app with the repo-cli that builds it.

## 0.11.3

### Patch Changes

- e27d025: The agent reports `cached: true` with a task's result when turbo printed its own cache-hit line for that task, so the coordinator can keep replays out of its duration history (#16724).

## 0.11.2

### Patch Changes

- 01d7b09: Comments and README use the new CI job names (plan job, `ci-agent` matrix); no behaviour change.

## 0.11.1

### Patch Changes

- 35cf076: The turbo graph keeps a no-script task's edges when it drops the task: a test that reaches its package's `build` only through `test:binary` now waits on that `build`, and a failed `build` skips it (#15603).

## 0.11.0

### Minor Changes

- 5718833: `dispatch --deadline` hands the deadline and hard stop to the coordinator and exits on its verdict (passed 0, unfinished 75, failed 1); `--result-file` writes the verdict as JSON. With `--deadline`, `--timeout` is ignored. A dispatch that starts at or past its deadline submits nothing and ends unfinished. A cancelled run or a finished session no longer exits 0.

## 0.10.5

### Patch Changes

- 3f47bc3: The dxcore agent now runs each turbo task with `--log-order=stream` instead of turbo's default `--log-order=auto`, which resolves to `grouped` off a TTY and holds a task's whole output until it ends. A running task's lines now reach the agent's log (and the coordinator) as turbo prints them, so a hung step is visible instead of silent for the task's whole run.

## 0.10.4

### Patch Changes

- d3b06ee: repo-cli now comes from the release pinned in `.config/mise/conf.d/repo-cli.toml` (#12296): the package no longer links `@repo/repo-cli`, no task waits for its build, and every task whose script runs repo-cli lists the pin as an input, so a pin bump reruns exactly those tasks.

## 0.10.3

### Patch Changes

- Updated dependencies [61b866d]
  - @repo/repo-cli@0.15.1

## 0.10.2

### Patch Changes

- 36cb2ce: A dxcore agent that loses the coordinator in the middle of a task no longer kills it 30 seconds later (#12435), and the coordinator no longer hands that task to a second agent while the first still runs it.
  - The agent lets the task run for 90 seconds past its 30-second reconnect window, then sends it SIGTERM, and SIGKILL to its whole process tree 60 seconds after that if it is still running. Once the task has ended, the agent reconnects, tells the coordinator it still holds the task, reports the result and exits. If the coordinator is still unreachable after another 30 seconds, it logs the result it could not report and exits. An idle agent still exits at the 30-second reconnect timeout. `DxCore.Agents.CLI.LostCoordinator` owns these numbers.
  - The scheduler holds a dropped agent's tasks for 3.5 minutes (`@default_lease_grace_ms` 210,000, up from 30,000): the agent's 30 + 90 + 60 seconds, plus 30 to report. A CLI test reads the scheduler's default and fails if it drops below what the agent needs. `DxCore.Core.Scheduler.default_lease_grace_ms/0` is new, and the SaaS coordinator's `:lease_grace_ms` now defaults to it. The longer hold applies to leases restored after a coordinator restart too: a task whose agent never comes back waits 3.5 minutes before it goes to another agent.
  - `WsClient.push_sync/3` is new: it returns once a push is on the wire, without waiting for a reply the coordinator never sends.

- Updated dependencies [22174eb]
- Updated dependencies [e19403d]
  - @repo/repo-cli@0.15.0

## 0.10.1

### Patch Changes

- Updated dependencies [1e864a8]
  - @repo/repo-cli@0.14.0

## 0.10.0

### Minor Changes

- 6c538d9: `dxcore dispatch --deadline <time>` (ISO 8601, with an offset) ends a run by a set time. At the deadline the run hands out no new tasks, and the running ones finish. Once nothing runs, or `--hard-stop-after` seconds later (default 120), the dispatcher cancels what is left, prints `N of M tasks left` and exits 75 (unfinished). A run with a failed task still exits 1. Both coordinators accept the new `drain_run` channel message, which replies with the number of tasks still assigned. The dispatcher waits until that number is 0, and sends `drain_run` again every 5 s while draining, so a scheduler rebuilt on another node is drained too. `cancel_run` now replies `{"cancelled": true | false}`. The OSS coordinator checks that the socket's tenant owns the session before it drains or cancels a run (#12312).

## 0.9.5

### Patch Changes

- Updated dependencies [f83116c]
  - @repo/repo-cli@0.13.0

## 0.9.4

### Patch Changes

- 6609123: Every Mix compile task (each Mix package's `build` except a hub's, a host's `dev-deps` and `dev-compile`, and the hub's `test-deps` and `test-compile-shell`) now runs through the new `repo-cli turbo mix-task` command, which checks its compiled apps before and after compiling and stops a compile that runs longer than 15 minutes (a NIF download with no timeout could hang it). Before the compile, an app that a cache restore left incomplete (modules missing, a missing NIF, priv link or colocated file) is removed and recompiled; consistent apps are kept, so a local compile stays incremental. After it, an incomplete app fails the task, so it is never uploaded to the shared build cache (#12200). A package's `build` no longer caches `_build/test`. `@repo/ui-components` now fails `build`, not `lint`, on a compile warning, and in the packages whose `mix format` loads a plugin (which compiles into `_build/dev` too) `lint` now waits for `build`.
- Updated dependencies [6609123]
  - @repo/repo-cli@0.12.0

## 0.9.3

### Patch Changes

- db956ac: Security: hpax (HTTP/2 header compression, used by the Bandit web server and the Mint HTTP client) is updated to 1.1.0 and, where the package uses it, mint is updated to 1.11.0. This fixes the published EEF advisories against the older versions (HTTP/2 and HTTP/1 denial-of-service, request-line injection and response-smuggling issues, #12128).

## 0.9.2

### Patch Changes

- 2dbd845: The `build` task caches only the Burrito binary (`burrito_out/**`), not `_build`, and the CLI's `burrito_out/` is gitignored. Burrito's compiled beams hold the absolute path they were built under, so a `_build` restored from a runner with another workspace path broke the next uncached release build, and the CLI's restored binary changed its own `build` hash, which made that uncached build happen (#12127).

## 0.9.1

### Patch Changes

- Updated dependencies [775be42]
  - @repo/repo-cli@0.11.6

## 0.9.0

### Minor Changes

- 9b36bc5: `dxcore dispatch` resumes its run after a reconnect (#11951). Once the graph is submitted, every rejoin asks the coordinator for that run, prints the tasks that finished while it was away (each task once), and ends with the run's exit status if the run is already over. A coordinator that has no record of the run makes the dispatch fail at once instead of waiting for its timeout.

  `dxcore agent` says in `agent_ready` which task it is running (or that it is idle), so after a reconnect the coordinator does not keep it on a task it finished, or push it work while it is busy.

  The WebSocket client rejoins a channel that crashed on the coordinator, instead of waiting for a reconnect that never comes.

## 0.8.13

### Patch Changes

- 888d150: The `deps` script now empties its own `deps` (and `.hex`, or the Playwright browsers folder) before fetching, so a cache restore that fails partway can no longer leave a half-restored dependency that the fetch takes as installed and that is then uploaded to the shared build cache (#11002).

## 0.8.12

### Patch Changes

- dc7f047: The dispatcher submits only the task fields the coordinator reads (`taskId`, `task`, `package`, `hash`, `command`, `dependencies`, `dependents`, `cache`, `cacheable`, `shard`, `requirements`). A turbo dry-run task also carries every input file's hash, its env vars and its resolved definition: an 827-task graph was 9.04 MB and OOM-killed the coordinator (#10866); the same graph is now 0.76 MB. A test keeps the field list equal to `DxCore.Core.TaskGraph`'s parser, and the test task now takes that file as an input so a change to it reruns the check.

## 0.8.11

### Patch Changes

- Updated dependencies [b2034b6]
  - @repo/repo-cli@0.11.5

## 0.8.10

### Patch Changes

- Updated dependencies [3317e93]
  - @repo/repo-cli@0.11.4

## 0.8.9

### Patch Changes

- Updated dependencies [ec5c930]
  - @repo/repo-cli@0.11.3

## 0.8.8

### Patch Changes

- 8c1239d: Fix CI runs hanging when a task depends on a filtered no-op (`<NONEXISTENT>`) task.

  The Turbo adapter drops `<NONEXISTENT>` (scriptless) tasks before dispatch, but
  left dangling references to them in surviving tasks' dependency lists. The
  coordinator's `compute_frontier` then treated a dependency on a task absent from
  the graph as permanently unsatisfiable, so the dependent task never became
  assignable — agents connected, requested work, and got nothing, hanging the run
  with no error (confirmed live: `@repo/github-workflows#lint` blocked forever on
  the dropped `@repo/github-workflows#deps`). See #4154.

  Defense in depth:
  - `@repo/dxcore-agents-cli`: when dropping `<NONEXISTENT>` tasks, prune their
    ids from surviving tasks' `dependencies` (a dropped no-op is logically done).
  - `@repo/dxcore-core`: treat a dependency on a task absent from the graph as
    already-satisfied instead of blocking the dependent forever.

## 0.8.7

### Patch Changes

- 7eabb71: Fix dxcore-agent crash when streaming invalid-UTF-8 build output.

  The agent reads task output through a `{:line, 4096}` port, which splits long
  lines at a fixed byte size and can cut a multibyte UTF-8 character in half.
  Burrito/Zig prod-release builds emit `\r`-joined progress lines containing the
  🔍 emoji, so such a split produced an invalid-UTF-8 chunk that crashed the
  agent: `IO.puts` raised `ArgumentError` and `Jason.encode` raised on the
  coordinator push, failing the task and turning CI red (#4144).

  `handle_info/2` now scrubs each chunk to valid UTF-8 (invalid byte sequences →
  U+FFFD) before logging to stdout and pushing to the coordinator.

- 886a944: Fix dispatcher startup stall: scan for `dxcore.json` shard config with a
  prune-walk instead of an unbounded `**/dxcore.json` wildcard.

  `ShardConfig.scan/1` previously ran `Path.wildcard("**/dxcore.json")` from the
  repo root, recursing through `node_modules` (~2k dirs / 4000 MiB), `_build`,
  `deps`, `.git`, and `.turbo`. On the CI box this added ~73s of dead time before
  the dispatcher submitted the task graph, while connected agents sat idle (#4140).
  The scan now walks the tree manually, prunes vendored/build directories, and
  does not follow symlinks — cutting a measured 21s (local) / 73s (CI) down to
  sub-second.

## 0.8.6

### Patch Changes

- dc88f44: Disable Brainstretch Mobile dev release publishing until Play Store automation exists.
  - Remove the unimplemented Brainstretch Mobile `release-dev` publish script.
  - Filter Turbo dry-run tasks with `<NONEXISTENT>` commands from DxCore dispatch.

## 0.8.5

### Patch Changes

- Updated dependencies [e5cbe6e]
  - @repo/repo-cli@0.11.2

## 0.8.4

### Patch Changes

- 6f9708b: Fix WsClient crashing when slipstream's transport process exits between an alive check and a `GenServer.call` (the race seen during a coordinator rolling redeploy). `handle_cast({:push, ...})` and `handle_call({:push_and_wait, ...})` now wrap the call in `try/catch :exit` and surface `{:error, {:transport_down, reason}}` instead of taking the agent down. Reconnects continue to be driven by `handle_disconnect`. Closes #2357.
- Updated dependencies [4836457]
  - @repo/repo-cli@0.11.1

## 0.8.3

### Patch Changes

- ac6793b: Add `repo-cli deps sync` and `repo-cli deps lint` for keeping `package.json`
  workspace deps in sync with Elixir `mix.exs` path deps. Bootstrap migration
  mirrors path deps across every Mix consumer — Turbo's hash graph now sees
  library changes that previously slipped past release-bump (#2101).

  The patch bump on every Mix consumer reflects the package.json content
  churn from the bootstrap migration; it has no functional behavior change.

- Updated dependencies [ac6793b]
  - @repo/repo-cli@0.11.0

## 0.8.2

### Patch Changes

- Updated dependencies [3ae837b]
  - @repo/repo-cli@0.10.0

## 0.8.1

### Patch Changes

- Updated dependencies [a16fda9]
  - @repo/repo-cli@0.9.1

## 0.8.0

### Minor Changes

- 4ff4dd4: Phase 1 of coordinator durability (#2019): rehydrate scheduler state from Postgres so an agent's `task_result` is processed even after the live scheduler PID is lost (channel reconnect, supervisor restart, pod replacement).

  **`@repo/dxcore-core`**
  - `Scheduler.start_link/1` accepts new options `:skip_expand?` (default `false`) and `:rehydrate_from` (default `[]`).
  - `Scheduler.report_result/4` now requires `agent_id` and enforces a strict ACK rule — only the lease holder (assigned agent on a `:running` task) can acknowledge. Returns `{:error, :not_assigned}` or `{:error, :unknown_task}` on rejection. Fires `[:dxcore, :scheduler, :ack_rejected]` telemetry on rejections.
  - `TaskGraph.serialize/1` paired with the existing `parse/1` — round-trippable wire format used to persist post-expansion graphs.
  - Channel helpers' `task_started` broadcast targets the run-scoped dispatcher topic via `Scheduler.dispatcher_topic/1`.

  **`@repo/dxcore-coordinator-saas`**
  - New columns on `runs`: `graph_json` (jsonb), `failure_strategy` (string), `topology_check` (string), `topology` (jsonb). Migration is additive — all nullable.
  - New unique index on `task_results(run_id, task_id)`. SmartPlugin task-result inserts use `on_conflict: :nothing` for idempotent rehydration.
  - `submit_graph` now persists the post-expansion graph + run config so rehydration can reconstruct the same DAG the original scheduler ran with.
  - `task_result` channel handler rewritten to authorize the run via `RunAuthorization.authorize_run/3` (cross-org / cross-session protection), look up the scheduler via Registry, and rehydrate from Postgres on demand.
  - Dispatcher channel topic switched from session-scoped to run-scoped (`dispatcher:<org>:<run_id>`). Agents stay session-scoped (warm pool preserved). Joining a terminal run replies with status + summary in the join ack.
  - Two new JwAudit security events: `security.coordinator.unauthorized_run` and `security.coordinator.task_ack_rejected`.

  **`@repo/dxcore-coordinator-oss`**
  - Updated `Scheduler.report_result` defdelegate to the new 4-arg signature; `agent_channel` passes `agent_id` through.

  **`@repo/dxcore-agents-cli`**
  - Agent stores `current_run_id` from `assign_task` and echoes it in `task_result`, making the message self-describing for routing after channel reconnect.
  - Dispatcher CLI generates `run_id` before connecting and joins the run-scoped topic. `submit_graph` payload now carries `session_id`.

  Phases 2 (Horde clustering) and 3 (rolling-deploy strategy) follow in subsequent PRs.

## 0.7.10

### Patch Changes

- Updated dependencies [d2ac461]
- Updated dependencies [e184a5e]
  - @repo/repo-cli@0.9.0

## 0.7.9

### Patch Changes

- Updated dependencies [88674d9]
  - @repo/repo-cli@0.8.1

## 0.7.8

### Patch Changes

- Updated dependencies [373a652]
- Updated dependencies [8f3ac5a]
  - @repo/repo-cli@0.8.0

## 0.7.7

### Patch Changes

- Updated dependencies [92f6c1e]
  - @repo/repo-cli@0.7.0

## 0.7.6

### Patch Changes

- Updated dependencies [448f6dc]
  - @repo/repo-cli@0.6.2

## 0.7.5

### Patch Changes

- Updated dependencies [0bdf827]
- Updated dependencies [62b343a]
  - @repo/repo-cli@0.6.1

## 0.7.4

### Patch Changes

- 9c977ba: CI/CD workflow tuning: bump runner sizes, drop universal github-release tag, remove dead linux-builder-image script.
  - Bump CI Agent and Release Agent runners to `ubicloud-standard-4`
  - Remove `github-release` from `dxcore.requirements` in agents-cli and all dxcore action packages
  - Remove entire `dxcore` block from dxcore-coordinator-oss and dxcore action packages (metadata cleanup)
  - Delete dead `apps/linux-builder-image/scripts/build-app.sh` script
  - Refactor cd-deploy.yml to drop detect job and reconcile dev+prod in parallel

- 5db4f07: Fix Logger.Formatter crash on OTP SSL alert messages in Burrito binary.
  - Add primary Logger filter that wraps SSL `report_cb` callbacks in try/catch
  - Prevents `:undef` crash on `ssl_alert:own_alert_format/4` (elixir-lang/elixir#14020)
  - Add `:ssl` to `extra_applications` for explicit dependency

- Updated dependencies [37d1de4]
- Updated dependencies [8ba6bbe]
- Updated dependencies [e71c7e1]
  - @repo/repo-cli@0.6.0

## 0.7.3

### Patch Changes

- b22fcd7: DxCore distributed CI reliability improvements: log agent tags on connect, handle dispatcher session_finished, remove idle timeout, narrow zig requirements, topology-aware unassignable task detection
- Updated dependencies [ee4ac1c]
  - @repo/repo-cli@0.5.3

## 0.7.2

### Patch Changes

- e2c111f: Align dxcore CLI binary asset naming: Burrito target includes arch suffix, upload uses filename directly, consumer actions match.
- 5762010: Fix run summary table column alignment by computing widths dynamically instead of using hardcoded padding values.
- Updated dependencies [e2c111f]
  - @repo/repo-cli@0.5.2

## 0.7.1

### Patch Changes

- Updated dependencies [a482526]
- Updated dependencies [74cb6a2]
  - @repo/repo-cli@0.5.1

## 0.7.0

### Minor Changes

- 6f70df3: Org-slug channel topic isolation and binary release support.
  - dxcore-agents-cli: CLI auto-discovers org slug via /api/whoami for channel isolation (#1667), Burrito binary build (#1669)
  - dxcore-coordinator-oss: topic assigns in channels (#1667), OTP release tarball build (#1669)

## 0.6.0

### Minor Changes

- f94b66c: Add --command-template CLI flag to dxcore agent
  - New CommandTemplate module interpolates {package}, {task}, {hash}, {shard_index}, {shard_count}, {command} placeholders
  - Agent CLI accepts --command-template flag to override coordinator commands
  - Template errors report as task failures (exit_code: -1)
  - Documentation added to generic adapter configuration page

### Patch Changes

- edf5a3e: State-scanning CD pipeline: replace event-chaining with turbo-task-driven state reconciliation
  - Add `repo-cli hash map` command for content hash generation
  - Add `repo-cli release bump` command for release.json state management
  - Add `repo-cli release publish` command with docker/github-release/npm strategies
  - Add `repo-cli deploy bump` command for Pulumi imageTag reconciliation
  - Add `hash`, `release-bump-dev/prod`, `release-dev/prod`, `deploy-bump-dev/prod`, `deploy-dev/prod` turbo tasks
  - Add `release.json` per releasable package for tracking release state
  - Add cd-release-bump.yml, cd-release.yml, cd-deploy-bump.yml, cd-deploy.yml workflow shells
  - Add cd-auto-merge.yml for auto-approving dev PRs
  - Add synthetic infra→app dependencies for turbo hash propagation
  - Augment version-packages with release-bump-prod for changeset PR integration
  - Seed Pulumi.dev.yaml imageTag fields for deploy-bump compatibility

## 0.5.3

### Patch Changes

- 4da0b84: Nx adapter reads cacheable from task cache field, fix docs to use correct graph command
  - Read `cache` boolean from Nx task graph JSON and set `cacheable` accordingly
  - Fix all Nx docs to use `nx run-many --graph=stdout` (not `nx graph --file=stdout`)

## 0.5.2

### Patch Changes

- 200da69: Fix generic and Docker adapter agent-side crash by sending command in assign_task payload
  - Include command field in assign_task WebSocket message from coordinator
  - Agent uses command directly when present, falls back to adapter.task_command
  - Fix Make parser script: filter deps to task IDs only, use directory as package

## 0.5.1

### Patch Changes

- d5f3e5f: Add Gradle adapter documentation and update generic JSON docs
  - Add dedicated Gradle docs section (setup, configuration, example workflow) marked as experimental
  - Add Gradle to getting-started adapter table and prose
  - Replace stale Gradle example in generic JSON docs with a Make-based example
  - Add Gradle to generic adapter comparison list
  - Fix inaccurate Gradle adapter moduledoc

## 0.5.0

### Minor Changes

- 40af799: Add Gradle build system adapter and graph contraction
  - Add `cacheable` boolean field to Task struct in dxcore-core (defaults true, backward compatible)
  - Add `TaskGraph.contract/1` — generic graph contraction that absorbs non-cacheable intermediate tasks, keeping cacheable split points and leaf goals
  - NullPlugin now applies contraction via `expand_graph/2`
  - New Gradle adapter implementing BuildSystem behaviour with `parse_graph/1` and `task_command/3`
  - DxCore Gradle plugin (buildSrc) that introspects `@CacheableTask` annotations and exports contracted DAG
  - Example Gradle monorepo with 3 Java modules and CI workflow

## 0.4.0

### Minor Changes

- 355e356: Add configurable CI failure strategy and structured run summary.
  - Scheduler: `:skipped` status, `failure_strategy` option (fail-fast/continue-all), `summary/1` function, extended `TaskState` with `exit_code`/`duration_ms`/`cache_status`/`completed_by`
  - Coordinators: ETS-based task log buffering, summary included in `run_complete` events, failure strategy resolution from payload/org settings/app config
  - SaaS: `organization_settings` table with `failure_strategy`, CI Configuration section in org settings UI
  - CLI: `--failure-strategy` flag, structured summary formatting and printing
  - Dispatch action: `failure-strategy` input

## 0.3.1

### Patch Changes

- 8b29e1d: Set per-app HEX_HOME to eliminate hex cache.ets race condition, enabling parallel `turbo run deps` execution.
  - Changed `deps` script to `HEX_HOME=$PWD/.hex mix deps.get` in all Elixir workspaces
  - Changed `clean-deps` to also remove `.hex` directory
  - Removed `--concurrency=1` from root `deps` task
  - Added `.hex` to turbo.json `deps` outputs and `.gitignore`

## 0.3.0

### Minor Changes

- 1f6f9d9: Add --help/-h flag support and rename binary from dxcore-agents to dxcore.
  - Add Help module with top-level and per-subcommand help output
  - Extract Config subcommand into its own module
  - Add @help/@shortdoc module attributes with Command behaviour for compile-time enforcement
  - Rename escript binary from dxcore-agents to dxcore (#1412)
  - Update all CLI documentation references to use new binary name

### Patch Changes

- 4e425fd: Revamp Claude Code instruction files: replace AGENTS.md with per-app CLAUDE.md, add branch protection hook, add PR workflow and Phoenix conventions skills, rewrite root CLAUDE.md from 740 to 118 lines.

## 0.2.1

### Patch Changes

- 46e470f: Fix flaky await_exit test race condition by using Process.info(:monitored_by) to deterministically verify monitor establishment instead of timing-based sleep

## 0.2.0

### Minor Changes

- 08d78da: Integrate DxCore distributed task execution system into joinwith monorepo
  - Add dxcore-core shared library (scheduler, task graph, plugin behaviour)
  - Add dxcore-coordinator-oss Phoenix app (API-only, WebSocket channels)
  - Add dxcore-agents-cli Elixir CLI (agent, dispatch, ci subcommands)
  - Add dxcore-coordinator-saas Phoenix app (Ecto/Postgres, smart scheduling, tenant management)
  - Add 4 GitHub Action composite action packages (coordinator, agent, dispatch, shutdown)
  - Add infra-dxcore Pulumi stack for DigitalOcean Kubernetes deployment
  - Add OSS sync workflow for one-directional sync to public repos
