defmodule Valimc.Player.Signs do
  @moduledoc """
  A player at a sign (VMC-051a): what its use of one does in the session, the
  editor of a sign it placed, and the text its editor sends. The sign's owner
  is the player's own group, which decides (`Valimc.World.Section.Signs`).
  """
  alias Valimc.Blocks.Sign
  alias Valimc.Data.Grid
  alias Valimc.Protocol.Packets
  alias Valimc.Text
  alias Valimc.Text.Dialog
  alias Valimc.World
  alias Valimc.World.Region

  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @doc "The owner's `reply` to a use of the sign at `position`: its clicks run, its editor opens."
  def used(state, position, reply) do
    if reply.edit, do: open(state, position, reply.edit)

    cond do
      reply.clicks == [] ->
        state

      # `sign.click_actions_disabled`: the lines hold actions an operator did
      # not allow.
      not reply.op ->
        message = Text.translatable("sign.click_actions_disabled")
        send_packets(state, [Packets.overlay(Text.style(message, [{"color", "red"}]))])
        state

      true ->
        for click <- reply.clicks do
          case click do
            {:command, command} ->
              send(self(), {:player, state.player.uuid, {:sign_command, position, command}})

            {:dialog, dialog} ->
              with {:ok, dialog} <- Dialog.holder(dialog),
                   do: send_packets(state, [Dialog.show(dialog)])

            :custom ->
              :ok
          end
        end

        state
    end
  end

  @doc "A sign placed from `stack` at `position` in `owner`: its text, and its editor for the player."
  def placed(state, owner, position, stack) do
    sign = Sign.from_item(stack, Valimc.Player.CommandBlocks.operator?(state))

    case Region.sign_placed(owner, position, sign, state.player.uuid) do
      {:ok, true} -> open(state, position, :front)
      _ -> :ok
    end
  end

  @doc """
  The player's `sign_update`. A sign outside the player's group is not one it
  may edit: its editor would have been let go.
  """
  def edit(state, %{position: {x, _, z} = position} = update) do
    section = Grid.section(state.player.dimension, Grid.chunk_key(x, z))

    with {:ok, {pid, _} = owner} when pid == self() <- World.existing_owner(section),
         do: Region.edit_sign(owner, position, update.side, update.lines, state.player.uuid)

    state
  end

  defp open(state, position, side),
    do: send_packets(state, [Packets.open_sign_editor(position, side)])
end
