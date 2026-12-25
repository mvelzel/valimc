defmodule Valimc.FetchProfileTest do
  @moduledoc "`/fetchprofile` with a stub for Mojang (VMC-053r5), and what is kept of its answers."
  use ExUnit.Case, async: false
  alias Valimc.Commands
  alias Valimc.Commands.Source
  alias Valimc.Net.Auth.{Profile, Profiles}

  defmodule Stub do
    def fetch({:name, "Stubbed"}), do: {:ok, profile()}
    def fetch({:id, <<1::64, 2::64>>}), do: {:ok, profile()}
    def fetch({:name, "Down"}), do: {:error, :session_unavailable}
    def fetch(_), do: :unknown

    defp profile do
      %{
        uuid: <<1::64, 2::64>>,
        name: "Stubbed",
        properties: [%{name: "textures", value: "c2tpbg==", signature: "c2ln"}]
      }
    end
  end

  setup do
    before = Application.fetch_env!(:valimc, :profile_service)
    Application.put_env(:valimc, :profile_service, Stub)
    on_exit(fn -> Application.put_env(:valimc, :profile_service, before) end)
  end

  defp run(command) do
    ref = make_ref()
    Commands.run(%{Source.console() | sink: {:components, self(), ref}}, command)
    assert_receive {^ref, message}, 5000
    inspect(message, limit: :infinity, printable_limit: :infinity)
  end

  test "a name's or an id's profile comes with its skin, and none is a failure" do
    profile =
      ~S({id:[I;0,1,0,2],name:\"Stubbed\",properties:[{name:\"textures\",signature:\"c2ln\",value:\"c2tpbg==\"}]})

    for {asked, key} <- [
          {"name Stubbed", "name"},
          {"id 00000000-0000-0001-0000-000000000002", "id"}
        ] do
      message = run("fetchprofile " <> asked)
      assert message =~ "commands.fetchprofile.#{key}.success"
      assert message =~ "give @s minecraft:player_head[profile=#{profile}]"
      assert message =~ "summon minecraft:mannequin ~ ~ ~ {profile:#{profile}}"
      assert message =~ ~s("{player:#{profile}}")
    end

    assert run("fetchprofile name Nobody") =~ "commands.fetchprofile.name.failure"
    assert run("fetchprofile name Down") =~ "commands.fetchprofile.name.failure"
    assert run("fetchprofile id 0-0-0-0-1") =~ "commands.fetchprofile.id.failure"
  end

  test "an answer is a profile under its own name, and a server in offline mode asks nobody" do
    body =
      ~S({"id":"00000000000000010000000000000002","name":"Stubbed","properties":[{"name":"textures","value":"c2tpbg==","signature":"c2ln"}]})

    assert {:ok, %{name: "Stubbed", uuid: <<1::64, 2::64>>, properties: [%{name: "textures"}]}} =
             Profile.decode(body)

    assert {:error, _} = Profile.decode(~S({"id":"1","name":"Stubbed"}))
    assert {:error, _} = Profile.decode("not JSON")
    assert Profiles.fetch({:name, "not a name"}) == :unknown
    assert {:error, _} = Profiles.fetch({:id, <<7::128>>})
  end
end
