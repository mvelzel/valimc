defmodule Valimc.Player.BuilderBlocks do
  @moduledoc """
  A player at a structure block or a jigsaw block (VMC-054c), a test block or a test
  instance block (VMC-053r7): what its screen sends, from a player who may use operator
  blocks; anyone else's is passed over, as vanilla does. The block's owner keeps what it
  says (`Valimc.World.Section.BuilderBlocks`); what its buttons do runs as a command of
  the player (`Valimc.Commands.Structures` and `Valimc.Commands.Tests`).
  """
  alias Valimc.Data.Grid
  alias Valimc.Protocol.Packets
  alias Valimc.Text
  alias Valimc.World
  alias Valimc.World.Region

  import Valimc.Player.CommandBlocks, only: [operator?: 1]
  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @doc "`{state, command | nil}`: the player's `set_structure_block`, and what it asks to be done."
  def structure(state, %{position: position, action: action, typed: typed, fields: fields}) do
    fields = Map.put(fields, :name, Valimc.Blocks.StructureBlock.name(typed))

    case edit(state, position, :structure, fields) do
      nil ->
        {state, nil}

      %{name: nil} ->
        text = Text.translatable("structure_block.invalid_structure_name", [typed])
        send_packets(state, [Packets.chat(text)])
        {state, nil}

      _record when action == :update ->
        {state, nil}

      _record ->
        {state, {:structure_block, action, position}}
    end
  end

  @doc "The player's `set_jigsaw_block`."
  def jigsaw(state, %{position: position, fields: fields}) do
    edit(state, position, :jigsaw, fields)
    state
  end

  @doc "`{state, command | nil}` of the player's `jigsaw_generate`."
  def generate(state, %{position: position, levels: levels, keep: keep}) do
    if operator?(state) and near(state, position) != nil,
      do: {state, {:jigsaw_generate, position, levels, keep}},
      else: {state, nil}
  end

  @doc "The player's `set_test_block`."
  def test(state, %{position: position, fields: fields}) do
    edit(state, position, :test, fields)
    state
  end

  @doc "`{state, command | nil}` of the player's `test_instance_block_action`."
  def test_instance(state, %{position: position, action: action, fields: fields})
      when action in [:init, :query] do
    # What it is told of the test it names, which its block need not hold yet.
    if operator?(state) and near(state, position) != nil,
      do: {state, {:test_instance, {action, fields.test}, position}},
      else: {state, nil}
  end

  def test_instance(state, %{position: position, action: action, fields: fields}) do
    if edit(state, position, :test_instance, fields) != nil and action != :set,
      do: {state, {:test_instance, action, position}},
      else: {state, nil}
  end

  defp edit(state, position, kind, fields) do
    with true <- operator?(state),
         owner when owner != nil <- near(state, position),
         {:ok, record} <- Region.edit_builder_block(owner, position, kind, fields),
         do: record,
         else: (_ -> nil)
  end

  # A block outside the player's group is far beyond its reach, so its screen
  # cannot be the one open.
  defp near(state, {x, _, z}) do
    section = Grid.section(state.player.dimension, Grid.chunk_key(x, z))

    case World.existing_owner(section) do
      {:ok, {pid, _} = owner} when pid == self() -> owner
      _ -> nil
    end
  end
end
