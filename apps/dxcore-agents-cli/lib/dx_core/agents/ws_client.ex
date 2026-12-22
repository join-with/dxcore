defmodule DxCore.Agents.WsClient do
  @moduledoc """
  WebSocket client for connecting to the Phoenix coordinator.

  Wraps Slipstream to provide a simple API that forwards channel
  messages to a caller process. Handles connection, joining a topic,
  pushing messages, and automatic reconnection with a configurable
  timeout deadline.

  When the connection drops, the client uses exponential backoff
  (100ms, 500ms, 1s, 2s, 5s) and gives up after the reconnect
  timeout (default `DxCore.Agents.CLI.LostCoordinator.reconnect_timeout_ms/0`),
  stopping with `{:shutdown, :reconnect_timeout}`.

  ## Options

    * `:url` - WebSocket URL (required)
    * `:topic` - Phoenix channel topic to join (required)
    * `:caller` - PID to receive channel messages (required)
    * `:token` - authentication token (optional)
    * `:reconnect_timeout_ms` - max time in ms to keep retrying (default
      `DxCore.Agents.CLI.LostCoordinator.reconnect_timeout_ms/0`)

  ## Usage

      {:ok, client} = WsClient.start_link(
        url: "ws://localhost:4000/agent/websocket",
        topic: "agent:lobby",
        caller: self(),
        reconnect_timeout_ms: 30_000
      )

      # Caller receives:
      #   {:joined, topic}
      #   {:channel_message, topic, event, payload}
      #   {:join_error, topic, reason}
      #   {:disconnected, reason}

      WsClient.push(client, "agent_ready", %{"agent_id" => "agent-1"})

  Every (re)join sends the params last set with `set_join_params/2` (`%{}`
  until then).
  """

  use Slipstream

  require Logger

  @reconnect_after_msec [100, 500, 1_000, 2_000, 5_000]

  # --- Public API ---

  @doc "Start the WebSocket client and connect to the coordinator."
  def start_link(opts) do
    url = Keyword.fetch!(opts, :url)
    topic = Keyword.fetch!(opts, :topic)
    caller = Keyword.fetch!(opts, :caller)
    token = Keyword.get(opts, :token)

    reconnect_timeout_ms =
      Keyword.get(
        opts,
        :reconnect_timeout_ms,
        DxCore.Agents.CLI.LostCoordinator.reconnect_timeout_ms()
      )

    config = %{
      url: url,
      topic: topic,
      caller: caller,
      token: token,
      reconnect_timeout_ms: reconnect_timeout_ms
    }

    Slipstream.start_link(__MODULE__, config)
  end

  @doc "Push an event with a payload to the joined channel."
  def push(client, event, payload) do
    GenServer.cast(client, {:push, event, payload})
  end

  @doc "Push an event and wait for the server reply (synchronous)."
  def push_and_wait(client, event, payload, timeout \\ 30_000) do
    GenServer.call(client, {:push_and_wait, event, payload}, timeout)
  end

  @doc """
  Push an event and return once it has gone to the connection, without
  waiting for a server reply (the coordinator replies to none of an agent's
  events). For a push that must be on the wire before the process exits.
  """
  def push_sync(client, event, payload, timeout \\ 10_000) do
    GenServer.call(client, {:push_sync, event, payload}, timeout)
  end

  @doc "Set the params sent with every later join, i.e. each rejoin after a reconnect."
  def set_join_params(client, params) when is_map(params) do
    GenServer.cast(client, {:set_join_params, params})
  end

  # --- Slipstream Callbacks ---

  @impl Slipstream
  def init(config) do
    socket =
      new_socket()
      |> assign(:topic, config.topic)
      |> assign(:caller, config.caller)
      |> assign(:pending_replies, %{})
      |> assign(:reconnect_timeout_ms, config.reconnect_timeout_ms)
      |> assign(:reconnect_deadline, nil)
      |> assign(:join_params, %{})

    uri = append_token_param(config.url, config.token)
    {:ok, connect!(socket, uri: uri, reconnect_after_msec: @reconnect_after_msec)}
  end

  @impl Slipstream
  def handle_connect(socket) do
    topic = socket.assigns.topic
    Logger.info("[ws_client] Connected, joining #{topic}")
    {:ok, join(assign(socket, :reconnect_deadline, nil), topic, socket.assigns.join_params)}
  end

  @impl Slipstream
  def handle_join(topic, _response, socket) do
    Logger.info("[ws_client] Joined #{topic}")
    send(socket.assigns.caller, {:joined, topic})
    {:ok, socket}
  end

  @impl Slipstream
  def handle_message(topic, event, payload, socket) do
    send(socket.assigns.caller, {:channel_message, topic, event, payload})
    {:ok, socket}
  end

  @impl Slipstream
  def handle_reply(ref, reply, socket) do
    case Map.pop(socket.assigns.pending_replies, ref) do
      {nil, _pending} ->
        # Not a tracked reply, ignore
        {:ok, socket}

      {from, pending} ->
        GenServer.reply(from, reply)
        {:ok, assign(socket, :pending_replies, pending)}
    end
  end

  @impl Slipstream
  def handle_disconnect(reason, socket) do
    Logger.warning("[ws_client] Disconnected: #{inspect(reason)}, attempting reconnect...")
    send(socket.assigns.caller, {:disconnected, reason})

    now = System.monotonic_time(:millisecond)
    deadline = socket.assigns.reconnect_deadline || now + socket.assigns.reconnect_timeout_ms
    socket = assign(socket, :reconnect_deadline, deadline)

    if now >= deadline do
      Logger.error(
        "[ws_client] Reconnect timeout exceeded " <>
          "(limit: #{socket.assigns.reconnect_timeout_ms}ms), giving up"
      )

      {:stop, {:shutdown, :reconnect_timeout}, socket}
    else
      reconnect(socket)
    end
  end

  # A channel that crashed on the server (`phx_error`, reason `{:error, _}`)
  # or a join that failed (`"join crashed"`, `"unauthorized"` from a failed
  # lookup) is rejoined, with backoff, on the same connection; the connection
  # staying up means no reconnect would ever rejoin it. The coordinator's
  # final refusals are the caller's to handle; the caller also bounds how
  # long the retries go on.
  @final_join_refusals ["session_finished", "run_not_found", "invalid_join_params"]

  @impl Slipstream
  def handle_topic_close(topic, reason, socket) do
    Logger.warning("[ws_client] Topic #{topic} closed: #{inspect(reason)}")
    send(socket.assigns.caller, {:topic_closed, topic, reason})

    case reason do
      {:error, _payload} -> rejoin_topic(socket, topic)
      {:failed_to_join, %{"reason" => r}} when r in @final_join_refusals -> {:ok, socket}
      {:failed_to_join, _payload} -> rejoin_topic(socket, topic)
      _ -> {:ok, socket}
    end
  end

  defp rejoin_topic(socket, topic) do
    case rejoin(socket, topic, socket.assigns.join_params) do
      {:ok, socket} -> {:ok, socket}
      {:error, _reason} -> {:ok, socket}
    end
  end

  # --- GenServer handlers for push API ---

  @impl Slipstream
  def handle_call({:push_and_wait, event, payload}, from, socket) do
    topic = socket.assigns.topic

    case safe_push(socket, topic, event, payload) do
      {:ok, ref} ->
        pending = Map.put(socket.assigns.pending_replies, ref, from)
        {:noreply, assign(socket, :pending_replies, pending)}

      {:error, reason} ->
        Logger.warning("[ws_client] push_and_wait failed: #{inspect(reason)}")
        {:reply, {:error, reason}, socket}
    end
  end

  @impl Slipstream
  def handle_call({:push_sync, event, payload}, _from, socket) do
    case safe_push(socket, socket.assigns.topic, event, payload) do
      {:ok, _ref} ->
        {:reply, :ok, socket}

      {:error, reason} ->
        Logger.warning("[ws_client] push_sync failed: #{inspect(reason)}")
        {:reply, {:error, reason}, socket}
    end
  end

  @impl Slipstream
  def handle_cast({:set_join_params, params}, socket) do
    {:noreply, assign(socket, :join_params, params)}
  end

  @impl Slipstream
  def handle_cast({:push, event, payload}, socket) do
    topic = socket.assigns.topic

    case safe_push(socket, topic, event, payload) do
      {:ok, _ref} ->
        {:noreply, socket}

      {:error, reason} ->
        Logger.warning("[ws_client] Push failed: #{inspect(reason)}")
        {:noreply, socket}
    end
  end

  # Slipstream.push/4 ultimately does a GenServer.call against slipstream's
  # internal connection process. If that process exits between the alive
  # check and the call (e.g. server-initiated close during a coordinator
  # rolling redeploy), the call propagates an :exit signal that would
  # otherwise crash this GenServer. Catch it and surface as {:error, reason}
  # so handle_disconnect can drive the reconnect (#2357).
  defp safe_push(socket, topic, event, payload) do
    try do
      push(socket, topic, event, payload)
    catch
      :exit, reason -> {:error, {:transport_down, reason}}
    end
  end

  defp append_token_param(url, nil), do: url

  defp append_token_param(url, token) do
    uri = URI.parse(url)
    query = if uri.query, do: uri.query <> "&token=#{token}", else: "token=#{token}"
    URI.to_string(%{uri | query: query})
  end
end
