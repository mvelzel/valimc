defmodule Valimc.EntityCrossingTest do
  @moduledoc """
  Every living family ValiMC runs crosses to and from a vanilla world
  (VMC-055b1): each name vanilla's loading of it reads has a place, and each
  field ValiMC holds of it is saved or is of the moment.

  A family that fails here needs its rows in `Valimc.Entity.EntityTag`, or a
  line below saying why it goes without.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.EntityTypes
  alias Valimc.Entity.{Body, EntityTag, MobState}
  alias Valimc.Text.SavedData

  # Names nothing in ValiMC acts on: kept as text and written back.
  @text ~w(CustomNameVisible DeathLootTable DeathLootTableSeed Glowing HasVisualFire Invulnerable
           Silent Tags Team data locator_bar_icon sleeping_pos)
  @own_text %{
    "pillager" => ~w(Inventory),
    "villager" => ~w(AgeLocked ForcedAge),
    "wandering_trader" => ~w(AgeLocked ForcedAge Inventory)
  }

  # Names that have their place elsewhere or no longer mean anything.
  @other %{
    "ConversionPlayer" => "a zombie villager's, which has its row; no other type reads it",
    "AngerTime" => "vanilla reads it from saves older than anger_end_time",
    "RaidId" => "Valimc.Storage.Anvil.Entity: a raid's number there, its uuid here",
    "listener" => "a vibration on its way arrives within a second"
  }

  # Fields vanilla saves nothing of either, or that a loaded mob finds again.
  @moment ~w(
    active age_locked aged_tick beam bred can_move celebrating charging charging_crossbow
    climbing creepy crouching dancing dash defending drinking eating faceplanted forced_age
    heal_cooldown heart_hurt home_bed interested invisible jukebox last_hit last_traded laying_egg
    leash_holder lying max_fuse mouth
    moving on_back peek_amount phase playing_dead point pose pouncing push_wait relax restock_day rolling
    searching seed_at sitting sneezes sneezing special speed spell sprinting standing
    stared_at state suffocating sway swell swell_dir swimming target_time tearing_down
    ticks ticks_outside_raid tongue_target trading trading_hero treasure twitch unhappy unprotected
    using_time
  )a
  @found %{
    listener: "see the name",
    raid: "see RaidId",
    raid_hero: "the raid gives it again",
    age: "a frog and a parrot save none: neither is ever a baby",
    anger: "warden: its highest anger, from the anger it saves",
    in_love: "sulfur cube: an animal it is not, so vanilla saves no love of it",
    love_cause: "sulfur cube: the same",
    brain: "dragon: its phase starts anew, as vanilla's fight resumes it",
    liked: "allay: a memory of its brain (Valimc.Entity.MobState)",
    note_block: "allay: the same"
  }

  # What a zombie never converts by it saves nothing of (`convertsInWater`,
  # `convertsWhenFreezing`), and its counts never start.
  @water ~w(conversion converting in_water)a
  @cold ~w(in_snow frost frosting)a
  @never %{
    "minecraft:drowned" => @water,
    "minecraft:frostbite" => @cold,
    "minecraft:zombie_villager" => @water ++ @cold,
    "minecraft:zombified_piglin" => @water ++ @cold
  }

  defp running,
    do: for(n <- EntityTypes.names(), EntityTypes.living?(n), Body.runs?(n), do: n)

  test "each name vanilla reads of a family that runs has a place" do
    assert length(running()) > 70

    lost =
      for type <- running(),
          "minecraft:" <> own = type,
          names =
            Enum.to_list(SavedData.entity(type).names) --
              (EntityTag.keys(type) ++
                 MobState.names() ++
                 Map.keys(MobState.passing()) ++
                 @text ++ Map.get(@own_text, own, []) ++ Map.keys(@other)),
          names != [],
          do: {type, names}

    assert lost == []
  end

  test "each name of the table is one vanilla reads" do
    for type <- running(),
        name <- EntityTag.keys(type),
        do: assert(name in SavedData.entity(type).names, "#{type}: #{name}")
  end

  test "each field of a family that runs is saved, or of the moment" do
    lost =
      for type <- running(),
          {:ok, body} = Body.new(type),
          kept = EntityTag.held(type) ++ Map.get(@never, type, []),
          fields = Map.keys(body.data) -- (kept ++ @moment ++ Map.keys(@found)),
          fields != [],
          do: {type, fields}

    assert lost == []
  end
end
