defmodule Valimc.Data.SleepFacts do
  @moduledoc """
  What beds, sleep and respawn points read beyond the block facts
  (`priv/physics/sleep.json`, `SleepOracle facts`, VMC-040a): the environment
  attribute with each bed's rule (`Valimc.World.Attributes.bed_rule/3`) and its sleep heights, the entity types that keep a player from resting,
  and per block state the inputs of vanilla's stand-up search
  (`DismountHelper`): whether it suffocates, is dangerous to a player or is
  `invalid_spawn_inside`, and the top of its non-climbable collision shape.
  """
  use Valimc.Data.Facts, "physics/sleep.json"
  use Valimc.Data.Tags
  import Bitwise

  @beds Map.new(@facts["beds"], fn {"minecraft:" <> name, b} ->
          {name,
           %{
             rule: String.to_atom(b["rule"]),
             explodes: b["explodes"],
             foot_height: b["foot_height"],
             head_height: b["head_height"],
             head_needs_foot: b["head_needs_foot"]
           }}
        end)

  @rest MapSet.new(@facts["rest_preventing"])
  @angry MapSet.new(@facts["rest_preventing_when_angry"])

  tagged standing(tags) do
    facts = Valimc.Data.TagFacts.read!("physics/sleep.json", tags)

    [flags, floors] =
      for part <- ~w(flags floor_states), do: Base.decode16!(facts[part], case: :lower)

    unless byte_size(flags) == Valimc.Data.Blocks.state_count() and
             byte_size(floors) == Valimc.Data.Blocks.state_count(),
           do: raise("Sleep facts do not cover every block state")

    {flags, floors, List.to_tuple(facts["floors"])}
  end

  @doc "The bed facts of block `name` (without namespace), or nil when it is no bed."
  def bed(name), do: Map.get(@beds, name)

  @doc "Whether entities of `type` (`\"minecraft:...\"`) keep a player from resting."
  def rest_preventing?(type), do: MapSet.member?(@rest, type)

  @doc "Whether entities of `type` keep a player from resting when angry at it."
  def rest_preventing_when_angry?(type), do: MapSet.member?(@angry, type)

  @doc "Whether `state` suffocates (`isSuffocating`): a player is not free there."
  def suffocating?(state), do: (flags(state) &&& 1) != 0

  @doc "Whether `state` is dangerous to stand in for a player (`isBlockDangerous`)."
  def dangerous?(state), do: (flags(state) &&& 2) != 0

  @doc "Whether a player may not respawn inside `state` (`invalid_spawn_inside`)."
  def invalid_inside?(state), do: (flags(state) &&& 4) != 0

  defp flags(state), do: :binary.at(elem(standing(), 0), state)

  @doc "The top of `state`'s non-climbable collision shape, nil when it has none."
  def floor(state) do
    {_, states, floors} = standing()
    elem(floors, :binary.at(states, state))
  end

  @doc """
  What standing up from a bed reads under `tags`, for the native mobs (VMC-081d):
  `{flags, floor_states, floors, beds}` (the per-state binaries, the
  floors, the bed blocks' names).
  """
  def native(tags) do
    {flags, states, floors} = __tagged__(:standing, tags)
    {flags, states, Tuple.to_list(floors), Map.keys(@beds)}
  end
end
