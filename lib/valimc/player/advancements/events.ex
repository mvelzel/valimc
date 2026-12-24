defmodule Valimc.Player.Advancements.Events do
  @moduledoc """
  What the game's events say to the triggers (VMC-052c): the subjects of
  `Valimc.Player.Advancements.Predicate` from what a hit, a death, a shot or a
  used item is where it happens.
  """
  alias Valimc.Player.Advancements

  @babies [:ageable_baby, :zombie_baby, :piglin_baby, :zoglin_baby]
  # The components criteria ask of an animal, by the entity data that shows them.
  @variants %{
    cat_variant: {"minecraft:cat/variant", "minecraft:cat_variant"},
    frog_variant: {"minecraft:frog/variant", "minecraft:frog_variant"},
    wolf_variant: {"minecraft:wolf/variant", "minecraft:wolf_variant"}
  }

  @shears Valimc.Protocol.ItemTypes.id("shears")

  @doc "The mob of a store's `entry`, in `dimension`."
  def mob(%{entity: entity, body: body}, dimension) do
    {values, equipment} =
      case body do
        %{shown: {values, _, %{} = equipment, _, _, _}} -> {values, equipment}
        _ -> {[], %{}}
      end

    %{
      type: body.type,
      position: {entity.x, entity.y, entity.z},
      dimension: dimension,
      baby: Enum.any?(values, &(elem(&1, 0) in @babies and elem(&1, 1) == true)),
      equipment: equipment,
      components:
        for(
          {field, id, _} <- values,
          {name, registry} <- List.wrap(@variants[field]),
          into: %{}
        ) do
          {name, Valimc.Protocol.Data.registry_name(registry, id)}
        end
    }
  end

  @doc """
  `tool`, as it was before, was used on the block at `position`: `state`, or
  nil for what is there now, as it left it.
  """
  def used_on_block(uuid, tool, position, state \\ nil),
    do:
      Advancements.trigger(uuid, :item_used_on_block, %{
        location: %{position: position, tool: tool, state: state}
      })

  @doc "The player put `state` (nil: what is there now) at `position` with `tool`."
  def placed(uuid, tool, position, state \\ nil),
    do:
      Advancements.trigger(uuid, :placed_block, %{
        location: %{position: position, tool: tool, state: state}
      })

  @doc "The player's allay threw it `stack` above the block `state` at `position`."
  def delivered(uuid, stack, position, state),
    do:
      Advancements.trigger(uuid, :allay_drop_item_on_block, %{
        location: %{position: position, tool: stack, state: state}
      })

  @doc """
  The player used `stack`, as it was before, on a mob: its facts `before` and
  as it is `now`, and the entity `events` it answered with. Hearts (event 7)
  say it is tame now, and shears take what it wore.
  """
  def interacted(uuid, stack, before, now, events) do
    if {:event, 7} in events, do: tamed(uuid, now)

    if match?(%{item_id: @shears}, stack) do
      for {slot, %{} = worn} <- before.equipment,
          now.equipment[slot] == nil,
          do: Advancements.trigger(uuid, :player_sheared_equipment, %{item: worn, entity: now})
    end

    Advancements.trigger(uuid, :player_interacted_with_entity, %{item: stack, entity: now})
  end

  @doc "The player tamed the mob of these facts."
  def tamed(uuid, mob), do: Advancements.trigger(uuid, :tame_animal, %{entity: mob})

  @doc "The lightning a player called struck `victims`, as they were before."
  def channeled(uuid, victims),
    do: Advancements.trigger(uuid, :channeled_lightning, %{victims: victims})

  @doc """
  A lightning bolt at `position` is gone, `fires` blocks burning of it, and
  left `bystanders` within fifteen blocks alone: for each of `players` nearer
  than 256 blocks, `{uuid, position}`.
  """
  def lightning(players, {x, y, z} = position, dimension, fires, bystanders) do
    bolt = %{
      type: "minecraft:lightning_bolt",
      position: position,
      dimension: dimension,
      blocks_on_fire: fires
    }

    for {uuid, {px, py, pz}} <- players,
        (px - x) ** 2 + (py - y) ** 2 + (pz - z) ** 2 < 256 * 256,
        do:
          Advancements.trigger(uuid, :lightning_strike, %{lightning: bolt, bystander: bystanders})

    :ok
  end

  @doc "The player crafted, smithed or cooked `recipe` from `ingredients`."
  def crafted(uuid, recipe, ingredients \\ []),
    do:
      Advancements.trigger(uuid, :recipe_crafted, %{
        recipes: recipe,
        ingredients: Enum.reject(ingredients, &is_nil/1)
      })

  @doc """
  A hit took (the end of `LivingEntity.hurtServer`): `player_hurt_entity` for
  the player that struck it.
  """
  def struck(%{attacker: %{player: true, uuid: uuid}} = hit, %{hurt: true} = outcome) do
    Advancements.trigger(uuid, :player_hurt_entity, %{
      damage: damage(hit, Map.get(outcome, :taken, hit.amount), Map.get(outcome, :blocked, false))
    })
  end

  def struck(_hit, _outcome), do: :ok

  @doc "The player took `hit`, `taken` of it after a shield."
  def hurt(uuid, hit, taken, blocked),
    do: Advancements.trigger(uuid, :entity_hurt_player, %{damage: damage(hit, taken, blocked)})

  defp damage(hit, taken, blocked),
    do: %{source: source(hit), dealt: hit.amount, taken: taken, blocked: blocked}

  # The entity that dealt it, with what it holds.
  defp source(hit) do
    direct = hit[:direct] || hit[:attacker]

    %{
      type: hit.source,
      direct:
        direct && direct[:type] &&
          %{
            type: direct.type,
            position: hit[:position],
            equipment: %{mainhand: direct[:mainhand]}
          }
    }
  end

  @doc "A mob died in `dimension`: `player_killed_entity` for the player it counts for."
  def killed(%{killer: nil}, _dimension), do: :ok

  def killed(%{killer: killer} = death, dimension) do
    Advancements.trigger(killer, :player_killed_entity, %{
      entity: %{
        type: death.type,
        position: death.position,
        dimension: dimension,
        baby: death.loot.baby,
        # A captain's banner always drops, and nothing else it wears is one.
        equipment: %{head: Enum.find(Map.get(death, :equipment, []), &banner?/1)}
      },
      killing_blow: killing_blow(death.loot[:source])
    })
  end

  @white_banner Valimc.Protocol.ItemTypes.id("white_banner")
  defp banner?(stack), do: stack.item_id == @white_banner

  defp killing_blow(nil), do: nil

  defp killing_blow(%{tags: tags} = source),
    do: %{tags: tags, direct: source[:direct] && %{type: source.direct}}

  @doc """
  The player `uuid` died, its kill credited to `credit` (an attacker, or
  nil); `victim` are its facts. What dealt the blow no criterion asks of a
  player.
  """
  def player_killed(uuid, credit, victim) do
    if credit && credit.uuid != uuid do
      Advancements.trigger(uuid, :entity_killed_player, %{})

      if credit.player,
        do:
          Advancements.trigger(credit.uuid, :player_killed_entity, %{
            entity: victim,
            killing_blow: nil
          })
    end

    :ok
  end

  @doc """
  An arrow of a player hurt `target`, which `died` of it or not
  (`AbstractArrow.onHitEntity`): the arrow's data, with those a piercing one
  killed so far.
  """
  def arrow(%{owner: %{player: true, uuid: uuid}} = data, target, died) do
    victim = Map.take(target, [:type, :position])

    cond do
      Map.get(data, :pierce, 0) > 0 ->
        killed = Map.get(data, :killed, [])
        killed = if died, do: [victim | killed], else: killed
        killed_by_arrow(uuid, killed, data[:weapon])
        Map.put(data, :killed, killed)

      died ->
        killed_by_arrow(uuid, [victim], data[:weapon])
        data

      true ->
        data
    end
  end

  def arrow(data, _target, _died), do: data

  defp killed_by_arrow(uuid, victims, weapon),
    do:
      Advancements.trigger(uuid, :killed_by_arrow, %{
        victims: victims,
        unique_entity_types: victims |> Enum.uniq_by(& &1.type) |> length(),
        fired_from_weapon: weapon
      })
end
