defmodule DxCore.Core.Scheduler do
  @moduledoc """
  GenServer that manages the task DAG execution.

  Tracks task states (pending/running/done/failed), assigns frontier
  tasks to agents, unblocks dependents on completion, and propagates
  failure transitively. Pre-marks cache hits as done when it starts.

  Accepts a `plugin:` option implementing `DxCore.Core.SchedulerPlugin`
  to customize task selection and graph expansion.

  Accepts an optional `context:` map (default `%{}`) that is passed to
  all plugin callbacks for tenant-scoped metadata.

  A coordinator-owned run (#15513) also takes `deadline_at:` and
  `hard_stop_at:` (both or neither). At `deadline_at` the scheduler drains;
  it asks once for the run to end through the context's
  `on_run_stopped: {module, function, extra_args}`, called as
  `apply(module, function, [run_id, reason, context | extra_args])` with
  `reason` one of `:drained` (draining, nothing running, run not finished),
  `:hard_stop` (`hard_stop_at` reached, run not finished) or `:failed`
  (topology evaluation failed the run). The hook runs in the scheduler
  process, so it must not call the scheduler back.

  At `deadline_at` a run that still has work (a ready task or a running one)
  first asks the context's optional `on_deadline_reached: {module, function,
  extra_args}`, called as `apply(module, function, [run_id, context | extra_args])`
  in the scheduler process (it must not call the scheduler back). It answers
  `{:extend, deadline_at, hard_stop_at}`, and the run goes on to those later
  times instead of draining (#16724), or anything else (or a raise), and the
  run drains as usual.

  Each task records when it became ready (`ready_at`, its dependencies done)
  and when its current assignment started (`started_at`), in wall-clock time,
  for a coordinator that keeps a run's timeline (#16021).
  """

  # :transient: a scheduler that gives up on loading or applying its run's
  # state stops with `{:shutdown, _}` and is not restarted, so it cannot
  # crash-loop the supervisor every run's scheduler shares. The run is rebuilt
  # from the database on the next agent result or dispatcher rejoin. A crash is
  # still restarted.
  use GenServer, restart: :transient

  require Logger

  alias DxCore.Core.AgentInfo
  alias DxCore.Core.Scheduler.LeaveRule
  alias DxCore.Core.TaskGraph

  # ── Task state tracked per task ──────────────────────────────────────

  defmodule TaskState do
    @moduledoc false

    @type t :: %__MODULE__{
            task_id: String.t(),
            task: String.t(),
            package: String.t(),
            hash: String.t(),
            command: String.t(),
            deps: [String.t()],
            dependents: [String.t()],
            shard: map() | nil,
            requirements: map(),
            status: :pending | :running | :done | :failed | :skipped,
            assigned_to: String.t() | nil,
            completed_by: String.t() | nil,
            run_id: String.t() | nil,
            agent_info: AgentInfo.t() | nil,
            started_at_mono: integer() | nil,
            ready_at: DateTime.t() | nil,
            started_at: DateTime.t() | nil,
            exit_code: integer() | nil,
            duration_ms: integer() | nil,
            cache_status: :hit | :miss
          }

    defstruct [
      :task_id,
      :task,
      :package,
      :hash,
      :command,
      :deps,
      :dependents,
      :shard,
      :status,
      :assigned_to,
      :completed_by,
      :run_id,
      :agent_info,
      :started_at_mono,
      :ready_at,
      :started_at,
      :exit_code,
      :duration_ms,
      :cache_status,
      requirements: %{}
    ]
  end

  # ── Client API ──────────────────────────────────────────────────────

  @default_registry DxCore.Core.SchedulerRegistry

  # How long a dropped agent's tasks stay on it. An agent that lost the
  # coordinator lets its task run on, then stops it and reconnects to report
  # it: apps/dxcore-agents-cli's DxCore.Agents.CLI.LostCoordinator owns those
  # numbers, and its lease_needed_ms/0 is the shortest hold that keeps the
  # task off a second agent meanwhile. @repo/dxcore-contract's
  # agent-protocol.json publishes it as `defaultLeaseGraceMs` (a test here
  # keeps the two equal), and a CLI
  # test fails if it drops below that. It also outlasts a drain, whose sockets
  # stay on the old pod for its drain wait (10 s) while the scheduler has
  # already moved.
  @default_lease_grace_ms 210_000

  # Waits between attempts to load the run's graph and state: one schedule
  # for both loads, a retry of either using up the next wait. They add up to
  # 3.1 s, under GenServer.call's 5 s default, so a caller that arrives
  # meanwhile waits instead of timing out.
  @default_state_load_backoff_ms [100, 200, 400, 800, 1_600]

  # How long a call to a scheduler waits for its answer: GenServer.call's 5 s
  # unless `config :dxcore_core, :call_timeout_ms` says otherwise. Production
  # never sets it; a test of a scheduler that cannot answer shortens it
  # instead of waiting out the 5 s.
  defp call(pid, message) do
    GenServer.call(pid, message, Application.get_env(:dxcore_core, :call_timeout_ms, 5_000))
  end

  # Registry module used for `{:via, _, _}` naming, lookup, and select. Defaults
  # to the local `Registry` (OSS coordinator). SaaS overrides via
  # `config :dxcore_core, :scheduler_via_module, Horde.Registry` so the same
  # process registration works across a Horde-distributed cluster. Tests can
  # also pass `:via_module` per call to keep using a local Registry without
  # touching app config.
  defp default_via_module do
    Application.get_env(:dxcore_core, :scheduler_via_module, Registry)
  end

  @doc """
  Start the scheduler.

  Required options:
  - exactly one of (an `ArgumentError` otherwise):
    - `:graph` — `%TaskGraph{}` to schedule.
    - `:graph_loader` — `{module, function, extra_args}` called as
      `apply(module, function, [run_id | extra_args])` every time the
      scheduler starts, before the `:state_loader`. It returns
      `{:ok, %TaskGraph{}}`, or `{:ok, %TaskGraph{}, context}` whose map is
      merged into `:context` (values derived from the graph), or
      `{:error, reason}` for a failure a retry may fix, or `{:halt, reason}`
      for one it cannot (no such run, a graph that does not parse). The graph
      then stays out of the start options, so a supervisor that keeps and
      replicates the child spec (Horde) does not copy it. A failed load is
      retried after the waits in `:state_load_backoff_ms`, which the graph and
      state loads share; when every attempt fails, or on a `{:halt, reason}`
      at once, the scheduler stops with
      `{:shutdown, {:graph_load_failed, reason}}`.
  - `:run_id` — DB run UUID.
  - `:session_id` — session identifier (used for Registry naming).
  - `:plugin` — module implementing `DxCore.Core.SchedulerPlugin`.

  Optional options:
  - `:context` (default `%{}`) — passed verbatim to plugin callbacks for tenant-scoped metadata.
  - `:failure_strategy` (default `:fail_fast`) — `:fail_fast` or `:continue_all`.
  - `:registry` (default `DxCore.Core.SchedulerRegistry`) — Registry used for `{:via, ...}` naming.
  - `:skip_expand?` (default `false`) — when `true`, the scheduler trusts that the graph was already
    expanded by the caller (e.g. `submit_graph` running plugin.expand_graph/2 ahead of persistence).
    Skipping expansion is required during rehydration so the rebuilt scheduler operates on the
    same graph the original ran with.
  - `:rehydrate_from` (default `[]`) — list of result maps with the shape
    `%{task_id: String.t(), status: :done | :failed | :skipped, agent_id: String.t() | nil,
       duration_ms: integer() | nil}`, plus an optional `exit_code: integer() | nil`. Each entry is
    applied to the corresponding task in `graph`, setting `status`, `duration_ms`, `exit_code`
    and `completed_by`. Unknown task_ids (cache flips) are skipped.
    After applying results, dependents of any `:failed` rehydrated task are marked `:skipped`.
    When non-empty, the scheduler also assumes topology has settled.
  - `:state_loader` (default: the `:dxcore_core, :scheduler_state_loader` app
    env, else `nil`) — `{module, function, extra_args}` called as
    `apply(module, function, [run_id | extra_args])` every time the scheduler
    starts, before it handles any message. It returns
    `{:ok, %{results: results, leases: leases}}`: `results` in the
    `:rehydrate_from` shape, and `leases` as
    `%{task_id: String.t(), agent_id: String.t(), assigned_at: DateTime.t() | nil, ready_at: DateTime.t() | nil}`
    for tasks handed to an agent. A supervisor that restarts the scheduler
    (Horde, when it moves the process to another node on a drain or a node
    loss) restarts it from the child spec it was first started with, so the
    loader, not the start options, is what carries the run's progress across
    the restart. The app env default covers a scheduler whose child spec was
    built by code that did not pass the option yet. A persisted result wins
    over a `:rehydrate_from` entry for the same task, which only fills in
    tasks with no persisted result. A failed load (the loader raises,
    exits or returns another shape) is retried after each wait in
    `:state_load_backoff_ms` (default #{inspect(@default_state_load_backoff_ms)})
    that a `:graph_loader`'s retries left;
    when every attempt fails the scheduler stops with
    `{:shutdown, {:state_load_failed, reason}}` instead of starting from the
    bare graph, which would hand finished tasks out again and reject the
    results of in-flight ones.
  - `:lease_grace_ms` (default #{@default_lease_grace_ms}) — how long a held
    lease is kept for an agent that is not connected: one restored by the
    loader, or one of an agent whose connection dropped (`hold_agent/2`).
    Once its window has passed, a held lease whose agent is absent is
    released; one whose agent is back is checked again a window later.
  """
  def start_link(opts) do
    graph = graph_source!(Keyword.get(opts, :graph), Keyword.get(opts, :graph_loader))
    run_id = Keyword.fetch!(opts, :run_id)
    session_id = Keyword.fetch!(opts, :session_id)
    plugin = Keyword.fetch!(opts, :plugin)
    context = Keyword.get(opts, :context, %{})
    failure_strategy = Keyword.get(opts, :failure_strategy, :fail_fast)
    skip_expand? = Keyword.get(opts, :skip_expand?, false)
    rehydrate_from = Keyword.get(opts, :rehydrate_from, [])
    registry = Keyword.get(opts, :registry, @default_registry)
    via_module = Keyword.get(opts, :via_module, default_via_module())
    # `org_id` defaults to nil for the OSS coordinator (single-tenant). SaaS
    # callers pass the connected organization's id so that `{org_id, session_id,
    # run_id}` is unique even if a malicious tenant manages to match another
    # tenant's session_id + run_id pair.
    org_id = Keyword.get(opts, :org_id)
    name = {:via, via_module, {registry, {org_id, session_id, run_id}}}

    restore = %{
      state_loader:
        Keyword.get_lazy(opts, :state_loader, fn ->
          Application.get_env(:dxcore_core, :scheduler_state_loader)
        end),
      lease_grace_ms: Keyword.get(opts, :lease_grace_ms, @default_lease_grace_ms),
      state_load_backoff_ms:
        Keyword.get_lazy(opts, :state_load_backoff_ms, fn ->
          Application.get_env(
            :dxcore_core,
            :state_load_backoff_ms,
            @default_state_load_backoff_ms
          )
        end)
    }

    restore =
      Map.merge(
        restore,
        deadlines!(Keyword.get(opts, :deadline_at), Keyword.get(opts, :hard_stop_at))
      )

    GenServer.start_link(
      __MODULE__,
      {graph, run_id, session_id, plugin, context, failure_strategy, skip_expand?, rehydrate_from,
       restore},
      name: name
    )
  end

  defp graph_source!(%TaskGraph{} = graph, nil), do: {:graph, graph}

  defp graph_source!(nil, {module, function, args} = loader)
       when is_atom(module) and is_atom(function) and is_list(args),
       do: {:loader, loader}

  defp graph_source!(nil, nil),
    do: raise(ArgumentError, "Scheduler needs one of :graph or :graph_loader, got neither")

  defp graph_source!(graph, nil),
    do: raise(ArgumentError, ":graph must be a %DxCore.Core.TaskGraph{}, got: #{inspect(graph)}")

  defp graph_source!(nil, loader),
    do:
      raise(
        ArgumentError,
        ":graph_loader must be {module, function, extra_args}, got: #{inspect(loader)}"
      )

  defp graph_source!(_graph, _loader),
    do: raise(ArgumentError, "Scheduler takes one of :graph or :graph_loader, got both")

  @doc """
  Look up the pid of a scheduler registered under `{org_id, session_id, run_id}`,
  or nil if not registered. OSS callers (single-tenant) pass `nil` for `org_id`.
  """
  def whereis(
        org_id,
        session_id,
        run_id,
        registry \\ @default_registry,
        via_module \\ default_via_module()
      ) do
    case via_module.lookup(registry, {org_id, session_id, run_id}) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  @doc """
  Return `[{pid, run_id}]` for all schedulers registered under
  `{org_id, session_id}`. OSS callers pass `nil` for `org_id`.
  """
  def list_for_session(
        org_id,
        session_id,
        registry \\ @default_registry,
        via_module \\ default_via_module()
      ) do
    via_module.select(registry, [
      {{{org_id, session_id, :"$1"}, :"$2", :_}, [], [{{:"$2", :"$1"}}]}
    ])
  end

  @doc """
  Request the next available task for `agent_id`.

  Optionally accepts an `AgentInfo` struct as third argument
  (defaults to `%AgentInfo{}`).

  Returns `{:ok, %TaskState{}}` or `:no_task`.

  With `may_leave: true` in `opts`, and the scheduler's context set to
  `early_leave: true`, an agent that gets no task is asked about through
  `DxCore.Core.Scheduler.LeaveRule`: when the rule says it may leave, the
  reply is `{:leave, :no_more_work}` instead of `:no_task`, and every later
  request from that agent gets the same answer. Only a caller that serves the
  agent for this one run passes the option (an agent of a session with
  several runs may still have work in another). The context's
  `:leave_spare` (default 1) is the rule's `spare`.
  """
  def request_task(pid, agent_id, agent_info \\ %AgentInfo{}, opts \\ []) do
    call(pid, {:request_task, agent_id, agent_info, opts})
  end

  @doc """
  Stops handing out tasks: every later `request_task/3` returns `:no_task`.
  Tasks already running finish and report as usual. Returns
  `{:ok, running}`, the number of tasks assigned and not yet reported. A CI
  dispatch drains its run at its deadline (`dxcore dispatch --deadline`) and
  cancels it once nothing runs. Draining twice is the same as once.
  """
  @spec drain(pid()) :: {:ok, non_neg_integer()}
  def drain(pid), do: call(pid, :drain)

  @doc """
  Report the result of a task execution.

  `agent_id` must match the agent the task was assigned to (lease holder).
  `result` is `:success`, `:failed`, `{:success, exit_code}`, or `{:failed, exit_code}`.

  Returns:
  - `{:ok, run_status}` on success, where run_status is `:running`, `:complete`, or `:failed`.
  - `{:error, :not_assigned}` if the task is not currently assigned to `agent_id`,
    or its status is not `:running`.
  - `{:error, :unknown_task}` if `task_id` does not exist in this scheduler.
  """
  def report_result(pid, task_id, agent_id, result) do
    call(pid, {:report_result, task_id, agent_id, result})
  end

  @doc "The `:lease_grace_ms` a scheduler gets when none is given."
  def default_lease_grace_ms, do: @default_lease_grace_ms

  @doc "Release every task assigned to `agent_id` (see `release_agent/3`)."
  def reassign_task(pid, agent_id), do: release_agent(pid, agent_id)

  @doc """
  The connection of `agent_id` dropped, but the agent may still be running
  its tasks (a pod drain closes the sockets of busy agents). Keep them on it
  for `:lease_grace_ms`, then release each one whose agent has not come back.
  An agent that comes back says what it runs (`release_agent/3`).
  """
  def hold_agent(pid, agent_id) do
    call(pid, {:hold_agent, agent_id})
  end

  @doc """
  Release every task assigned to `agent_id` except `keep_task_id`: each goes
  back to the frontier, or is skipped once a `:fail_fast` run has failed.
  Used when the agent disconnects (`keep_task_id` nil) and when it announces
  what it is running (the task it names is kept).
  """
  def release_agent(pid, agent_id, keep_task_id \\ nil) do
    call(pid, {:release_agent, agent_id, keep_task_id})
  end

  @doc "Return the current scheduler status."
  def status(pid) do
    call(pid, :status)
  end

  @doc """
  Return the scheduler's stored `:dispatcher_topic` from its context, or `nil`
  if not set. Used by channel helpers to broadcast run-scoped events without
  re-deriving the topic from socket assigns (which may be session-scoped).
  """
  def dispatcher_topic(pid) do
    call(pid, :dispatcher_topic)
  end

  @doc "Return a structured summary of the run."
  def summary(pid) do
    call(pid, :summary)
  end

  @doc "Trigger topology evaluation. Called when agents connect or disconnect."
  def check_topology(pid) do
    GenServer.cast(pid, :check_topology)
  end

  # ── Server callbacks ────────────────────────────────────────────────

  @impl true
  def init(
        {graph_source, run_id, session_id, plugin, context, failure_strategy, skip_expand?,
         rehydrate_from, restore}
      ) do
    state = %{
      run_id: run_id,
      session_id: session_id,
      plugin: plugin,
      context: context,
      tasks: %{},
      agents: %{},
      frontier: MapSet.new(),
      failure_strategy: failure_strategy,
      failed_fast: false,
      draining: false,
      # #15513: a coordinator-owned run drains at deadline_at and is stopped
      # at hard_stop_at; nil for every other run.
      deadline_at: restore.deadline_at,
      hard_stop_at: restore.hard_stop_at,
      deadline_timer: nil,
      hard_stop_timer: nil,
      stop_requested: false,
      topology_check: Map.get(context, :topology_check, "infer"),
      expected_agents: get_in(context, [:topology, "agents"]),
      topology_timer: nil,
      topology_settled: false,
      # task_id => {agent_id, deadline}: leases kept on an agent that is not
      # connected, released after the deadline if the agent is still absent.
      held_leases: %{},
      lease_timer: nil,
      lease_grace_ms: restore.lease_grace_ms,
      # Agents `LeaveRule` released (`request_task/4` with `may_leave: true`).
      # In memory only: a restarted scheduler forgets them, and they are
      # already gone or marked leaving in the coordinator's presence list.
      leaving: MapSet.new(),
      # Whether any agent has taken a task of this run (see has_work?/1).
      agent_seen: false
    }

    case graph_source do
      {:graph, graph} ->
        state = with_graph(state, graph, skip_expand?)

        # The persisted state is loaded in handle_continue, which runs before any
        # message is handled, so a supervisor starting many schedulers at once
        # (Horde moving a drained node's runs) is not held up by the queries.
        {:ok, state,
         {:continue,
          {:restore, rehydrate_from, restore.state_loader, restore.state_load_backoff_ms}}}

      {:loader, graph_loader} ->
        {:ok, state,
         {:continue,
          {:load_graph, graph_loader, skip_expand?, rehydrate_from, restore.state_loader,
           restore.state_load_backoff_ms}}}
    end
  end

  # Expands the graph with the plugin unless the caller already did.
  defp with_graph(state, graph, skip_expand?) do
    graph = if skip_expand?, do: graph, else: state.plugin.expand_graph(graph, state.context)
    %{state | tasks: build_initial_tasks(graph, state.run_id)}
  end

  @impl true
  def handle_continue(
        {:load_graph, graph_loader, skip_expand?, rehydrate_from, state_loader, backoff_ms},
        state
      ) do
    load = &load_graph(graph_loader, &1, state, skip_expand?)

    case load_retrying(:graph, load, state.run_id, backoff_ms) do
      {:ok, state, backoff_left} ->
        handle_continue({:restore, rehydrate_from, state_loader, backoff_left}, state)

      {:error, reason} ->
        {:stop, {:shutdown, {:graph_load_failed, reason}}, state}
    end
  end

  def handle_continue({:restore, rehydrate_from, state_loader, backoff_ms}, state) do
    case load_retrying(:state, &load_state(state_loader, &1), state.run_id, backoff_ms) do
      {:ok, loaded, _backoff_left} ->
        restore_loaded(state, loaded, rehydrate_from)

      {:error, reason} ->
        {:stop, {:shutdown, {:state_load_failed, reason}}, state}
    end
  end

  # Persisted state that cannot be applied would raise again on every restart
  # from the same child spec, so it stops the scheduler with `{:shutdown, _}`
  # (not restarted) instead of crash-looping.
  defp restore_loaded(state, loaded, rehydrate_from) do
    {:noreply,
     state
     |> restore(loaded, rehydrate_from)
     |> later_deadlines(loaded)
     |> schedule_deadlines()}
  rescue
    error ->
      Logger.error(
        "Scheduler for run #{state.run_id} could not apply its persisted state: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      {:stop, {:shutdown, {:state_restore_failed, error.__struct__}}, state}
  end

  # A run moved to a later window (#16724) keeps it when its scheduler is
  # restarted from the options it was first started with: the persisted times
  # count when they are later than the start options'.
  defp later_deadlines(%{deadline_at: %DateTime{} = deadline} = state, loaded) do
    with %DateTime{} = d <- loaded[:deadline_at],
         %DateTime{} = h <- loaded[:hard_stop_at],
         :gt <- DateTime.compare(d, deadline),
         true <- DateTime.compare(h, d) != :lt do
      %{state | deadline_at: d, hard_stop_at: h}
    else
      _ -> state
    end
  end

  defp later_deadlines(state, _loaded), do: state

  defp restore(state, %{results: loaded_results, leases: leases}, rehydrate_from) do
    results = merge_results(loaded_results, rehydrate_from)

    {tasks, frontier} =
      state.tasks
      |> restore_leases(leases)
      |> apply_rehydration(results, state.failure_strategy)
      |> with_frontier()

    restored =
      for {task_id, %TaskState{status: :running, assigned_to: agent_id}} <- tasks,
          do: {task_id, agent_id}

    state = %{
      state
      | tasks: tasks,
        agents: agents_from_tasks(tasks),
        frontier: frontier,
        failed_fast: failed_fast_from_results(results, state.failure_strategy),
        # A scheduler rebuilt from persisted progress assumes topology has
        # already settled; a fresh submit has none and uses the live timer.
        topology_settled: results != [] or restored != [],
        agent_seen: loaded_results != [] or restored != []
    }

    hold_leases(state, restored)
  end

  @impl true
  def handle_call(
        {:request_task, _agent_id, _agent_info, _opts},
        _from,
        %{draining: true} = state
      ),
      do: {:reply, :no_task, state}

  def handle_call(:drain, _from, state) do
    running = Enum.count(state.tasks, fn {_id, %TaskState{status: s}} -> s == :running end)
    {:reply, {:ok, running}, %{state | draining: true}}
  end

  def handle_call({:request_task, agent_id, agent_info, opts}, _from, state) do
    may_leave? = Keyword.get(opts, :may_leave, false) and early_leave?(state)

    if may_leave? and MapSet.member?(state.leaving, agent_id) do
      {:reply, {:leave, :no_more_work}, state}
    else
      assign_task(agent_id, agent_info, may_leave?, state)
    end
  end

  # An agent runs one task at a time, so once it reports a result it holds
  # nothing else: any other task still marked as running on it was pushed to
  # it while it was busy (a reconnecting agent announces itself even mid-task
  # and ignores a second assignment), and it goes back to the frontier.
  @impl true
  def handle_call({:report_result, task_id, agent_id, result}, _from, state) do
    {reply, state} = do_report_result(task_id, agent_id, result, state)
    state = release_tasks_held_by(state, agent_id, task_id, :reported_other)
    {:reply, reply, maybe_stop(state, :drained)}
  end

  @impl true
  def handle_call({:hold_agent, agent_id}, _from, state) do
    held =
      for {task_id, %TaskState{status: :running, assigned_to: ^agent_id}} <- state.tasks,
          do: {task_id, agent_id}

    {:reply, :ok, hold_leases(state, held)}
  end

  @impl true
  def handle_call({:release_agent, agent_id, keep_task_id}, _from, state) do
    state = release_tasks_held_by(state, agent_id, keep_task_id, :released)
    {:reply, :ok, maybe_stop(state, :drained)}
  end

  @impl true
  def handle_call(:summary, _from, state) do
    {:reply, build_summary(state), state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    run_status = compute_run_status(state.tasks, state.failed_fast)

    reply = %{
      run_id: state.run_id,
      run_status: run_status,
      tasks: state.tasks,
      agents: state.agents,
      frontier: state.frontier,
      draining: state.draining
    }

    {:reply, reply, state}
  end

  @impl true
  def handle_call(:dispatcher_topic, _from, state) do
    {:reply, Map.get(state.context, :dispatcher_topic), state}
  end

  @impl true
  def handle_cast(:check_topology, state) do
    alias DxCore.Core.Scheduler.TopologyEvaluator
    {:noreply, state |> TopologyEvaluator.evaluate() |> maybe_stop(:failed)}
  end

  @impl true
  def handle_info(:check_held_leases, state) do
    now = System.monotonic_time(:millisecond)

    present =
      state
      |> DxCore.Core.Scheduler.TopologyEvaluator.list_agents()
      |> MapSet.new(& &1.agent_id)

    # A lease that no longer stands (the task finished, or went to another
    # agent) is dropped; one whose window has not passed waits.
    {due, waiting} =
      state.held_leases
      |> Enum.filter(fn {task_id, {agent_id, _deadline}} ->
        match?(%TaskState{status: :running, assigned_to: ^agent_id}, state.tasks[task_id])
      end)
      |> Enum.split_with(fn {_task_id, {_agent_id, deadline}} -> deadline <= now end)

    {released, kept} =
      Enum.split_with(due, fn {_task_id, {agent_id, _}} ->
        not MapSet.member?(present, agent_id)
      end)

    held =
      Map.new(waiting)
      |> Map.merge(
        Map.new(kept, fn {task_id, {agent_id, _}} ->
          {task_id, {agent_id, now + state.lease_grace_ms}}
        end)
      )

    state = %{state | held_leases: held, lease_timer: nil}

    state =
      Enum.reduce(released, state, fn {task_id, {agent_id, _deadline}}, acc ->
        Logger.warning(
          "Releasing task #{task_id} of run #{state.run_id}: its agent " <>
            "#{inspect(agent_id)} has not come back"
        )

        release_task(acc, task_id)
      end)

    state = schedule_lease_check(state)
    if released != [], do: broadcast_tasks_available(state)

    # One event per check: which held leases it released (agent absent past
    # the window), kept (agent back; a new window starts) and left waiting
    # (window not over yet).
    :telemetry.execute(
      [:dxcore, :scheduler, :held_leases_checked],
      %{released: length(released), kept: length(kept)},
      %{
        run_id: state.run_id,
        checked_at: now,
        released: Enum.map(released, &elem(&1, 0)),
        kept: Enum.map(kept, &elem(&1, 0)),
        waiting: Enum.map(waiting, &elem(&1, 0))
      }
    )

    {:noreply, maybe_stop(state, :drained)}
  end

  @impl true
  def handle_info(:deadline_reached, state) do
    case extend_deadline(state) do
      {:ok, state} ->
        {:noreply, state}

      :drain ->
        :telemetry.execute([:dxcore, :scheduler, :deadline], %{count: 1}, %{
          run_id: state.run_id,
          kind: :drain
        })

        {:noreply, maybe_stop(%{state | draining: true}, :drained)}
    end
  end

  @impl true
  def handle_info(:hard_stop_reached, state) do
    :telemetry.execute([:dxcore, :scheduler, :deadline], %{count: 1}, %{
      run_id: state.run_id,
      kind: :hard_stop
    })

    state = %{state | draining: true}

    if run_finished?(state),
      do: {:noreply, state},
      else: {:noreply, maybe_request_stop(state, :hard_stop)}
  end

  @impl true
  def handle_info(:topology_stabilized, state) do
    alias DxCore.Core.Scheduler.TopologyEvaluator
    new_state = %{state | topology_settled: true, topology_timer: nil}
    {:noreply, new_state |> TopologyEvaluator.evaluate_assignability() |> maybe_stop(:failed)}
  end

  # ── Private helpers ─────────────────────────────────────────────────

  # Whether this run's agents may be released at all: the coordinator's
  # switch, fixed in the context when the scheduler started.
  defp early_leave?(state), do: Map.get(state.context, :early_leave) == true

  defp assign_task(agent_id, agent_info, may_leave?, state) do
    # Build list of frontier TaskState structs for the plugin
    frontier_tasks =
      state.frontier
      |> MapSet.to_list()
      |> Enum.map(fn task_id -> state.tasks[task_id] end)

    case state.plugin.select_task(frontier_tasks, agent_info, state.context) do
      nil when may_leave? ->
        maybe_release(agent_id, agent_info, state)

      nil ->
        {:reply, :no_task, state}

      selected_task ->
        task_id = selected_task.task_id

        updated_task = %{
          selected_task
          | status: :running,
            assigned_to: agent_id,
            agent_info: agent_info,
            started_at_mono: System.monotonic_time(:millisecond),
            started_at: DateTime.utc_now()
        }

        new_state = %{
          state
          | tasks: Map.put(state.tasks, task_id, updated_task),
            agents: Map.put(state.agents, agent_id, task_id),
            frontier: MapSet.delete(state.frontier, task_id),
            agent_seen: true
        }

        notify_plugin_task_assigned(state, updated_task, agent_info)
        {:reply, {:ok, updated_task}, new_state}
    end
  end

  # The agent got no task: `LeaveRule` decides whether it may leave the run.
  # It runs inside this call, so two agents asking at once are decided one
  # after the other, the second seeing the first as gone.
  defp maybe_release(agent_id, agent_info, state) do
    case LeaveRule.decide(leave_snapshot(state, agent_id, agent_info), agent_id) do
      :leave ->
        :telemetry.execute([:dxcore, :scheduler, :agent_released], %{count: 1}, %{
          run_id: state.run_id,
          agent_id: agent_id,
          reason: :no_more_work
        })

        {:reply, {:leave, :no_more_work}, %{state | leaving: MapSet.put(state.leaving, agent_id)}}

      {:stay, _reason} ->
        {:reply, :no_task, state}
    end
  end

  # The agents are the session's present ones (the context's
  # `:agent_lister`) minus those already released, with the asking agent's
  # own entry from its request: its tags are what the rule checks, and the
  # lister may not show it yet.
  defp leave_snapshot(state, agent_id, %AgentInfo{} = agent_info) do
    agents =
      state
      |> DxCore.Core.Scheduler.TopologyEvaluator.list_agents()
      |> Enum.reject(&(&1.agent_id == agent_id or MapSet.member?(state.leaving, &1.agent_id)))

    %{
      run_status: compute_run_status(state.tasks, state.failed_fast),
      draining: state.draining,
      tasks:
        Enum.map(state.tasks, fn {task_id, %TaskState{} = t} ->
          %{
            task_id: task_id,
            status: t.status,
            requirements: t.requirements,
            assigned_to: t.assigned_to,
            ready?: MapSet.member?(state.frontier, task_id)
          }
        end),
      agents: [%{agent_info | agent_id: agent_id} | agents],
      spare: Map.get(state.context, :leave_spare, 1)
    }
  end

  defp deadlines!(nil, nil), do: %{deadline_at: nil, hard_stop_at: nil}

  defp deadlines!(%DateTime{} = deadline_at, %DateTime{} = hard_stop_at) do
    if DateTime.compare(hard_stop_at, deadline_at) == :lt,
      do: raise(ArgumentError, "hard_stop_at is before deadline_at")

    %{deadline_at: deadline_at, hard_stop_at: hard_stop_at}
  end

  defp deadlines!(_deadline_at, _hard_stop_at),
    do: raise(ArgumentError, "deadline_at and hard_stop_at go together")

  defp schedule_deadlines(%{deadline_at: nil} = state), do: state

  defp schedule_deadlines(state) do
    now = DateTime.utc_now()

    %{
      state
      | deadline_timer:
          Process.send_after(self(), :deadline_reached, ms_until(state.deadline_at, now)),
        hard_stop_timer:
          Process.send_after(self(), :hard_stop_reached, ms_until(state.hard_stop_at, now))
    }
  end

  # #16724: a run with work left asks the coordinator at its deadline whether
  # it may go on to a later window. Only a later deadline and hard stop count.
  defp extend_deadline(%{hard_stop_at: nil}), do: :drain
  defp extend_deadline(%{stop_requested: true}), do: :drain
  defp extend_deadline(%{draining: true}), do: :drain

  defp extend_deadline(state) do
    with {module, function, args} <- Map.get(state.context, :on_deadline_reached),
         true <- has_work?(state),
         {:extend, %DateTime{} = deadline_at, %DateTime{} = hard_stop_at} <-
           apply(module, function, [state.run_id, state.context | args]),
         :gt <- DateTime.compare(deadline_at, state.deadline_at),
         true <- DateTime.compare(hard_stop_at, deadline_at) != :lt do
      cancel_timer(state.deadline_timer)
      cancel_timer(state.hard_stop_timer)

      # A hard stop at the old time that was already delivered is stale.
      receive do
        :hard_stop_reached -> :ok
      after
        0 -> :ok
      end

      Logger.info(
        "Run #{state.run_id} reached its deadline with work left: moved to " <>
          "#{DateTime.to_iso8601(deadline_at)}, hard stop #{DateTime.to_iso8601(hard_stop_at)}"
      )

      :telemetry.execute([:dxcore, :scheduler, :deadline], %{count: 1}, %{
        run_id: state.run_id,
        kind: :extended
      })

      {:ok, schedule_deadlines(%{state | deadline_at: deadline_at, hard_stop_at: hard_stop_at})}
    else
      _ -> :drain
    end
  rescue
    e ->
      Logger.error(
        "on_deadline_reached for run #{state.run_id} raised: " <>
          Exception.format(:error, e, __STACKTRACE__)
      )

      :drain
  catch
    kind, value ->
      Logger.error(
        "on_deadline_reached for run #{state.run_id} failed: #{inspect({kind, value})}"
      )

      :drain
  end

  # Ready work some agent may still take, or a running task still within its
  # limit (the context's `:task_limit_seconds`, 180 by default): a run held up
  # by one task that is past its limit is not moved to a longer window for it.
  defp has_work?(state) do
    limit_ms = Map.get(state.context, :task_limit_seconds, 180) * 1000
    now = DateTime.utc_now()

    (MapSet.size(state.frontier) > 0 and ready_work_has_taker?(state)) or
      Enum.any?(state.tasks, fn {_id, t} ->
        t.status == :running and
          (t.started_at == nil or DateTime.diff(now, t.started_at, :millisecond) <= limit_ms)
      end)
  end

  # Ready tasks are work only while an agent may still take them: one is
  # connected and not leaving, a dropped one's lease is held for its return,
  # or no agent has taken a task yet (the run's agents may still be starting).
  # A task lost with the run's last agent goes back to the frontier with
  # nobody left to run it; counting it would move the run to a later window
  # that it would sit out to the hard stop. Without an `:agent_lister` the
  # agents are unknown, and ready tasks count.
  defp ready_work_has_taker?(state) do
    not Map.has_key?(state.context, :agent_lister) or not state.agent_seen or
      map_size(state.held_leases) > 0 or
      state
      |> DxCore.Core.Scheduler.TopologyEvaluator.list_agents()
      |> Enum.any?(&(not MapSet.member?(state.leaving, &1.agent_id)))
  end

  defp cancel_timer(ref) when is_reference(ref), do: Process.cancel_timer(ref)
  defp cancel_timer(_), do: :ok

  defp ms_until(at, now), do: max(DateTime.diff(at, now, :millisecond), 0)

  # Only a coordinator-owned run (one with a hard stop) asks to end, and only once.
  defp maybe_stop(%{hard_stop_at: nil} = state, _reason), do: state
  defp maybe_stop(%{stop_requested: true} = state, _reason), do: state

  defp maybe_stop(state, :drained) do
    running? = Enum.any?(state.tasks, fn {_id, t} -> t.status == :running end)

    if state.draining and not running? and not run_finished?(state),
      do: request_stop(state, :drained),
      else: state
  end

  defp maybe_stop(state, :failed) do
    if compute_run_status(state.tasks, state.failed_fast) == :failed,
      do: request_stop(state, :failed),
      else: state
  end

  # The hard stop asks even when a drain already did not: only once overall.
  defp maybe_request_stop(%{hard_stop_at: nil} = state, _reason), do: state
  defp maybe_request_stop(%{stop_requested: true} = state, _reason), do: state
  defp maybe_request_stop(state, reason), do: request_stop(state, reason)

  defp run_finished?(state), do: compute_run_status(state.tasks, state.failed_fast) != :running

  # Runs in the scheduler process: the hook must hand the work to another
  # process (the SaaS one starts a task), never call this scheduler.
  defp request_stop(state, reason) do
    :telemetry.execute([:dxcore, :scheduler, :run_stop_requested], %{count: 1}, %{
      run_id: state.run_id,
      reason: reason
    })

    case Map.get(state.context, :on_run_stopped) do
      {module, function, args} ->
        try do
          apply(module, function, [state.run_id, reason, state.context | args])
        rescue
          e ->
            Logger.error(
              "on_run_stopped for run #{state.run_id} raised: " <>
                Exception.format(:error, e, __STACKTRACE__)
            )
        catch
          kind, value ->
            Logger.error(
              "on_run_stopped for run #{state.run_id} failed: #{inspect({kind, value})}"
            )
        end

      nil ->
        Logger.warning(
          "Run #{state.run_id} reached its #{reason} stop with no on_run_stopped hook"
        )
    end

    %{state | stop_requested: true, draining: true}
  end

  defp do_report_result(task_id, agent_id, {result_atom, exit_code}, state)
       when result_atom in [:success, :failed] do
    with {:ok, %TaskState{assigned_to: ^agent_id, status: :running} = task_state} <-
           Map.fetch(state.tasks, task_id) do
      duration_ms = compute_duration(task_state)
      updated_task = %{task_state | exit_code: exit_code, duration_ms: duration_ms}
      state = %{state | tasks: Map.put(state.tasks, task_id, updated_task)}
      do_report_result(task_id, agent_id, result_atom, state)
    else
      result -> reply_ack_rejection(result, state, agent_id, task_id)
    end
  end

  defp do_report_result(task_id, agent_id, :success, state) do
    with {:ok, %TaskState{assigned_to: ^agent_id, status: :running} = task_state} <-
           Map.fetch(state.tasks, task_id) do
      duration_ms = task_state.duration_ms || compute_duration(task_state)

      updated_task = %{
        task_state
        | status: :done,
          assigned_to: nil,
          completed_by: task_state.assigned_to,
          duration_ms: duration_ms
      }

      tasks = Map.put(state.tasks, task_id, updated_task)

      # Free the agent
      agents =
        case task_state.assigned_to do
          nil -> state.agents
          aid -> Map.delete(state.agents, aid)
        end

      # Recompute frontier with the newly completed task
      {tasks, frontier} = with_frontier(tasks)
      new_state = %{state | tasks: tasks, agents: agents, frontier: frontier}

      # Notify plugin of task completion (wrapped in try/catch for resilience)
      notify_plugin_task_complete(state, task_state, :success)

      {{:ok, compute_run_status(tasks, state.failed_fast)}, new_state}
    else
      result -> reply_ack_rejection(result, state, agent_id, task_id)
    end
  end

  defp do_report_result(task_id, agent_id, :failed, state) do
    with {:ok, %TaskState{assigned_to: ^agent_id, status: :running} = task_state} <-
           Map.fetch(state.tasks, task_id) do
      duration_ms = task_state.duration_ms || compute_duration(task_state)

      updated_task = %{
        task_state
        | status: :failed,
          assigned_to: nil,
          completed_by: task_state.assigned_to,
          duration_ms: duration_ms
      }

      tasks = Map.put(state.tasks, task_id, updated_task)

      # Apply failure strategy
      tasks =
        case state.failure_strategy do
          :continue_all -> propagate_skipped(tasks, task_state.dependents)
          :fail_fast -> skip_all_pending(tasks)
        end

      failed_fast = state.failed_fast || state.failure_strategy == :fail_fast

      # Free the agent
      agents =
        case task_state.assigned_to do
          nil -> state.agents
          aid -> Map.delete(state.agents, aid)
        end

      # Recompute frontier (may be empty after failure propagation)
      {tasks, frontier} = with_frontier(tasks)

      new_state = %{
        state
        | tasks: tasks,
          agents: agents,
          frontier: frontier,
          failed_fast: failed_fast
      }

      # Notify plugin of task completion (wrapped in try/catch for resilience)
      notify_plugin_task_complete(state, task_state, :failed)

      {{:ok, compute_run_status(tasks, failed_fast)}, new_state}
    else
      result -> reply_ack_rejection(result, state, agent_id, task_id)
    end
  end

  defp compute_duration(%{started_at_mono: nil}), do: 0

  defp compute_duration(%{started_at_mono: started}),
    do: System.monotonic_time(:millisecond) - started

  defp reply_ack_rejection({:ok, %TaskState{} = t}, state, agent_id, task_id) do
    log_and_emit_ack_rejected(agent_id, task_id, state.run_id, :wrong_agent_or_status, t)
    {{:error, :not_assigned}, state}
  end

  defp reply_ack_rejection(:error, state, agent_id, task_id) do
    log_and_emit_ack_rejected(agent_id, task_id, state.run_id, :unknown_task, nil)
    {{:error, :unknown_task}, state}
  end

  defp log_and_emit_ack_rejected(agent_id, task_id, run_id, reason, task) do
    log_msg =
      case task do
        %TaskState{} = t ->
          "ACK rejected: agent=#{inspect(agent_id)} task=#{task_id} run=#{run_id} " <>
            "(actual assigned_to=#{inspect(t.assigned_to)}, status=#{t.status})"

        nil ->
          "ACK rejected: agent=#{inspect(agent_id)} task=#{task_id} run=#{run_id} " <>
            "(unknown task)"
      end

    Logger.warning(log_msg)

    :telemetry.execute(
      [:dxcore, :scheduler, :ack_rejected],
      %{count: 1},
      %{agent_id: agent_id, task_id: task_id, run_id: run_id, reason: reason}
    )
  end

  defp notify_plugin_task_complete(state, task_state, result) do
    duration_ms =
      case task_state.started_at_mono do
        nil -> 0
        started -> System.monotonic_time(:millisecond) - started
      end

    agent_info = task_state.agent_info || %AgentInfo{}

    try do
      state.plugin.on_task_complete(task_state, result, duration_ms, agent_info, state.context)
    rescue
      e ->
        Logger.warning("Plugin on_task_complete failed: #{inspect(e)}")
        :ok
    catch
      kind, reason ->
        Logger.warning("Plugin on_task_complete failed (#{kind}): #{inspect(reason)}")
        :ok
    end
  end

  defp notify_plugin_task_assigned(state, task, agent_info),
    do: notify_plugin(state, :on_task_assigned, [task, agent_info, state.context])

  # Calls an optional plugin callback; a failure is logged and ignored.
  defp notify_plugin(state, callback, args) do
    if Code.ensure_loaded?(state.plugin) and
         function_exported?(state.plugin, callback, length(args)) do
      try do
        apply(state.plugin, callback, args)
      rescue
        e -> Logger.warning("Plugin #{callback} failed: #{inspect(e)}")
      catch
        kind, reason ->
          Logger.warning("Plugin #{callback} failed (#{kind}): #{inspect(reason)}")
      end
    end

    :ok
  end

  # Loads the run's graph (`:graph`) or persisted progress (`:state`) with
  # `load`, retrying a failure after each wait in `backoff_ms`, and returns
  # the waits it did not use. A `{:halt, reason}` failure is not retried.
  # Every failed attempt is logged and counted.
  defp load_retrying(what, load, run_id, backoff_ms) do
    case load.(run_id) do
      {:ok, loaded} ->
        {:ok, loaded, backoff_ms}

      {:halt, reason} ->
        load_failed(what, run_id, reason, [])
        {:error, reason}

      {:error, reason} ->
        load_failed(what, run_id, reason, backoff_ms)

        case backoff_ms do
          [] ->
            {:error, reason}

          [wait | rest] ->
            Process.sleep(wait)
            load_retrying(what, load, run_id, rest)
        end
    end
  end

  # The loaded graph, expanded unless `skip_expand?`, becomes `state`'s tasks;
  # a context map the loader returns with it is merged into `state.context`.
  defp load_graph({module, function, args}, run_id, state, skip_expand?) do
    case apply(module, function, [run_id | args]) do
      {:ok, %TaskGraph{} = graph} ->
        {:ok, with_graph(state, graph, skip_expand?)}

      {:ok, %TaskGraph{} = graph, %{} = context_extra} ->
        state = %{state | context: Map.merge(state.context, context_extra)}
        {:ok, with_graph(state, graph, skip_expand?)}

      {:error, reason} ->
        {:error, reason}

      {:halt, reason} ->
        {:halt, reason}

      other ->
        {:error, {:bad_return, other}}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp load_state(nil, _run_id), do: {:ok, %{results: [], leases: []}}

  defp load_state({module, function, args}, run_id)
       when is_atom(module) and is_atom(function) and is_list(args) do
    case apply(module, function, [run_id | args]) do
      {:ok, %{results: results, leases: leases} = loaded}
      when is_list(results) and is_list(leases) ->
        {:ok, Map.take(loaded, [:results, :leases, :deadline_at, :hard_stop_at])}

      other ->
        {:error, {:bad_return, other}}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp load_state(loader, _run_id), do: {:error, {:bad_loader, loader}}

  defp load_failed(what, run_id, reason, backoff_ms) do
    next = if backoff_ms == [], do: "giving up", else: "retrying in #{hd(backoff_ms)} ms"

    Logger.error(
      "Scheduler for run #{run_id} could not load its #{what} (#{next}): #{inspect(reason)}"
    )

    event = if what == :graph, do: :graph_load_failed, else: :state_load_failed

    :telemetry.execute([:dxcore, :scheduler, event], %{count: 1}, %{
      run_id: run_id,
      final: backoff_ms == []
    })
  end

  defp merge_results(loaded, explicit) do
    loaded_ids = MapSet.new(loaded, & &1.task_id)
    loaded ++ Enum.reject(explicit, &MapSet.member?(loaded_ids, &1.task_id))
  end

  # A lease puts a task that has no result back on the agent that was running
  # it, so its result is accepted and nobody else is handed the same work.
  defp restore_leases(tasks, leases) do
    now_mono = System.monotonic_time(:millisecond)

    Enum.reduce(leases, tasks, fn lease, acc ->
      with %{task_id: task_id, agent_id: agent_id} when is_binary(agent_id) <- lease,
           %{^task_id => %TaskState{status: :pending} = task} <- acc do
        Map.put(acc, task_id, %{
          task
          | status: :running,
            assigned_to: agent_id,
            agent_info: %AgentInfo{agent_id: agent_id},
            started_at_mono: now_mono - elapsed_ms(Map.get(lease, :assigned_at)),
            started_at: Map.get(lease, :assigned_at),
            ready_at: Map.get(lease, :ready_at)
        })
      else
        _ -> acc
      end
    end)
  end

  defp elapsed_ms(%DateTime{} = at),
    do: max(DateTime.diff(DateTime.utc_now(), at, :millisecond), 0)

  defp elapsed_ms(_), do: 0

  defp agents_from_tasks(tasks) do
    for {task_id, %TaskState{status: :running, assigned_to: agent_id}} <- tasks,
        is_binary(agent_id),
        into: %{},
        do: {agent_id, task_id}
  end

  # Every lease in `held` gets a fresh window of `:lease_grace_ms`.
  defp hold_leases(state, []), do: state

  defp hold_leases(state, held) do
    deadline = System.monotonic_time(:millisecond) + state.lease_grace_ms

    held_leases =
      Enum.reduce(held, state.held_leases, fn {task_id, agent_id}, acc ->
        Map.put(acc, task_id, {agent_id, deadline})
      end)

    schedule_lease_check(%{state | held_leases: held_leases})
  end

  # One timer at a time, for the earliest deadline. A lease added while it
  # runs has a later deadline (every window is the same length), so the
  # check it triggers reschedules for that one.
  defp schedule_lease_check(%{lease_timer: nil, held_leases: held} = state)
       when map_size(held) > 0 do
    next = held |> Map.values() |> Enum.map(&elem(&1, 1)) |> Enum.min()
    delay = max(next - System.monotonic_time(:millisecond), 0)
    %{state | lease_timer: Process.send_after(self(), :check_held_leases, delay)}
  end

  defp schedule_lease_check(state), do: state

  defp release_tasks_held_by(state, agent_id, keep_task_id, reason) do
    state.tasks
    |> Enum.filter(fn {id, t} ->
      t.status == :running and t.assigned_to == agent_id and id != keep_task_id
    end)
    |> Enum.reduce(state, fn {task_id, _t}, acc ->
      if reason == :reported_other do
        Logger.warning(
          "Task #{task_id} of run #{state.run_id} was held by #{inspect(agent_id)}, " <>
            "which reported another result; releasing it"
        )
      end

      release_task(acc, task_id)
    end)
  end

  # A released task goes back to the frontier, or is skipped once a
  # :fail_fast run has failed (it would never have started then). The
  # plugin hears of it so a persisted lease does not outlive it.
  defp release_task(state, task_id) do
    task = state.tasks[task_id]
    status = if state.failed_fast, do: :skipped, else: :pending

    {tasks, frontier} =
      state.tasks
      |> Map.put(task_id, %{task | status: status, assigned_to: nil, started_at: nil})
      |> with_frontier()

    holder = task.assigned_to

    agents =
      case state.agents do
        %{^holder => ^task_id} -> Map.delete(state.agents, holder)
        agents -> agents
      end

    notify_plugin(state, :on_task_released, [task, state.context])

    %{
      state
      | tasks: tasks,
        agents: agents,
        frontier: frontier,
        held_leases: Map.delete(state.held_leases, task_id)
    }
  end

  # Wakes the session's idle agents. The payload carries this scheduler's pid
  # so they skip the registry lookup (#2143).
  defp broadcast_tasks_available(state) do
    case state.context do
      %{endpoint: endpoint, agent_topic: topic} when not is_nil(endpoint) and is_binary(topic) ->
        endpoint.broadcast(topic, "tasks_available", %{
          scheduler_pid: self(),
          run_id: state.run_id
        })

      _ ->
        :ok
    end
  end

  defp build_initial_tasks(%TaskGraph{tasks: graph_tasks}, run_id) do
    Map.new(graph_tasks, fn {id, t} ->
      {id,
       %TaskState{
         task_id: t.task_id,
         task: t.task,
         package: t.package,
         hash: t.hash,
         command: t.command,
         deps: t.deps,
         dependents: t.dependents,
         shard: t.shard,
         requirements: t.requirements,
         status: if(t.cache_status == :hit, do: :done, else: :pending),
         assigned_to: nil,
         completed_by: nil,
         run_id: run_id,
         agent_info: nil,
         started_at_mono: nil,
         exit_code: nil,
         duration_ms: nil,
         cache_status: t.cache_status
       }}
    end)
  end

  defp apply_rehydration(tasks, [], _failure_strategy), do: tasks

  defp apply_rehydration(tasks, results, failure_strategy) do
    tasks =
      Enum.reduce(results, tasks, fn r, acc ->
        case Map.fetch(acc, r.task_id) do
          # task no longer in graph (e.g. cache flip), skip
          :error ->
            acc

          {:ok, task} ->
            Map.put(acc, r.task_id, %{
              task
              | status: r.status,
                duration_ms: r.duration_ms,
                exit_code: Map.get(r, :exit_code, task.exit_code),
                completed_by: r.agent_id,
                assigned_to: nil
            })
        end
      end)

    case failure_strategy do
      :fail_fast ->
        # Mirror the live :fail_fast path: a single failure short-circuits the
        # entire run by skipping every still-pending task, regardless of
        # dependency. propagate_rehydrated_failures only handles dependents,
        # which would leave independent tasks runnable on the rehydrated
        # scheduler.
        if Enum.any?(results, &(&1.status == :failed)) do
          skip_all_pending(tasks)
        else
          tasks
        end

      _ ->
        propagate_rehydrated_failures(tasks)
    end
  end

  defp propagate_rehydrated_failures(tasks) do
    failed_dependents =
      tasks
      |> Enum.filter(fn {_id, t} -> t.status == :failed end)
      |> Enum.flat_map(fn {_id, t} -> t.dependents end)

    Enum.reduce(failed_dependents, tasks, fn dep_id, acc ->
      propagate_skipped(acc, [dep_id])
    end)
  end

  defp failed_fast_from_results(results, :fail_fast),
    do: Enum.any?(results, &(&1.status == :failed))

  defp failed_fast_from_results(_, _), do: false

  # The frontier of `tasks`, with each task that just entered it stamped
  # with when it became ready. A task keeps its first ready time: one
  # released back to the frontier was ready since then.
  defp with_frontier(tasks) do
    frontier = compute_frontier(tasks)
    now = DateTime.utc_now()

    tasks =
      Enum.reduce(frontier, tasks, fn id, acc ->
        case acc do
          %{^id => %TaskState{ready_at: nil} = task} -> Map.put(acc, id, %{task | ready_at: now})
          _ -> acc
        end
      end)

    {tasks, frontier}
  end

  defp compute_frontier(tasks) do
    tasks
    |> Enum.filter(fn {_id, t} ->
      t.status == :pending and
        Enum.all?(t.deps, fn dep ->
          case tasks[dep] do
            # A dependency on a task absent from the graph (e.g. a <NONEXISTENT>
            # no-op the dispatcher dropped) is treated as already-satisfied
            # rather than blocking the dependent forever. See #4154.
            nil -> true
            dep_task -> dep_task.status in [:done, :skipped]
          end
        end)
    end)
    |> MapSet.new(fn {id, _t} -> id end)
  end

  defp propagate_skipped(tasks, dependent_ids) do
    Enum.reduce(dependent_ids, tasks, fn dep_id, acc ->
      dep_task = acc[dep_id]

      if dep_task && dep_task.status == :pending do
        updated = %{dep_task | status: :skipped}
        acc = Map.put(acc, dep_id, updated)
        propagate_skipped(acc, dep_task.dependents)
      else
        acc
      end
    end)
  end

  @doc false
  def skip_all_pending(tasks) do
    Map.new(tasks, fn {id, task} ->
      if task.status == :pending do
        {id, %{task | status: :skipped}}
      else
        {id, task}
      end
    end)
  end

  @doc """
  The summary a scheduler would give for `graph` with `results` applied, built
  without starting one: for a run that already finished, whose scheduler is
  gone.
  """
  def offline_summary(%TaskGraph{} = graph, run_id, results, failure_strategy) do
    tasks = graph |> build_initial_tasks(run_id) |> apply_rehydration(results, failure_strategy)

    build_summary(%{
      tasks: tasks,
      failed_fast: failed_fast_from_results(results, failure_strategy)
    })
  end

  defp build_summary(state) do
    tasks_list =
      state.tasks
      |> Enum.map(fn {_id, t} ->
        %{
          task_id: t.task_id,
          package: t.package,
          task: t.task,
          status: t.status,
          cached: t.cache_status == :hit,
          agent_id: t.completed_by || t.assigned_to,
          duration_ms: t.duration_ms,
          exit_code: t.exit_code
        }
      end)
      |> Enum.sort_by(& &1.task_id)

    done_non_cached = Enum.count(tasks_list, &(&1.status == :done and not &1.cached))
    cached = Enum.count(tasks_list, & &1.cached)
    failed = Enum.count(tasks_list, &(&1.status == :failed))
    skipped = Enum.count(tasks_list, &(&1.status == :skipped))

    failures =
      state.tasks
      |> Enum.filter(fn {_id, t} -> t.status == :failed end)
      |> Enum.map(fn {_id, t} ->
        %{
          task_id: t.task_id,
          agent_id: t.completed_by || t.assigned_to,
          duration_ms: t.duration_ms,
          exit_code: t.exit_code
        }
      end)
      |> Enum.sort_by(& &1.task_id)

    %{
      status: compute_run_status(state.tasks, state.failed_fast),
      tasks: tasks_list,
      counts: %{passed: done_non_cached, failed: failed, skipped: skipped, cached: cached},
      failures: failures
    }
  end

  @doc false
  def compute_run_status(tasks, failed_fast) do
    statuses = tasks |> Map.values() |> Enum.map(& &1.status)

    cond do
      failed_fast and Enum.all?(statuses, &(&1 in [:done, :failed, :skipped])) ->
        :failed

      Enum.any?(statuses, &(&1 == :failed)) and
          Enum.all?(statuses, &(&1 in [:done, :failed, :skipped])) ->
        :failed

      Enum.all?(statuses, &(&1 in [:done, :skipped])) ->
        :complete

      true ->
        :running
    end
  end
end
