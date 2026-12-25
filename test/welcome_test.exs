defmodule Valimc.WelcomeTest do
  @moduledoc """
  What a client is asked before it plays (VMC-054a): the code of conduct in its language,
  then the resource pack, with time to answer. The packets themselves are checked against
  vanilla (stage `server_settings`).
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Net.Welcome
  alias Valimc.Protocol.Wire
  alias Valimc.TestClient, as: Client

  @accepted <<0::128, 3>>
  @loaded <<0::128, 0>>
  @declined <<0::128, 1>>

  setup do
    before = Application.get_all_env(:valimc)
    folder = Path.join(System.tmp_dir!(), "welcome#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(folder, "codeofconduct"))
    File.write!(Path.join(folder, "codeofconduct/en_us.txt"), "Be kind.\n")
    File.write!(Path.join(folder, "codeofconduct/nl_NL.txt"), "§6Wees aardig.")

    on_exit(fn ->
      Application.put_all_env(valimc: before)
      Welcome.init!()
      File.rm_rf!(folder)
    end)

    put(server_folder: folder)
    :ok
  end

  defp put(values) do
    Application.put_all_env(valimc: values)
    ExUnit.CaptureLog.capture_log(&Welcome.init!/0)
  end

  # Up to what the server asks first.
  defp arrive(language) do
    client = Client.begin_login("Asked#{System.unique_integer([:positive])}")
    {_compression, <<_, _::binary>> = body, client} = Client.read(client)
    client = %{client | threshold: elem(Wire.take_varint(body), 0)}
    {_, client} = Client.await(client, :login, "login_finished")
    client = Client.send_packet(client, :login, "login_acknowledged", <<>>)
    on_exit(fn -> Client.close(client) end)
    settings = [Wire.string(language), <<10, 0, 1, 127, 1, 0, 1, 0>>]
    Client.send_packet(client, :configuration, "client_information", settings)
    {packs, client} = Client.await(client, :configuration, "select_known_packs")
    Client.send_packet(client, :configuration, "select_known_packs", packs)
  end

  defp await(client, name), do: Client.await(client, :configuration, name)
  defp answer(client, name, body), do: Client.send_packet(client, :configuration, name, body)

  test "the code of conduct comes in the client's language, then the resource pack" do
    put(code_of_conduct: true, resource_pack: "https://a.example/pack.zip")
    client = arrive("nl_nl")
    {text, client} = await(client, "code_of_conduct")
    assert text == IO.iodata_to_binary(Wire.string("Wees aardig."))
    client = answer(client, "accept_code_of_conduct", <<>>)
    {_, client} = await(client, "resource_pack_push")
    client = client |> answer("resource_pack", @accepted) |> answer("resource_pack", @loaded)
    {<<>>, client} = await(client, "finish_configuration")
    client = answer(client, "finish_configuration", <<>>)
    {_, _} = Client.await(client, :play, "login")

    {text, _} = "fr_fr" |> arrive() |> await("code_of_conduct")
    assert text == IO.iodata_to_binary(Wire.string("Be kind."))
  end

  test "who rejects a required resource pack does not play" do
    put(resource_pack: "https://a.example/pack.zip", require_resource_pack: true)
    {_, client} = "en_us" |> arrive() |> await("resource_pack_push")
    {reason, _} = client |> answer("resource_pack", @declined) |> await("disconnect")
    assert reason =~ "multiplayer.requiredTexturePrompt.disconnect"
  end

  test "who reads for long stays, answering keepalives" do
    put(code_of_conduct: true, login_timeout_ms: 1500, keepalive_interval_ms: 400)
    {_, client} = "en_us" |> arrive() |> await("code_of_conduct")

    client =
      Enum.reduce(1..5, client, fn _, client ->
        {id, client} = await(client, "keep_alive")
        answer(client, "keep_alive", id)
      end)

    {<<>>, client} =
      client |> answer("accept_code_of_conduct", <<>>) |> await("finish_configuration")

    # The login's own time counts again.
    assert {:error, :closed} = closed(client.socket)
  end

  defp closed(socket) do
    case :gen_tcp.recv(socket, 0, 10_000) do
      {:ok, _} -> closed(socket)
      error -> error
    end
  end
end
