defmodule Valimc.World.Footsteps do
  @moduledoc """
  What moving sounds like to a listener (VMC-051e): the steps, strokes and
  wing beats, the landings and splashes of `Entity.move`
  (`applyMovementEmissionAndPlaySound`, `checkFallDamage`,
  `doWaterSplashEffect`), and the weight of what stands on sculk
  (`Block.stepOn`).

  Only what is near a listener is followed: at the end of a tick `tick/2`
  compares where the group's bodies near one are with where they were a tick
  before. Nothing else in the simulation knows of it, and a group without
  listeners does none of it. Players' moves come with their packets
  (`Valimc.Player.Noise`), through the same `stride/2`.
  """
  alias Valimc.Blocks.Rails
  alias Valimc.Data.{BlockFacts, Float32}
  alias Valimc.Entity.{Body, Cart, NativeBody, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.World.{GameEvents, View}

  @climbable MapSet.new(
               for id <- Valimc.Protocol.Data.tags()["minecraft:block"]["minecraft:climbable"],
                   name = Valimc.Data.Blocks.name(id),
                   name <- [name, "powder_snow"],
                   state <- Valimc.Data.Blocks.states(name),
                   do: state
             )

  # `Entity.getMovementEmission` NONE: these land, but make no step.
  @silent ~w(minecraft:shulker minecraft:end_crystal minecraft:tnt minecraft:falling_block)
  # `isFlapping` by the tick: every how many.
  @beats %{
    "minecraft:bat" => 10,
    "minecraft:bee" => 2,
    "minecraft:vex" => 4,
    "minecraft:phantom" => 25,
    "minecraft:allay" => 1
  }
  # By the way flown (`flyDist > nextFlap`), with how far a beat carries.
  @flown %{"minecraft:parrot" => 0.5, "minecraft:chicken" => 0.5}
  # Bodies whose `checkFallDamage` raises no landing, and those that hang or lie still.
  @no_landing ~w(minecraft:boat minecraft:leash_knot minecraft:lightning_bolt
                 minecraft:area_effect_cloud minecraft:evoker_fangs)
  # Further than anything moves by itself in a tick: it was put there.
  @leap 10.0

  # What a body's own sounds tell of it (`{sound, game event}`).
  @told for {name, event} <- [
              {"creeper.primed", :prime_fuse},
              {"witch.drink", :drink},
              {"ravager.roar", :entity_action},
              {"wolf.shake", :entity_action},
              {"armadillo.roll", :entity_action},
              {"armadillo.unroll_finish", :entity_action},
              {"armadillo.scute_drop", :entity_place},
              {"armadillo.brush", :entity_interact},
              {"chicken.egg", :entity_place},
              {"turtle.lay_egg", :block_place},
              {"camel.sit", :entity_action},
              {"camel.stand", :entity_action},
              {"camel_husk.sit", :entity_action},
              {"camel_husk.stand", :entity_action},
              {"horse.eat", :eat},
              {"donkey.eat", :eat},
              {"mule.eat", :eat},
              {"baby_horse.eat", :eat},
              {"zombie_horse.eat", :eat},
              {"llama.eat", :eat},
              {"camel.eat", :eat},
              {"camel_husk.eat", :eat},
              {"shulker.open", :container_open},
              {"shulker.close", :container_close},
              {"enderman.teleport", :teleport},
              {"shulker.teleport", :teleport}
            ],
            {_, payload} =
              Valimc.Protocol.CombatPackets.sound(
                "minecraft:entity." <> name,
                "neutral",
                {0.0, 0.0, 0.0},
                1.0,
                1.0,
                0
              ),
            {sound, _} = Valimc.Protocol.Wire.take_varint(IO.iodata_to_binary(payload)),
            into: %{},
            do: {sound, event}
  @sound elem(
           Valimc.Protocol.CombatPackets.sound(
             "minecraft:entity.creeper.primed",
             "neutral",
             {0.0, 0.0, 0.0},
             1.0,
             1.0,
             0
           ),
           0
         )
  @event elem(Valimc.Protocol.EntityPackets.entity_event(1, 10), 0)

  @doc "The strides of a body first heard at `at`."
  def new(at, wet),
    do: %{at: at, distance: 0.0, flown: 0.0, next: 1, beat: 1.0, fall: 0.0, wet: wet}

  @doc """
  One move of a body: `move` is `%{to, ground, block, wet}`, with the block
  under it (`block/3`), and may say it is `quiet` (makes no step), `swimming`,
  `crouching`, on `rails` or `beats` its wings. The strides after it and its
  events, each with its block.
  """
  def stride(%{at: {x0, y0, z0}} = strides, %{to: {x, y, z} = to} = move) do
    {dx, dy, dz} = {x - x0, y - y0, z - z0}

    if abs(dx) + abs(dy) + abs(dz) > @leap do
      {new(to, move.wet), []}
    else
      splash = if move.wet and not strides.wet, do: [{:splash, nil}], else: []
      rails = Map.get(move, :rails, false)

      fall =
        cond do
          rails -> 0.0
          dy < 0 and not move.wet -> strides.fall - Float32.round(dy)
          true -> strides.fall
        end

      landing = if move.ground and fall > 0, do: [{:hit_ground, move.block}], else: []
      fall = if move.ground or move.wet, do: 0.0, else: fall
      climbing = MapSet.member?(@climbable, move.block || 0)
      level = Float32.round(:math.sqrt(dx * dx + dz * dz) * 0.6000000238418579)
      whole = Float32.round(:math.sqrt(dx * dx + dy * dy + dz * dz) * 0.6000000238418579)

      strides = %{strides | at: to, wet: move.wet, fall: fall}

      if Map.get(move, :quiet, false) do
        {strides, splash ++ landing}
      else
        strides = %{
          strides
          | distance: Float32.round(strides.distance + if(climbing, do: whole, else: level)),
            flown: Float32.round(strides.flown + whole)
        }

        {strides, steps} = steps(strides, move, climbing, dy)
        {strides, splash ++ landing ++ steps}
      end
    end
  end

  defp steps(strides, %{block: block} = move, _climbing, _dy) when block in [nil, 0] do
    case Map.get(move, :beats, false) do
      true ->
        {strides, [{:flap, nil}]}

      far when is_float(far) and strides.flown > strides.beat ->
        {%{strides | beat: strides.flown + far}, [{:flap, nil}]}

      _ ->
        {strides, []}
    end
  end

  defp steps(strides, move, climbing, dy) do
    walks =
      (move.ground or climbing or Map.get(move, :rails, false) or
         (Map.get(move, :crouching, false) and dy == 0.0)) and
        not Map.get(move, :swimming, false)

    cond do
      strides.distance <= strides.next -> {strides, []}
      walks -> {%{strides | next: trunc(strides.distance) + 1}, [{:step, move.block}]}
      move.wet -> {%{strides | next: trunc(strides.distance) + 1}, [{:swim, nil}]}
      true -> {strides, []}
    end
  end

  @doc """
  The block a body `width` wide stands on at `at` (`getOnPos`): under its
  middle, or under a corner of its box where it stands over an edge, or one
  lower under a fence's height.
  """
  def block(view, {x, y, z}, width) do
    r = width / 2 - 1.0e-7

    Enum.find_value([1.0e-5, 0.6], fn down ->
      Enum.find_value([{0, 0}, {-r, -r}, {r, -r}, {-r, r}, {r, r}], fn {dx, dz} ->
        block = View.block(view, {floor(x + dx), floor(y - down), floor(z + dz)})
        if block not in [nil, 0], do: block
      end)
    end)
  end

  @doc "Whether the cell of `at` holds water."
  def wet?(view, {x, y, z}) do
    block = View.block(view, {floor(x), floor(y), floor(z)})
    block != nil and BlockFacts.fluid(block).kind == :water
  end

  @doc "The cell a body at `at` presses on (`getOnPosLegacy`)."
  def under({x, y, z}), do: {floor(x), floor(y - 0.2), floor(z)}

  @doc """
  The bodies of the group's `resources` (`%{section => resource}`) near a
  listener have moved: their events of tick `now`, and their `strides`
  (by uuid) after it.
  """
  def tick(resources, strides, dimension, now) do
    case GameEvents.columns() do
      columns when map_size(columns) == 0 ->
        %{}

      columns ->
        view = View.new(dimension)

        for {key, chunks} <- Enum.sort(columns),
            store = resources[key],
            store != nil,
            kind <- [:mob, :object, :item, :orb],
            {_id, entry} <- Enum.sort_by(Store.in_chunks(store, chunks, kind), &elem(&1, 0)),
            near?(entry) and not rides?(entry),
            into: %{} do
          moved(entry, strides, view, now)
        end
    end
  end

  # A passenger is carried, and moves nothing itself.
  defp rides?(%{body: %NativeBody{shown: {_, _, _, _, _, vehicle}}}), do: vehicle != nil
  defp rides?(_entry), do: false

  defp near?(%{entity: %{x: x, y: y, z: z}}), do: GameEvents.near?({x, y, z})

  defp moved(%{entity: e} = entry, strides, view, now) do
    uuid = e.uuid
    at = {e.x * 1.0, e.y * 1.0, e.z * 1.0}
    source = fn -> GameEvents.source(entry) end
    known = strides[uuid]

    next =
      case known do
        nil ->
          new(at, wet?(view, at))

        %{at: ^at, fall: +0.0} ->
          known

        _ ->
          {next, events} = stride(known, move(entry, at, view, now))
          for {event, block} <- events, do: GameEvents.emit(event, at, source, block)
          next
      end

    seen = seen(entry)
    if known != nil and known.seen != seen, do: lived(entry, known, seen, at, source)

    if ground?(entry) and entry_type(entry) != "minecraft:warden",
      do: GameEvents.step_on(under(at), source, at)

    {uuid, Map.put(next, :seen, seen)}
  end

  # What a mob shows of itself: its health, its gear and how many events it had.
  defp seen(%{body: %NativeBody{shown: {values, _, equipment, _, _, _}}, event_seq: seq}),
    do: {health(values), equipment, seq}

  defp seen(_entry), do: nil

  defp health(values) do
    case List.keyfind(values, :health, 0) do
      {_, health, _} -> health
      nil -> 0.0
    end
  end

  defp lived(entry, %{at: from, seen: {health, gear, seq}}, {left, now, last}, at, source) do
    if left < health, do: GameEvents.emit(:entity_damage, at, source)

    if gear != now do
      for {_slot, stack} <- Valimc.Entity.Mob.equipment_changes(now, gear) do
        event = if equippable?(stack), do: :equip, else: :unequip
        GameEvents.emit(event, at, source)
      end
    end

    if last > seq do
      for {nth, packet} when nth > seq <- entry.events, event = told(packet) do
        # It leaves where it was with a sound there.
        place = if event == :teleport, do: from, else: at
        GameEvents.emit(event, place, source)
      end
    end
  end

  defp lived(_entry, _known, _seen, _at, _source), do: :ok

  defp equippable?(nil), do: false
  defp equippable?(stack), do: ItemStack.component(stack, "minecraft:equippable") != nil

  defp told({@sound, payload}), do: @told[elem(Valimc.Protocol.Wire.take_varint(payload), 0)]
  # `Mob.ate`: a sheep's meal.
  defp told({@event, <<_id::32, 10>>}), do: :eat
  defp told(_packet), do: nil

  defp move(entry, at, view, now) do
    type = entry_type(entry)

    %{
      to: at,
      rails: type != nil and Cart.cart?(type) and rails?(view, at),
      ground: ground?(entry) and type not in @no_landing and not boat?(type),
      block: block(view, at, width(entry)),
      wet: wet?(view, at),
      quiet: type == nil or type in @silent or Valimc.Entity.Projectile.projectile?(type),
      beats:
        case @beats do
          %{^type => every} -> rem(now + entry.entity.entity_id, every) == 0
          _ -> @flown[type] || false
        end
    }
  end

  # `AbstractMinecart.tick`: in the rail's cell, or in the one over it.
  defp rails?(view, {x, y, z}) do
    {x, y, z} = {floor(x), floor(y), floor(z)}

    Enum.any?([y - 1, y], fn y ->
      block = View.block(view, {x, y, z})
      block != nil and Rails.rail?(block)
    end)
  end

  defp boat?(type), do: type != nil and Valimc.Entity.Boat.boat?(type)

  # Items and orbs have no body.
  defp entry_type(%{body: %{type: type}}), do: type
  defp entry_type(_entry), do: nil

  defp ground?(%{body: %{on_ground: ground}}), do: ground == true
  defp ground?(%{motion: %{on_ground: ground}}), do: ground == true
  defp ground?(_entry), do: false

  defp width(%{body: %NativeBody{dimensions: {width, _, _}}}), do: width
  defp width(%{body: %Body{} = body}), do: elem(Body.dimensions(body), 0)
  defp width(_entry), do: 0.25
end
