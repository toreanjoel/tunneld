defmodule Tunneld.Machines do
  @moduledoc """
  Machine registry and SSH-backed control plane for managed Linux boxes.

  Each managed machine is a record in `machines.json`:

      %{
        "id" => "uuid",
        "name" => "human label",
        "address" => "host or ip",
        "ssh_port" => 22,
        "kind" => "host",
        "location" => "local" | "remote",
        "added_at" => "ISO8601",
        "capabilities" => %{...} | nil,
        "last_seen" => "ISO8601" | nil,
        "status" => "enrolled" | "probing" | "ready" | "unreachable"
      }

  `location` distinguishes machines reachable on the gateway's own subnet
  (`"local"`) from machines reached over the internet (`"remote"`).

  State on disk is a hint. Live state (listeners, capabilities) is always
  queried from the machine over SSH, never trusted from the cache.

  SSH is shelled out to `ssh` with ControlMaster multiplexing so repeated
  commands (list, exec, probe) reuse one master connection per machine.
  In mock mode (`:mock_data`), no SSH is performed and probe responses are
  stubbed so the full enroll -> probe -> list loop works on a laptop.
  """

  require Logger

  alias Tunneld.Machines.{Store, SSH, Runtime}

  @pubsub_topic "component:machines"

  @doc "List all enrolled machines (from disk; status is a hint)."
  def list, do: Store.all()

  @doc "Fetch a single machine by id."
  def get(id), do: Store.get(id)

  @doc """
  Infer whether a machine address is local (on the gateway's own subnet) or
  remote, based on the configured gateway IP.
  """
  def infer_location(address) when is_binary(address) do
    same_subnet?(address, Tunneld.Config.gateway_ip())
  end

  defp same_subnet?(address, gateway) do
    with {:ok, a} <- parse_ip4(address),
         {:ok, g} <- parse_ip4(gateway) do
      ({a, g} |> same_prefix?() && "local") || "remote"
    else
      _ -> "remote"
    end
  end

  defp same_prefix?({[a, b, c, _], [a, b, c, _]}), do: true
  defp same_prefix?(_), do: false

  defp parse_ip4(str) do
    case :inet.parse_address(String.to_charlist(str)) do
      {:ok, {a, b, c, d}} -> {:ok, [a, b, c, d]}
      _ -> :error
    end
  end

  @doc """
  Enroll a new machine. Generates an Ed25519 keypair, stores the private
  half on tunneld (mode 600), returns the public half for the operator to
  install on the target. Does not probe yet — call `probe/1` after the
  operator has installed the key.
  """
  def enroll(params) when is_map(params) do
    name = String.trim(params["name"] || "")
    address = String.trim(params["address"] || "")
    ssh_port = params["ssh_port"] || 22
    ssh_user = String.trim(params["ssh_user"] || "root")
    kind = params["kind"] || "host"
    location = params["location"] || infer_location(address)

    cond do
      name == "" ->
        {:error, "name is required"}

      address == "" ->
        {:error, "address is required"}

      location not in ["local", "remote"] ->
        {:error, "location must be local or remote"}

      true ->
        id = UUID.uuid4()
        {pub, priv} = SSH.generate_keypair()
        :ok = SSH.store_key(id, priv)

        record = %{
          "id" => id,
          "name" => name,
          "address" => address,
          "ssh_port" => ssh_port,
          "ssh_user" => ssh_user,
          "kind" => kind,
          "location" => location,
          "added_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "capabilities" => nil,
          "last_seen" => nil,
          "status" => "enrolled"
        }

        :ok = Store.put(record)
        broadcast(:added, record)
        {:ok, %{"id" => id, "public_key" => pub, "machine" => record}}
    end
  end

  @doc """
  Probe a machine's capabilities over SSH (or mock). Stores the result
  against the machine record and broadcasts an update.
  """
  def probe(id) do
    with {:ok, machine} <- Store.get(id) do
      do_probe(machine)
    end
  end

  @doc "List listening sockets on a machine (runtime-agnostic, live over SSH or mock)."
  def listeners(id) do
    with {:ok, machine} <- Store.get(id),
         {:ok, listeners} <- Runtime.listeners(machine) do
      {:ok, listeners}
    end
  end

  # Timeout for remote teardown operations (seconds)
  @teardown_timeout_ms 5_000

  @doc """
  Remove a machine from the registry and delete its keypair.

  Remote cleanup (egress, overlay) is attempted with a timeout. If the target
  host is unreachable, local state is still deleted - a dead host cannot block
  machine removal.
  """
  def remove(id) do
    case Store.get(id) do
      {:error, :not_found} ->
        {:error, "not found"}

      {:ok, machine} ->
        # Clients enrolled against this machine dial its address, so they go
        # with it. Done before the remote teardown so their peers are gone from
        # the gateway even if the machine itself is unreachable.
        _ = Tunneld.Clients.revoke_for_machine(id)

        # Local teardown first and unconditionally. It only touches the gateway,
        # so it cannot block, and doing it after the remote attempt meant a dead
        # host took the whole budget and left gateway state behind.
        _ = Tunneld.Egress.cleanup_machine(machine)
        _ = Tunneld.Overlay.remove_overlay_ip(machine)
        _ = Tunneld.Overlay.remove_peer_local(machine)

        # Then the target's half, which may well be unreachable.
        teardown_result = attempt_remote_teardown(machine)

        # Always delete local state, regardless of remote teardown outcome
        :ok = Store.delete(id)
        SSH.delete_key(id)
        broadcast(:removed, %{"id" => id})

        case teardown_result do
          :ok -> :ok
          {:error, reason} -> {:ok, %{warning: "Remote cleanup failed: #{reason}"}}
        end
    end
  end

  defp attempt_remote_teardown(machine) do
    task =
      Task.async(fn ->
        try do
          _ = Tunneld.Overlay.remove_peer_remote(machine)
          :ok
        rescue
          e -> {:error, Exception.message(e)}
        catch
          :exit, reason -> {:error, "Exit: #{inspect(reason)}"}
        end
      end)

    case Task.yield(task, @teardown_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      nil -> {:error, "timeout - host unreachable"}
    end
  end

  @doc "Subscribe to machine updates (PubSub)."
  def subscribe do
    Phoenix.PubSub.subscribe(Tunneld.PubSub, @pubsub_topic)
  end

  @doc "Startup recovery: probe all enrolled machines and mark unreachable ones."
  def recover_all do
    for machine <- Store.all() do
      case do_probe(machine) do
        {:ok, _} -> :ok
        {:error, reason} -> mark_unreachable(machine, reason)
      end
    end

    :ok
  end

  # The liveness check must not ride the ControlMaster socket: a machine that
  # was powered off or suspended leaves a dead master behind, and reusing it
  # hangs past ConnectTimeout until the TCP retransmit timeout expires. A
  # fresh, mux-free connection with BatchMode and a short timeout bounds it.
  @liveness_ssh_opts [
    ssh_opts: [
      "-o",
      "ControlPath=none",
      "-o",
      "ControlMaster=no",
      "-o",
      "BatchMode=yes",
      "-o",
      "ConnectTimeout=5"
    ]
  ]

  @doc """
  Lightweight liveness pass: one `true` command per machine over SSH.

  Only machines already `ready` or `unreachable` are checked: a machine
  mid-enrollment has no installed key yet and would flip to a wrong status,
  and a `ready` machine must never be demoted to `ready`-with-nil-capabilities
  by an unprompted pass. Machines that answer go `ready` (with a fresh
  `last_seen`), machines that do not go `unreachable`. The record is
  re-read from the store just before writing, so a machine removed during the
  slow SSH call is not resurrected and a concurrent probe's capabilities are
  not overwritten. Status and `last_seen` are only written — and only
  broadcast — when the status actually changes. Driven on a timer by
  `Tunneld.Machines.LivenessMonitor`.
  """
  def liveness_pass do
    for machine <- Store.all(), machine["status"] in ["ready", "unreachable"] do
      live? = match?({:ok, _}, SSH.run(machine, "true", @liveness_ssh_opts))
      new_status = if live?, do: "ready", else: "unreachable"

      if machine["status"] != new_status do
        cond do
          # unreachable -> ready with no cached capabilities: a plain status
          # flip would leave a `ready` machine with nil capabilities, so run
          # the full probe instead (it refills caps, last_seen and status).
          live? and is_nil(machine["capabilities"]) ->
            do_probe(machine)

          true ->
            case Store.get(machine["id"]) do
              {:ok, fresh} ->
                updated =
                  fresh
                  |> Map.put("status", new_status)
                  |> Map.put("last_seen", DateTime.utc_now() |> DateTime.to_iso8601())

                :ok = Store.put(updated)
                broadcast(:updated, updated)

              {:error, :not_found} ->
                # Removed mid-pass; nothing to update.
                :ok
            end
        end
      end
    end

    :ok
  end

  defp broadcast(event, payload) do
    Phoenix.PubSub.broadcast(Tunneld.PubSub, @pubsub_topic, %{
      id: "machines",
      event: event,
      data: payload
    })
  end

  defp do_probe(machine) do
    with {:ok, caps} <- Runtime.probe(machine) do
      updated =
        machine
        |> Map.put("capabilities", caps)
        |> Map.put("last_seen", DateTime.utc_now() |> DateTime.to_iso8601())
        |> Map.put("status", "ready")

      :ok = Store.put(updated)
      broadcast(:updated, updated)
      {:ok, updated}
    end
  end

  defp mark_unreachable(machine, reason) do
    Logger.warning("Machine #{machine["id"]} unreachable on startup: #{inspect(reason)}")

    updated =
      machine
      |> Map.put("status", "unreachable")
      |> Map.put("last_seen", DateTime.utc_now() |> DateTime.to_iso8601())

    :ok = Store.put(updated)
    broadcast(:updated, updated)
  end
end
