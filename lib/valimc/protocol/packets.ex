defmodule Valimc.Protocol.Packets do
  @moduledoc "Minecraft 26.3 clientbound packet payloads. All integers are network endian."
  alias Valimc.Data.{NBT, Registries}
  alias Valimc.Protocol.{Data, ItemStack, RegistryFormats, Wire}
  alias Valimc.Protocol.DamageTypes
  import Bitwise

  def packet(name, payload, state \\ :play), do: {Data.id(state, :clientbound, name), payload}
  def frame({id, payload}, threshold), do: Wire.frame(id, payload, threshold)
  # Packets framed before (`Valimc.Entity.Observer`).
  def frame({:framed, bytes, _count}, _threshold), do: bytes

  def container_slot(state_id, slot, stack) do
    packet("container_set_slot", [
      Wire.varint(0),
      Wire.varint(state_id),
      <<slot::signed-16>>,
      ItemStack.encode(stack)
    ])
  end

  # Native event1 opens for any positive byte; binary occupancy avoids wrapping
  # an opener count of256 to a spurious close. Ordinary chest registry ID245.
  def chest_lid(position, open?) when is_boolean(open?),
    do:
      packet("block_event", [
        Wire.position(position),
        <<1, if(open?, do: 1, else: 0)>>,
        Wire.varint(245)
      ])

  @doc "A block event (`ClientboundBlockEventPacket`): `b0` and `b1` for `block`'s registry id."
  def block_event(position, b0, b1, block),
    do: packet("block_event", [Wire.position(position), <<b0, b1>>, Wire.varint(block)])

  def held_slot(slot), do: packet("set_held_slot", Wire.varint(slot))
  def cursor(stack), do: packet("set_cursor_item", ItemStack.encode(stack))

  def player_inventory_slot(slot, stack) when slot in 0..40,
    do: packet("set_player_inventory", [Wire.varint(slot), ItemStack.encode(stack)])

  def known_packs do
    packet(
      "select_known_packs",
      [<<1>>, Wire.string("minecraft"), Wire.string("core"), Wire.string(Valimc.version())],
      :configuration
    )
  end

  @doc "What a client learns of the registries, in configuration."
  def configuration do
    tags = Data.tags()

    registries =
      for registry <- Registries.sent() do
        names = Registries.names(tags, registry)
        elements = Registries.elements(tags, registry)

        entries =
          for name <- names do
            case elements do
              %{^name => element} ->
                tag = RegistryFormats.network(registry, element.tag)
                [Wire.string(name), <<1>>, NBT.encode_server_component(tag)]

              _ ->
                [Wire.string(name), <<0>>]
            end
          end

        packet(
          "registry_data",
          [Wire.string(registry), Wire.varint(length(names)), entries],
          :configuration
        )
      end

    registries ++ [update_tags(:configuration)]
  end

  def features,
    do:
      packet("update_enabled_features", [<<1>>, Wire.string("minecraft:vanilla")], :configuration)

  @doc "The tags in force, as a client learns them before it plays and after `/reload`."
  def update_tags(state \\ :play), do: packet("update_tags", Data.tags_payload(), state)

  def teleport(player, teleport_id, {dx, dy, dz} \\ {0.0, 0.0, 0.0}) do
    %{x: x, y: y, z: z, yaw: yaw, pitch: pitch} = player

    packet("player_position", [
      Wire.varint(teleport_id),
      <<x::float-64, y::float-64, z::float-64, dx::float-64, dy::float-64, dz::float-64,
        yaw::float-32, pitch::float-32, 0::32>>
    ])
  end

  @doc """
  `player_position` that takes the client from `from` to `player`'s pose, the
  axes and turns of `relative` as differences (`Relative`): on those axes the
  client keeps its motion, and stops on the others.
  """
  def teleport_by(player, from, teleport_id, %{axes: {rx, ry, rz}, turns: {yaw?, pitch?}}) do
    by = fn
      true, field -> Map.fetch!(player, field) - Map.fetch!(from, field)
      false, field -> Map.fetch!(player, field)
    end

    turn = &Valimc.Data.Mth.wrap(Valimc.Data.Float32.round(by.(&1, &2) * 1.0))
    bits = [rx, ry, rz, yaw?, pitch?, rx, ry, rz]
    flags = for {true, bit} <- Enum.with_index(bits), reduce: 0, do: (all -> all ||| 1 <<< bit)

    packet("player_position", [
      Wire.varint(teleport_id),
      <<by.(rx, :x)::float-64, by.(ry, :y)::float-64, by.(rz, :z)::float-64, 0::size(3)-unit(64),
        turn.(yaw?, :yaw)::float-32, turn.(pitch?, :pitch)::float-32, flags::32>>
    ])
  end

  @doc "`player_position` to `player`'s place, turning it no way (`Relative.ROTATION`)."
  def move_player(%{x: x, y: y, z: z}, teleport_id) do
    packet("player_position", [
      Wire.varint(teleport_id),
      <<x::float-64, y::float-64, z::float-64, 0::size(3)-unit(64), 0::size(2)-unit(32), 24::32>>
    ])
  end

  @doc "`move_vehicle`: where the vehicle its client moves is (VMC-046a2)."
  def move_vehicle({x, y, z}, yaw, pitch) do
    packet(
      "move_vehicle",
      <<x::float-64, y::float-64, z::float-64, yaw::float-32, pitch::float-32>>
    )
  end

  def level_load_start, do: packet("game_event", <<13, 0.0::float-32>>)
  def puffer_sting, do: packet("game_event", <<9, 0.0::float-32>>)

  def remove_effect(entity_id, effect_id) do
    life_entity_id!(entity_id)

    unless Valimc.Data.EffectTypes.valid_id?(effect_id),
      do: raise(ArgumentError, "invalid effect packet")

    packet("remove_mob_effect", [Wire.varint(entity_id), Wire.varint(effect_id)])
  end

  def self_magic_damage(entity_id) do
    life_entity_id!(entity_id)

    packet("damage_event", [
      Wire.varint(entity_id),
      Wire.varint(DamageTypes.id(:indirect_magic)),
      Wire.varint(entity_id + 1),
      Wire.varint(entity_id + 1),
      <<0>>
    ])
  end

  @doc """
  `ClientboundDamageEventPacket`: entity `entity_id` took damage of type
  `source`, caused by entity `cause` directly through entity `direct` (network
  ids or nil), from an explicit source `position` (nil for entity sources).
  """
  def damage_event(entity_id, source \\ :fall, cause \\ nil, direct \\ nil, position \\ nil) do
    life_entity_id!(entity_id)

    unless DamageTypes.known?(source), do: raise(ArgumentError, "invalid damage source")

    packet("damage_event", [
      Wire.varint(entity_id),
      Wire.varint(DamageTypes.id(source)),
      Wire.varint(if(cause, do: cause + 1, else: 0)),
      Wire.varint(if(direct, do: direct + 1, else: 0)),
      case position do
        nil -> <<0>>
        {x, y, z} -> <<1, x::float-64, y::float-64, z::float-64>>
      end
    ])
  end

  @doc "`ClientboundHurtAnimationPacket`: the camera tilts from `yaw`, relative to the player's."
  def hurt_animation(entity_id, yaw),
    do: packet("hurt_animation", [Wire.varint(entity_id), <<yaw::float-32>>])

  def death(entity_id, message) do
    life_entity_id!(entity_id)

    unless (is_binary(message) and byte_size(message) <= 1024 and String.valid?(message)) or
             is_struct(message, Valimc.Protocol.ServerText) or
             Valimc.Text.Codec.valid?(message),
           do: raise(ArgumentError, "invalid death message")

    encoded = Wire.text_component(message)

    if not is_binary(message) and not is_struct(message, Valimc.Protocol.ServerText) and
         IO.iodata_length(encoded) > 1024,
       do: raise(ArgumentError, "death message exceeds limit")

    packet("player_combat_kill", [Wire.varint(entity_id), encoded])
  end

  def death_animation(entity_id) do
    life_entity_id!(entity_id)
    packet("entity_event", <<entity_id::signed-32, 3>>)
  end

  def use_item_finished(entity_id) do
    life_entity_id!(entity_id)
    packet("entity_event", <<entity_id::signed-32, 9>>)
  end

  @doc "Raises unless `entity_id` is a living entity's network id."
  def life_entity_id!(entity_id) do
    unless is_integer(entity_id) and entity_id in 1..2_147_483_647,
      do: raise(ArgumentError, "invalid entity ID")
  end

  def difficulty(%{level: level, locked: locked})
      when is_integer(level) and level in 0..3 and is_boolean(locked),
      do: packet("change_difficulty", <<level, if(locked, do: 1, else: 0)>>)

  @doc "`ClientboundChunksBiomesPacket`: per chunk its packed position and biome containers."
  def chunks_biomes(entries) do
    packet("chunks_biomes", [
      Wire.varint(length(entries)),
      for {{x, z}, bytes} <- entries do
        <<z::signed-32, x::signed-32>> |> then(&[&1, Wire.varint(byte_size(bytes)), bytes])
      end
    ])
  end

  def center({x, z}), do: packet("set_chunk_cache_center", [Wire.varint(x), Wire.varint(z)])
  def unload({x, z}), do: packet("forget_level_chunk", <<z::signed-32, x::signed-32>>)
  def chat(text), do: packet("system_chat", [Wire.text_component(text), <<0>>])

  @doc "What the server says of itself: its message of the day, and its icon (a PNG) or nil."
  def server_data(motd, icon) do
    icon = if icon, do: [1, Wire.varint(byte_size(icon)), icon], else: 0
    packet("server_data", [Wire.text_component(motd), icon])
  end

  @doc "A message above the hotbar (`sendOverlayMessage`: system chat as an overlay)."
  def overlay(text), do: packet("system_chat", [Wire.text_component(text), <<1>>])

  def block(position, state),
    do: packet("block_update", [Wire.position(position), Wire.varint(state)])

  @doc "The block a falling block became, shown until its section is drawn again."
  def transient_block(position, state),
    do: packet("add_transient_block", [Wire.position(position), Wire.varint(state)])

  @doc "The client's screen of the written book in `hand`."
  def open_book(hand),
    do: packet("open_book", Wire.varint(if(hand == :off, do: 1, else: 0)))

  @doc "The client's sign editor for a side (`:front` or `:back`) of the sign at `position`."
  def open_sign_editor(position, side),
    do:
      packet("open_sign_editor", [
        Wire.position(position),
        Wire.varint(if(side == :front, do: 1, else: 0))
      ])

  def ack(sequence), do: packet("block_changed_ack", Wire.varint(sequence))

  @doc """
  A level event (vanilla `levelEvent`; type 2001 is a block's break particles
  and sound); a global one plays for every player at any distance.
  """
  def level_event(type, position, data, global \\ false)
      when type in 0..2_147_483_647 and data in -2_147_483_648..2_147_483_647 and
             is_boolean(global),
      do:
        packet("level_event", [
          <<type::32>>,
          Wire.position(position),
          <<data::signed-32, if(global, do: 1, else: 0)>>
        ])

  def block_destruction(entity_id, position, stage)
      when entity_id in 0..2_147_483_647 and stage in -1..9,
      do:
        packet("block_destruction", [
          Wire.varint(entity_id),
          Wire.position(position),
          <<stage::8>>
        ])

  @doc "One derived attribute `{id, base, modifiers}` of a living entity."
  def attribute(entity_id, attribute), do: attributes(entity_id, [attribute])

  @doc "Derived attributes `{id, base, modifiers}` of a living entity."
  def attributes(entity_id, attributes) do
    packet("update_attributes", [
      Wire.varint(entity_id),
      Wire.varint(length(attributes)),
      Enum.map(attributes, fn {id, base, modifiers} ->
        [
          Wire.varint(id),
          <<base::float-64>>,
          Wire.varint(length(modifiers)),
          Enum.map(modifiers, fn {name, amount, operation} ->
            [Wire.string(name), <<amount::float-64, operation>>]
          end)
        ]
      end)
    ])
  end

  def properties(values) when is_list(values) and length(values) <= 16 do
    [
      Wire.varint(length(values)),
      Enum.map(values, fn property ->
        [
          Wire.string(property.name),
          Wire.string(property.value),
          if(property.signature == nil, do: <<0>>, else: [<<1>>, Wire.string(property.signature)])
        ]
      end)
    ]
  end

  def remove_info(player), do: packet("player_info_remove", [<<1>>, player.uuid])

  def add_entity(player) do
    packet("add_entity", [
      Wire.varint(player.entity_id),
      player.uuid,
      Wire.varint(Data.player_type()),
      <<player.x::float-64, player.y::float-64, player.z::float-64, 0, angle(player.pitch),
        angle(player.yaw), angle(player.yaw), 0>>
    ])
  end

  def drowning_bubbles(entity_id) do
    life_entity_id!(entity_id)
    packet("entity_event", <<entity_id::signed-32, 67>>)
  end

  defp angle(value), do: round(value * 256 / 360) &&& 255
end
