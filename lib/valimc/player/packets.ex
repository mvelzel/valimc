defmodule Valimc.Player.Packets do
  @moduledoc """
  The packets of a player's state (VMC-077r): login and respawn into its
  level, the world spawn, abilities, experience, health and food, its
  permission level, its player-list entry and the metadata peers see.
  """
  alias Valimc.Protocol.{EntityPackets, Packets, SignedChat, Wire}
  import Bitwise

  def login(player) do
    levels = Valimc.World.Dimension.ids()

    Packets.packet("login", [
      <<player.entity_id::signed-32>>,
      Wire.bool(Valimc.World.Settings.get(:hardcore)),
      Wire.varint(length(levels)),
      Enum.map(levels, &Wire.string(Valimc.World.Dimension.name(&1))),
      Wire.varint(Valimc.config(:max_players)),
      Wire.varint(Valimc.Player.ChunkView.server_distance()),
      Wire.varint(Valimc.config(:simulation_distance)),
      # The rules the client reads (VMC-006d): reduced debug info, the death
      # screen (`!immediate_respawn`) and limited crafting.
      Wire.bool(Valimc.World.GameRules.get(:reduced_debug_info)),
      Wire.bool(not Valimc.World.GameRules.get(:immediate_respawn)),
      Wire.bool(Valimc.World.GameRules.get(:limited_crafting)),
      spawn_info(player, Map.get(player, :last_death)),
      Wire.bool(Valimc.config(:online_mode)),
      Wire.bool(SignedChat.enforced?())
    ])
  end

  @doc """
  A respawn into the player's dimension. `keep` is vanilla's data-to-keep
  flags: 0 after death, 3 (attributes and entity data) when changing
  dimension (VMC-026b).
  """
  def respawn(player, last_death \\ nil, keep \\ 0),
    do: Packets.packet("respawn", [spawn_info(player, last_death), <<keep>>])

  # Vanilla's `CommonPlayerSpawnInfo` of the player's level.
  defp spawn_info(player, last_death) do
    dimension = Map.get(player, :dimension, :overworld)
    facts = Valimc.World.Dimension.facts(dimension)
    {hashed_seed, flat?} = Valimc.World.Spec.client_info(Valimc.World.Spec.current(), dimension)
    overworld = dimension == :overworld

    [
      Wire.varint(facts.type_id),
      Wire.string(Valimc.World.Dimension.name(dimension)),
      <<hashed_seed::signed-64>>,
      Wire.varint(
        Valimc.Player.GameMode.id(Map.get(player, :game_mode, %Valimc.Player.GameMode{}).current)
      ),
      previous_mode(Map.get(player, :game_mode, %Valimc.Player.GameMode{}).previous),
      <<0, if(flat?, do: 1, else: 0)>>,
      death_location(last_death, Map.get(player, :death_dimension, :overworld)),
      Wire.varint(Map.get(player, :portal_cooldown, 0)),
      Wire.varint(if(overworld, do: 63, else: facts.sea_level))
    ]
  end

  defp death_location(nil, _dimension), do: <<0>>

  defp death_location({x, y, z} = position, dimension)
       when is_integer(x) and abs(x) <= 29_999_984 and is_integer(z) and abs(z) <= 29_999_984 and
              is_integer(y) and abs(y) <= 1_000_000,
       do: [<<1>>, Wire.string(Valimc.World.Dimension.name(dimension)), Wire.position(position)]

  defp death_location(_, _), do: raise(ArgumentError, "invalid death location")

  def spawn_position do
    Packets.packet("set_default_spawn_position", [
      Wire.string(Valimc.World.Dimension.name(Valimc.World.Spawn.dimension())),
      Wire.position(Valimc.World.Spawn.position()),
      <<Valimc.World.Spawn.yaw()::float-32, Valimc.World.Spawn.pitch()::float-32>>
    ])
  end

  def abilities(abilities \\ Valimc.Player.Abilities.for_mode(:creative)) do
    Packets.packet(
      "player_abilities",
      <<Valimc.Player.Abilities.flags(abilities), abilities.flying_speed::float-32,
        abilities.walking_speed::float-32>>
    )
  end

  def experience(%Valimc.Player.Experience{} = xp) do
    true = Valimc.Player.Experience.valid?(xp)

    Packets.packet("set_experience", [
      <<xp.progress::float-32>>,
      Wire.varint(xp.level),
      Wire.varint(xp.total)
    ])
  end

  def health(health \\ %Valimc.Living.Health{}, food \\ %Valimc.Player.Food{}) do
    unless Valimc.Living.Health.valid?(health) and Valimc.Player.Food.valid?(food),
      do: raise(ArgumentError, "invalid health/food")

    Packets.packet("set_health", [
      <<health.value::float-32>>,
      Wire.varint(food.level),
      <<food.saturation::float-32>>
    ])
  end

  @doc "The entity event that sets the client's permission level (24..28)."
  def permission_level(entity_id, level) do
    Packets.life_entity_id!(entity_id)

    Packets.packet(
      "entity_event",
      <<entity_id::signed-32, Valimc.Admin.Permissions.entity_event(level)>>
    )
  end

  @doc "A player's whole entry in the tab list (`createPlayerInitializing`)."
  def player_info(player) do
    Packets.packet("player_info_update", [
      <<0xFF, 1>>,
      player.uuid,
      Wire.string(player.name),
      Packets.properties(Map.get(player, :properties, [])),
      SignedChat.session_info(chat_session(player)),
      Wire.varint(
        Valimc.Player.GameMode.id(Map.get(player, :game_mode, %Valimc.Player.GameMode{}).current)
      ),
      # Listed, its ping, no name of its own and no place in the list.
      <<1>>,
      Wire.varint(Valimc.Player.PlayerList.latency(player.pid)),
      <<0, 0>>,
      Wire.bool(hat?(player))
    ])
  end

  @doc "A player's new chat session, for the entry clients have (`INITIALIZE_CHAT`)."
  def info_chat(player) do
    session = SignedChat.session_info(chat_session(player))
    Packets.packet("player_info_update", [<<0x02, 1>>, player.uuid, session])
  end

  @doc "Whether a player's hat shows, for the entry clients have (`UPDATE_HAT`)."
  def info_hat(player),
    do: Packets.packet("player_info_update", [<<0x80, 1>>, player.uuid, Wire.bool(hat?(player))])

  @doc "The pings of `players`, `[{uuid, milliseconds}]` (`UPDATE_LATENCY`)."
  def info_latency(players),
    do:
      Packets.packet("player_info_update", [
        <<0x10>>,
        Wire.varint(length(players)),
        for({uuid, latency} <- players, do: [uuid, Wire.varint(latency)])
      ])

  # `ServerPlayer.getChatSession`: none once its key has expired.
  defp chat_session(player) do
    case Map.get(player, :chat_session) do
      %{expires: expires} = session ->
        if expires >= System.os_time(:millisecond), do: session

      nil ->
        nil
    end
  end

  # `PlayerModelPart.HAT`.
  @hat 0x40

  @doc "Whether the player's skin shows its hat layer."
  def hat?(player), do: (Map.get(player, :skin_parts, 0) &&& @hat) != 0

  defp previous_mode(nil), do: <<0>>

  defp previous_mode(mode), do: Wire.varint(Valimc.Player.GameMode.id(mode) + 1)

  def player_flags(player),
    do: EntityPackets.metadata(player.entity_id, shared_flags: shared_flags(player))

  def player_pose(player),
    do: EntityPackets.metadata(player.entity_id, pose: Map.get(player, :pose, :standing))

  @doc "Where the player sleeps (VMC-040a): its bed's head, or none."
  def player_sleeping_pos(player),
    do: EntityPackets.metadata(player.entity_id, sleeping_pos: sleeping_pos(player))

  @doc "The pose and the bed together, as a player lies down or gets up (VMC-040a)."
  def player_sleeping(player),
    do:
      EntityPackets.metadata(player.entity_id,
        pose: Map.get(player, :pose, :standing),
        sleeping_pos: sleeping_pos(player)
      )

  @doc "The bed's head a sleeping player lies in, or nil."
  def sleeping_pos(%{sleeping: %{bed: bed}}), do: bed
  def sleeping_pos(_player), do: nil

  @doc "A player wakes up (`ClientboundAnimatePacket.WAKE_UP`)."
  def wake_up(entity_id), do: EntityPackets.animate(entity_id, :wake_up)

  @doc "The respawn point's block is gone or blocked (`NO_RESPAWN_BLOCK_AVAILABLE`)."
  def no_respawn_block, do: Packets.packet("game_event", <<0, 0.0::float-32>>)

  def player_health(player),
    do: EntityPackets.metadata(player.entity_id, health: living(player).health.value)

  def player_absorption(player),
    do: EntityPackets.metadata(player.entity_id, absorption: living(player).absorption)

  @doc "What the death screen counts: every experience point got (`Player.increaseScore`)."
  def player_score(player),
    do: EntityPackets.metadata(player.entity_id, score: player.progression.experience.total)

  def player_use(player),
    do: EntityPackets.metadata(player.entity_id, living_flags: Map.get(player, :use_flags, 0))

  def player_equipment(player, previous \\ %{}) do
    case Valimc.Player.Equipment.changes(Map.get(player, :equipment, %{}), previous) do
      [] -> []
      changes -> [EntityPackets.equipment(player.entity_id, changes)]
    end
  end

  # Players and their peer replicas carry `living`; bare test bodies default to a fresh one.
  defp living(player), do: Map.get(player, :living, %Valimc.Living{})

  @doc "The parrots on the player's shoulders (VMC-043h)."
  def player_lodged(player) do
    {arrows, stingers} = Valimc.Player.Lodged.counts(player)
    EntityPackets.metadata(player.entity_id, arrow_count: arrows, stinger_count: stingers)
  end

  @doc "The layers of its skin that show, and its main hand (`Avatar`)."
  def player_model(player),
    do:
      EntityPackets.metadata(player.entity_id,
        main_hand: if(player.left_handed, do: :left, else: :right),
        skin_parts: player.skin_parts
      )

  def player_shoulders(player) do
    {left, right} = Valimc.Player.Shoulders.variants(player)
    EntityPackets.metadata(player.entity_id, shoulder_left: left, shoulder_right: right)
  end

  def player_environment(player) do
    %{freezing: %{frozen_ticks: frozen}, air_supply: air} = living(player)

    unless Valimc.Living.Freezing.valid_ticks?(frozen),
      do: raise(ArgumentError, "invalid frozen ticks")

    unless Valimc.Living.Air.valid?(air), do: raise(ArgumentError, "invalid air supply")
    EntityPackets.metadata(player.entity_id, frozen_ticks: frozen, air_supply: air)
  end

  def player_air(player) do
    air = living(player).air_supply
    unless Valimc.Living.Air.valid?(air), do: raise(ArgumentError, "invalid air supply")
    EntityPackets.metadata(player.entity_id, air_supply: air)
  end

  @invisibility Valimc.Data.EffectTypes.id("invisibility")
  @glowing Valimc.Data.EffectTypes.id("glowing")

  @doc """
  The shared flags (`Entity.DATA_SHARED_FLAGS_ID`): the input's sneaking and
  sprinting, fire, swimming, and Invisibility (`updateInvisibilityStatus`)
  and Glowing (`updateGlowingStatus`).
  """
  def shared_flags(player) do
    flags =
      Map.get(player, :input, %Valimc.Player.Input{}).shared_flags &&& bnot(17 ||| 32 ||| 64)

    effects = living(player).effects
    flags = if living(player).fire_ticks > 0, do: flags ||| 1, else: flags

    flags =
      if Map.get(player, :motion, %Valimc.Player.Motion{}).swimming, do: flags ||| 16, else: flags

    flags = if Map.has_key?(effects, @invisibility), do: flags ||| 32, else: flags
    if Map.has_key?(effects, @glowing), do: flags ||| 64, else: flags
  end

  @doc "The entity whose eyes the client looks through."
  def camera(entity_id), do: Packets.packet("set_camera", Wire.varint(entity_id))

  @doc """
  A turn of the player's own view (`/rotate`): `{:rotation, yaw, relative?,
  pitch, relative?}`, or `{:look_at, from, position, entity}` towards a place,
  or an entity as `{id, anchor}`.
  """
  def turn({:rotation, yaw, relative_yaw, pitch, relative_pitch}),
    do:
      Packets.packet("player_rotation", [
        <<yaw * 1.0::float-32, flag(relative_yaw), pitch * 1.0::float-32, flag(relative_pitch)>>
      ])

  def turn({:look_at, from, {x, y, z}, entity}) do
    at =
      case entity do
        nil -> [0]
        {id, anchor} -> [1, Valimc.Protocol.Wire.varint(id), anchor(anchor)]
      end

    Packets.packet("player_look_at", [
      anchor(from),
      <<x * 1.0::float-64, y * 1.0::float-64, z * 1.0::float-64>> | at
    ])
  end

  defp flag(true), do: 1
  defp flag(false), do: 0
  defp anchor(:feet), do: 0
  defp anchor(:eyes), do: 1

  @doc "The effect swirls others see on the player (`Living.Effects.particles/1`)."
  def player_effect_particles(player) do
    {particles, ambience} = Valimc.Living.Effects.particles(living(player).effects)

    EntityPackets.metadata(player.entity_id,
      effect_particles: particles,
      effect_ambience: ambience
    )
  end
end
