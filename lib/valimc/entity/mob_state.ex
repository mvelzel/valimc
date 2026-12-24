defmodule Valimc.Entity.MobState do
  @moduledoc """
  What a mob's save says of the moment beside its family's fields
  (`Valimc.Entity.EntityTag`), as `LivingEntity`, `Mob` and `Leashable` name
  it (VMC-055b1): its brain's memories, its lead, its home, who hurt it and
  its hurt and death timers. `/data` shows it (`Valimc.Entity.EntityData`),
  an import and an export carry it (`Valimc.Storage.Anvil.Entity`).

  A memory crosses when vanilla saves its type (`MemoryModuleType`s with a
  codec) and ValiMC's brains have it. An allay keeps whom and what it likes in
  its data. What vanilla saves and ValiMC starts anew is in `passing/0`.
  """
  alias Valimc.Data.{Grid, NBT}
  alias Valimc.Entity.{Body, Mob}

  # Vanilla's memory types by the codec of their value.
  @codecs %{
    global: ~w(home job_site potential_job_site meeting_point)a,
    globals: ~w(sniffer_explored_positions visited_block_positions
                unreachable_transport_block_positions)a,
    int: ~w(play_dead_ticks temptation_cooldown_ticks gaze_cooldown_ticks
            long_jump_cooling_down ram_cooldown_ticks liked_noteblock_cooldown_ticks
            item_pickup_cooldown_ticks charge_cooldown_ticks
            attack_target_cooldown)a,
    long: ~w(last_slept last_woken last_worked_at_poi)a,
    bool: ~w(golem_detected_recently danger_detected_recently has_hunting_cooldown is_panicking
             universal_anger admiring_item admiring_disabled hunted_recently)a,
    unit: ~w(is_in_water is_pregnant recent_projectile is_sniffing is_emerging roar_sound_delay
             dig_cooldown roar_sound_cooldown sniff_cooldown touch_cooldown vibration_cooldown
             sonic_boom_cooldown sonic_boom_sound_cooldown sonic_boom_sound_delay
             breeze_jump_cooldown breeze_shoot breeze_shoot_charging breeze_shoot_recover
             breeze_shoot_cooldown breeze_jump_inhaling breeze_leaving_water)a,
    position: ~w(breeze_jump_target)a,
    entity: ~w(angry_at)a
  }
  @memories for {codec, names} <- @codecs, name <- names, into: %{}, do: {name, codec}
  @by_name Map.new(@memories, fn {name, codec} -> {"minecraft:#{name}", {name, codec}} end)

  # An allay's memories, as its data holds them.
  @liked %{
    "minecraft:liked_player" => {:liked, :entity},
    "minecraft:liked_noteblock" => {:note_block, :global}
  }

  @levels Map.new(Grid.levels(), &{"minecraft:#{&1}", &1})
  @names ~w(Brain HurtTime DeathTime leash home_pos home_radius last_hurt_by_player
            last_hurt_by_player_memory_time)
  @passing %{
    "FallFlying" => "no mob glides",
    "invulnerable_time" => "it is over in half a second",
    "current_impulse_context_reset_grace_time" => "it is over in two seconds",
    "current_explosion_impact_pos" => "the fall it softens is not kept either",
    "last_hurt_by_mob" => "a mob takes its revenge within five seconds",
    "ticks_since_last_hurt_by_mob" => "it goes with last_hurt_by_mob"
  }

  @doc "The names `write/1` gives and `read/2` takes."
  def names, do: @names

  @doc "The names of every living type's save that nothing keeps, each with its reason."
  def passing, do: @passing

  @doc "The fields a mob's save has of it."
  def write(%Body{mob: %Mob{} = mob} = body) do
    health = mob.living.health

    %{
      "HurtTime" => {:short, health.hurt_ticks},
      "DeathTime" => {:short, health.death_ticks},
      "Brain" => {:compound, %{"memories" => {:compound, memories(body)}}}
    }
    |> Map.merge(home_tags(mob.home))
    |> Map.merge(leash_tag(mob.leash))
    |> Map.merge(hurt_by(mob))
  end

  @doc """
  `body` with what the save `fields` say of the moment. What is not of its
  kind is as if it were not there, as vanilla reads it.
  """
  def read(%Body{mob: %Mob{} = mob} = body, fields) do
    {memories, data} = remembered(body.data, fields["Brain"])
    health = mob.living.health

    health = %{
      health
      | hurt_ticks: ticks(fields["HurtTime"], 32_767),
        death_ticks: ticks(fields["DeathTime"], 20)
    }

    {by, memory} =
      hurt(fields["last_hurt_by_player"], fields["last_hurt_by_player_memory_time"])

    mob = %{
      mob
      | living: %{mob.living | health: health},
        ai: mind(memories),
        leash: with(holder when holder != nil <- holder(fields["leash"]), do: %{holder: holder}),
        home: home(fields["home_radius"], fields["home_pos"]),
        hurt_by_player: by,
        player_memory: memory
    }

    %{body | data: data, mob: mob}
  end

  # ## Its brain

  defp memories(%Body{data: data, mob: mob}) do
    kept = (mob.ai && mob.ai[:memories]) || %{}

    own =
      for {name, {value, ttl}} <- kept,
          codec = @memories[name],
          tag = value_tag(codec, value),
          do: {"minecraft:#{name}", memory_tag(tag, ttl)}

    liked =
      for {name, {field, codec}} <- @liked,
          value = data[field],
          tag = value_tag(codec, value),
          do: {name, memory_tag(tag, :never)}

    Map.new(own ++ liked)
  end

  defp memory_tag(tag, ttl) when is_integer(ttl),
    do: {:compound, %{"value" => tag, "ttl" => {:long, ttl}}}

  defp memory_tag(tag, _never), do: {:compound, %{"value" => tag}}

  # `Brain.Packed`: the memories this brain has, and the data an allay keeps
  # of its own.
  defp remembered(data, {:compound, %{"memories" => {:compound, memories}}}) do
    kept =
      for {name, {:compound, %{"value" => tag} = memory}} <- memories,
          {name, codec} <- [@by_name[name] || {nil, nil}],
          {:ok, value} <- [value(codec, tag)],
          into: %{},
          do: {name, {value, ttl(memory["ttl"])}}

    data =
      for {name, {field, codec}} <- @liked,
          is_map_key(data, field),
          {:compound, %{"value" => tag}} <- [memories[name]],
          {:ok, value} <- [value(codec, tag)],
          reduce: data do
        data -> %{data | field => own(value)}
      end

    {kept, data}
  end

  defp remembered(data, _none), do: {%{}, data}

  defp own({:player, uuid}), do: uuid
  defp own(value), do: value

  # A mind without a random of its own is given one: vanilla saves none.
  defp mind(memories) when memories == %{}, do: nil
  defp mind(memories), do: %{random: :rand.uniform(0x1000000000000) - 1, memories: memories}

  defp ttl(tag) do
    case integer(tag, 64) do
      {:ok, ticks} -> max(ticks, 0)
      :error -> :never
    end
  end

  defp value(:unit, _tag), do: {:ok, true}
  # A flag that is off is as good as none: brains ask whether it is there.
  defp value(:bool, tag), do: if(NBT.to_integer(tag, 8) not in [nil, 0], do: {:ok, true})
  defp value(:int, tag), do: integer(tag, 32)
  defp value(:long, tag), do: integer(tag, 64)
  defp value(:position, tag), do: cell(tag)
  defp value(:entity, tag), do: with({:ok, uuid} <- uuid(tag), do: {:ok, {:player, uuid}})

  defp value(:global, {:compound, %{"dimension" => {:string, name}, "pos" => pos}}) do
    with {:ok, level} <- Map.fetch(@levels, name),
         {:ok, cell} <- cell(pos),
         do: {:ok, {level, cell}}
  end

  defp value(:globals, {:list, _} = list) do
    places = for tag <- NBT.items(list), {:ok, place} <- [value(:global, tag)], do: place
    if places != [], do: {:ok, places}
  end

  defp value(_codec, _tag), do: :error

  defp value_tag(:unit, true), do: {:compound, %{}}
  defp value_tag(:bool, true), do: {:byte, 1}
  defp value_tag(kind, n) when kind in [:int, :long] and is_integer(n), do: {kind, n}
  defp value_tag(:position, {_, _, _} = cell), do: cell_tag(cell)
  defp value_tag(:entity, {_kind, uuid}), do: {:int_array, uuid}
  defp value_tag(:entity, <<_::128>> = uuid), do: {:int_array, uuid}

  defp value_tag(:global, {level, {_, _, _} = cell}),
    do: {:compound, %{"dimension" => {:string, "minecraft:#{level}"}, "pos" => cell_tag(cell)}}

  defp value_tag(:globals, places) when is_list(places),
    do: NBT.list(Enum.map(places, &value_tag(:global, &1)))

  defp value_tag(_codec, _value), do: nil

  # ## Its lead, its home and its hurts

  @doc """
  The holder a saved lead names (`Leashable.LeashData`): its uuid, or its
  fence knot's cell, nil for neither. Whose uuid it is shows when the lead
  looks for it.
  """
  def holder({:compound, %{"UUID" => {:int_array, <<_::128>> = uuid}}}), do: {:player, uuid}

  def holder({:int_array, <<_::96>>} = tag) do
    {:ok, cell} = cell(tag)
    {:knot, cell}
  end

  def holder(_tag), do: nil

  @doc "What a save names `holder` by."
  def holder_tag({:knot, cell}), do: cell_tag(cell)
  def holder_tag({_kind, uuid}), do: {:compound, %{"UUID" => {:int_array, uuid}}}

  defp leash_tag(%{holder: holder}), do: %{"leash" => holder_tag(holder)}
  defp leash_tag(nil), do: %{}

  # A radius of -1 is no home; a radius alone is one at the origin.
  defp home(radius, pos) do
    with {:ok, n} when n >= 0 <- integer(radius, 32) do
      case cell(pos) do
        {:ok, cell} -> {cell, n}
        :error -> {{0, 0, 0}, n}
      end
    else
      _ -> nil
    end
  end

  defp home_tags({cell, radius}),
    do: %{"home_radius" => {:int, radius}, "home_pos" => cell_tag(cell)}

  defp home_tags(nil), do: %{}

  defp hurt({:int_array, <<_::128>> = uuid}, time) do
    memory = ticks(time, 100)
    if memory > 0, do: {uuid, memory}, else: {nil, 0}
  end

  defp hurt(_none, _time), do: {nil, 0}

  defp hurt_by(%{hurt_by_player: <<_::128>> = uuid, player_memory: ticks}),
    do: %{
      "last_hurt_by_player" => {:int_array, uuid},
      "last_hurt_by_player_memory_time" => {:int, ticks}
    }

  defp hurt_by(_mob), do: %{}

  # ## Values

  defp ticks(tag, most) do
    case integer(tag, 32) do
      {:ok, n} -> n |> max(0) |> min(most)
      :error -> 0
    end
  end

  defp integer(tag, bits) do
    case NBT.to_integer(tag, bits) do
      nil -> :error
      n -> {:ok, n}
    end
  end

  defp uuid({:int_array, <<_::128>> = uuid}), do: {:ok, uuid}
  defp uuid(_tag), do: :error

  defp cell({:int_array, <<x::signed-32, y::signed-32, z::signed-32>>}), do: {:ok, {x, y, z}}
  defp cell(_tag), do: :error

  defp cell_tag({x, y, z}), do: {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>}
end
