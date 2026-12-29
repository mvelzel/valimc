defmodule Valimc.ControlledSessionService do
  def lookup(name, digest, nil, deadline) do
    # What the login made has to be what the real service may be asked for.
    endpoint = "https://sessionserver.mojang.com/session/minecraft/hasJoined"
    {:ok, _} = Valimc.Net.Auth.SessionService.url(name, digest, nil, endpoint)

    send(
      Application.fetch_env!(:valimc, :auth_test_owner),
      {:verify_session, self(), name, digest, deadline}
    )

    receive do
      {:auth_result, result} -> result
    after
      5000 -> {:error, :session_unavailable}
    end
  end
end

defmodule Valimc.OnlineConnectionTest do
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.TestClient, as: Client
  alias Valimc.Protocol.{Encryption, Wire}
  alias Valimc.Player.PlayerList
  alias Valimc.Net.LoginJobs

  setup do
    previous =
      for key <- [:online_mode, :encrypt_login, :session_service, :auth_test_owner],
          into: %{},
          do: {key, Application.get_env(:valimc, key)}

    Application.put_env(:valimc, :online_mode, true)
    Application.put_env(:valimc, :encrypt_login, false)
    Application.put_env(:valimc, :session_service, Valimc.ControlledSessionService)
    Application.put_env(:valimc, :auth_test_owner, self())

    on_exit(fn ->
      for {key, value} <- previous do
        if value == nil,
          do: Application.delete_env(:valimc, key),
          else: Application.put_env(:valimc, key, value)
      end
    end)

    :ok
  end

  defp eventually(fun, _budget \\ nil) do
    Valimc.TestWait.until(fun)
    :ok
  end

  defp owner(name), do: Client.connection(name)

  defp profile(name) do
    %{
      name: name,
      uuid: :crypto.hash(:md5, "synthetic-online:" <> name),
      properties: [
        %{name: "textures", value: "synthetic-value+/=", signature: "synthetic-signature+/="},
        %{name: "other", value: "unsigned λ", signature: nil}
      ]
    }
  end

  defp key(name) do
    {client, answer, keys} = Client.begin_key(name)
    pid = owner(name)
    {Client.send_packet(client, :login, "key", answer) |> Map.put(:keys, keys), pid, keys.digest}
  end

  defp no_lease(pid, name) do
    assert :ets.lookup(PlayerList, pid) == []

    for uuid <- [Valimc.Data.UUID.offline(name), profile(name).uuid],
        do: assert(Registry.lookup(Valimc.PlayerRegistry, uuid) == [])
  end

  defp verified(name) do
    {client, pid, digest} = key(name)
    assert_receive {:verify_session, worker, ^name, ^digest, _}
    no_lease(pid, name)
    send(worker, {:auth_result, {:ok, profile(name)}})
    {uuid, client} = Client.login_session(Client.encrypt(client, client.keys), name)
    assert uuid == profile(name).uuid
    assert client.properties == profile(name).properties
    {Client.load_world(client), pid}
  end

  test "online mode enforces encryption and authenticated UUID/properties before admission" do
    name = "VerifiedOne"
    {client, pid} = verified(name)
    assert {:ok, player} = PlayerList.get(pid)
    assert player.uuid == profile(name).uuid
    assert player.uuid != Valimc.Data.UUID.offline(name)
    assert player.properties == profile(name).properties
    state = Valimc.TestConn.state(pid)
    assert state.cipher.owner == pid and state.auth_job == nil
    assert state.key_exchange == nil and state.keys == nil and state.profile == nil
    client = Client.send_packet(client, :play, "chat_command", Wire.string("stats"))
    {_body, _} = Client.await_stats(client)
    Client.close(client)
    eventually(fn -> not Process.alive?(pid) end)
    eventually(fn -> Registry.lookup(Valimc.PlayerRegistry, profile(name).uuid) == [] end)
    {client, _} = verified(name)
    Client.close(client)
  end

  test "what comes too early waits for verification; stale results cannot admit" do
    name = "VerifiedTail"
    {client, pid, digest} = key(name)
    assert_receive {:verify_session, worker, ^name, ^digest, _}
    no_lease(pid, name)
    # Before the server asked for it, which no client does: it waits, and is then in order.
    client = Client.send_packet(client, :login, "options_applied", <<>>)
    send(pid, {:session_verified, self(), make_ref(), {:ok, profile(name)}})
    send(pid, {:session_deadline, make_ref()})
    assert Valimc.TestConn.state(pid).step == :auth_job
    no_lease(pid, name)
    send(worker, {:auth_result, {:ok, profile(name)}})
    {<<1>>, client} = Client.await(client, :login, "apply_options")
    client = Map.put(client, :cipher, Encryption.new(client.keys))
    {uuid, client} = Client.login_session(client, name)
    assert uuid == profile(name).uuid
    Client.close(Client.load_world(client))
  end

  test "unverified, unavailable and malformed profiles reject without offline fallback" do
    for {name, result} <- [
          {"InvalidSession", {:error, :unverified_session}},
          {"WrongProfile", {:ok, profile("DifferentName")}},
          {"HugeProperties",
           {:ok,
            %{
              profile("HugeProperties")
              | properties: List.duplicate(hd(profile("HugeProperties").properties), 17)
            }}}
        ] do
      {client, pid, digest} = key(name)
      assert_receive {:verify_session, worker, ^name, ^digest, _}
      no_lease(pid, name)
      send(worker, {:auth_result, result})
      {_body, _} = Client.await(client, :login, "login_disconnect")
      eventually(fn -> not Process.alive?(pid) end)
      no_lease(pid, name)
      Client.close(client)
    end
  end

  test "authentication saturation rejects a new peer while existing encrypted play responds" do
    {live, _} = verified("AuthLive")
    limit = :sys.get_state(LoginJobs).limit

    jobs =
      for _ <- 1..limit do
        {:ok, job} = LoginJobs.session(self(), make_ref(), "Dormant", "abc", nil)
        job
      end

    try do
      {client, pid, _} = key("AuthBusy")
      live = Client.send_packet(live, :play, "chat_command", Wire.string("stats"))
      {_body, _} = Client.await_stats(live)
      {_body, _} = Client.await(client, :login, "login_disconnect")
      eventually(fn -> not Process.alive?(pid) end)
      no_lease(pid, "AuthBusy")
      Client.close(client)
    after
      for job <- jobs do
        Process.demonitor(job.monitor, [:flush])
        LoginJobs.cancel(job)
      end

      Client.close(live)
    end

    eventually(fn -> map_size(:sys.get_state(LoginJobs).jobs) == 0 end)
  end

  test "absolute deadlines reject late valid results and expire stalled verification" do
    for {name, late} <- [{"AuthDeadline", false}, {"AuthLate", true}] do
      {client, pid, digest} = key(name)
      assert_receive {:verify_session, worker, ^name, ^digest, _}

      Valimc.TestConn.replace(pid, fn state ->
        job = state.auth_job
        Process.cancel_timer(job.timer)
        ms = if late, do: -1, else: 100

        timer =
          Process.send_after(self(), {:session_deadline, job.token}, if(late, do: 5000, else: ms))

        %{
          state
          | auth_job: %{job | deadline: System.monotonic_time(:millisecond) + ms, timer: timer}
        }
      end)

      if late, do: send(worker, {:auth_result, {:ok, profile(name)}})
      {_body, _} = Client.await(client, :login, "login_disconnect")
      eventually(fn -> not Process.alive?(pid) end)
      no_lease(pid, name)
      Client.close(client)
    end

    eventually(fn -> map_size(:sys.get_state(LoginJobs).jobs) == 0 end)
  end

  test "abrupt connection loss cancels its authentication worker and reclaims capacity" do
    {client, pid, digest} = key("AuthOwnerGone")
    assert_receive {:verify_session, worker, "AuthOwnerGone", ^digest, _}
    ref = Process.monitor(worker)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}
    no_lease(pid, "AuthOwnerGone")
    Client.close(client)
    eventually(fn -> map_size(:sys.get_state(LoginJobs).jobs) == 0 end)
  end

  test "worker failure rejects its pending encrypted login" do
    {client, pid, digest} = key("AuthWorkerGone")
    assert_receive {:verify_session, worker, "AuthWorkerGone", ^digest, _}
    Process.exit(worker, :kill)
    {_body, _} = Client.await(client, :login, "login_disconnect")
    eventually(fn -> not Process.alive?(pid) end)
    no_lease(pid, "AuthWorkerGone")
    Client.close(client)
  end

  test "stalled auth admission is bounded without blocking an admitted player" do
    {live, _} = verified("SessionLive")
    # A short admission wait keeps the stalled login's rejection quick.
    previous = Valimc.config(:admission_call_ms)
    Application.put_env(:valimc, :admission_call_ms, 50)
    on_exit(fn -> Application.put_env(:valimc, :admission_call_ms, previous) end)
    :sys.suspend(LoginJobs)

    try do
      {client, pid, _} = key("SessionAdmission")
      live = Client.send_packet(live, :play, "chat_command", Wire.string("stats"))
      {_body, _} = Client.await_stats(live)
      {_body, _} = Client.await(client, :login, "login_disconnect")
      eventually(fn -> not Process.alive?(pid) end)
      no_lease(pid, "SessionAdmission")
      Client.close(client)
    after
      :sys.resume(LoginJobs)
      Client.close(live)
    end

    eventually(fn -> map_size(:sys.get_state(LoginJobs).jobs) == 0 end)
  end
end
