defmodule Valimc.Entity.Body do
  @moduledoc """
  The record of every entity kind beyond items and XP orbs (VMC-043a): one
  schema for living types (kind `:mob`, with a `Valimc.Entity.Mob`) and the
  rest (kind `:object`). A body holds its type, rotation and head yaw, motion,
  its type's own data (a primed TNT's fuse and block) and, for a mob, its
  living part. Its position and uuid are the store entry's, as for every kind.

  Only modelled types (`modelled?/1`) are made: their entity data is known
  value by value, so what a client is sent is what vanilla sends. A mob's
  body is only the record its section starts from (VMC-081d): a fresh one
  is its family's (`Native.mob_section_fresh/1`), and once stored it lives
  in its section. Generation makes a body of any type (`generated/3`,
  VMC-042b): one not modelled yet is inert, its type's data at the client's
  defaults, and keeps what generation gave it (`preserved`).

  `values/1` gives every modelled entity data field of a body that is not a
  mob with its value and vanilla's default; a spawn sends those that differ
  (vanilla's `getNonDefaultValues`), a tracker those that changed.
  """
  alias Valimc.Data.{Blocks, EntityTypes}
  alias Valimc.Entity.{Boat, Cart, Cushion, Display, FishingHook, Hanging, Mob, Projectile}
  alias Valimc.Protocol.{EntityPackets, Packets}

  defstruct type: nil,
            yaw: 0.0,
            pitch: 0.0,
            head_yaw: 0.0,
            velocity: {0.0, 0.0, 0.0},
            on_ground: false,
            no_gravity: false,
            data: %{},
            mob: nil,
            # A name tag's text component (VMC-042a), as items keep theirs.
            custom_name: nil,
            # What generation gave it beyond type, position and yaw, as SNBT
            # (VMC-042b: a template's entity NBT, a minecart's loot table, a
            # frame's item), kept until its family reads it.
            preserved: nil,
            # Ticks before a portal takes the body again (VMC-026d, `portalCooldown`).
            portal_cooldown: 0,
            # Who rides it, in order: `{uuid, id, :player | :mob | :boat}` (VMC-046a2,
            # `World.Section.Riding`), and what its driver's moves need: `%{first,
            # moves, eye_water}`, its place as its last tick ended, the paths
            # it was driven since and whether its eye is in water. Not saved.
            passengers: [],
            ride: nil,
            # The minecart a boat rides (VMC-046g, `World.Section.CarriedBoats`):
            # `{uuid, id}`, the id nil until it is found again after a load, or
            # the ticks before one takes it once more. The uuid is saved.
            mount: nil

  @tnt "minecraft:tnt"
  @falling "minecraft:falling_block"
  @cloud "minecraft:area_effect_cloud"
  @hangings Hanging.types()
  @stand "minecraft:armor_stand"
  # A mannequin (VMC-053r6).
  @mannequin "minecraft:mannequin"
  @inert Display.types()
  @villager "minecraft:villager"
  # A fence knot mobs are leashed to (VMC-043c3).
  @knot "minecraft:leash_knot"
  @crystal "minecraft:end_crystal"
  # An evoker's fangs (VMC-044d3).
  @fangs "minecraft:evoker_fangs"
  # Lightning (VMC-039d).
  @bolt "minecraft:lightning_bolt"
  # What an ominous trial lets fall (VMC-034u).
  @ominous "minecraft:ominous_item_spawner"
  @dragon "minecraft:ender_dragon"
  @hook FishingHook.type()
  @cushion Cushion.type()
  @modelled MapSet.new(
              [@tnt, @falling, @cloud, @fangs, @bolt, @ominous, @knot, @crystal, @villager] ++
                [@hook, @cushion] ++
                ["minecraft:iron_golem", "minecraft:snow_golem", "minecraft:copper_golem"] ++
                [@stand, @mannequin] ++
                @hangings ++
                @inert ++
                Projectile.types() ++ MapSet.to_list(Boat.types()) ++ Map.keys(Cart.types())
            )
  @plain for name <- EntityTypes.names(),
             EntityTypes.living?(name) and EntityTypes.fetch(name).category != :misc,
             into: MapSet.new(),
             do: name

  @doc """
  Whether type `type` is modelled (it can be summoned and stored): the types
  above, and every living type of a spawning category (VMC-042a).
  """
  def modelled?(type), do: MapSet.member?(@modelled, type) or MapSet.member?(@plain, type)

  def modelled, do: @modelled

  @doc """
  Whether ValiMC runs living type `type`: it has a family, or is one vanilla
  leaves without goals of its own (a giant). Any other mob only stands there.
  """
  def runs?("minecraft:giant"), do: true

  def runs?(type) do
    key = {__MODULE__, :runs}

    types =
      with nil <- :persistent_term.get(key, nil) do
        Valimc.Entity.MobFacts.install!()
        types = MapSet.new(Valimc.Native.mob_section_types())
        :persistent_term.put(key, types)
        types
      end

    MapSet.member?(types, type)
  end

  @doc "The store kind of type `type`: `:mob` for a living type, else `:object`."
  def kind(type), do: if(EntityTypes.living?(type), do: :mob, else: :object)

  @still MapSet.new([@cushion | @hangings] ++ @inert)

  @doc """
  Whether nothing of an object of type `type` runs from tick to tick
  (VMC-051c): the chunk index files it apart (`Spatial`), and its tracker
  only ticks once it changed.
  """
  def still?(type), do: MapSet.member?(@still, type)

  @doc "A fresh body of modelled type `type`, as `/summon` makes it."
  def new(type) do
    cond do
      not modelled?(type) -> {:error, :unmodelled_type}
      kind(type) == :mob -> {:ok, fresh(type)}
      true -> {:ok, %__MODULE__{type: type, data: data(type)}}
    end
  end

  # A fresh mob as its family makes it (VMC-081d): its data, full health,
  # its family's air and motion. A chicken's first egg comes after
  # `random.nextInt(6000) + 6000` ticks of a random vanilla never seeds.
  defp fresh(type) do
    {:ok, body} = restore(fresh_record(type))

    case body.data do
      %{egg_time: _} -> %{body | data: %{body.data | egg_time: 5999 + :rand.uniform(6000)}}
      _ -> body
    end
  end

  defp fresh_record(type) do
    case :persistent_term.get({__MODULE__, :fresh, type}, nil) do
      nil ->
        Valimc.Entity.MobFacts.install!()
        {:ok, record} = Valimc.Native.mob_section_fresh(type)
        :persistent_term.put({__MODULE__, :fresh, type}, record)
        record

      record ->
        record
    end
  end

  @doc """
  A fresh body of modelled type `type` that enters the world for `reason`
  (`:natural`, `:spawner`, `:command`, `:chunk_generation`, ...): a mob
  finishes its spawn (`finalizeSpawn`, VMC-043b) on its first tick.
  """
  # An armour stand and a mannequin are no `Mob`: they have nothing to finish.
  def spawned(type, _reason) when type in [@stand, @mannequin], do: new(type)

  # A warden a shrieker summoned emerges from the start: its first spawn packet
  # tells so, and may leave before the tick that finishes its spawn.
  def spawned("minecraft:warden" = type, :triggered = reason) do
    with {:ok, %__MODULE__{mob: %Mob{} = mob} = body} <- new(type),
         do: {:ok, %{body | data: %{body.data | pose: :emerging}, mob: %{mob | finalize: reason}}}
  end

  def spawned(type, reason) do
    with {:ok, %__MODULE__{mob: %Mob{} = mob} = body} <- new(type),
         do: {:ok, %{body | mob: %{mob | finalize: reason}}}
  end

  @doc """
  `InfestedBlock.spawnInfestation` (VMC-043b6): the record of a silverfish
  coming out of the infested block at `{x, y, z}`, at its bottom centre,
  facing south (no spawn of its own to finish).
  """
  def infestation({x, y, z}) do
    {:ok, body} = new("minecraft:silverfish")

    Valimc.Entity.Store.body_record(
      body,
      :crypto.strong_rand_bytes(16),
      {x + 0.5, y * 1.0, z + 0.5}
    )
  end

  @doc """
  A body of any entity type `type` that generation added (VMC-042b): as
  `new/1` makes a modelled type's, else inert with no data of its own;
  `preserved` (SNBT or nil) is kept with it, and `persistent` makes a mob's
  `PersistenceRequired`.
  """
  def generated(type, preserved, persistent) do
    if EntityTypes.fetch(type) == nil do
      {:error, :unknown_type}
    else
      body =
        if kind(type) == :mob do
          body = fresh(type)
          %{body | preserved: preserved, mob: %{body.mob | persistent: persistent}}
        else
          %__MODULE__{type: type, data: data(type), preserved: preserved}
        end

      {:ok, generated_data(body)}
    end
  end

  # A villager reads what generation gave it (VMC-044a1).
  defp generated_data(%__MODULE__{type: @villager, preserved: preserved} = body),
    do: %{
      body
      | data: Valimc.Entity.Villager.from_preserved(preserved, body.data),
        preserved: nil
    }

  defp generated_data(%__MODULE__{type: @crystal, preserved: preserved} = body),
    do: %{body | data: Valimc.Entity.EndCrystal.from_preserved(preserved), preserved: nil}

  defp generated_data(%__MODULE__{type: @dragon, preserved: preserved} = body),
    do: %{body | data: Valimc.Entity.Dragon.from_preserved(preserved, body.data), preserved: nil}

  # Any other mob, with what its template or its spawn gave it (VMC-097d); a
  # hanging one hangs once its position is known (`settle/2`).
  defp generated_data(%__MODULE__{type: type, mob: mob, preserved: <<_, _::binary>>} = body)
       when mob != nil or type in @hangings do
    tags = Valimc.Entity.Tags.fields(body.preserved)
    {patch, _} = Valimc.Entity.EntityTag.read(type, tags)
    # Templates carry what older versions saved too, which nothing reads.
    kept = Valimc.Entity.EntityData.extra(type, tags)
    Valimc.Entity.EntityTag.apply(%{body | preserved: kept}, patch)
  end

  # A mineshaft's chest minecart (VMC-046b2).
  defp generated_data(%__MODULE__{data: %{flipped: _}, preserved: <<_::binary>>} = body) do
    {data, preserved} = Cart.from_preserved(body.preserved, body.data)
    %{body | data: data, preserved: preserved}
  end

  defp generated_data(body), do: body

  @doc """
  `body` as it enters the world at `position`, and where that puts it: a
  hanging entity's position and rotation are those its cell and facing give.
  """
  def settle(%__MODULE__{type: type} = body, position) when type in @hangings,
    do: Hanging.settle(body, position)

  # A cushion lies where it is, and only notes the cell it is on.
  def settle(%__MODULE__{type: @cushion, data: data} = body, position),
    do: {%{body | data: %{data | cell: Hanging.cell(data.cell, position)}}, position}

  def settle(%{type: "minecraft:shulker"} = body, position), do: {body, in_cell(position)}
  def settle(body, position), do: {body, position}

  @doc "Where a shulker that rides nothing stands for `position` (`Shulker.setPos`)."
  def in_cell({x, y, z}), do: {floor(x) + 0.5, floor(y + 0.5) * 1.0, floor(z) + 0.5}

  @doc "`body` moved to `position` (`setPos`), and where that puts it."
  def moved(%__MODULE__{type: type} = body, position) when type in @hangings,
    do: Hanging.move(body, position)

  def moved(%__MODULE__{type: @cushion, data: data} = body, position),
    do: {%{body | data: %{data | cell: Hanging.cell(nil, position)}}, position}

  def moved(body, position), do: {body, position}

  @doc """
  A primed TNT as `new PrimedTnt` makes it (VMC-050a): `fuse` ticks, a hop of
  0.2 up and 0.02 in a random direction.
  """
  def primed_tnt(fuse, lit_by \\ nil) when is_integer(fuse) and fuse > 0 do
    {:ok, body} = new(@tnt)
    angle = :rand.uniform() * Valimc.Data.Float32.round(:math.pi() * 2)

    velocity =
      {-:math.sin(angle) * 0.02, Valimc.Data.Float32.round(0.2), -:math.cos(angle) * 0.02}

    %{body | velocity: velocity, data: %{body.data | fuse: fuse, lit_by: lit_by}}
  end

  @doc """
  A falling block of `state` that left cell `start` (VMC-050a2,
  `FallingBlockEntity.fall`): still, its time at 0; an anvil hurts what it
  lands on.
  """
  def falling_block(state, {_, _, _} = start) do
    {:ok, body} = new(@falling)
    anvil = Blocks.class(state) == "AnvilBlock"
    data = %{body.data | block_state: state, start: start, hurts: anvil}
    %{body | data: if(anvil, do: %{data | hurt_by: 2.0}, else: data)}
  end

  @doc """
  `falling_block/2` of what the block rules let fall (VMC-031d): it hurts what
  it lands on by `damage` a block fallen (a stalactite's tip; 0 for nothing),
  or breaks where it lands without an item (`damage` 255: suspicious sand).
  """
  def falling_block(state, start, damage) do
    body = falling_block(state, start)

    case damage do
      0 -> body
      255 -> %{body | data: %{body.data | cancel_drop: true}}
      _ -> %{body | data: %{body.data | hurts: true, hurt_by: damage * 1.0}}
    end
  end

  @doc """
  The type's spawn data (`getAddEntityPacket`): a falling block's state, a
  frame's facing, a projectile's owner, whether a warden emerges (its family's
  `spawn_data` in Rust, for who sees it before its section tracked it), else 0.
  """
  def spawn_data(%Valimc.Entity.NativeBody{data: %{pose: :emerging}}), do: 1
  def spawn_data(%Valimc.Entity.NativeBody{}), do: 0
  def spawn_data(%__MODULE__{type: @falling, data: %{block_state: state}}), do: state

  def spawn_data(%__MODULE__{type: type, data: %{facing: facing}}) when type in @hangings,
    do: facing

  def spawn_data(%__MODULE__{type: @hook, data: %{owner: %{id: id}}}), do: id

  def spawn_data(%__MODULE__{type: type} = body),
    do: if(Projectile.projectile?(type), do: Projectile.spawn_data(body), else: 0)

  # A type's own data and its defaults (`PrimedTnt.defineSynchedData`,
  # `FallingBlockEntity`'s fields: its state, ticks fallen, fall distance,
  # start cell, whether it hurts what it lands on, by how much a block fallen
  # and how much at most, whether it drops an item where it
  # cannot land, or breaks without one). Both keep whether they were in water
  # or lava and what slows their next move (`Loose`, VMC-097k).
  defp data(@tnt),
    do: %{
      fuse: 80,
      block_state: Blocks.default_state("tnt"),
      fall_distance: 0.0,
      wet: false,
      lava: false,
      stuck: nil,
      # Who lit it (`PrimedTnt.owner`), as a projectile's owner.
      lit_by: nil
    }

  defp data(@falling),
    do: %{
      block_state: Blocks.default_state("sand"),
      time: 0,
      fall_distance: 0.0,
      start: {0, 0, 0},
      hurts: false,
      hurt_by: 0.0,
      hurt_most: 40,
      drops: true,
      cancel_drop: false,
      wet: false,
      lava: false,
      stuck: nil
    }

  defp data(@cloud), do: Valimc.Entity.EffectCloud.data()
  defp data(@crystal), do: Valimc.Entity.EndCrystal.data()
  defp data(@fangs), do: Valimc.Entity.EvokerFangs.data()
  defp data(@bolt), do: Valimc.Entity.LightningBolt.data()
  defp data(@hook), do: FishingHook.data()
  defp data(@ominous), do: Valimc.Entity.OminousItemSpawner.data()
  # The game tick it was made at (`BlockAttachedEntity.ticksSinceLastCheck`
  # counts from it).
  defp data(@knot), do: %{since: 0}
  defp data(@cushion), do: Cushion.data()
  defp data(type) when type in @hangings, do: Hanging.data(type)
  defp data(type) when type in @inert, do: Display.data(type)

  defp data(type) do
    cond do
      Projectile.projectile?(type) -> Projectile.data(type)
      Boat.boat?(type) -> Boat.data(type)
      Cart.cart?(type) -> Cart.data(type)
      true -> %{}
    end
  end

  # The keys a record's data holds: a mob's family's (VMC-081d).
  defp data_keys(type) do
    data = if kind(type) == :mob, do: fresh_record(type).data, else: data(type)
    Map.keys(data)
  end

  @doc "The fields a record saves of `body` (position and uuid are the entry's)."
  def record(%__MODULE__{} = body) do
    record = %{
      type: body.type,
      rotation: {body.yaw, body.pitch, body.head_yaw},
      velocity: body.velocity,
      on_ground: body.on_ground,
      no_gravity: body.no_gravity,
      data: body.data
    }

    record =
      if body.custom_name, do: Map.put(record, :custom_name, body.custom_name), else: record

    record = if body.preserved, do: Map.put(record, :preserved, body.preserved), else: record

    record =
      if body.portal_cooldown > 0,
        do: Map.put(record, :portal_cooldown, body.portal_cooldown),
        else: record

    record =
      with {uuid, _} <- body.mount, do: Map.put(record, :mount, uuid), else: (_ -> record)

    if body.mob, do: Map.put(record, :mob, Mob.record(body.mob)), else: record
  end

  @doc """
  A stored record as this version holds it: an armour stand or a mannequin
  made before they were modelled (VMC-051c2) reads what it was given.
  """
  def current(%{type: type, data: data, preserved: <<_, _::binary>>, rotation: rotation} = record)
      when data == %{} and type in [@stand, @mannequin] do
    {:ok, body} = generated(type, record.preserved, false)
    record |> Map.delete(:preserved) |> Map.merge(%{record(body) | rotation: rotation})
  end

  def current(record), do: record

  @doc "The body of a record, or `{:error, :invalid_body}`."
  def restore(
        %{
          type: type,
          rotation: {yaw, pitch, head},
          velocity: {vx, vy, vz},
          on_ground: on_ground,
          no_gravity: no_gravity,
          data: data
        } = record
      ) do
    preserved = Map.get(record, :preserved)
    {data, preserved} = restore_data(type, data, preserved)
    {data, preserved} = hung(type, data, preserved, record)

    with true <- EntityTypes.fetch(type) != nil,
         true <- Enum.all?([yaw, pitch, head, vx, vy, vz], &is_float/1),
         true <- preserved == nil or is_binary(preserved),
         true <- is_boolean(on_ground) and is_boolean(no_gravity),
         true <- is_map(data) and Map.keys(data) == data_keys(type),
         true <- valid_water_age?(type, data),
         cooldown = Map.get(record, :portal_cooldown, 0),
         true <- is_integer(cooldown) and cooldown in 0..32_767,
         {:ok, mount} <- mount(type, Map.get(record, :mount)),
         {:ok, mob} <- restore_mob(type, Map.get(record, :mob)) do
      {:ok,
       %__MODULE__{
         type: type,
         yaw: yaw,
         pitch: pitch,
         head_yaw: head,
         velocity: {vx, vy, vz},
         on_ground: on_ground,
         no_gravity: no_gravity,
         data: data,
         mob: mob,
         custom_name: Map.get(record, :custom_name),
         preserved: preserved,
         portal_cooldown: cooldown,
         mount: mount
       }}
    else
      _ -> {:error, :invalid_body}
    end
  end

  def restore(_record), do: {:error, :invalid_body}

  defp mount(_type, nil), do: {:ok, nil}

  defp mount(type, <<_::128>> = uuid),
    do: if(Boat.boat?(type), do: {:ok, {uuid, nil}}, else: :error)

  defp mount(_type, _mount), do: :error

  # A minecart stored before its type was modelled (VMC-046b2).
  defp restore_data(type, data, preserved) when data == %{} do
    if Cart.cart?(type),
      do: Cart.from_preserved(preserved, Cart.data(type)),
      else: {restore_data(type, data), preserved}
  end

  defp restore_data(type, data, preserved), do: {restore_data(type, data), preserved}

  # Arrows and tridents saved before they kept a colour (VMC-086).
  defp restore_data(type, data)
       when type in ["minecraft:arrow", "minecraft:trident"] and is_map(data),
       do: Map.put_new(data, :color, -1)

  # A boat's lead is saved by its holder alone; those saved before they took
  # leads have none (VMC-097b).
  defp restore_data(type, %{paddles: _} = data) do
    leash = with %{holder: holder} <- data[:leash], do: Boat.lead(holder)
    if Boat.boat?(type), do: Map.put(data, :leash, leash), else: data
  end

  # Those in the air saved before they met blocks (VMC-097k).
  defp restore_data(type, data) when type in [@tnt, @falling] and is_map(data),
    do: Map.merge(data(type), data)

  # TNT minecarts from before they knew who lit them (VMC-097b).
  defp restore_data("minecraft:tnt_minecart", data) when is_map(data),
    do: Map.put_new(data, :lit_by, nil)

  # A mob's record of before its family gained a field takes a fresh one's
  # (the whole family's, where it had none); a boat's from before it kept how
  # far it fell has not fallen.
  defp restore_data(type, data) when is_map(data),
    do:
      (cond do
         kind(type) == :mob -> Map.merge(fresh_record(type).data, data)
         Boat.boat?(type) -> Map.put_new(data, :fall, 0.0)
         true -> data
       end)

  defp restore_data(_type, data), do: data

  # Generated frames stored before frames were modelled (VMC-051c1): inert,
  # with what generation gave them.
  defp hung(type, data, preserved, %{x: x, y: y, z: z}) when type in @hangings and data == %{} do
    {:ok, body} = generated(type, preserved, false)
    {body, _position} = settle(body, {x, y, z})
    {body.data, body.preserved}
  end

  defp hung(_type, data, preserved, _record), do: {data, preserved}

  defp valid_water_age?(type, data)
       when type in ["minecraft:dolphin", "minecraft:squid", "minecraft:glow_squid"],
       do: is_integer(data.age) and is_integer(data.forced_age) and is_boolean(data.age_locked)

  defp valid_water_age?(_type, _data), do: true

  defp restore_mob(type, nil), do: if(kind(type) == :object, do: {:ok, nil}, else: :error)
  defp restore_mob(type, record), do: if(kind(type) == :mob, do: Mob.restore(type, record))

  @doc "Whether the body is alive (a mob with health, or any other body)."
  def alive?(%Valimc.Entity.NativeBody{alive: alive}), do: alive
  def alive?(%__MODULE__{mob: nil}), do: true
  def alive?(%__MODULE__{mob: mob}), do: Mob.alive?(mob)

  @doc """
  `ticks` ticks of the body's timers: its portal cooldown runs down
  (`processPortalCooldown`); a mob's timers are its section's.
  """
  def tick(%__MODULE__{portal_cooldown: cooldown} = body, ticks),
    do: %{body | portal_cooldown: max(cooldown - ticks, 0)}

  @doc "`/kill` of a body that is not a mob: it is removed."
  def kill(%__MODULE__{}), do: :remove

  @doc """
  A hit of `amount` from damage type `source` with no attacker (explosions
  and falling blocks, VMC-050a) on a body that is not a mob: no damage.
  """
  def hurt(%__MODULE__{} = body, _source, _amount), do: {body, []}

  @doc """
  A name tag used on a living body (`NameTagItem.interactLivingEntity`): its
  custom name, and persistence for a mob (`setPersistenceRequired`).
  """
  def name(%__MODULE__{mob: %Mob{} = mob} = body, name),
    do: %{body | custom_name: name, mob: %{mob | persistent: true}}

  @doc "`Entity.push`: the body's velocity plus `impulse`."
  def push(%__MODULE__{velocity: {x, y, z}} = body, {dx, dy, dz}),
    do: %{body | velocity: {x + dx, y + dy, z + dz}}

  @doc """
  The packet of an event a body's change returned, for entity `id` at
  `entity`'s position (a sound's), encoded once.
  """
  def event_packet(id, event, entity \\ nil)
  def event_packet(id, {:event, event}, _), do: binary(EntityPackets.entity_event(id, event))
  def event_packet(id, {:damage, source}, _), do: binary(Packets.damage_event(id, source))

  def event_packet(id, {:swing, hand}, _) when hand in [:main_hand, :off_hand],
    do:
      binary(
        Packets.packet("swing_animation", [
          Valimc.Protocol.Wire.varint(id),
          Valimc.Data.AiFacts.swing_fields(hand)
        ])
      )

  # `/swing`'s, with an animation of its own (VMC-053q4).
  def event_packet(id, {:swing, hand, type, duration}, _),
    do: binary(EntityPackets.swing(id, hand, type, duration))

  def event_packet(id, {:sound, name, source, volume, pitch, seed}, %{x: x, y: y, z: z}) do
    at = {x, y, z}
    binary(Valimc.Protocol.CombatPackets.mob_sound(id, name, source, at, volume, pitch, seed))
  end

  # Absolute particles from an owner-local actor (the dragon's death).
  def event_packet(_id, {:particles, name, {_, _, _} = at, delta, speed, count}, _),
    do: binary(Valimc.Protocol.CombatPackets.particles(name, at, delta, speed, count))

  # A native cue's (`mobs::cue`, VMC-042d): `{id, option}` with its encoded
  # option, its speeds and how the client spreads them.
  def event_packet(_id, {:particles, {_, _} = particle, at, spread, speeds, count, mode}, _),
    do: binary(Valimc.Protocol.Particles.packet(particle, at, spread, speeds, count, mode))

  # A sound where the mob was (a shulker's teleport, VMC-043e).
  def event_packet(_id, {:sound_at, name, source, position, volume, pitch}, _) do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    binary(Valimc.Protocol.CombatPackets.sound(name, source, position, volume, pitch, seed))
  end

  # A sound at the centre of the block the body stands in (VMC-043c: a
  # golden dandelion's).
  def event_packet(_id, {:sound_block, name, source, volume, pitch, seed}, %{x: x, y: y, z: z}) do
    at = {Float.floor(x) + 0.5, Float.floor(y) + 0.5, Float.floor(z) + 0.5}
    binary(Valimc.Protocol.CombatPackets.sound(name, source, at, volume, pitch, seed))
  end

  def event_packet(id, {:damage, source, cause, direct, position}, _),
    do: binary(Packets.damage_event(id, source, cause, direct, position))

  @doc """
  Every modelled entity data field of `body`: `[{field, value, default}]`,
  in index order.
  """
  def values(%__MODULE__{} = body) do
    common = [
      {:shared_flags, flagged(shared_flags(body), body.preserved), 0},
      {:air_supply, 300, 300},
      {:custom_name, body.custom_name, nil},
      {:custom_name_visible, shows?(body, "CustomNameVisible"), false},
      {:silent, shows?(body, "Silent"), false},
      {:no_gravity, body.no_gravity, false},
      {:pose, :standing, :standing},
      {:frozen_ticks, 0, 0}
    ]

    common ++ own(body)
  end

  defp own(%__MODULE__{type: @tnt, data: data}),
    do: [
      {:tnt_fuse, data.fuse, 80},
      {:tnt_block_state, data.block_state, Blocks.default_state("tnt")}
    ]

  defp own(%__MODULE__{type: @falling, data: data}),
    do: [{:falling_block_start_pos, data.start, {0, 0, 0}}]

  defp own(%__MODULE__{type: @cushion} = body), do: Cushion.values(body)
  defp own(%__MODULE__{type: type} = body) when type in @hangings, do: Hanging.values(body)
  defp own(%__MODULE__{type: type} = body) when type in @inert, do: Display.values(body)
  defp own(%__MODULE__{type: @cloud} = body), do: Valimc.Entity.EffectCloud.values(body)
  defp own(%__MODULE__{type: @crystal} = body), do: Valimc.Entity.EndCrystal.values(body)
  defp own(%__MODULE__{type: @knot}), do: []
  defp own(%__MODULE__{type: @fangs}), do: []
  defp own(%__MODULE__{type: @bolt}), do: []
  defp own(%__MODULE__{type: @hook} = body), do: FishingHook.values(body)
  defp own(%__MODULE__{type: @ominous} = body), do: Valimc.Entity.OminousItemSpawner.values(body)
  defp own(%__MODULE__{data: %{paddles: _}} = body), do: Boat.values(body)
  defp own(%__MODULE__{data: %{flipped: _}} = body), do: Cart.values(body)
  defp own(%__MODULE__{} = body), do: Projectile.values(body)

  @doc """
  The body's dimensions, `{width, height, eye height}` as floats
  (`getDimensions`): its type's, or what its family changes (a baby's,
  VMC-043b).
  """
  def dimensions(%Valimc.Entity.NativeBody{dimensions: dimensions}), do: dimensions

  def dimensions(%__MODULE__{type: "minecraft:interaction", data: data}),
    do: Display.dimensions(data)

  def dimensions(%__MODULE__{type: type}) do
    facts = EntityTypes.fetch(type)

    {Valimc.Data.Float32.round(facts.width), Valimc.Data.Float32.round(facts.height),
     Valimc.Data.Float32.round(facts.eye_height)}
  end

  @doc "The body's physical bounding box (a mob's row's, `NativeBody.box/2`)."
  def box(%Valimc.Entity.NativeBody{} = body, position),
    do: Valimc.Entity.NativeBody.box(body, position)

  def box(%__MODULE__{type: @knot}, {x, y, z}),
    do: {x + 0.3125, y + 0.375, z + 0.3125, x + 0.6875, y + 0.875, z + 0.6875}

  def box(%__MODULE__{type: type} = body, _at) when type in @hangings, do: Hanging.box(body)

  def box(%__MODULE__{} = body, {x, y, z}) do
    {w, h, _} = dimensions(body)
    {x - w / 2, y, z - w / 2, x + w / 2, y + h, z + w / 2}
  end

  @doc "Whether the body is a boat, raft or minecart (`Valimc.Entity.Vehicle`)."
  def vehicle?(%__MODULE__{data: %{hurt_dir: _}}), do: true
  def vehicle?(_body), do: false

  @doc "Whether others can sit on the body, which is no mob: a vehicle or a cushion."
  def seats?(%__MODULE__{type: @cushion}), do: true
  def seats?(body), do: vehicle?(body)

  @doc "The box it blocks others with (`canBeCollidedWith`: a shulker, a boat), or nil."
  def collider(%Valimc.Entity.NativeBody{} = row, position),
    do: Valimc.Entity.NativeBody.collider(row, position)

  def collider(%__MODULE__{data: %{paddles: _}} = body, position), do: box(body, position)
  def collider(_body, _position), do: nil

  # A flag of every entity that no field holds (`Valimc.Entity.Tags`).
  defp shows?(%{preserved: kept}, flag), do: Valimc.Entity.Tags.flag?(kept, flag)

  @doc """
  `flags`, an entity's shared flags, with those its kept text sets: a visual
  fire (bit 0) and a glow (bit 6).
  """
  def flagged(flags, kept) do
    alias Valimc.Entity.Tags
    flags = if Tags.flag?(kept, "HasVisualFire"), do: Bitwise.bor(flags, 1), else: flags
    if Tags.flag?(kept, "Glowing"), do: Bitwise.bor(flags, 0x40), else: flags
  end

  @doc "Whether `body` makes no sound (`Entity.isSilent`)."
  def silent?(%{preserved: kept}), do: Valimc.Entity.Tags.flag?(kept, "Silent")
  def silent?(_body), do: false

  @doc "`events` without the sounds a silent `body` does not make (`Entity.playSound`)."
  def heard(events, %{preserved: kept}) when events == [] or kept == nil, do: events

  def heard(events, body) do
    if silent?(body),
      do: Enum.reject(events, &own_sound?/1),
      else: events
  end

  defp own_sound?({:sound, name, _, volume, _, _}),
    do: not Valimc.Protocol.CombatPackets.carried?(name, volume)

  defp own_sound?(_event), do: false

  # Vanilla's on-fire flag (bit 0) for a burning projectile.
  defp shared_flags(%__MODULE__{data: %{fire: _}} = body),
    do: if(Projectile.burning?(body), do: 1, else: 0)

  defp shared_flags(%__MODULE__{data: %{on_fire: true}}), do: 1
  defp shared_flags(%__MODULE__{data: %{invisible: true}}), do: 0x20
  defp shared_flags(_body), do: 0

  @doc """
  What observers are shown of `body` beyond its motion: its entity data
  values, a mob's attribute overrides and equipment. Equal shown parts send
  equal packets, so a body that only moved keeps its encoded ones.
  """
  def shown(%Valimc.Entity.NativeBody{} = body), do: Valimc.Entity.NativeBody.shown(body)

  def shown(%__MODULE__{} = body),
    do:
      {values(body), nil, nil, Boat.held_by(body), Enum.map(body.passengers, &elem(&1, 1)),
       elem(riding(body), 1)}

  @doc "Whether a player's client moves `body`, as its driver."
  def driven?(%Valimc.Entity.NativeBody{players: [_ | _], driven: driven}), do: driven

  def driven?(%__MODULE__{type: @cushion}), do: false
  def driven?(%{passengers: [{_, _, :player} | _]}), do: true
  def driven?(_body), do: false

  @doc "The player who controls `body` (`getControllingPassenger`): a boat's or a driven mob's first."
  def pilot(%Valimc.Entity.NativeBody{players: [{uuid, _, _} | _], driven: true}), do: uuid

  def pilot(%__MODULE__{type: type, passengers: [{uuid, _, :player} | _]}),
    do: if(Boat.boat?(type), do: uuid)

  def pilot(_body), do: nil

  @doc """
  Who rides `body` and what it rides, `{passengers, vehicle}` as network ids
  (nil for none): what an observer needs to seat them (`Entity.Observer`).
  """
  def riding(%Valimc.Entity.NativeBody{shown: {_, _, _, _, passengers, vehicle}}),
    do: {passengers, vehicle}

  def riding(%__MODULE__{passengers: riders, mount: {_, id}}),
    do: {Enum.map(riders, &elem(&1, 1)), id}

  def riding(%__MODULE__{passengers: [_ | _] = riders}), do: {Enum.map(riders, &elem(&1, 1)), nil}
  def riding(_body), do: {[], nil}

  @doc "Whether `body` is a boat in a minecart."
  def carried?(%__MODULE__{mount: {_, _}}), do: true
  def carried?(_body), do: false

  # `Entity.removePassenger`'s `boardingCooldown`.
  @cooldown 60

  @doc "`body` out of the minecart it is in, if it is in one."
  def alight(%__MODULE__{mount: {_, _}} = body), do: %{body | mount: @cooldown}
  def alight(body), do: body

  @doc """
  What an observer that starts tracking entity `id` is sent after its spawn
  (`ServerEntity.sendPairingData`): its non-default entity data (a mob's
  synced attributes and equipment too, `NativeBody.pairing/2`).
  """
  def pairing(id, %Valimc.Entity.NativeBody{} = body),
    do: Valimc.Entity.NativeBody.pairing(id, body)

  def pairing(id, %__MODULE__{} = body) do
    data =
      for {field, value, default} <- values(body), value != default, do: {field, value}

    seats = elem(riding(body), 0)
    held = Boat.held_by(body)

    if(data == [], do: [], else: [binary(EntityPackets.metadata(id, data))]) ++
      if(held == nil, do: [], else: [binary(EntityPackets.link(id, held))]) ++
      if(seats == [], do: [], else: [binary(EntityPackets.passengers(id, seats))])
  end

  @doc """
  The packets of what changed from `old` to `new` (entity data, a mob's
  attributes and equipment) once what they show differs, for observers
  already tracking entity `id`.
  """
  def shown_changes(id, %Valimc.Entity.NativeBody{} = old, %Valimc.Entity.NativeBody{} = new),
    do: Valimc.Entity.NativeBody.shown_changes(id, old, new)

  def shown_changes(id, old, new) do
    data =
      for {{field, value, _}, {_, before, _}} <- Enum.zip(values(new), values(old)),
          value != before,
          do: {field, value}

    # A vehicle's passengers changed (`ServerEntity.sendChanges`).
    seats = elem(riding(new), 0)

    if(seats == elem(riding(old), 0),
      do: [],
      else: [binary(EntityPackets.passengers(id, seats))]
    ) ++
      if(Boat.held_by(new) == Boat.held_by(old),
        do: [],
        else: [binary(EntityPackets.link(id, Boat.held_by(new)))]
      ) ++ if(data == [], do: [], else: [binary(EntityPackets.metadata(id, data))])
  end

  defp binary({id, payload}), do: {id, IO.iodata_to_binary(payload)}
end
