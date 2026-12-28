defmodule Valimc.JukeboxConnectionTest do
  @moduledoc """
  A player looks into a chest on a jukebox (VMC-110): the playlist's own
  screen, whose data slot says which disc plays, and the discs in it change
  places. How it plays is stage `pot_jukebox`'s.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Commands.Source
  alias Valimc.Data.Blocks
  alias Valimc.Menus.{Inventory, Menu}
  alias Valimc.Protocol.Wire
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestBlocks, TestPlayer, TestWait}

  setup do
    TestPlayer.scope("Playlist", {171_000, 1217})
  end

  defp command(ctx, input) do
    at = {ctx.pose.x, ctx.pose.y, ctx.pose.z}
    source = %{Source.rcon() | dimension: :overworld, position: at}
    Valimc.Commands.run(source, input)
    Source.collect(source)
  end

  defp shown(client, id, slot) do
    {body, client} = Client.await(client, :play, "container_set_data")
    {^id, <<0::signed-16, shown::signed-16>>} = Wire.take_varint(body)
    if shown == slot, do: client, else: shown(client, id, slot)
  end

  test "a chest on a jukebox has the playlist's screen and feeds it", ctx do
    TestPlayer.save(ctx, ctx.pose, Inventory.new())
    {client, _pid} = TestPlayer.login(ctx)
    Client.send_packet(client, :play, "player_loaded", <<>>)
    box = {floor(ctx.pose.x) + 2, 64, floor(ctx.pose.z)}
    {x, y, z} = box
    playing = &Blocks.state("jukebox", %{"has_record" => &1, "playlist_mode" => &2})

    command(ctx, "setblock #{x} #{y} #{z} jukebox")
    assert TestBlocks.get(box) == playing.("false", "false")

    command(
      ctx,
      "setblock #{x} #{y + 1} #{z} chest{Items:[{Slot:4b,id:\"music_disc_cat\",count:1}," <>
        "{Slot:9b,id:\"music_disc_mall\",count:1}]}"
    )

    TestWait.until(fn -> TestBlocks.get(box) == playing.("true", "true") end)
    assert command(ctx, "data get block #{x} #{y} #{z} RecordItem.id") =~ "music_disc_cat"
    assert command(ctx, "data get block #{x} #{y} #{z} playlist_position") =~ "4"

    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position({x, y + 1, z}),
      <<4, 0.0::float-32, 0.5::float-32, 0.5::float-32, 0, 0, 1>>
    ])

    {body, client} = Client.await(client, :play, "open_screen")
    {id, body} = Wire.take_varint(body)
    {type, _title} = Wire.take_varint(body)
    assert type == Menu.type_id("jukebox")
    client = shown(client, id, 4)

    # The disc out, the next comes in and the screen follows.
    command(ctx, "item replace block #{x} #{y} #{z} container.0 with air")
    shown(client, id, 9)
    assert command(ctx, "data get block #{x} #{y} #{z} RecordItem.id") =~ "music_disc_mall"

    # Without the chest it plays alone.
    command(ctx, "setblock #{x} #{y + 1} #{z} stone")
    TestWait.until(fn -> TestBlocks.get(box) == playing.("true", "false") end)
  end
end
