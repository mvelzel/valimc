defmodule Valimc.Entity.NativeBody do
  @moduledoc """
  What a store keeps of a native mob (VMC-081d): the row its section's
  native mobs (`Valimc.Entity.NativeMobs`) publish whenever it changes, in
  place of a `Valimc.Entity.Body`. Routing, sensing, spawning and
  publication read it as they read a body: its type, rotations, motion and
  ground, whether it is alive, its dimensions, name, portal cooldown,
  persistence, the bucket flag, whom it targets and who hurt it last, what observers are shown of it (`shown`:
  `Body.shown/1`'s projection, `{values, synced attributes, equipment,
  link, passengers, vehicle}`), what other mobs sense of it, the attribute values its owner's
  pushes and explosions read, whether a death waits to drop and its lead
  (`leash`: nil or `%{holder, id, restored}`, `Valimc.Entity.Leashes`), and
  the players riding it, in order (`players`: `{uuid, id, :player}`,
  `Valimc.World.Section.Mounts`), the first of whom may drive it (`driven`).

  Its state lives in Rust; every change goes through its section's
  resource, never through this row.
  """
  alias Valimc.Data.Float32
  alias Valimc.Entity.{Body, Mob, Shared, Tags}
  alias Valimc.Protocol.{BossPackets, EntityPackets, Packets}

  defstruct [
    :type,
    :yaw,
    :pitch,
    :head_yaw,
    :velocity,
    :on_ground,
    :no_gravity,
    :alive,
    :dimensions,
    :custom_name,
    :preserved,
    :portal_cooldown,
    :persistent,
    :from_bucket,
    :shown,
    :in_water,
    :killed_by,
    :recent,
    :data,
    :target,
    :attacker,
    :knockback_resistance,
    :explosion_resistance,
    :step_height,
    :gravity,
    :death,
    :no_ai,
    :idle,
    :leash,
    players: [],
    driven: false
  ]

  @doc "What a mob's body wears and holds, `%{slot => stack}`; none for another body."
  def equipment(%__MODULE__{shown: {_, _, equipment, _, _, _}}), do: equipment
  def equipment(%{mob: %{equipment: equipment}}), do: equipment
  def equipment(_body), do: %{}

  @doc "A new row over `previous`: a nil `shown` keeps what was shown."
  def merge(%__MODULE__{shown: nil} = row, %__MODULE__{shown: shown}), do: %{row | shown: shown}
  def merge(%__MODULE__{} = row, _previous), do: %{row | shown: Shared.term(row.shown)}

  @doc """
  The physical box at `{x, y, z}` (`Body.box/2`): a shulker's opens with its
  lid toward the face opposite its attachment (`getProgressAabb` of its
  physical peek).
  """
  def box(
        %__MODULE__{
          type: "minecraft:shulker",
          data: %{attach_face: face, peek_amount: peek},
          dimensions: {size, _, _}
        },
        at
      ),
      do: progress_box(size, Bitwise.bxor(face, 1), physical_peek(peek), at)

  def box(%__MODULE__{dimensions: {w, h, _}}, {x, y, z}),
    do: {x - w / 2, y, z - w / 2, x + w / 2, y + h, z + w / 2}

  @doc """
  The box a mob blocks others with (`canBeCollidedWith`), else nil: a living
  shulker's, and a grown happy ghast's while it holds still (VMC-046d4).
  """
  def collider(%__MODULE__{type: "minecraft:shulker", alive: true} = row, at), do: box(row, at)

  def collider(
        %__MODULE__{
          type: "minecraft:happy_ghast",
          alive: true,
          data: %{still_timeout: still, age: age}
        } = row,
        at
      )
      when still > 0 and age >= 0,
      do: box(row, at)

  def collider(_row, _at), do: nil

  @pi Float32.round(:math.pi())
  # `Direction` steps by 3D value.
  @steps {{0, -1, 0}, {0, 1, 0}, {0, 0, -1}, {0, 0, 1}, {-1, 0, 0}, {1, 0, 0}}

  # `getPhysicalPeek`: `0.5F - Mth.sin((0.5F + amount) * (float)Math.PI) * 0.5F`.
  defp physical_peek(amount) do
    angle = Float32.round(Float32.round(0.5 + amount) * @pi)
    Float32.round(0.5 - Float32.round(Valimc.Data.Mth.sin(angle) * 0.5))
  end

  # `getProgressAabb(size, direction, progress, position)`: a shulker is a
  # block wide, so its width is its scale.
  defp progress_box(size, direction, progress, {x, y, z}) do
    {dx, dy, dz} = elem(@steps, direction)

    grow = fn low, high, d ->
      if d > 0, do: {low, high + d * progress * size}, else: {low + d * progress * size, high}
    end

    {x0, x1} = grow.(-size * 0.5, size * 0.5, dx)
    {y0, y1} = grow.(0.0, size, dy)
    {z0, z1} = grow.(-size * 0.5, size * 0.5, dz)
    {x0 + x, y0 + y, z0 + z, x1 + x, y1 + y, z1 + z}
  end

  @doc """
  `Body.shown/1` of a native mob: `shown`, with the flags of every entity
  that only its kept text holds (`Valimc.Entity.Tags`).
  """
  def shown(%__MODULE__{preserved: nil, shown: shown}), do: shown
  def shown(%__MODULE__{} = row), do: flagged(row)

  defp flagged(%__MODULE__{preserved: kept, shown: shown}) do
    [{:shared_flags, flags, 0} | values] = elem(shown, 0)

    values = [
      {:shared_flags, Body.flagged(flags, kept), 0},
      {:custom_name_visible, Tags.flag?(kept, "CustomNameVisible"), false},
      {:silent, Tags.flag?(kept, "Silent"), false}
      | values
    ]

    put_elem(shown, 0, values)
  end

  @doc """
  `Body.pairing/2` of a native mob: its non-default data, synced
  attributes, equipment and link, then its passengers
  (`ServerEntity.sendPairingData`, VMC-044e4). The vehicle it rides is
  named with all its passengers by the observer that spawns it
  (`Entity.Observer`).
  """
  def pairing(id, %__MODULE__{} = row) do
    {values, synced, equipment, link, passengers, _vehicle} = shown(row)
    data = for {field, value, default} <- values, value != default, do: {field, value}
    {bar, data} = bar(id, data)
    data = if data == [], do: [], else: [EntityPackets.metadata(id, data)]
    changes = Mob.equipment_changes(equipment, %{})

    (data ++
       [Packets.attributes(id, synced)] ++
       if(changes == [], do: [], else: [EntityPackets.equipment(id, changes)]) ++
       if(link == nil, do: [], else: [EntityPackets.link(id, link)]) ++
       if(passengers == [], do: [], else: [EntityPackets.passengers(id, passengers)]) ++ bar)
    |> Enum.map(&binary/1)
  end

  @doc """
  The boss bar of the entity `id`, nil when its type has none: a wither's
  comes and goes with the wither itself (`WitherBoss.startSeenByPlayer`,
  VMC-045b2a). Its uuid is only ever a name for the bar, so it is made of
  the network id.
  """
  def boss_bar(id, "minecraft:wither"), do: <<"wither", 0x4000::16, id::64>>
  def boss_bar(_id, _type), do: nil

  # Purple, unnotched, with a darkened sky.
  @purple 5
  @unnotched 0
  @darkened 1

  defp bar(id, data) do
    case List.keytake(data, :boss_bar, 0) do
      nil ->
        {[], data}

      {{_, progress}, data} ->
        name = bar_name(List.keyfind(data, :custom_name, 0))
        uuid = boss_bar(id, "minecraft:wither")
        {[BossPackets.add(uuid, name, progress, @purple, @unnotched, @darkened)], data}
    end
  end

  defp bar_changes(_id, [], _barred), do: {[], []}
  defp bar_changes(_id, data, false), do: {[], data}

  defp bar_changes(id, data, true) do
    uuid = boss_bar(id, "minecraft:wither")

    named =
      case List.keyfind(data, :custom_name, 0) do
        nil -> []
        name -> [BossPackets.name(uuid, bar_name(name))]
      end

    case List.keytake(data, :boss_bar, 0) do
      nil -> {named, data}
      {{_, progress}, data} -> {[BossPackets.progress(uuid, progress) | named], data}
    end
  end

  defp bar_name({_, name}) when name != nil, do: name
  defp bar_name(_), do: Valimc.Text.translatable("entity.minecraft.wither")

  @doc "`Body.shown_changes/3` of a native mob between two rows."
  def shown_changes(id, %__MODULE__{} = old, %__MODULE__{type: type} = new) do
    # Both or neither with their flags: the values are compared by place.
    read = if old.preserved == new.preserved, do: &shown/1, else: &flagged/1
    {old_values, old_synced, old_eq, old_link, old_passengers, _} = read.(old)
    {values, synced, equipment, link, passengers, _vehicle} = read.(new)

    data =
      for {{field, value, _}, {_, before, _}} <- Enum.zip(values, old_values),
          value != before,
          do: {field, value}

    {bar, data} = bar_changes(id, data, type == "minecraft:wither")
    data = if data == [], do: [], else: [EntityPackets.metadata(id, data)]
    changed = synced -- old_synced
    equipment = Mob.equipment_changes(equipment, old_eq)
    link = if old_link == link, do: [], else: [EntityPackets.link(id, link)]

    # A vehicle's passengers changed (`ServerEntity.sendChanges`).
    seats =
      if old_passengers == passengers,
        do: [],
        else: [EntityPackets.passengers(id, passengers)]

    (data ++
       if(changed == [], do: [], else: [Packets.attributes(id, changed)]) ++
       if(equipment == [], do: [], else: [EntityPackets.equipment(id, equipment)]) ++
       link ++ seats ++ bar)
    |> Enum.map(&binary/1)
  end

  defp binary({id, payload}), do: {id, IO.iodata_to_binary(payload)}
end
