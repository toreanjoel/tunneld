defmodule Tunneld.Machines.LivenessMonitor do
  @moduledoc """
  Keeps the machine status dot honest.

  `status` in `machines.json` is only refreshed by explicit probes: startup
  recovery (`recover_all/0`) and manual re-probes. A machine that was `ready`
  and then powered off therefore kept showing green forever, while the devices
  list (which reads live DHCP leases) went grey for the same box.

  This monitor runs `Tunneld.Machines.liveness_pass/0` on a timer: one cheap
  SSH round trip per machine, flipping status between `ready` and `unreachable`
  and broadcasting the change so open dashboards update on their own.
  """

  use GenServer

  require Logger

  @default_interval_ms 60_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Run one liveness pass immediately, outside the timer."
  def check_now, do: GenServer.cast(__MODULE__, :check)

  @impl true
  def init(_opts) do
    interval = interval_ms()
    schedule(interval)
    {:ok, %{interval: interval}}
  end

  @impl true
  def handle_info(:tick, state) do
    pass()
    schedule(state.interval)
    {:noreply, state}
  end

  @impl true
  def handle_cast(:check, state) do
    pass()
    {:noreply, state}
  end

  defp pass do
    try do
      Tunneld.Machines.liveness_pass()
    rescue
      e -> Logger.warning("Liveness pass failed: #{Exception.message(e)}")
    end
  end

  defp schedule(ms), do: Process.send_after(self(), :tick, ms)

  defp interval_ms do
    Application.get_env(:tunneld, :machine_liveness_interval_ms, @default_interval_ms)
  end
end
