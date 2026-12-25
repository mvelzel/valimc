defmodule Valimc.Blocks.Jigsaw do
  @moduledoc """
  Jigsaw blocks (`JigsawBlock`, `JigsawBlockEntity`, VMC-054c), as pure rules
  over the compound vanilla saves for one: its own `name`, the `pool` it draws
  the next piece from and the name of the jigsaw it joins there (`target`), the
  block it turns into and the order in which it is taken and placed.
  """
  alias Valimc.Data.{Blocks, NBT}
  alias Valimc.Text.Identifier

  @empty "minecraft:empty"
  @air "minecraft:air"
  @states Map.new(Blocks.states("jigsaw"), fn state ->
            {"orientation", orientation} =
              List.keyfind(Blocks.properties(state), "orientation", 0)

            {state, orientation}
          end)
  @steps %{
    "down" => {0, -1, 0},
    "up" => {0, 1, 0},
    "north" => {0, 0, -1},
    "south" => {0, 0, 1},
    "west" => {-1, 0, 0},
    "east" => {1, 0, 0}
  }

  defstruct name: @empty,
            target: @empty,
            pool: @empty,
            final_state: @air,
            joint: "rollable",
            placement_priority: 0,
            selection_priority: 0,
            components: {:compound, %{}}

  def jigsaw?(state), do: is_map_key(@states, state)

  @doc "Its `orientation`: where it points and which way is up for it (`north_up`)."
  def orientation(state), do: Map.fetch!(@states, state)

  @doc "The cell a piece joins the jigsaw of `state` at `position` in (`front`)."
  def front({x, y, z}, state) do
    [front, _top] = state |> orientation() |> String.split("_")
    {dx, dy, dz} = @steps[front]
    {x + dx, y + dy, z + dz}
  end

  @doc "The record a compound describes; no compound is a new block's."
  def read(nil, _state), do: %__MODULE__{}

  def read({:compound, fields}, state) do
    %__MODULE__{
      name: id(fields["name"]),
      target: id(fields["target"]),
      pool: id(fields["pool"]),
      final_state: with({:string, text} <- fields["final_state"], do: text, else: (_ -> @air)),
      joint:
        case fields["joint"] do
          {:string, joint} when joint in ["rollable", "aligned"] -> joint
          _ -> default_joint(state)
        end,
      placement_priority: number(fields["placement_priority"]),
      selection_priority: number(fields["selection_priority"]),
      components:
        with(
          {:compound, _} = kept <- fields["components"],
          do: kept,
          else: (_ -> {:compound, %{}})
        )
    }
  end

  # `StructureTemplate.getDefaultJointType`.
  defp default_joint(state) do
    if String.starts_with?(orientation(state), ["up", "down"]),
      do: "rollable",
      else: "aligned"
  end

  defp id({:string, text}) do
    case Identifier.parse(text) do
      {:ok, id} -> id
      :error -> @empty
    end
  end

  defp id(_), do: @empty

  defp number(nil), do: 0
  defp number(tag), do: NBT.to_integer(tag, 32) || 0

  @doc "The compound vanilla saves for the block at `position` (`saveWithFullMetadata`)."
  def write(record, {x, y, z}) do
    {:compound,
     %{
       "id" => {:string, "minecraft:jigsaw"},
       "x" => {:int, x},
       "y" => {:int, y},
       "z" => {:int, z},
       "components" => record.components,
       "name" => {:string, record.name},
       "target" => {:string, record.target},
       "pool" => {:string, record.pool},
       "final_state" => {:string, record.final_state},
       "joint" => {:string, record.joint},
       "placement_priority" => {:int, record.placement_priority},
       "selection_priority" => {:int, record.selection_priority}
     }}
  end
end
