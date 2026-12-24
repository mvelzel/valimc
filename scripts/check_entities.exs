alias Valimc.Living.{Attributes, Health}
alias Valimc.Protocol.{EntityPackets, ItemStack, PackedVelocity, Packets, Wire}
[input, output] = System.argv()
fixtures = :json.decode(File.read!(input))
Code.ensure_loaded!(Valimc.Data.PlayerPose)

velocities =
  Enum.map(fixtures["velocities"], fn fixture ->
    bytes = PackedVelocity.encode(List.to_tuple(fixture["source"]))
    expected = Base.decode16!(fixture["wire"], case: :lower)
    if bytes != expected, do: raise("Velocity bytes differ: #{fixture["name"]}")
    {:ok, vector} = PackedVelocity.decode(expected)

    if Tuple.to_list(vector) != fixture["decoded"],
      do: raise("Velocity values differ: #{fixture["name"]}")

    %{
      name: fixture["name"],
      wire: Base.encode16(bytes, case: :lower),
      decoded: Tuple.to_list(vector)
    }
  end)

by_name = Map.new(fixtures["velocities"], &{&1["name"], List.to_tuple(&1["source"])})

base = %{
  entity_id: 300,
  uuid: <<0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15>>,
  x: -3.25,
  y: 64.2,
  z: 1.75,
  pitch: 22.5,
  yaw: -91.0
}

stone = %{
  ItemStack.new("stone", 7)
  | components: %{
      "minecraft:enchantment_glint_override" => true,
      "minecraft:custom_data" => {:compound, %{"probe" => {:string, "entity " <> <<0>> <> "😀é"}}}
    },
    removed: MapSet.new(["minecraft:rarity"])
}

packets =
  Enum.map(fixtures["packets"], fn fixture ->
    name = fixture["name"]

    packet =
      case name do
        "body_spawn_" <> type ->
          base
          |> Map.merge(%{velocity: {0.0, 0.0, 0.0}, head_yaw: 45.0})
          |> EntityPackets.spawn("minecraft:" <> type)

        "body_metadata_mob" ->
          EntityPackets.metadata(300, pose: :dying, health: 20.0, mob_flags: 2)

        "body_metadata_tnt" ->
          unstable = Valimc.Data.Blocks.state("tnt", %{"unstable" => "true"})
          EntityPackets.metadata(300, tnt_fuse: 79, tnt_block_state: unstable)

        "body_attributes_zombie" ->
          Packets.attributes(300, Valimc.Entity.Mob.synced("minecraft:zombie", %{}))

        "spawn_" <> vector ->
          EntityPackets.spawn_item(Map.put(base, :velocity, by_name[vector]))

        "motion_" <> vector ->
          EntityPackets.motion(300, by_name[vector])

        "angle_" <> angle ->
          EntityPackets.spawn_item(%{
            base
            | x: 0.0,
              y: 64.0,
              z: 0.0,
              pitch: 0.0,
              yaw: String.to_float(angle)
          })

        "metadata" ->
          EntityPackets.metadata(300, item_stack: stone, no_gravity: true, shared_flags: 64)

        "effect_particles_" <> i ->
          specs = [
            [],
            [{0, 0, 1}],
            [{0, 1, 1}],
            [{0, 1, 1}, {18, 0, 1}, {33, 1, 1}, {35, 0, 1}],
            [{1, 0, 0}, {24, 1, 1}],
            [{30, 0, 1}, {36, 0, 1}, {37, 0, 1}, {38, 0, 1}]
          ]

          effects =
            for {id, ambient, visible} <- Enum.at(specs, String.to_integer(i)),
                into: %{},
                do: {id, [{100, 0, ambient == 1, visible == 1, true}]}

          {particles, ambience} = Valimc.Living.Effects.particles(effects)
          EntityPackets.metadata(300, effect_particles: particles, effect_ambience: ambience)

        "metadata_empty_stack" ->
          EntityPackets.metadata(300, item_stack: nil)

        "metadata_empty" ->
          EntityPackets.metadata(300, [])

        "metadata_clear_flags" ->
          EntityPackets.metadata(300, shared_flags: 0, no_gravity: false)

        "pose_" <> pose ->
          EntityPackets.metadata(300, pose: String.to_existing_atom(pose))

        "frozen_" <> ticks ->
          EntityPackets.metadata(300, frozen_ticks: String.to_integer(ticks))

        "air_" <> supply ->
          EntityPackets.metadata(300, air_supply: String.to_integer(supply))

        "jump_safe_distance_" <> amp ->
          amp = String.to_integer(amp)

          effects =
            if amp < 0,
              do: %{},
              else: %{
                Valimc.Data.EffectTypes.id("jump_boost") => [{200, amp, false, true, true}]
              }

          {:ok, derived} = Attributes.jump_boost(effects)
          Packets.attribute(base.entity_id, derived.attribute)

        "absorption_maximum_" <> amp ->
          amp = String.to_integer(amp)

          effects =
            if amp < 0,
              do: %{},
              else: %{
                Valimc.Data.EffectTypes.id("absorption") => [{200, amp, false, true, true}]
              }

          {:ok, derived} = Attributes.absorption(effects)
          Packets.attribute(base.entity_id, derived.attribute)

        "absorption_" <> points ->
          EntityPackets.metadata(300, absorption: String.to_float(points))

        "health_absorption_" <> points ->
          EntityPackets.metadata(300, health: 18.0, absorption: String.to_float(points))

        "health_metadata_" <> points ->
          EntityPackets.metadata(300, health: String.to_float(points))

        "health_" <> points ->
          {:ok, health} =
            Health.set(
              %Health{maximum: 1024.0},
              String.to_float(points)
            )

          Valimc.Player.Packets.health(health)

        "projectile_power" ->
          EntityPackets.projectile_power(300, 0.1)

        "teleport" ->
          EntityPackets.teleport(Map.merge(base, %{velocity: {0.5, -0.25, 0.0}, on_ground: true}))

        "transient_block" ->
          Packets.transient_block({-3, 64, 1}, Valimc.Data.Blocks.default_state("sand"))

        "pickup" ->
          EntityPackets.pickup(300, 301, 7)

        "remove" ->
          EntityPackets.remove([300, 301])

        "remove_empty" ->
          EntityPackets.remove([])

        "passengers" ->
          EntityPackets.passengers(300, [301])

        "passengers_empty" ->
          EntityPackets.passengers(300, [])
      end

    {id, payload} = packet
    bytes = IO.iodata_to_binary([Wire.varint(id), payload])

    if name != "metadata" and bytes != Base.decode16!(fixture["wire"], case: :lower),
      do: raise("Entity packet differs: #{name}")

    %{name: name, wire: Base.encode16(bytes, case: :lower)}
  end)

File.write!(output, :json.encode(%{velocities: velocities, packets: packets}))

IO.puts(
  "PASS: Elixir independently encoded #{length(velocities)} packed velocities and #{length(packets)} complete entity packets"
)
