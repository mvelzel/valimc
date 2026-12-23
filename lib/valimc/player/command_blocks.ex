defmodule Valimc.Player.CommandBlocks do
  @moduledoc """
  A player at a command block (VMC-053r2): who may use operator blocks, and
  what its screen sends. The block's owner decides the rest
  (`Valimc.World.Section.CommandBlocks`).
  """
  alias Valimc.Data.Grid
  alias Valimc.Protocol.Packets
  alias Valimc.Text
  alias Valimc.World
  alias Valimc.World.Region

  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @doc "Whether the player may use operator blocks (`canUseGameMasterBlocks`)."
  def operator?(state),
    do:
      state.player.game_mode.current == :creative and
        Valimc.Admin.Permissions.level(state.player) >= 2

  @doc """
  The player's `set_command_block`. A block outside the player's group is far
  beyond its reach, so its screen cannot be the one open.
  """
  def edit(state, %{position: {x, _, z} = position} = update) do
    if operator?(state) do
      section = Grid.section(state.player.dimension, Grid.chunk_key(x, z))

      with {:ok, {pid, _} = owner} when pid == self() <- World.existing_owner(section),
           {:ok, works?} when works? != nil and update.command != "" <-
             Region.edit_command_block(owner, position, update) do
        key = if works?, do: "advMode.setCommand.success", else: "advMode.setCommand.disabled"
        tell(state, Text.translatable(key, [update.command]))
      else
        _ -> state
      end
    else
      tell(state, Text.translatable("advMode.notAllowed"))
    end
  end

  defp tell(state, message) do
    send_packets(state, [Packets.chat(message)])
    state
  end
end
