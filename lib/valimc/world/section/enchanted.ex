defmodule Valimc.World.Section.Enchanted do
  @moduledoc """
  What enchantments do in a section (VMC-008c4, `EnchantmentEntityEffect`): the actions
  `Valimc.Living.Enchant` names, on whom they affect and in the world where they happen.

  A mob's own section carries out what it does to the mob alone (`combat::act`); a player's
  session what it does to the player (`Valimc.Player.Enchantments`). Both hand the rest over
  to here, as `{action, position}`, and so does whoever affects another.

  A function reaches other owners, so a worker of `Valimc.CommandWorkers` runs it, as it does
  the commands of command block minecarts. Vanilla runs it at once.
  """
  import Valimc.World.Section
  alias Valimc.Data.{EffectTypes, Float32}
  alias Valimc.Entity.{Body, Creation, EntityData, Hanging, Store, Tags}
  alias Valimc.Living.{Enchant, Spear}
  alias Valimc.Protocol.{CombatPackets, DamageTypes}
  alias Valimc.World.{Clock, Explosion, GameEvents, GameRules, Lightning, View}
  alias Valimc.World.Scoreboard.Feed
  alias Valimc.World.Section.{Rules, Shots}

  require Logger

  @doc """
  Runs the function `name` as the entity `uuid` of `dimension`, at `position` and with
  `rotation`: silent, as a game master.
  """
  @callback function(%{
              name: String.t(),
              uuid: binary(),
              dimension: atom(),
              position: {float(), float(), float()},
              rotation: {float(), float()}
            }) :: :ok

  @bolt "minecraft:lightning_bolt"
  # `Level.isInSpawnableBounds`
  @far 30_000_000
  @high 20_000_000

  @doc "The body of a store's entry as `act/5` takes whom an action affects."
  def body(%{entity: e, body: body}) do
    {width, height, _} = Body.dimensions(body)

    %{
      uuid: e.uuid,
      entity_id: e.entity_id,
      player: false,
      type: body.type,
      mainhand: nil,
      source: CombatPackets.mob_sounds(body.type)["sound_source"],
      silent: Tags.flag?(body.preserved, "Silent"),
      size: {width, height},
      position: {e.x, e.y, e.z},
      movement: body.velocity,
      rotation: {body.yaw, body.pitch}
    }
  end

  @doc """
  `hit` on an entry of a store or a projectile's target with the `weather` there, whether it
  thunders and whether it sees the sky, which the enchantments of a weapon may ask for
  (Channeling, VMC-039d).
  """
  def weathered(state, struck, %{post_attack: true} = hit) do
    {x, y, z} =
      case struck do
        %{entity: e} -> {e.x, e.y, e.z}
        %{position: position} -> position
        _ -> hit.position
      end

    sky = Lightning.sees_sky?(View.new(state.dimension), {floor(x), floor(y), floor(z)})
    Map.put(hit, :weather, {Rules.thundering?(state), sky})
  end

  def weathered(_state, _struck, hit), do: hit

  @doc """
  What enchantments do around the mob of `entry` once a hit came to `outcome`
  (`Valimc.Entity.Combat.resolve/2`).
  """
  def around(state, entry, outcome) do
    for {action, at, by} <- outcome[:enchanted] || [], reduce: state do
      state -> act(state, body(entry), at, action, by || body(entry))
    end
  end

  @doc "`around/3`, and what they do to whoever dealt the `hit`, which no session waits for."
  def after_hit(state, entry, hit, outcome) do
    state = around(state, entry, outcome)

    for action <- outcome[:post_attack] || [], reduce: state do
      state -> on(state, hit[:attacker], action, body(entry))
    end
  end

  @doc "`action` on `whom`, a hit's attacker, where it is, by the enchanted item of `by`."
  def on(state, nil, _action, _by), do: state

  def on(state, %{player: true, uuid: uuid}, action, by) do
    send(self(), {:player, uuid, {:enchanted, action, by}})
    state
  end

  def on(state, %{uuid: uuid}, action, by) do
    with sid when sid != nil <- group_id(state, uuid),
         {_, _, %{entity: e} = entry} <- group_entry(state, sid) do
      act(state, body(entry), {e.x, e.y, e.z}, action, by)
    else
      _ -> state
    end
  end

  @doc """
  `action` on `who` (`body/1`'s, or a player's of `Valimc.Player.Enchantments`) at `position`,
  by the enchanted item of `by` (an attacker of a hit, or nil).
  """
  def act(state, who, _at, {:ignite, seconds}, by) do
    ticks = floor(Float32.round(Float32.round(seconds) * 20.0))

    affect(
      state,
      who,
      {:ignite, seconds},
      by,
      &(Shots.native_effect(&1, &2, {:ignite, ticks}) || &1)
    )
  end

  def act(state, who, _at, {:mob_effect, "minecraft:" <> name, ticks, amplifier} = action, by) do
    rung = [{ticks, min(amplifier, 255), false, true, true}]
    id = EffectTypes.id(name)
    affect(state, who, action, by, &(Shots.native_effect(&1, &2, {:add, id, rung}) || &1))
  end

  def act(state, who, {_, _, _} = at, {:damage, amount, type} = action, by) do
    affect(state, who, action, by, fn state, sid ->
      # (Where who dealt it stands, as a session knows it, or a mob of the group.)
      hit = %{source: nil, amount: 0.0, attacker: by, direct: by, position: by[:position] || at}
      hurt = {:hurt, DamageTypes.named(type), amount}
      Shots.mob_effect(state, sid, %{ref: {:mob, sid}}, hurt, hit)
    end)
  end

  def act(state, who, _at, {:impulse, direction, scale, magnitude} = action, by) do
    {yaw, pitch} = who.rotation
    push = Spear.impulse(direction, scale, magnitude, pitch, yaw)
    affect(state, who, action, by, &(Shots.native_effect(&1, &2, {:push, push}) || &1))
  end

  # Only players hunger, and what wears out or changes is its owner's.
  def act(state, %{player: true} = who, _at, {:exhaustion, _} = action, by),
    do: affect(state, who, action, by, fn state, _ -> state end)

  def act(state, %{silent: true}, _at, {:sound, _, _, _}, _by), do: state

  def act(state, who, at, {:sound, name, volume, pitch}, _by),
    do: Shots.projectile_effect(state, nil, {:sound, name, who.source, at, volume, pitch})

  def act(state, who, at, {:particles, spec}, _by) do
    packet = Enchant.particles(spec, at, who.size, who.movement)
    Valimc.World.publish(route_key(state), {:sound, at, 32.0, packet})
    state
  end

  def act(state, _who, {x, y, z}, {:summon, _, _}, _by)
      when abs(x) >= @far or abs(z) >= @far or abs(y) >= @high,
      do: state

  def act(state, _who, _at, {:summon, [], _}, _by), do: state

  def act(state, who, at, {:summon, types, team}, by) do
    with %{} = record <- summoned(Enum.random(types), at, by) do
      if team, do: Feed.inherit(record.uuid, who.uuid)
      create_group_body(state, record)
    else
      _ -> state
    end
  end

  def act(state, who, at, {:explode, number, radius, knockback}, _by) do
    explosion = number |> Enchant.explosion() |> Explosion.enchantment(at, radius, knockback, who)
    state |> drop_deaths() |> Shots.explode(explosion)
  end

  def act(state, who, at, {:place, %{disk: disk} = spec}, _by) do
    # A mob's disk (`ReplaceDisk`) is griefing.
    griefs = disk != nil and Hanging.griefing?(who, %{mob_griefing: GameRules.get(:mob_griefing)})
    if griefs, do: state, else: place(state, who, spec, Enchant.cells(spec, at))
  end

  def act(state, who, at, {:function, name}, _by) do
    runner = Valimc.config(:block_commands)

    request = %{
      name: name,
      uuid: who.uuid,
      dimension: state.dimension,
      position: at,
      rotation: who.rotation
    }

    # Past the workers' limit it does nothing.
    Task.Supervisor.start_child(Valimc.CommandWorkers, fn -> runner.function(request) end)
    state
  end

  # The questions of a mob's own enchantments (`living::enchanted::asks`): whom it strikes with
  # them is not known yet, so those that ask for that one hold for nobody.
  def act(state, %{player: false} = who, at, {:ask, questions}, _by) do
    with sid when sid != nil <- group_id(state, who.uuid),
         {_, _, %{entity: e} = entry} <- group_entry(state, sid) do
      data = fn -> EntityData.of(Store.record(entry)) end
      view = %{who: Enchant.known(who.type, {e.x, e.y, e.z}, uuid: who.uuid, data: data)}
      own = Enchant.context(origin: at, this: view)
      strikes = Enchant.context(origin: at, attacker: view, direct: view)

      answers =
        for {number, level, struck} <- questions,
            answer <- Enchant.answers([{number, level}], if(struck, do: strikes, else: own)),
            do: answer

      Shots.native_effect(state, sid, {:answers, answers}) || state
    else
      _ -> state
    end
  end

  def act(state, _who, _at, _action, _by), do: state

  defp place(state, who, %{placer: placer, event: event}, cells) do
    input = %{
      actions: for(cell <- cells, do: {:enchant, cell, placer}),
      redstone: Rules.redstone_context(state, [], Rules.contact_entities(state))
    }

    {state, outcome} = Rules.rule_run(state, input)

    if event && outcome do
      for {cell, 1} <- Enum.zip(cells, outcome.results),
          do: GameEvents.emit_at(event(event), cell, fn -> GameEvents.attacker(who) end)
    end

    state
  end

  # What happens to `who` itself: a player's session does it, `fun` a mob of the group.
  defp affect(state, %{player: true} = who, action, by, _fun), do: on(state, who, action, by)

  defp affect(state, %{uuid: uuid}, _action, _by, fun) do
    case group_id(state, uuid) do
      nil -> state
      sid -> fun.(state, sid)
    end
  end

  # `EntityType.spawn` for `TRIGGERED`, where a peaceful world lets it.
  defp summoned(@bolt, at, by),
    do: Lightning.record(at, false, if(by && by.player, do: by.uuid))

  defp summoned(type, at, _by) do
    {difficulty, _} = Clock.difficulty()

    with true <- Creation.allowed?(type, difficulty.level),
         {:ok, body} <- Body.spawned(type, :triggered) do
      yaw = Float32.round(:rand.uniform() * 360.0 - 180.0)
      body = %{body | yaw: yaw, head_yaw: yaw}
      Store.body_record(body, :crypto.strong_rand_bytes(16), at)
    else
      false ->
        nil

      {:error, reason} ->
        Logger.warning("An enchantment summons #{type}: #{inspect(reason)}")
        nil
    end
  end

  defp event("minecraft:" <> name), do: String.to_existing_atom(name)
end
