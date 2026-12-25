defmodule Valimc.Session.Events do
  @moduledoc """
  World and peer events (VMC-069). Since VMC-077i3 an event has two parts:
  what the client sees (`view/2`, at the connection: block updates of loaded
  chunks, entity pickups, peer packets, lids, chat) and what the session does
  (`session/2`, at the owner: block menus' grants and contents, and block
  changes that touch mining, menus and the pose).
  """

  alias Valimc.Data.Grid

  alias Valimc.Protocol.{
    Packets
  }

  alias Valimc.Session.ChatWindow
  alias Valimc.Menus.Recipes
  alias Valimc.Player.{Menus, Mining, RecipeBook}

  import Valimc.Protocol.Codec,
    only: [send_packets: 2, send_frames: 2]

  alias Valimc.World

  alias Valimc.World.{ChestLidReplication}

  # The block menus whose views their owner notifies (VMC-077i3).
  @views Valimc.Menus.MenuAccess.containers()

  @doc "The session's part of `event`."
  def session(
        %{
          phase: :play,
          table_menu: %{kind: kind, owner: owner, view_ref: ref, position: position}
        } = state,
        {:container_changed, owner, ref, position, revision}
      )
      when kind in @views and
             is_integer(revision),
      do: Menus.changed(state, revision)

  def session(
        %{
          phase: :play,
          table_menu: %{kind: kind, owner: owner, view_ref: ref, position: position}
        } = state,
        {:container_progress, owner, ref, position, generation}
      )
      when kind in [:cooking, :brewing] and is_integer(generation) and generation > 0,
      do: Menus.progressed(state, generation)

  def session(
        %{phase: :play, table_menu: %{kind: kind, owner: owner, view_ref: ref}} = state,
        {:container_closed, owner, ref}
      )
      when kind in @views,
      do: Menus.close(state)

  def session(%{phase: :play} = state, {:loot_ready, position, request}),
    do: Menus.loot_ready(state, position, request)

  # The rule changed: which results the crafting grid gives (VMC-033i).
  def session(%{phase: :play} = state, {:limited_crafting, _packet}),
    do: RecipeBook.limit(state)

  # The packs changed the tags, which come before the recipes (VMC-008b1).
  def session(%{phase: :play} = state, {:tags_reloaded}) do
    send_packets(state, [Packets.update_tags()])
    state
  end

  # The packs were read again: what a client holds of the recipes (VMC-008a).
  def session(%{phase: :play} = state, {:recipes_reloaded}) do
    send_packets(state, [Recipes.packet() | RecipeBook.packets(state)])
    state
  end

  def session(state, _), do: state

  @doc """
  Blocks changed near the player: its pose is sampled again, and mining and
  an open block menu check their block.
  """
  def blocks_changed(%{phase: :play} = state) do
    state
    |> Map.put(:pose_generation, state.pose_generation + 1)
    |> Mining.mining_changed()
    |> Menus.check_table_menu()
    |> Valimc.Player.Movement.sample_pose()
  end

  def blocks_changed(state), do: state

  def view(
        %{phase: :play} = state,
        {:chest_lid, owner, {x, _, z} = position, open, frame, sound}
      ) do
    chunk = Grid.chunk_key(x, z)

    if MapSet.member?(state.chunks, chunk) and
         World.existing_owner(Grid.section(state.player.dimension, chunk)) ==
           {:ok, owner} do
      lids = ChestLidReplication.observe(state.chest_lids, owner, position, open)

      sounds =
        if sound != nil and Valimc.Protocol.ChestSounds.audible?(state.player, position),
          do: [sound],
          else: []

      frames =
        if not open or lids.positions[position] == owner, do: [frame | sounds], else: sounds

      send_frames(state, frames)
      %{state | chest_lids: lids}
    else
      state
    end
  end

  # `ServerLevel.globalLevelEvent` (an end portal opening, VMC-026b3): every
  # player hears it (VMC-006d).
  def view(%{phase: :play} = state, {:global_level_event, type, position, data, dimension}) do
    at = global_position(state.player, position, dimension)
    send_packets(state, [Packets.level_event(type, at, data, true)])
    state
  end

  # `ServerPlayer.acceptsSystemMessages` and `acceptsChatMessages`: what the
  # client's chat setting lets through.
  def view(%{phase: :play} = state, {:chat, message}) do
    if state.chat_visibility != :hidden, do: send_packets(state, [Packets.chat(message)])
    state
  end

  def view(%{phase: :play} = state, {said, _})
      when said in [:player_chat, :disguised_chat] and state.chat_visibility != :full,
      do: state

  def view(%{phase: :play} = state, {:disguised_chat, packet}) do
    send_packets(state, [packet])
    state
  end

  # A player's message, by its number and what this client has seen (VMC-009).
  def view(%{phase: :play} = state, {:player_chat, message}) do
    {packet, window} = ChatWindow.deliver(state.chat_window, message)
    send_packets(state, [packet])

    if ChatWindow.overrun?(window),
      do:
        Valimc.Protocol.Codec.reject(
          state,
          Valimc.Text.message("multiplayer.disconnect.too_many_pending_chats")
        ),
      else: %{state | chat_window: window}
  end

  def view(%{phase: :play} = state, {:kick, reason}),
    do: Valimc.Protocol.Codec.reject(state, reason)

  # `reduced_debug_info` changed (VMC-006d): each player hears it on its own entity.
  def view(%{phase: :play} = state, {:own_entity_event, event}) do
    send_packets(state, [
      Valimc.Protocol.EntityPackets.entity_event(state.player.entity_id, event)
    ])

    state
  end

  def view(%{phase: :play} = state, {:limited_crafting, packet}) do
    send_packets(state, [packet])
    state
  end

  def view(%{phase: :play} = state, {:packet, packet}) do
    send_packets(state, [packet])
    state
  end

  # The scoreboard changed (VMC-052b): what the join's snapshot held already
  # is not sent again.
  def view(%{phase: :play} = state, {:scoreboard, version, packets}) do
    if version > Map.get(state, :scoreboard_version, 0), do: send_packets(state, packets)
    state
  end

  def view(%{phase: :play} = state, :spawn_position) do
    send_packets(state, [Valimc.Player.Packets.spawn_position()])
    state
  end

  def view(%{phase: :play} = state, {:block, {x, _, z} = pos, block}) do
    if MapSet.member?(state.chunks, Grid.chunk_key(x, z)),
      do: send_packets(state, [Packets.block(pos, block)])

    state
  end

  # `/fillbiome` (VMC-053j4): the new biomes of chunks this player has loaded.
  # A packet not sent yet that a reply brought is stale after a change of its
  # chunk; it is asked for again (VMC-077e).
  def view(%{phase: :play} = state, {:chunks_biomes, entries}) do
    state = forget_ready(state, Enum.map(entries, &elem(&1, 0)))

    entries =
      for {chunk, bytes} <- entries, MapSet.member?(state.chunks, chunk), do: {chunk, bytes}

    if entries != [], do: send_packets(state, [Packets.chunks_biomes(entries)])
    state
  end

  def view(%{phase: :play} = state, {:block_batch, updates}) do
    state = forget_ready(state, Enum.map(updates, &chunk_of(elem(&1, 0))))
    frames = for {target, frame} <- updates, sends?(state.chunks, target), do: frame
    send_frames(state, frames)
    state
  end

  # Level events a player caused, but to its own client, which played them
  # (`levelEvent(player, …)`, VMC-039a).
  def view(state, {:level_events, _, except}) when except == state.connection, do: state
  def view(state, {:level_events, events, _except}), do: view(state, {:level_events, events})

  # Vanilla broadcasts level events to players within 64 blocks of the block corner.
  def view(%{phase: :play, player: %{x: px, y: py, z: pz}} = state, {:level_events, events}) do
    packets =
      for {{x, y, z} = position, type, data} <- events,
          MapSet.member?(state.chunks, Grid.chunk_key(x, z)),
          (x - px) * (x - px) + (y - py) * (y - py) + (z - pz) * (z - pz) < 4096.0,
          do: Packets.level_event(type, position, data)

    if packets != [], do: send_packets(state, packets)
    state
  end

  # A sound (or a block event, VMC-047a) at a position: to players within
  # its range of it but the connection `except` names, whose client played it.
  def view(state, {:sound, _, _, _, except}) when except == state.connection, do: state

  def view(state, {:sound, at, range, packet, _except}),
    do: view(state, {:sound, at, range, packet})

  # The steps, landings and particles of a section's mobs near the player.
  def view(%{phase: :play, player: %{x: x, y: y, z: z}} = state, {:cues, cues}) do
    packets = Valimc.Protocol.Cues.near(cues, {x, y, z}, state.chunks)
    if packets != [], do: send_packets(state, packets)
    state
  end

  # A sound at a position (VMC-050a): to players within its range of it.
  def view(
        %{phase: :play, player: %{x: px, y: py, z: pz}} = state,
        {:sound, {x, y, z}, range, packet}
      ) do
    if MapSet.member?(state.chunks, Grid.chunk_key(floor(x), floor(z))) and
         (x - px) * (x - px) + (y - py) * (y - py) + (z - pz) * (z - pz) < range * range,
       do: send_packets(state, [packet])

    state
  end

  # The tab list holds every online player, near or far; players themselves
  # come and go with the rows their groups publish (VMC-077i4).
  def view(%{phase: :play} = state, {:player_joined, player}) do
    if player.pid != state.connection,
      do: send_packets(state, [Valimc.Player.Packets.player_info(player)])

    state
  end

  def view(%{phase: :play} = state, {:player_info, packet}) do
    send_packets(state, [packet])
    state
  end

  def view(%{phase: :play} = state, {:experience_pickup, epoch, id, collector}) do
    if match?(%{epoch: ^epoch}, state.entity_replication.tracked[id]),
      do: send_packets(state, [Valimc.Protocol.EntityPackets.pickup(id, collector, 1)])

    state
  end

  def view(%{phase: :play} = state, {:item_pickup, epoch, id, collector, count}) do
    if match?(%{epoch: ^epoch}, state.entity_replication.tracked[id]),
      do: send_packets(state, [Valimc.Protocol.EntityPackets.pickup(id, collector, count)])

    state
  end

  # A player's own event (a swing, a hurt, a death): for observers tracking it.
  def view(%{phase: :play} = state, {:player_packet, _pid, entity, packet, {threshold, frame}}) do
    if Map.has_key?(state.entity_replication.tracked, entity) do
      if threshold == state.threshold,
        do: send_frames(state, [frame]),
        else: send_packets(state, [packet])
    end

    state
  end

  # A respawned player is a new body: it spawns again from its row.
  def view(%{phase: :play} = state, {:player_respawned, _pid, entity}) do
    untrack(state, entity)
  end

  def view(%{phase: :play} = state, {:player_left, player}) do
    sight = Valimc.Session.EntitySight.forget(state.entity_sight, player.entity_id)
    state = untrack(%{state | entity_sight: sight}, player.entity_id)
    send_packets(state, [Packets.remove_info(player)])
    state
  end

  # Whose eyes the client looks through, told once it knows the entity
  # (`camera/1`, `Valimc.Player.Camera`).
  def view(%{phase: :play} = state, {:camera, entity, body}),
    do: camera(Map.put(state, :camera, {entity, body, false}))

  @doc "The client's part of `event`."
  def view(state, _), do: state

  @doc """
  Tell the client whose eyes it looks through (`{entity, body, whether it was told}`) once it
  knows that entity's body (the dragon of a part), and again when it was gone from its view and came back.
  """
  def camera(%{camera: {entity, body, told}} = state) do
    own = entity == state.player.entity_id
    known = own or Map.has_key?(state.entity_replication.tracked, body)
    if known and not told, do: send_packets(state, [Valimc.Player.Packets.camera(entity)])

    cond do
      own -> Map.delete(state, :camera)
      known == told -> state
      true -> %{state | camera: {entity, body, known}}
    end
  end

  def camera(state), do: state

  defp untrack(state, entity) do
    if Map.has_key?(state.entity_replication.tracked, entity) do
      send_packets(state, [Valimc.Protocol.EntityPackets.remove([entity])])

      %{
        state
        | entity_replication: Valimc.Entity.Observer.untrack(state.entity_replication, entity)
      }
    else
      state
    end
  end

  defp forget_ready(state, chunks),
    do: %{state | chunk_sender: Valimc.Session.ChunkSender.forget(state.chunk_sender, chunks)}

  # Light after block changes reaches a client only for a chunk on the edge of
  # what it has, as vanilla sends it (`ChunkMap.isChunkOnTrackedBorder`):
  # inside it the client relights from the block updates itself (VMC-077c).
  defp sends?(chunks, {:light, {cx, cz} = chunk}) do
    MapSet.member?(chunks, chunk) and
      Enum.any?(
        for(dx <- -1..1, dz <- -1..1, {dx, dz} != {0, 0}, do: {cx + dx, cz + dz}),
        &(not MapSet.member?(chunks, &1))
      )
  end

  defp sends?(chunks, chunk), do: MapSet.member?(chunks, chunk)

  defp chunk_of({:light, chunk}), do: chunk
  defp chunk_of(chunk), do: chunk

  @doc """
  Where a player hears a global level event at block `{x, y, z}` in
  `dimension`: the block's centre within 32 blocks, else 32 blocks from the
  player toward it, and in another dimension where the player stands.
  """
  def global_position(player, {x, y, z}, dimension) do
    {px, py, pz} = {player.x, player.y, player.z}
    {cx, cy, cz} = {x + 0.5, y + 0.5, z + 0.5}
    {dx, dy, dz} = {cx - px, cy - py, cz - pz}
    distance = :math.sqrt(dx * dx + dy * dy + dz * dz)

    {ax, ay, az} =
      cond do
        Map.get(player, :dimension, :overworld) != dimension -> {px, py, pz}
        distance < 32.0 -> {cx, cy, cz}
        true -> {px + dx / distance * 32.0, py + dy / distance * 32.0, pz + dz / distance * 32.0}
      end

    {floor(ax), floor(ay), floor(az)}
  end
end
