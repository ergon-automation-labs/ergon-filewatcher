defmodule BotArmyFileWatcher.NATS.Consumer do
  @moduledoc """
  NATS message consumer for Filewatcher Bot.

  Filewatcher is primarily a watcher (publishes signals),
  not a subscriber, but this module handles any request/reply
  for file status queries.
  """

  use GenServer
  require Logger

  alias BotArmyLibraryRuntime.NATS.Reply

  @version Mix.Project.config()[:version]
  @reconnect_delay_ms 5000

  # Register subjects with their metadata for runtime discovery
  @subjects [
    %{
      subject: "filewatcher.status.query",
      type: :request_reply,
      description: "Query current filewatcher status"
    },
    %{
      subject: "filewatcher.git_status.query",
      type: :request_reply,
      description: "Query git status for a directory"
    },
    %{
      subject: "context.state.desired",
      type: :subscribe,
      description: "Subscribe to context state changes (directory changes)"
    },
    %{
      subject: "context.state.query",
      type: :request_reply,
      description: "Request/reply for filewatcher context queries"
    },
    %{
      subject: "context.signal.filewatcher",
      type: :publish,
      description: "Filewatcher context signal"
    },
    %{subject: "events.filewatcher.git_status", type: :publish, description: "Git status event"},
    %{
      subject: "events.filewatcher.dirty_repo_warning",
      type: :publish,
      description: "Dirty repo warning event"
    },
    %{subject: "system.health", type: :publish, description: "System health signal"},
    %{subject: "bot.filewatcher.pulse", type: :publish, description: "Filewatcher pulse signal"}
  ]

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    Logger.info("[Filewatcher] Starting NATS consumer")

    state = %{
      subscriptions: [],
      conn: nil,
      opts: opts
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    case GenServer.call(BotArmyLibraryRuntime.NATS.Connection, :get_connection, 5000) do
      {:ok, conn} ->
        Logger.info("[Filewatcher] Connected to NATS")

        # Register subjects for runtime discovery
        deployment_status =
          Application.get_env(:bot_army_filewatcher, :deployment_status, "experimental")

        case register_with_retry("filewatcher", @subjects, @version, deployment_status, 0) do
          :ok ->
            {:noreply, %{state | conn: conn}}

          :error ->
            Logger.warning("Could not register with registry, retrying in 1s")
            Process.send_after(self(), :connect_retry, 1_000)
            {:noreply, state}
        end

      {:error, _reason} ->
        Logger.warning("[Filewatcher] NATS connection not ready, will retry")
        Process.send_after(self(), :connect_retry, @reconnect_delay_ms)
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:connect_retry, state) do
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info({:nats, :disconnected}, state) do
    Logger.warning("[Filewatcher] Disconnected from NATS")
    {:noreply, %{state | conn: nil}}
  end

  @impl true
  def handle_info({:nats, :connected}, state) do
    Logger.info("[Filewatcher] Reconnected to NATS")
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info({:msg, msg}, state) do
    BotArmyLibraryRuntime.Tracing.with_consumer_span(msg.topic, Map.get(msg, :headers, []), fn ->
      Logger.debug("[Filewatcher] Received NATS message on subject: #{msg.topic}")

      case msg.topic do
        "context.state.desired" ->
          handle_context_desired(msg, state)

        "context.state.query" ->
          handle_context_query(msg, state)

        _ when msg.reply_to ->
          handle_request(msg, state)

        _ ->
          nil
      end
    end)

    {:noreply, state}
  end

  # Request handlers

  defp handle_request(msg, state) do
    case msg.topic do
      "filewatcher.status.query" ->
        response = %{
          "ok" => true,
          "schema_version" => "1.0",
          "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
          "status" => %{
            "watching" => true,
            "watch_interval_ms" => 1000
          }
        }

        BotArmyLibraryRuntime.NATS.Reply.ok(response)
        send_response(state, msg.reply_to, response)

      "filewatcher.git_status.query" ->
        handle_git_status_query(msg, state)

      _ ->
        Logger.debug("[Filewatcher] Unknown request subject: #{msg.topic}")
    end
  end

  defp handle_git_status_query(msg, state) do
    with {:ok, payload} <- Jason.decode(msg.body),
         directory <- Map.get(payload, "directory", System.cwd!()) do
      case get_git_status(directory) do
        {:ok, status} ->
          response = %{
            "ok" => true,
            "schema_version" => "1.0",
            "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
            "directory" => directory,
            "status" => status
          }

          BotArmyLibraryRuntime.NATS.Reply.ok(response)
          send_response(state, msg.reply_to, response)

        {:error, reason} ->
          response = %{
            "ok" => false,
            "schema_version" => "1.0",
            "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
            "error" => inspect(reason)
          }

          BotArmyLibraryRuntime.NATS.Reply.error(inspect(reason), :git_status_error)
          send_response(state, msg.reply_to, response)
      end
    else
      _ ->
        response = %{
          "ok" => false,
          "schema_version" => "1.0",
          "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
          "error" => "Invalid request payload"
        }

        BotArmyLibraryRuntime.NATS.Reply.error("Invalid request payload", :validation_error)
        send_response(state, msg.reply_to, response)
    end
  end

  defp get_git_status(dir) do
    cmd = "cd #{shell_escape(dir)} && git status --porcelain 2>/dev/null"

    case System.cmd("bash", ["-c", cmd], stderr: :merge) do
      {output, 0} ->
        lines = String.split(String.trim(output), "\n")
        lines = Enum.filter(lines, &(&1 != ""))

        status = %{
          untracked: Enum.count(lines, &String.starts_with?(&1, "??")),
          staged: Enum.count(lines, &String.match?(&1, ~r/^[AMDR]/)),
          unstaged: Enum.count(lines, &String.match?(&1, ~r/^.[AMDR]/)),
          total: Enum.count(lines),
          lines: lines
        }

        {:ok, status}

      {_, _} ->
        # Check if it's a git repo
        if File.exists?(Path.join(dir, ".git")) do
          {:error, "git command failed"}
        else
          {:error, "not_a_git_repo"}
        end
    end
  end

  defp shell_escape(path) do
    String.replace(path, "'", "'\\''")
  end

  defp send_response(state, reply_to, response) do
    if state.conn do
      Gnat.pub(state.conn, reply_to, Jason.encode!(response))
    end
  end

  # Context handlers

  defp handle_context_desired(msg, state) do
    case Jason.decode(msg.body) do
      {:ok, payload} ->
        process_context_change(msg, payload, state)

      _ ->
        Logger.debug("[Filewatcher] Invalid context.state.desired payload")
    end

    {:noreply, state}
  end

  defp process_context_change(msg, payload, state) do
    mode = Map.get(payload, "mode")
    path = Map.get(payload, "path")

    if mode == "context_change" and path do
      case get_git_status(path) do
        {:ok, status} -> handle_git_status_change(msg, path, status, state)
        {:error, _reason} -> nil
      end
    end
  end

  defp handle_git_status_change(msg, path, status, state) do
    total = status.untracked + status.staged + status.unstaged

    if total > 0 do
      publish_git_change_signal(path, status)
      send_context_response(msg, status, state)
    end
  end

  defp publish_git_change_signal(path, status) do
    context_update = %{
      "event" => "context.signal.filewatcher",
      "event_id" => UUID.uuid4(),
      "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
      "source" => "bot_army_filewatcher",
      "signal" => %{
        "type" => "git_changes",
        "path" => path,
        "status" => status,
        "confidence" => "suggested"
      }
    }

    BotArmyLibraryRuntime.NATS.Publisher.publish("context.signal.filewatcher", context_update)
  end

  defp send_context_response(msg, status, state) when msg.reply_to do
    total = status.untracked + status.staged + status.unstaged

    response = %{
      "ok" => true,
      "schema_version" => "1.0",
      "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
      "has_updates" => total > 0,
      "updates" => %{
        "untracked" => status.untracked,
        "staged" => status.staged,
        "unstaged" => status.unstaged,
        "suggestion" =>
          if(status.staged + status.unstaged > 0,
            do: "Run tests?",
            else: "Repo has untracked files"
          )
      }
    }

    send_response(state, msg.reply_to, response)
  end

  defp send_context_response(_msg, _status, _state), do: nil

  defp handle_context_query(msg, state) do
    # Handle queries for filewatcher context
    reply_to = Map.get(msg, :reply_to)

    if reply_to do
      # Get current git status for current directory
      case get_git_status(System.cwd!()) do
        {:ok, status} ->
          response = %{
            "ok" => true,
            "schema_version" => "1.0",
            "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
            "has_changes" => status.total > 0,
            "git_status" => status,
            "suggestion" =>
              if(status.staged + status.unstaged > 0, do: "Run tests?", else: "All clean")
          }

          send_response(state, reply_to, response)

        {:error, reason} ->
          response = %{
            "ok" => false,
            "schema_version" => "1.0",
            "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
            "error" => inspect(reason)
          }

          send_response(state, reply_to, response)
      end
    end

    {:noreply, state}
  end

  defp register_with_retry(_bot, _subjects, _version, _status, attempts) when attempts > 3 do
    :error
  end

  defp register_with_retry(bot, subjects, version, status, attempts) do
    BotArmyLibraryRuntime.Registry.register(bot, subjects, version, status)
    :ok
  rescue
    _e ->
      Process.sleep(100 * (attempts + 1))
      register_with_retry(bot, subjects, version, status, attempts + 1)
  end
end
