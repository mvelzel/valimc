defmodule Valimc.Player.PlayerTag do
  @moduledoc """
  A player as the compound vanilla saves (`ServerPlayer.saveWithoutId`) with
  its `SelectedItem` (`NbtPredicate.getEntityTagToCompare`), which `/data
  get`, `nbt=` and `nbt` text read (VMC-053q1). Read in its own session;
  vanilla lets no command write it. Left out: its mind, the locator bar's
  icon and the pearls it threw, none of which it holds here.
  """
  alias Valimc.Data.NBT
  alias Valimc.Entity.{EntityData, EntityTag, Tags}
  alias Valimc.Living.{Health, Weapons}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{GameMode, Packets, RecipeBook}
  alias Valimc.Protocol.ItemData
  alias Valimc.World.GameTick

  @doc "The fields of the player of session `state`."
  def read(%{player: player, inventory: inventory} = state) do
    [whole(player), living(player), own(state), Tags.put(%{}, Map.get(player, :tags, []))]
    |> Enum.reduce(items(inventory), &Map.merge/2)
  end

  defp whole(player) do
    motion = player.motion

    %{
      "Pos" => doubles({player.x, player.y, player.z}),
      "Motion" => doubles(motion.velocity),
      "Rotation" => NBT.list([NBT.float(player.yaw), NBT.float(player.pitch)]),
      "fall_distance" => NBT.double(motion.fall_distance * 1.0),
      "Fire" => {:short, player.living.fire_ticks},
      "Air" => {:short, player.living.air_supply},
      "OnGround" => flag(Map.get(motion, :on_ground, true)),
      "Invulnerable" => flag(false),
      "PortalCooldown" => {:int, player.portal_cooldown},
      "UUID" => {:int_array, player.uuid}
    }
    |> put("TicksFrozen", player.living.freezing.frozen_ticks, 0, &{:int, &1})
  end

  defp living(%{living: living} = player) do
    {:ok, health} = Health.saved(living.health)

    %{
      "Health" => NBT.float(health.value),
      "HurtTime" => {:short, health.hurt_ticks},
      "DeathTime" => {:short, health.death_ticks},
      "AbsorptionAmount" => NBT.float(living.absorption),
      "FallFlying" => flag(Map.get(player, :pose) == :fall_flying)
    }
    |> Map.merge(
      EntityTag.living(%{effects: living.effects, attributes: saved_attributes(living)})
    )
    |> Map.merge(struck_by(living.hurt_by))
    |> put("sleeping_pos", Packets.sleeping_pos(player), nil, &cell/1)
  end

  # Of a player's attributes only what a command gave it is kept.
  defp saved_attributes(living) do
    Map.new(living.attributes, fn {name, entry} ->
      {name, %{entry | base: entry.base || Weapons.player_base(name)}}
    end)
  end

  # `getLastHurtByMob`, forgotten after 100 ticks.
  defp struck_by({%{uuid: <<_::128>> = uuid}, at}) do
    case GameTick.current() - at do
      ago when ago <= 100 ->
        %{
          "last_hurt_by_mob" => {:int_array, uuid},
          "ticks_since_last_hurt_by_mob" => {:int, ago}
        }

      _ ->
        %{}
    end
  end

  defp struck_by(_none), do: %{}

  defp own(%{player: player} = state) do
    %{experience: xp} = player.progression
    food = player.food

    %{
      "DataVersion" => {:int, Valimc.Data.Version.data_version()},
      "SleepTimer" => {:short, sleep_ticks(player)},
      "XpP" => NBT.float(xp.progress),
      "XpLevel" => {:int, xp.level},
      "XpTotal" => {:int, xp.total},
      "XpSeed" => {:int, player.enchantment_seed},
      "Score" => {:int, xp.total},
      "foodLevel" => {:int, food.level},
      "foodTickTimer" => {:int, food.timer},
      "foodSaturationLevel" => NBT.float(food.saturation),
      "foodExhaustionLevel" => NBT.float(food.exhaustion),
      "abilities" => abilities(player.abilities),
      "EnderItems" => slots(player.ender_items),
      "playerGameType" => {:int, GameMode.id(player.game_mode.current)},
      "seenCredits" => flag(player.seen_credits),
      "Dimension" => dimension(player.dimension),
      "spawn_extra_particles_on_fall" => flag(false),
      "recipeBook" => recipes(RecipeBook.known(state))
    }
    |> put("previousPlayerGameType", player.game_mode.previous, nil, &{:int, GameMode.id(&1)})
    |> put("entered_nether_pos", Map.get(state, :entered_nether), nil, &doubles/1)
    |> put("raid_omen_position", player.raid_omen_position, nil, &cell/1)
    |> put("LastDeathLocation", player.last_death, nil, fn at ->
      {:compound, %{"dimension" => dimension(player.death_dimension), "pos" => cell(at)}}
    end)
    |> put("respawn", player.respawn, nil, &respawn/1)
    |> Map.merge(shoulders(Map.get(player, :shoulders, %{})))
  end

  # The parrots on its shoulders, each as itself with its type.
  defp shoulders(shoulders) do
    for {side, bird} <- shoulders, into: %{} do
      name = if side == :left, do: "ShoulderEntityLeft", else: "ShoulderEntityRight"
      {name, {:compound, Map.put(EntityData.of(bird), "id", {:string, bird.type})}}
    end
  end

  defp items(inventory) do
    hotbar = for n <- 0..8, stack = Inventory.get(inventory, 36 + n), do: {n, stack}
    main = for n <- 9..35, stack = Inventory.get(inventory, n), do: {n, stack}

    worn =
      for {slot, n} <- [feet: 8, legs: 7, chest: 6, head: 5, offhand: 45],
          stack = Inventory.get(inventory, n),
          into: %{},
          do: {to_string(slot), ItemData.tag(stack)}

    %{
      "Inventory" => slots(hotbar ++ main),
      "SelectedItemSlot" => {:int, inventory.selected}
    }
    |> put("equipment", worn, %{}, &{:compound, &1})
    |> put(
      "SelectedItem",
      Inventory.get(inventory, 36 + inventory.selected),
      nil,
      &ItemData.tag/1
    )
  end

  defp slots(stacks) do
    NBT.list(
      for {slot, stack} <- Enum.sort_by(stacks, &elem(&1, 0)) do
        {:compound, item} = ItemData.tag(stack)
        {:compound, Map.put(item, "Slot", {:byte, slot})}
      end
    )
  end

  defp abilities(abilities) do
    {:compound,
     %{
       "invulnerable" => flag(abilities.invulnerable),
       "flying" => flag(abilities.flying),
       "mayfly" => flag(abilities.may_fly),
       "instabuild" => flag(abilities.infinite_materials),
       "mayBuild" => flag(abilities.may_build),
       "flySpeed" => NBT.float(abilities.flying_speed),
       "walkSpeed" => NBT.float(abilities.walking_speed)
     }}
  end

  # Its settings and highlights are the client's (VMC-033).
  defp recipes(known) do
    settings =
      for kind <- ["", "Furnace", "BlastingFurnace", "Smoker"],
          name <- ["is#{kind}GuiOpen", "is#{kind}FilteringCraftable"],
          into: %{},
          do: {name, flag(false)}

    {:compound,
     Map.merge(settings, %{
       "recipes" => NBT.list(for name <- Enum.sort(known), do: {:string, name}),
       "toBeDisplayed" => NBT.list([])
     })}
  end

  defp respawn(point) do
    {:compound,
     %{
       "dimension" => dimension(point.dimension),
       "pos" => cell(point.position),
       "yaw" => NBT.float(point.yaw),
       "pitch" => NBT.float(point.pitch),
       "forced" => flag(point.forced)
     }}
  end

  defp sleep_ticks(%{sleeping: %{ticks: ticks}}), do: ticks
  defp sleep_ticks(_player), do: 0

  defp cell({x, y, z}), do: {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>}

  defp dimension(dimension), do: {:string, "minecraft:#{dimension}"}
  defp doubles({x, y, z}), do: NBT.list(for v <- [x, y, z], do: NBT.double(v * 1.0))
  defp flag(value), do: {:byte, if(value, do: 1, else: 0)}

  defp put(fields, _name, none, none, _encode), do: fields
  defp put(fields, name, value, _none, encode), do: Map.put(fields, name, encode.(value))
end
