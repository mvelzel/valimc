defmodule Valimc.Session.Play do
  @moduledoc """
  A session's play packets (VMC-069): movement, abilities, input, mining,
  placement, inventory and menus, item use, chat and commands, routed to
  their domain modules. In play a session runs at its group, which applies
  the packets its connection forwards (`Valimc.Net.Link`) in arrival order;
  the connection keeps keepalives, chunk acknowledgements and the client's
  view distance (`packet/3`).
  """

  alias Valimc.Protocol.{
    BuilderBlocks,
    ClientCommand,
    ClientInformation,
    ClientTick,
    Data,
    Packets,
    TestBlocks
  }

  alias Valimc.Protocol.{SignedChat, Wire}

  alias Valimc.Session.{Chat, ChunkSender, Commands, Replication}
  alias Valimc.Player.Placement
  alias Valimc.Player.Menus
  alias Valimc.Player.CreativeInventory
  alias Valimc.Player.Mining
  alias Valimc.Player.Movement
  alias Valimc.Player.ItemUse
  alias Valimc.Player.Vitals

  import Valimc.Protocol.Codec,
    only: [send_packets: 2, reject: 2]

  alias Valimc.Menus.Inventory
  alias Valimc.Text
  alias Valimc.Player.{PlayerList, Abilities, Input, Motion, Riding, Use}

  @doc "A play packet `id` with `payload`; acting packets reset the idle time."
  def handle(state, id, payload) do
    name = Data.name(:play, :serverbound, id)
    after_packet = packet(state, name, payload)
    if action?(name, state, after_packet), do: acted(after_packet), else: after_packet
  end

  # VMC-010c: the packets after which vanilla resets a player's idle time
  # (`resetLastActionTime`). Input counts once the client has loaded, movement
  # when the player moved; ValiMC does not repeat each handler's own conditions.
  @actions ~w(player_action use_item_on use_item set_carried_item chat chat_command
              chat_command_signed punch player_command attack interact spectator_action
              client_command container_click place_recipe container_button_click sign_update)

  defp action?(name, _before, _after) when name in @actions, do: true

  defp action?("player_input", before, _after),
    do: Valimc.Player.Input.loaded?(before.player.input)

  defp action?(name, before, after_packet)
       when name in ["move_player_pos", "move_player_pos_rot"] do
    dx = after_packet.player.x - before.player.x
    dy = after_packet.player.y - before.player.y
    dz = after_packet.player.z - before.player.z
    dx * dx + dy * dy + dz * dz > 1.0e-5
  end

  defp action?(_name, _before, _after), do: false

  defp acted(%{last_action: _} = state),
    do: %{state | last_action: System.monotonic_time(:millisecond)}

  defp acted(state), do: state

  # What a structure block's or jigsaw block's button asks runs as a command.
  defp built({state, nil}), do: state
  defp built({state, action}), do: Commands.command(state, action)

  # Who may not ask is not answered.
  defp tag_query(state, id, target) do
    if Valimc.Admin.Permissions.level(state.player) >= 2,
      do: Commands.command(state, {:tag_query, id, target}),
      else: state
  end

  # `printForAvatar`: a gamemaster who picks a player or a mannequin with its
  # data is told whom it shows (VMC-053r6).
  defp picked_profile(state, payload) do
    {id, <<data>>} = Wire.take_varint(payload)

    with true <- data == 1 and state.inventory.infinite_materials,
         true <- Valimc.Admin.Permissions.level(state.player) >= 2,
         {:ok, %{type: type}, _} <- Valimc.Player.Attack.target(state, id),
         true <- type in ["minecraft:player", "minecraft:mannequin"],
         do: Commands.command(state, {:profile, id}),
         else: (_ -> state)
  end

  @doc "One play packet, by name, applied to the session."
  def packet(state, name, payload) do
    case name do
      name
      when state.life_stage != :alive and
             name in [
               "move_player_pos",
               "move_player_pos_rot",
               "move_player_rot",
               "move_player_status_only",
               "player_abilities",
               "player_input",
               "player_command",
               "player_action",
               "set_carried_item",
               "set_creative_mode_slot",
               "container_click",
               "place_recipe",
               "container_close",
               "bundle_item_selected",
               "move_vehicle",
               "paddle_boat",
               "select_trade",
               "container_button_click",
               "container_slot_state_changed",
               "rename_item",
               "edit_book",
               "use_item",
               "use_item_on"
             ] ->
        state

      # The client's ping chart (`handlePingRequest`).
      "ping_request" ->
        <<token::64>> = payload
        send_packets(state, [Packets.packet("pong_response", <<token::64>>)])
        state

      "client_command" ->
        case ClientCommand.decode(payload) do
          {:ok, :respawn} when state.life_stage in [:sealing_death, :dropping, :dead] ->
            Vitals.continue_life(%{state | respawn_requested: true})

          {:ok, :respawn} ->
            Valimc.Player.Portals.credits_done(state)

          {:ok, :gamerules} ->
            Commands.command(state, :game_rule_values)

          {:ok, :stats} ->
            {packet, state} = Valimc.Player.Statistics.answer(state)
            send_packets(state, [packet])
            state

          {:error, _} ->
            reject(state, "Invalid client lifecycle request")
        end

      "accept_teleportation" ->
        {id, <<x::float-64, y::float-64, z::float-64, yaw::float-32, pitch::float-32>>} =
          Wire.take_varint(payload)

        # Vanilla's `handleAcceptTeleportPacket` ignores any but the awaited
        # teleport: a client confirms one the server already replaced (a
        # command's, then a portal's or a travel's) before it sees the next.
        if id != state.teleport do
          state
        else
          confirmed = state.teleport_pending
          resume = confirmed and state.login_velocity_pending

          state = %{
            state
            | teleport_pending: false,
              motion_window: nil,
              login_velocity_pending: false
          }

          if confirmed and state.socket != nil, do: send(self(), :send_chunks)

          state =
            if resume,
              do: Movement.send_velocity(state, state.player.motion.velocity),
              else: state

          # A client that moved on while a relative teleport (`/tp @s ~ ~ ~`) was
          # under way adds it to where it is by then: the difference is a move
          # like any other. A rider's seat is its place (VMC-046a2).
          if confirmed and Map.get(state.player, :vehicle) == nil and
               {x, y, z} != {state.player.x, state.player.y, state.player.z},
             do: Movement.move(state, %{x: x, y: y, z: z, yaw: yaw, pitch: pitch}, 0),
             else: state
        end

      "keep_alive" ->
        <<id::signed-64>> = payload

        case state.keepalive do
          {^id, sent} ->
            rtt = System.monotonic_time(:millisecond) - sent
            Valimc.Data.ProfileTicks.rtt(state.connection, rtt)
            PlayerList.answered(state.connection, rtt)

            %{state | keepalive: nil}

          _ ->
            reject(state, "Invalid keepalive")
        end

      "move_player_pos" ->
        <<x::float-64, y::float-64, z::float-64, flags>> = payload
        Movement.move(Movement.admit_position(state), %{x: x, y: y, z: z}, flags)

      "move_player_pos_rot" ->
        <<x::float-64, y::float-64, z::float-64, yaw::float-32, pitch::float-32, flags>> =
          payload

        Movement.move(
          Movement.admit_position(state),
          %{x: x, y: y, z: z, yaw: yaw, pitch: pitch},
          flags
        )

      "move_player_rot" ->
        <<yaw::float-32, pitch::float-32, flags>> = payload
        Movement.move(state, %{yaw: yaw, pitch: pitch}, flags)

      "move_player_status_only" ->
        <<flags>> = payload
        Movement.move(state, %{}, flags)

      "move_vehicle" ->
        Riding.drive(state, payload)

      "paddle_boat" ->
        <<left, right>> = payload
        true = left in 0..1 and right in 0..1
        Riding.paddle(state, {left == 1, right == 1})

      "client_tick_end" ->
        <<>> = payload
        player = %{state.player | motion: Motion.finish_tick(state.player.motion)}
        PlayerList.update(state.connection, player)

        %{
          state
          | client_tick: ClientTick.finish(state.client_tick),
            player: player,
            motion_window: nil
        }

      "chunk_batch_received" ->
        %{state | chunk_sender: ChunkSender.acknowledged(state.chunk_sender, payload)}

      "client_information" ->
        state = client_information(state, payload)
        if Map.get(state, :next_view_distance), do: view_distance(state), else: state

      "player_abilities" ->
        {:ok, abilities} = Abilities.request_flight(state.player.abilities, payload)

        player = %{
          state.player
          | abilities: abilities,
            motion: Motion.flight(state.player.motion, abilities.flying)
        }

        PlayerList.update(state.connection, player)
        %{state | player: player}

      "player_input" ->
        {:ok, input} = Input.receive_input(state.player.input, payload)
        Movement.update_player_input(state, input)

      "player_command" ->
        {:ok, input} = Input.receive_command(state.player.input, payload)
        state = Movement.update_player_input(state, input)

        # Leaving the bed (VMC-040a, `STOP_SLEEPING`).
        case Input.decode_command(payload) do
          {:ok, {_, :stop_sleeping, _}} -> Valimc.Player.Sleep.stop(state, false)
          {:ok, {_, :start_fall_flying, _}} -> Valimc.Player.Gliding.start(state)
          # Its inventory key on a chest boat (`openCustomInventoryScreen`).
          {:ok, {_, :start_riding_jump, charge}} when charge > 0 -> Riding.jump(state)
          {:ok, {_, :open_inventory, _}} -> Valimc.Player.Cargo.open_ridden(state)
          _ -> state
        end

      "player_loaded" ->
        <<>> = payload
        Movement.update_player_input(state, Input.loaded(state.player.input))

      # The client's mode keys (F3+N, F3+F4), for operators (VMC-016b2).
      "change_game_mode" ->
        {id, <<>>} = Wire.take_varint(payload)

        if Valimc.Admin.Permissions.level(state.player) >= 2,
          do: Commands.command(state, "gamemode #{Valimc.Player.GameMode.from_id(id)}"),
          else: state

      "player_action" ->
        Mining.break_block(state, payload)

      "set_carried_item" ->
        <<slot::signed-16>> = payload

        case Inventory.select(state.inventory, slot) do
          {:ok, inventory} ->
            send_packets(state, [Packets.held_slot(slot)])

            state =
              if slot != state.inventory.selected and
                   match?(%Use{hand: :main}, state.active_use),
                 do: ItemUse.stop_item_use(state),
                 else: state

            %{state | inventory: inventory}

          {:error, _} ->
            reject(state, "Invalid hotbar slot")
        end

      "set_creative_mode_slot" ->
        CreativeInventory.creative_slot(state, payload)

      "container_click" ->
        CreativeInventory.inventory_click(state, payload)

      # The recipe book (VMC-033i).
      "place_recipe" ->
        Menus.place_recipe(state, payload)

      "recipe_book_change_settings" ->
        Valimc.Player.RecipeBook.change_settings(state, payload)

      "recipe_book_seen_recipe" ->
        Valimc.Player.RecipeBook.seen(state, payload)

      # The item a bundle's next removal takes (VMC-004b9).
      "bundle_item_selected" ->
        Valimc.Player.Bundles.select(state, payload)

      "select_trade" ->
        Valimc.Player.Merchant.select(state, payload)

      # A crafter's slot toggles (VMC-032c6e).
      "container_slot_state_changed" ->
        Menus.slot_state(state, payload)

      # An enchanting table's buttons (VMC-038a), a lectern's (VMC-032c6c).
      "container_button_click" ->
        Valimc.Player.Menus.button(state, payload)

      "set_beacon" ->
        Menus.beacon(state, payload)

      # An anvil's rename field (VMC-038b).
      "rename_item" ->
        Valimc.Player.Anvil.rename(state, payload)

      "sign_update" ->
        case Valimc.Protocol.SignUpdate.decode(payload) do
          {:ok, update} -> Valimc.Player.Signs.edit(state, update)
          {:error, _} -> reject(state, "Malformed sign text")
        end

      # A command block minecart's command (VMC-046b3).
      "set_command_minecart" ->
        Valimc.Player.Carts.command(state, payload)

      # A command block's screen (VMC-053r2).
      "set_command_block" ->
        case Valimc.Protocol.SetCommandBlock.decode(payload) do
          {:ok, update} -> Valimc.Player.CommandBlocks.edit(state, update)
          {:error, _} -> reject(state, "Malformed command block")
        end

      # The screens of structure blocks and jigsaw blocks (VMC-054c).
      "set_structure_block" ->
        case BuilderBlocks.structure(payload) do
          {:ok, update} -> built(Valimc.Player.BuilderBlocks.structure(state, update))
          {:error, _} -> reject(state, "Malformed structure block")
        end

      "set_jigsaw_block" ->
        case BuilderBlocks.jigsaw(payload) do
          {:ok, update} -> Valimc.Player.BuilderBlocks.jigsaw(state, update)
          {:error, _} -> reject(state, "Malformed jigsaw block")
        end

      "jigsaw_generate" ->
        case BuilderBlocks.generate(payload) do
          {:ok, request} -> built(Valimc.Player.BuilderBlocks.generate(state, request))
          {:error, _} -> reject(state, "Malformed jigsaw block")
        end

      # The screens of test blocks and test instance blocks (VMC-053r7).
      "set_test_block" ->
        case TestBlocks.test(payload) do
          {:ok, update} -> Valimc.Player.BuilderBlocks.test(state, update)
          {:error, _} -> reject(state, "Malformed test block")
        end

      "test_instance_block_action" ->
        case TestBlocks.instance(payload) do
          {:ok, request} -> built(Valimc.Player.BuilderBlocks.test_instance(state, request))
          {:error, _} -> reject(state, "Malformed test instance block")
        end

      # A book written in or signed (VMC-051b).
      "edit_book" ->
        case Valimc.Protocol.EditBook.decode(payload) do
          {:ok, edit} -> Valimc.Player.Books.edit(state, edit)
          {:error, _} -> reject(state, "Malformed book")
        end

      "container_close" ->
        {_container, <<>>} = Wire.take_varint(payload)
        state = %{state | inventory: %{state.inventory | bundle_selection: nil}}
        # Native close retires the current menu regardless of the supplied ID.
        if state.table_menu, do: Menus.close(state), else: Menus.closed(state)

      "use_item_on" ->
        Placement.place_block(state, payload)

      "use_item" ->
        ItemUse.use_item(state, payload)

      "attack" ->
        Valimc.Player.Attack.attack(state, payload)

      "interact" ->
        Valimc.Player.Interact.interact(state, payload)

      # What a spectator clicks and where its menu sends it (VMC-016b2).
      "spectator_action" ->
        Valimc.Player.Spectating.action(state, payload)

      "teleport_to_entity" ->
        Valimc.Player.Spectating.teleport(state, payload)

      "pick_item_from_block" ->
        Valimc.Player.Pick.block(state, payload)

      "pick_item_from_entity" ->
        state |> Valimc.Player.Pick.entity(payload) |> picked_profile(payload)

      "punch" ->
        Valimc.Player.Attack.punch(state)

      "chat" ->
        legal!(state, payload.content)
        Chat.say(state, payload)

      "chat_session_update" ->
        Chat.open(state, SignedChat.take_session(payload))

      "set_game_rule" ->
        case decode_game_rules(payload) do
          {:ok, entries} -> Commands.command(state, {:set_game_rules, entries})
          :error -> reject(state, "Invalid game rule request")
        end

      # F3+I at a block or an entity (VMC-054d).
      "block_entity_tag_query" ->
        {id, payload} = Wire.take_varint(payload)
        {position, <<>>} = Wire.take_position(payload)
        tag_query(state, id, {:block, position})

      "entity_tag_query" ->
        {id, payload} = Wire.take_varint(payload)
        {entity, <<>>} = Wire.take_varint(payload)
        tag_query(state, id, {:entity, entity})

      "command_suggestion" ->
        {id, payload} = Wire.take_varint(payload)
        {text, <<>>} = Wire.take_string(payload, 32_500)
        Commands.suggest(state, id, text)

      "chat_command" ->
        {command, <<>>} = Wire.take_string(payload)
        legal!(state, command)
        state |> Commands.throttle(:command_throttle) |> Chat.command(command)

      # A command with text its player signs (`/say`, `/msg`, a kick's reason).
      "chat_command_signed" ->
        legal!(state, payload.command)
        state |> Commands.throttle(:command_throttle) |> Chat.signed_command(payload)

      "seen_advancements" ->
        case Wire.take_varint(payload) do
          {0, rest} ->
            {id, <<>>} = Wire.take_string(rest)
            Valimc.Player.Advancements.seen(state, id)

          {1, <<>>} ->
            state
        end

      nil ->
        reject(state, "Unknown packet ID")

      _known_but_unimplemented ->
        state
    end
  end

  # The client's settings, in configuration and whenever they change in play. In
  # play the connection keeps the view distance (VMC-070, vanilla's tracking clamps
  # it to the server's), the session what others see of the player, and both which
  # messages the client wants.
  def client_information(state, payload) do
    case ClientInformation.decode(payload) do
      {:ok, settings} ->
        wanted = if state.phase == :play, do: :next_view_distance, else: :requested_view_distance

        state
        |> Map.replace(wanted, settings.view_distance)
        |> Map.put(:chat_visibility, settings.chat_visibility)
        |> Map.put(:language, settings.language)
        |> Valimc.Player.Avatar.take(settings)

      {:error, _} ->
        reject(state, "Invalid client information")
    end
  end

  @doc """
  Apply the view distance the client asked for last, at most one change a
  second: each one resends chunks and asks every group around for them.
  """
  def view_distance(%{next_view_distance: nil} = state), do: state

  def view_distance(state) do
    now = System.monotonic_time(:millisecond)

    if now >= state.view_distance_after do
      Replication.update_view(%{
        state
        | requested_view_distance: state.next_view_distance,
          next_view_distance: nil,
          view_distance_after: now + 1000
      })
    else
      state
    end
  end

  # Vanilla `isChatMessageIllegal`, for chat and commands alike: section signs,
  # control characters and DEL end the session.
  defp legal!(state, text) do
    if String.match?(text, ~r/[\x{A7}\x{00}-\x{1F}\x{7F}]/u),
      do: reject(state, Text.message("multiplayer.disconnect.illegal_characters"))
  end

  # `ServerboundSetGameRulePacket`: a list of (rule key, value text), bounded
  # by the rules there are.
  @max_game_rules 256

  defp decode_game_rules(payload) do
    with {:ok, count, rest} when count <= @max_game_rules <- Wire.read_varint(payload),
         {:ok, entries, <<>>} <- take_game_rules(rest, count, []) do
      {:ok, entries}
    else
      _ -> :error
    end
  end

  defp take_game_rules(rest, 0, entries), do: {:ok, Enum.reverse(entries), rest}

  defp take_game_rules(binary, count, entries) do
    {id, binary} = Wire.take_varint(binary)
    {value, binary} = Wire.take_string(binary, 64)

    case Valimc.Data.BuiltinRegistries.name("minecraft:game_rule", id) do
      nil -> :error
      name -> take_game_rules(binary, count - 1, [{name, value} | entries])
    end
  end
end
