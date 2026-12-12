defmodule Tunneld.Machines.LivenessMonitorTest do
  use ExUnit.Case, async: false

  alias Tunneld.Machines

  setup do
    tmp =
      Path.join(System.tmp_dir!(), "tunneld_liveness_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp)
    prev_root = Application.get_env(:tunneld, :fs, []) |> Keyword.get(:root)
    Application.put_env(:tunneld, :fs, root: tmp, auth: "auth.json", resources: "resources.json")

    on_exit(fn ->
      File.rm_rf!(tmp)
      Application.put_env(:tunneld, :fs, root: prev_root)
    end)

    :ok
  end

  test "check_now runs a liveness pass on demand" do
    {:ok, %{"machine" => machine}} =
      Machines.enroll(%{"name" => "mon1", "address" => "10.0.0.7"})

    # The pass only checks machines already ready or unreachable; start from
    # unreachable so the promotion proves the pass ran.
    Tunneld.Machines.Store.put(Map.put(machine, "status", "unreachable"))

    Tunneld.Machines.LivenessMonitor.check_now()
    # Sync on the cast: once the monitor has processed :check, its state is back.
    :sys.get_state(Tunneld.Machines.LivenessMonitor)

    assert {:ok, updated} = Machines.get(machine["id"])
    assert updated["status"] == "ready"
    refute is_nil(updated["last_seen"])
  end
end
