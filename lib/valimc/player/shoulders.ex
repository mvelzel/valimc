defmodule Valimc.Player.Shoulders do
  @moduledoc """
  The parrots on a player's shoulders (VMC-043h, `ServerPlayer`'s shoulder
  entities), kept in the player as `shoulders`: `%{left: record, right:
  record}`, only the taken sides, each the parrot's own entity record, saved
  with the player.

  A parrot that touches its owner asks to sit there (`Effect::Perch`), and
  the owner's session takes it from its section (`Region.take_parrot/3`) or
  leaves it where it is. The way back is the same call the other way. The
  section and the session are in one group, so a parrot leaves the one and
  enters the other in one callback and one durable record: it is never in
  both nor in neither.

  Both leave once their player falls, swims, flies, sleeps, is in powder
  snow, is hurt, dies, spins with a trident or watches as a spectator, and
  the last of them has sat for a second. Now and then one is heard, itself
  or as a monster nearby.
  """
  alias Valimc.Data.{AnimalFacts, EntityTypes, Grid}
  alias Valimc.Entity.Body
  alias Valimc.Living.DamageSource
  alias Valimc.Player.{Movement, Packets, PlayerList}
  alias Valimc.Protocol.CombatPackets
  alias Valimc.World
  alias Valimc.World.{GameTick, Region}

  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @parrot "minecraft:parrot"
  # `timeEntitySatOnShoulder + 20`.
  @settled 20
  # How often one is heard, and how far it hears monsters.
  @heard 200
  @hears 20.0

  @doc "Whether `shoulders` is what a player's file may hold."
  def valid?(shoulders) when is_map(shoulders) do
    Enum.all?(shoulders, fn {side, record} ->
      side in [:left, :right] and match?(%{kind: :mob, type: @parrot, uuid: <<_::128>>}, record) and
        match?({:ok, _}, Body.restore(record))
    end)
  end

  def valid?(_), do: false

  @doc "What sits on each shoulder, as its variant (`{left, right}`, nil for none)."
  def variants(player) do
    case shoulders(player) do
      none when none == %{} -> {nil, nil}
      some -> {variant(some[:left]), variant(some[:right])}
    end
  end

  defp variant(nil), do: nil
  defp variant(%{data: %{variant: variant}}), do: variant

  @doc """
  What its parrots sense of the player (`LandOnOwnersShoulderGoal`):
  whether it may be sat on at all, and whether a shoulder takes one now.
  """
  def sensed(player) do
    open =
      player.game_mode.current != :spectator and not player.abilities.flying and
        not wet?(player) and not snowed?(player)

    {open, open and free?(player)}
  end

  # `ServerPlayer.setEntityOnShoulder`.
  defp free?(player),
    do:
      player.motion.on_ground and Map.get(player, :vehicle) == nil and not wet?(player) and
        not snowed?(player) and
        map_size(shoulders(player)) < 2

  defp wet?(player), do: Map.get(player, :in_water, false)
  defp snowed?(player), do: player.living.freezing.powder_snow

  @doc "The parrot `uuid` of the section `key` sits down on the player, if it can."
  def land(%{life_stage: :alive, player: player} = state, key, uuid) do
    with true <- player.dimension == elem(key, 0) and free?(player),
         {:ok, {pid, _} = owner} when pid == self() <- World.existing_owner(key),
         {:ok, record} <- Region.take_parrot(owner, player.uuid, uuid) do
      side = if is_map_key(shoulders(player), :left), do: :right, else: :left

      player
      |> Map.put(:shoulders, Map.put(shoulders(player), side, record))
      |> Map.put(:shoulders_at, GameTick.current())
      |> changed(state)
    else
      _ -> state
    end
  end

  def land(state, _key, _uuid), do: state

  @doc "`handleShoulderEntities`, every tick."
  def tick(%{player: %{shoulders: shoulders} = player, life_stage: :alive} = state)
      when shoulders != %{} do
    state = Enum.reduce(shoulders, state, fn _, state -> heard(state) end)

    if player.motion.fall_distance > 0.5 or wet?(player) or player.abilities.flying or
         Map.get(player, :sleeping) != nil or snowed?(player),
       do: leave(state),
       else: state
  end

  def tick(state), do: state

  @doc "Damage from `source` reaches the player, whether or not it hurts."
  def struck(%{player: %{shoulders: shoulders} = player} = state, source)
      when shoulders != %{} do
    if player.abilities.invulnerable and not DamageSource.is?(source, :bypasses_invulnerability),
      do: state,
      else: leave(state)
  end

  def struck(state, _source), do: state

  @doc """
  `removeEntitiesOnShoulder`: both stand where the player is again. One its
  section does not take stays on the shoulder.
  """
  def leave(%{player: %{shoulders: shoulders} = player} = state) when shoulders != %{} do
    if Map.get(player, :shoulders_at, 0) + @settled < GameTick.current() do
      left = Map.reject(shoulders, fn {_side, record} -> released?(player, record) end)

      if left == shoulders,
        do: state,
        else: player |> Map.put(:shoulders, left) |> changed(state)
    else
      state
    end
  end

  def leave(state), do: state

  defp released?(player, record) do
    # `y + 0.7F`.
    at = {player.x, player.y + Valimc.Data.Float32.round(0.7), player.z}
    {x, y, z} = at

    record = %{
      record
      | x: x,
        y: y,
        z: z,
        data: %{record.data | owner: player.uuid, tame: true}
    }

    key = Grid.section(player.dimension, Grid.chunk_key(x, z))

    with {:ok, {pid, _} = owner} when pid == self() <- World.existing_owner(key),
         :ok <- Region.release_parrot(owner, record) do
      true
    else
      _ -> false
    end
  end

  # The player sees its own parrots as others do, whom the tracker tells.
  defp changed(player, state) do
    PlayerList.update(state.connection, player)
    send_packets(state, [Packets.player_shoulders(player)])
    %{state | player: player}
  end

  # `playShoulderEntityAmbientSound`: a monster nearby imitated, else the
  # parrot's own sound.
  defp heard(state) do
    if :rand.uniform(@heard) == 1 do
      case :rand.uniform(2) == 1 && imitated(state.player) do
        name when is_binary(name) -> sound(state, name, 0.7)
        _ -> sound(state, ambient(), 1.0)
      end
    else
      state
    end
  end

  defp imitated(player) do
    {cx, cz} = Grid.chunk_key(player.x, player.z)
    chunks = for dx <- -2..2, dz <- -2..2, do: {cx + dx, cz + dz}
    sections = MapSet.new(chunks, &Grid.section(player.dimension, &1))
    {views, _} = World.visible_entities(sections, chunks)
    sounds = AnimalFacts.parrot_sounds()

    near =
      for {_, %{kind: :mob, type: type, at: at, body: body}} <- views,
          name = sounds[type],
          not Valimc.Entity.Body.silent?(body),
          near?(player, type, at),
          do: name

    if near != [], do: Enum.random(near)
  end

  # Whether a mob's box meets the player's, grown by 20 blocks.
  defp near?(player, type, {x, y, z}) do
    mob = EntityTypes.fetch(type)
    {:ok, own} = Valimc.Living.PlayerBody.dimensions(player)
    across = @hears + (mob.width + own["width"]) / 2

    abs(x - player.x) < across and abs(z - player.z) < across and
      y < player.y + own["height"] + @hears and y + mob.height > player.y - @hears
  end

  defp ambient do
    {difficulty, _} = Valimc.World.Clock.difficulty()

    if difficulty.level > 0 and :rand.uniform(1000) == 1,
      do: AnimalFacts.parrot_sounds() |> Map.values() |> Enum.random(),
      else: "minecraft:entity.parrot.ambient"
  end

  defp sound(state, name, volume) do
    %{x: x, y: y, z: z} = state.player
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    pitch = (:rand.uniform() - :rand.uniform()) * 0.2 + 1.0
    packet = CombatPackets.sound(name, "player", {x, y, z}, volume, pitch, seed)
    Movement.broadcast_player_packet(state, packet)
    send_packets(state, [packet])
    state
  end

  defp shoulders(player), do: Map.get(player, :shoulders, %{})
end
