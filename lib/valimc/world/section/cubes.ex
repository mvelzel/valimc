defmodule Valimc.World.Section.Cubes do
  @moduledoc """
  What a section does for its sulfur cubes (VMC-043m6) that their family
  (`mobs::monsters::sulfur_cube`) cannot: where whoever hits one looks, which
  turns what the hit does to it, and what a dispenser feeds one, lights it
  with or lets out of a bucket.
  """
  import Valimc.World.Section
  alias Valimc.Data.JavaRandom
  alias Valimc.Entity.{Bucketable, Creation, Ids, Store}
  alias Valimc.World.Section.Mobs

  @type_name "minecraft:sulfur_cube"

  @doc """
  `hit` on `entry` with its `aim` (`{eye, {yaw, pitch}, feet}`) where the
  entry is a cube: a player's from its attack, else of the attacker as the
  group has it now. A burning arrow is told from others.
  """
  def aimed(state, %{body: %{type: @type_name}}, hit) do
    attacker = hit[:attacker]
    aim = attacker && (attacker[:aim] || aim(state, attacker))
    hit = if aim, do: Map.put(hit, :aim, aim), else: hit
    if Map.has_key?(hit, :burning_arrow), do: Map.put(hit, :burning, true), else: hit
  end

  def aimed(_state, _entry, hit), do: hit

  defp aim(state, %{player: true, uuid: uuid}) do
    case Enum.find(state.player_sensed, &(&1.uuid == uuid)) do
      nil -> nil
      %{x: x, y: y, z: z} = p -> {{x, y + p.eye, z}, {p.yaw, p.pitch}, {x, y, z}}
    end
  end

  defp aim(state, %{uuid: uuid}) do
    Enum.find_value(group_stores(state), fn {_, store} ->
      with {:ok, {_, id, _}} <- Store.find(store, uuid),
           %{entity: %{x: x, y: y, z: z}, body: %{dimensions: {_, _, eye}} = body} <-
             store.entries[id] do
        {{x, y + eye, z}, {body.yaw, body.pitch}, {x, y, z}}
      else
        _ -> nil
      end
    end)
  end

  defp aim(_state, _attacker), do: nil

  @doc """
  `SulfurCubeBlockDispenseItemBehavior.dispenseBlock`: the first cube in the
  `cell` before a dispenser that swallows one of `stack`; nil when none does.
  """
  def feed(state, cell, stack) do
    with {state, _} <- given(state, cell, stack, &match?(%{hand: {:use, 1}}, &1)), do: state
  end

  @doc """
  `tryIgniteExplosiveEntities`: the first cube in the `cell` that can explode
  is lit by `tool`, or is not while TNT does not explode; nil when none can.
  """
  def light(state, cell, tool) do
    case given(state, cell, tool, &(&1 == :refused or match?(%{hand: {:wear, 1}}, &1))) do
      {state, _} -> state
      nil -> nil
    end
  end

  defp given(state, cell, stack, taken?),
    do: Mobs.offered(state, cell, %{stack | count: 1}, taken?, @type_name)

  @doc """
  `MobBucketItem.checkExtraContent`: what `stack` holds, in the cell; `pour`
  empties its fluid there first (`{state, result}`, none poured for a result
  of 0 or nil). `{:ok, result, state}`, or `{:error, reason}` where the mob
  cannot be made.
  """
  def let_out(state, stack, cell, pour) do
    read = fn state -> &Mobs.local_or_sibling_block(state, &1) end
    key = route_of(state, cell)
    {_, home} = List.keyfind(group_stores(state), key, 0, {key, nil})

    with true <- home != nil and (key == state.key or not state.siblings[key].busy),
         {:ok, body} <- Bucketable.release(stack),
         {:ok, point} <- Creation.point(body.type, cell, read.(state)),
         {:ok, id} <- Ids.next(),
         uuid = :crypto.strong_rand_bytes(16),
         record = body |> Store.body_record(uuid, point) |> Map.put(:entity_id, id),
         # A preflight only: a native section (VMC-081d) would keep the mob.
         {:ok, _, _} <- Store.create_record(%{home | native: nil}, key, record) do
      case pour.(state) do
        {next, result} when is_integer(result) and result > 0 ->
          # The preflight reserves only an id. Preserve all entity effects
          # of the fluid operation, then admit the animal into that store.
          {:ok, point} = Creation.point(body.type, cell, read.(next))
          random = next.ai_random || JavaRandom.create()
          {:ok, body, random} = Bucketable.spawn(stack, uuid, point, random)
          record = body |> Store.body_record(uuid, point) |> Map.put(:entity_id, id)
          {:ok, result, create_group_body(%{next | ai_random: random}, record)}

        {next, result} ->
          {:ok, result, next}
      end
    else
      false -> {:error, :missing_section}
      error -> error
    end
  end
end
