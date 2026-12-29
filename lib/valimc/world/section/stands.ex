defmodule Valimc.World.Section.Stands do
  @moduledoc """
  The section's armour stands (VMC-051c2, vanilla's `ArmorStand`): placing
  them, and what a hit from outside does to one. A stand is a body of the
  section's mobs, whose family (`mobs::ambient::armor_stand`) has its rules:
  `hurtServer`, what a click swaps, its boxes. What needs the world is here:
  the time between two hits, the game rules, its drops, and that a broken
  one is gone at once, without the death a mob dies.
  """
  import Valimc.World.Section
  alias Valimc.Data.EntityTypes
  alias Valimc.Entity.{Body, Combat, Creation, Displacement, NativeBody, Store}
  alias Valimc.Living.DamageSource
  alias Valimc.Physics.{CollisionContext, Kernel}
  alias Valimc.World.{Explosion, GameEvents, GameRules, View}
  alias Valimc.World.Section.{Cubes, Hangings, Shots}

  @type_name "minecraft:armor_stand"

  @doc "Whether `entry` is an armour stand."
  def stand?(%{body: %{type: @type_name}}), do: true
  def stand?(_entry), do: false

  @doc """
  The change and outcome of a hit on a store's entry (`Combat.resolve/2`, by
  way of `Hangings.resolve/2`), with what an armour stand or a sulfur cube
  (`Cubes.aimed/3`) asks of it.
  """
  def resolve(state, %{native: ref, body: %NativeBody{type: @type_name}} = entry, hit)
      when ref != nil do
    attacker = hit[:attacker]

    if attacker != nil and not player?(attacker) and not GameRules.get(:mob_griefing) do
      {:keep, %{hurt: false}}
    else
      stand = %{
        tick: state.game_tick || 0,
        creative: player?(attacker) and attacker[:creative] == true,
        may_build: not player?(attacker) or Map.get(attacker, :may_build, true)
      }

      entry
      |> Combat.resolve(Map.put(hit, :stand, stand))
      |> broken(entry, hit)
      |> Hangings.credited(hit)
    end
  end

  def resolve(state, entry, hit), do: Hangings.resolve(entry, Cubes.aimed(state, entry, hit))

  @doc "What an explosion's hit does to one: it breaks, or is pushed where it holds."
  def blast(state, entry, {:hurt, amount, impulse, cause}) do
    hit =
      case cause do
        {source, attacker} -> %{source: source, amount: amount, attacker: attacker}
        source -> %{source: source, amount: amount}
      end

    case resolve(state, entry, hit) do
      {change, _} = broken when elem(change, 0) == :break -> broken
      _ -> {Explosion.change(entry, {:push, impulse}), %{}}
    end
  end

  defp player?(%{player: true}), do: true
  defp player?(_attacker), do: false

  # `kill` after `brokenByAnything`: it goes at once with its feedback, and
  # its section's death holds what it leaves.
  defp broken(
         {{:native, _, %{alive: false} = row, events}, _},
         %{native: ref, entity: %{entity_id: id} = e},
         hit
       ) do
    drops =
      case Valimc.Native.mob_section_deaths(ref, [id]) do
        [{^id, %{drops: drops}, _}] -> drops
        _ -> []
      end

    at = {e.x, e.y, e.z}
    # Killed (`/kill`, the void) it makes no sound.
    heard = Enum.any?(events, &(elem(&1, 0) == :sound))
    struck = heard and not DamageSource.is?(hit.source, :is_explosion)
    sound = {:sound, "minecraft:entity.armor_stand.break", "neutral", at, 1.0, 1.0}

    feedback =
      if(heard, do: [sound], else: []) ++ if(struck, do: [splinters(row, at)], else: [])

    {{:break, drops}, %{hurt: true, previous: 0.0, health: 0.0, feedback: feedback}}
  end

  # The first of two hits is heard as well as seen (`ENTITY_DAMAGE`).
  defp broken({{:native, _, _, events} = change, outcome}, %{entity: e}, _hit) do
    outcome =
      if {:event, 32} in events,
        do:
          Map.update(outcome, :feedback, [damaged(e)], fn effects -> effects ++ [damaged(e)] end),
        else: outcome

    {change, outcome}
  end

  defp broken(result, _entry, _hit), do: result

  defp damaged(e), do: {:game_event, :entity_damage, {e.x, e.y, e.z}}

  # `showBreakingParticles`.
  defp splinters(%{dimensions: {width, height, _}}, {x, y, z}) do
    {:particles, {:block, "oak_planks"}, {x, y + height * 2 / 3, z},
     {width / 4, height / 4, width / 4}, 0.05, 10}
  end

  @doc """
  The record of the stand `stack` makes in `cell` facing `yaw`, `{x, y, z}`
  its place there (`EntityType.create` with the stack's configuration).
  """
  def made(stack, {x, y, z}, yaw, operator) do
    {:ok, body} = Body.new(@type_name)
    body = Creation.equip(%{body | yaw: yaw, head_yaw: yaw}, stack, operator)
    Store.body_record(body, :crypto.strong_rand_bytes(16), {x + 0.5, y * 1.0, z + 0.5})
  end

  @doc """
  Put one of `stack` in `cell`, facing `yaw` whatever its data says
  (`ArmorStandItem.useOn`), where no block and nothing else is in its way
  (`players` the boxes of those near): `{:ok, state}` or `{:error, reason}`.
  """
  def place(state, %{cell: {x, y, z} = cell, stack: stack, yaw: yaw} = request, players) do
    at = {x + 0.5, y * 1.0, z + 0.5}
    box = box(at)

    with {:ok, false} <-
           Kernel.colliding?(
             View.new(state.dimension),
             box,
             CollisionContext.empty(),
             Kernel.extra([]),
             at
           ),
         false <- Enum.any?(players, &Valimc.Data.Box.intersects?(box, &1)),
         false <- occupied?(state, box),
         record = made(stack, cell, yaw, request.operator),
         record = %{record | rotation: {yaw, 0.0, yaw}},
         {:ok, store, _} <- Store.create_record(state.entities.store, state.key, record) do
      sound = {:sound, "minecraft:entity.armor_stand.place", "block", at, 0.75, 0.8}
      GameEvents.emit(:entity_place, at, &GameEvents.actor/0)
      {:ok, state |> put_entities(store) |> Shots.projectile_effect(nil, sound)}
    else
      {:error, _} = error -> error
      _ -> {:error, :occupied}
    end
  end

  defp occupied?(state, box) do
    Enum.any?(group_entries(state), fn {_, entry} ->
      Displacement.input(entry) != nil and
        Valimc.Data.Box.intersects?(box, Displacement.box(entry))
    end)
  end

  defp box({x, y, z}) do
    %{width: width, height: height} = EntityTypes.fetch(@type_name)
    half = Valimc.Data.Float32.round(width) / 2
    {x - half, y, z - half, x + half, y + Valimc.Data.Float32.round(height), z + half}
  end
end
