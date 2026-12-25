defmodule Valimc.World.Section.Signs do
  @moduledoc """
  This section's signs (VMC-051a): uses, edits and placements by
  `Valimc.Blocks.Sign`'s rules, over the preserved compounds
  (`Valimc.World.BlockEntities`), whose `editors` name the player each open
  editor belongs to.
  """
  import Bitwise, only: [<<<: 2]
  import Valimc.World.Section
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Blocks.Sign
  alias Valimc.Data.Grid
  alias Valimc.Living.Interaction
  alias Valimc.Protocol.Packets
  alias Valimc.World.{BlockEntities, Blocks, GameEvents}
  alias Valimc.World.Section.{Rules, Uses}

  @doc """
  A player's use of a sign: `{{:sign, reply}, state}` or `:pass`. `reply` says
  what the session does: `consume` one of the held stack, `swing` the arm, open
  the editor (`edit: side`), and run the `clicks` a sign with `op` allows.
  """
  def use(state, epoch, position, grant) do
    with %{hand: hand, face: face} <- grant,
         true <- Uses.use_granted?(state, epoch, position, %{grant | hand: :main}),
         block = Blocks.get(state.blocks, position),
         true <- Sign.sign?(block) do
      sign = sign(state, position, block)
      {x, _, z} = grant.feet
      side = Sign.facing(block, position, {x, z})

      use = %{
        held: grant.held,
        hand: hand,
        side: side,
        face: face,
        builds: grant.mode in [:survival, :creative],
        editing: state.block_entities.editors[position] not in [nil, grant.player]
      }

      reply = %{
        consume: false,
        swing: true,
        edit: nil,
        op: sign.op,
        clicks: Sign.clicks(sign[side])
      }

      case Sign.use(block, sign, use) do
        {:applied, sign, effect} ->
          case put(state, position, block, sign) do
            {:ok, state} ->
              if effect == :wax, do: publish_level_events(state, [{position, 3003, 0}])
              sound(state, position, Sign.sound(effect, block))
              GameEvents.emit_at(:block_change, position, &GameEvents.actor/0, block)
              {{:sign, %{reply | consume: true, swing: false}}, state}

            :error ->
              :pass
          end

        :waxed ->
          sound(state, position, Sign.sound(:waxed, block))
          {{:sign, reply}, state}

        :clicked ->
          {{:sign, reply}, state}

        :edit ->
          {{:sign, %{reply | edit: side}}, editor(state, position, grant.player)}

        :pass ->
          :pass
      end
    else
      _ -> :pass
    end
  end

  @doc """
  The sign a player just placed at `position` (`setPlacedBy`): `sign` from its
  item, and its front's editor open for the player unless the item's text or
  wax forbids it. `{edit?, state}`.
  """
  def placed(state, position, sign, player) do
    block = Blocks.get(state.blocks, position)

    if Sign.sign?(block) do
      state =
        with true <- sign != Sign.blank(),
             {:ok, state} <- put(state, position, block, sign),
             do: state,
             else: (_ -> state)

      if not sign.waxed and Sign.editable?(sign.front),
        do: {true, editor(state, position, player)},
        else: {false, state}
    else
      {false, state}
    end
  end

  @doc """
  The editor's text from `player` (`updateSignText`): written when the player is
  the one the sign's editor belongs to and the sign is not waxed. Whether it was.
  """
  def edit(state, position, side, lines, player) do
    block = Blocks.get(state.blocks, position)

    with true <- Sign.sign?(block),
         ^player <- state.block_entities.editors[position],
         %{waxed: false} = sign <- sign(state, position, block),
         edited = Map.put(sign, side, Sign.edited(sign[side], lines)),
         {:ok, state} <- put(state, position, block, edited) do
      {true, editor(state, position, nil)}
    else
      _ -> {false, state}
    end
  end

  @doc """
  The block entities' tick: an editor whose player `reach` (uuid => `{mode,
  eye}`) no longer holds, or that stands over four blocks past its reach, may
  write no more.
  """
  def tick(state, reach) do
    gone =
      for {position, player} <- state.block_entities.editors,
          not (case reach do
                 %{^player => {range, eye}} ->
                   Interaction.within_block?(range, eye, position, 4.0)

                 _ ->
                   false
               end),
          do: position

    if gone == [],
      do: state,
      else: Enum.reduce(gone, state, &editor(&2, &1, nil))
  end

  defp editor(state, position, player) do
    entities = state.block_entities

    editors =
      if player,
        do: Map.put(entities.editors, position, player),
        else: Map.delete(entities.editors, position)

    %{state | block_entities: %{entities | editors: editors}}
  end

  defp sign(state, position, block),
    do: state.block_entities |> BlockEntities.tag(position, block) |> Sign.read()

  # The sign's compound, for the next frame, the chunk's packet and everyone
  # who sees the chunk (`markUpdated`).
  defp put(state, {x, _, z} = position, block, sign) do
    tag = Sign.write(sign, position, block)

    case BlockEntities.write(state.block_entities, position, Types.type_id(block), tag) do
      {:ok, entities} ->
        chunk = Grid.chunk_key(x, z)
        state = Rules.light_changed(%{state | block_entities: entities}, [chunk])
        packet = Rules.preserved_update(state, position)
        frame = Packets.frame(packet, Valimc.config(:compression_threshold))
        Valimc.World.publish(route_key(state), {:block_batch, [{chunk, frame}]})
        {:ok, state}

      _ ->
        :error
    end
  end

  defp sound(state, {x, y, z}, name) do
    at = {x + 0.5, y + 0.5, z + 0.5}
    packet = Valimc.World.Sounds.packet(name, :block, at, :rand.uniform(1 <<< 62))
    Valimc.World.publish(route_key(state), {:sound, at, 16.0, packet})
  end
end
