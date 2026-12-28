defmodule Valimc.Net.LoginFlow do
  @moduledoc "Login and world entry: finishing login, loading a saved player, starting the session and entering the world (VMC-069)."

  # Erlang loses messages otherwise (docs/architecture.md, Processes that wait).
  @compile :no_recv_opt

  require Logger

  alias Valimc.Protocol.{
    Packets,
    Wire
  }

  alias Valimc.Net.LoginJobs
  alias Valimc.Session.Replication
  alias Valimc.Player.ItemUse
  alias Valimc.Player.Vitals

  import Valimc.Protocol.Codec,
    only: [send_packets: 2, reject: 2]

  alias Valimc.Player.{GameMode, PlayerList, Food, Input, Kinetics, Life, Motion, RecipeBook}

  alias Valimc.World.TickClock

  # Flags of what a login turns on: `apply_options` and the end of `login_finished`.
  @encryption 1
  @compression 2

  @doc "Name this run of the server, as every client is told; call once at application start."
  def init!, do: :persistent_term.put(__MODULE__, Valimc.Data.UUID.random())

  @doc "Ask the session service whether the client is who it says; the connection waits."
  def authenticate(state) do
    token = make_ref()

    address =
      if Valimc.config(:prevent_proxy_connections),
        do: Valimc.Admin.Login.address(state.socket)

    case LoginJobs.session(self(), token, state.login_name, state.keys.digest, address) do
      {:ok, job} ->
        timeout = max(job.deadline - System.monotonic_time(:millisecond), 0)
        timer = Process.send_after(self(), {:session_deadline, token}, timeout)
        LoginJobs.activate(job)
        %{state | step: :auth_job, auth_job: Map.put(job, :timer, timer)}

      _ ->
        reject(state, "Authentication busy; please retry")
    end
  end

  @doc "Have the client encrypt from its answer on."
  def apply_encryption(state) do
    send_packets(state, [Packets.packet("apply_options", <<@encryption>>, :login)])
    %{state | step: :options}
  end

  # The threshold is named before the login ends and counts from the client's
  # acknowledgement on.
  def finish_login(state) do
    threshold = Valimc.config(:compression_threshold)

    if threshold != nil,
      do:
        send_packets(state, [Packets.packet("setup_compression", Wire.varint(threshold), :login)])

    send_packets(state, [
      Packets.packet(
        "login_finished",
        [
          state.player.uuid,
          Wire.string(state.player.name),
          Packets.properties(state.player.properties),
          :persistent_term.get(__MODULE__),
          if(threshold != nil, do: @compression, else: 0)
        ],
        :login
      )
    ])

    %{state | step: :ack}
  end

  # `PlayerList.placeNewPlayer`'s duplicate check (VMC-010e): a session of the
  # same profile is kicked ("You logged in from another location") and the
  # login continues once it has left, as vanilla waits for it.
  defp join(player, attempts) do
    case PlayerList.join(player, Valimc.Admin.Login.bypasses_limit?(player)) do
      :ok ->
        Valimc.World.TickRate.wake()

      {:error, {:duplicate, old}} when attempts > 0 ->
        ref = Process.monitor(old)
        reason = Valimc.Text.translatable("multiplayer.disconnect.duplicate_login")
        Valimc.Player.PlayerList.deliver(old, {:kick, Valimc.Text.encode(reason)})

        receive do
          {:DOWN, ^ref, :process, ^old, _} -> :ok
        after
          10_000 -> Process.demonitor(ref, [:flush])
        end

        # The registry learns of the exit through its own monitor.
        Process.sleep(20)
        join(player, attempts - 1)

      {:error, {:duplicate, _}} ->
        {:error, "That name is already connected"}

      other ->
        other
    end
  end

  def start_player_login(state, name, profile \\ nil) do
    mode = GameMode.new(Valimc.World.Settings.get(:default_game_mode))

    player = %{
      pid: state.connection,
      name: name,
      uuid: if(profile, do: profile.uuid, else: Valimc.Data.UUID.offline(name)),
      properties: if(profile, do: profile.properties, else: []),
      entity_id: elem(Valimc.Entity.Ids.next(), 1),
      address: Valimc.Admin.Login.address(state.socket),
      x: Valimc.World.Spawn.pose().x,
      y: Valimc.World.Spawn.pose().y,
      z: Valimc.World.Spawn.pose().z,
      yaw: Valimc.World.Spawn.yaw(),
      pitch: Valimc.World.Spawn.pitch(),
      game_mode: mode,
      abilities: GameMode.abilities(mode, false),
      input: %Input{},
      motion: %Motion{},
      living: %Valimc.Living{},
      progression: %Valimc.Player.Progression{},
      food: %Food{},
      use_flags: 0,
      equipment: %{},
      last_death: nil,
      dimension: Valimc.World.Spawn.dimension(),
      death_dimension: :overworld,
      portal_cooldown: 0,
      seen_credits: false,
      # VMC-032c3: the player's ender chest slots (`Valimc.Player.EnderChest`).
      ender_items: %{},
      # VMC-043h: the parrots on its shoulders (`Valimc.Player.Shoulders`).
      shoulders: %{},
      respawn: nil,
      sleeping: nil,
      # A new player's first enchanting seed (`Player.enchantmentSeed`).
      enchantment_seed: :rand.uniform(4_294_967_296) - 2_147_483_649,
      raid_omen_position: nil,
      raid_omen: Valimc.Player.Omens.ledger(),
      root_vehicle: nil,
      pearls: %{},
      tags: [],
      warnings: Valimc.Player.Warnings.none(),
      waypoint_icon: Valimc.World.Waypoints.default_icon(),
      post_effects: [],
      # Its client's settings others see (`Avatar`), and its chat session (VMC-009).
      skin_parts: 0,
      left_handed: false,
      # Whether the server list may name it (`Valimc.Net.Status`).
      allows_listing: false,
      chat_session: nil,
      # The name it joined with last.
      former_name: name,
      pose: :standing,
      ready: false
    }

    # VMC-010a: the name cache learns every login before the list checks.
    player = %{player | former_name: Valimc.Admin.Lists.remember(player.uuid, name)}

    if reason = Valimc.Admin.Login.refusal(player, Valimc.Admin.Login.address(state.socket)),
      do: reject(state, Valimc.Text.encode(reason))

    case join(player, 3) do
      :ok ->
        :ok

      {:error, :full} ->
        reject(
          state,
          Valimc.Text.encode(Valimc.Text.translatable("multiplayer.disconnect.server_full"))
        )

      {:error, reason} ->
        reject(state, reason)
    end

    {storage, player, inventory, kept} =
      case Valimc.Player.Storage.load(player.uuid) do
        {:ok, storage, nil} ->
          # A new player appears near the world spawn (VMC-027e).
          player = Map.merge(player, Valimc.World.PlayerSpawn.find())

          # What it did in the vanilla world this one came from (VMC-052a, VMC-052c).
          {storage, player,
           %{state.inventory | infinite_materials: player.abilities.infinite_materials},
           %{
             statistics: Valimc.Player.Statistics.imported(player.uuid),
             advancements: Valimc.Player.Advancements.Progress.imported(player.uuid)
           }}

        {:ok, storage, snapshot} ->
          mode = snapshot.game_mode || player.game_mode

          mode =
            if Valimc.config(:force_game_mode),
              do: %{mode | current: player.game_mode.current},
              else: mode

          abilities = GameMode.abilities(mode, snapshot.flying)
          {:ok, velocity} = Kinetics.restore_velocity(snapshot.velocity)

          {:ok, living} = Valimc.Living.restore(snapshot)

          inventory = %{
            snapshot.inventory
            | infinite_materials: abilities.infinite_materials
          }

          player = %{
            Map.merge(player, snapshot.pose)
            | game_mode: mode,
              abilities: abilities,
              living: living,
              last_death: snapshot.last_death,
              dimension: snapshot.dimension,
              death_dimension: snapshot.death_dimension,
              portal_cooldown: snapshot.portal_cooldown,
              seen_credits: snapshot.seen_credits,
              ender_items: snapshot.ender_items,
              shoulders: snapshot.shoulders,
              respawn: snapshot.respawn,
              # A sleeper saved in its bed gets up once it plays (VMC-040a).
              sleeping: snapshot.sleeping && %{bed: snapshot.sleeping, ticks: 0},
              enchantment_seed: snapshot.enchantment_seed,
              raid_omen_position: snapshot.raid_omen_position,
              raid_omen: snapshot.raid_omen,
              # It comes back with the player (VMC-046a4, `Player.Riding`).
              root_vehicle: snapshot.root_vehicle,
              pearls: Valimc.Player.Pearls.loaded(snapshot.pearls),
              tags: snapshot.tags,
              input: Valimc.Player.Gliding.set(player.input, snapshot.gliding),
              warnings: snapshot.warnings,
              waypoint_icon: snapshot.waypoint_icon,
              post_effects: snapshot.post_effects,
              motion:
                Motion.flight(
                  %Motion{
                    fall_distance: snapshot.fall_distance,
                    velocity: velocity
                  },
                  abilities.flying
                ),
              progression: snapshot.progression,
              food: snapshot.food
          }

          player = if living.health.value <= 0, do: Life.dead(player), else: player

          {recipes, book} = RecipeBook.loaded(snapshot.recipes, snapshot.recipe_book)

          {storage, player, inventory,
           snapshot
           |> Map.take([:statistics, :advancements, :entered_nether])
           |> Map.merge(%{recipes: recipes, recipe_book: book})}

        {:error, reason} ->
          Logger.warning("Player state load failed: #{inspect(reason)}")
          reject(state, "Player save unavailable; please retry after storage is repaired")
      end

    # The connection works in its player's dimension from here on (VMC-026b).
    Valimc.World.Dimension.put(player.dimension)
    PlayerList.update(state.connection, player)

    # A dead player's drops (if a crash came before them) and a cursor or grid
    # left from a lost connection settle at its group once it plays (`:entered`).
    state = %{
      state
      | player: player,
        life_stage: life_stage(player, inventory),
        storage: storage,
        inventory: inventory
    }

    finish_login(state |> Map.merge(kept) |> RecipeBook.limit())
  end

  defp life_stage(player, inventory) do
    cond do
      player.living.health.value > 0 -> :alive
      Valimc.Menus.Inventory.contents(inventory) == [] and inventory.carried == nil -> :dead
      true -> :sealing_death
    end
  end

  def enter_world(state) do
    state = ItemUse.publish_equipment(state)

    state = %{
      state
      | phase: :play,
        step: nil,
        login_velocity_pending: state.player.motion.velocity != {0.0, 0.0, 0.0}
    }

    # The one way into a level (`Valimc.Player.Level`): the world views first.
    {views, level} = Valimc.Player.Level.views()

    state = %{
      state
      | clock_version: views.clock_version,
        weather_view: views.weather,
        difficulty_view: views.difficulty,
        border_view: views.border
    }

    [book_settings, book] = RecipeBook.packets(state)

    send_packets(state, [
      Valimc.Player.Packets.login(state.player),
      Valimc.Player.Packets.experience(state.player.progression.experience),
      Valimc.Menus.Recipes.packet(),
      book_settings,
      book,
      level.border,
      level.clock,
      level.difficulty,
      Valimc.Player.Packets.abilities(state.player.abilities),
      Valimc.Player.Packets.health(state.player.living.health, state.player.food),
      Valimc.Player.Packets.spawn_position(),
      Valimc.Player.Packets.permission_level(
        state.player.entity_id,
        Valimc.Admin.Permissions.level(state.player)
      ),
      Valimc.Commands.packet(Valimc.Admin.Permissions.level(state.player)),
      Valimc.World.TickRate.state_packet(Valimc.World.TickRate.published()),
      Valimc.World.TickRate.step_packet(Valimc.World.TickRate.join_steps()),
      Valimc.Menus.Packets.inventory(state.inventory),
      Packets.cursor(state.inventory.carried),
      Packets.held_slot(state.inventory.selected),
      Packets.teleport(state.player, state.teleport),
      Packets.server_data(Valimc.config(:motd), Valimc.Net.Status.favicon()),
      Packets.level_load_start(),
      Valimc.Player.Packets.player_info(state.player),
      Valimc.Living.Packets.interaction_attributes(state.player),
      Valimc.Living.Packets.armor_attributes(
        state.player.entity_id,
        Valimc.Player.OwnAttributes.worn(state)
      ),
      Valimc.Player.Packets.player_environment(state.player),
      Valimc.Player.Packets.player_flags(state.player),
      Valimc.Player.Packets.player_pose(state.player),
      Valimc.Player.Packets.player_health(state.player),
      Valimc.Player.Packets.player_use(state.player),
      Valimc.Player.Packets.player_shoulders(state.player),
      Valimc.Player.Packets.player_model(state.player)
    ])

    send_packets(
      state,
      level.weather ++
        Valimc.Player.Level.effects(state.player) ++
        Valimc.Player.PostEffects.shown(state.player)
    )

    state =
      state
      |> Valimc.Player.Vitals.publish_effect_attributes()

    # With what its client said of itself in configuration.
    PlayerList.update(state.connection, state.player)
    existing = PlayerList.ready(state.connection)
    # Only now: what wrote its row before would have listed it too early.
    state = put_in(state.player.ready, true)
    Valimc.Net.Status.changed()
    state = scoreboard(state)
    Valimc.World.BossBars.join(state.player.uuid, state.connection)
    state = state |> Valimc.Player.Presence.joined() |> Replication.update_view()

    state =
      Enum.reduce(existing, state, fn player, acc ->
        Valimc.Session.Events.view(acc, {:player_joined, player})
      end)

    clock = TickClock.new(make_ref(), System.monotonic_time(:millisecond))
    ticks = Valimc.config(:player_ticks, state.player.uuid)
    state = %{state | simulation_clock: clock, player_ticks: ticks}
    Process.send_after(state.connection, :replicate, 50)

    state =
      if state.player.living.health.value <= 0, do: Vitals.death_notice(state, false), else: state

    # In play the session runs at the group that owns the player's section.
    link = Valimc.Net.Link.host(state)
    Valimc.Net.Link.forward(link, :entered)
    Valimc.Net.Listener.playing(state.socket)
    link
  end

  # `PlayerList.updateEntireScoreboard` (VMC-052b). The connection is listed
  # by now: a change after this snapshot reaches it as an event.
  defp scoreboard(state) do
    {version, board} = Valimc.World.Scoreboard.join()
    send_packets(state, Valimc.World.Scoreboard.Board.join_packets(board))
    Map.put(state, :scoreboard_version, version)
  end
end
