defmodule Valimc.Session.Messages do
  @moduledoc """
  A session's message router (VMC-069): its jobs' outcomes, ticks, play
  input and deliveries. In play the session's group runs it on the session
  (`Valimc.Player.Host`, whose callbacks it implements); the connection's
  own messages (socket data, login jobs, keepalives, the chunk stream) are
  `Valimc.Net.Messages`', which runs before play on the whole state and
  hands the rest here. `guard/2` is every session's exception boundary.
  """
  @behaviour Valimc.Player.Host

  alias Valimc.Data.Grid
  require Logger

  alias Valimc.Data.EffectTypes

  alias Valimc.Session.Events
  alias Valimc.Player.Jobs
  alias Valimc.Player.{CreativeInventory, Items, ItemUse, Menus, Mining, Movement}
  alias Valimc.Player.{Advancements, Statistics, Vitals}

  import Valimc.Protocol.Codec, only: [send_packets: 2, reject: 2, say_goodbye: 2]

  alias Valimc.Menus.Inventory
  alias Valimc.Data.{Latency, Metrics}
  alias Valimc.Player.{Input, Inputs}
  alias Valimc.World
  alias Valimc.World.TickClock

  @resistance EffectTypes.id("resistance")
  # Events region owners publish to their visibility topics (`Valimc.World.publish/2`).
  @region_events [
    :block,
    :block_batch,
    :level_events,
    :sound,
    :chest_lid,
    :item_pickup,
    :experience_pickup
  ]

  # What one player's packets may take of its group's time per tick, and the
  # most it can owe (one slow packet delays its player half a second at most),
  # in microseconds.
  @input_share 10_000
  @input_debt 100_000

  @doc """
  The session's exception boundary: malformed input and server defects both
  end the session, never silently; a thrown `{:disconnect, ...}` ends it too.
  """
  def guard(state, work) do
    work.()
  rescue
    exception ->
      # Malformed input and server defects both end the session; never silently.
      Metrics.add(:malformed_connections)

      stack = __STACKTRACE__

      Valimc.Data.LogLimit.warning(:malformed_connection, fn ->
        "Connection closed after exception: " <> Exception.format(:error, exception, stack)
      end)

      apologize(state)
      {:stop, :normal, state}
  catch
    {:disconnect, _reason, current} -> {:stop, :normal, current}
    {:disconnect, _reason} -> {:stop, :normal, state}
  end

  # Its client is told as vanilla's is. The state may be what broke.
  defp apologize(%{phase: phase} = state) when phase in [:login, :configuration, :play] do
    say_goodbye(state, Valimc.Text.message("disconnect.packetError"))
  rescue
    _ -> :ok
  catch
    {:disconnect, _reason, _state} -> :ok
  end

  defp apologize(_state), do: :ok

  @doc """
  Route `message`: a session job's outcome (`Valimc.Player.Jobs`), else
  `fallback` (the session's own messages, `info/2`; the connection's router
  before play, `Valimc.Net.Messages`).
  """
  @impl Valimc.Player.Host
  def dispatch(message, state, fallback \\ &info/2)

  def dispatch(message, %{jobs: %Jobs{}} = state, fallback) do
    case Jobs.classify(state.jobs, message) do
      {:result, kind, job, payload, jobs} ->
        Valimc.Session.JobHandlers.job_result(kind, job, payload, %{state | jobs: jobs})

      {:down, kind, job, reason, jobs} ->
        Valimc.Session.JobHandlers.job_down(kind, job, reason, %{state | jobs: jobs})

      {:timeout, kind, job, jobs} ->
        Valimc.Session.JobHandlers.job_timeout(kind, job, %{state | jobs: jobs})

      :stale ->
        {:noreply, state}

      :unknown ->
        fallback.(message, state)
    end
  end

  def dispatch(message, state, fallback), do: fallback.(message, state)

  @doc """
  Whether a process-bound `message` (a task reply, a DOWN, a job timer) is
  this session's: its group hands it the ones it claims.
  """
  @impl Valimc.Player.Host
  def claims?(session, {:job_timeout, kind, ref}),
    do: match?(%{ref: ^ref}, Jobs.get(session.jobs, kind))

  def claims?(session, {:DOWN, ref, :process, _, _}), do: owns_ref?(session, ref)
  def claims?(session, {ref, _}) when is_reference(ref), do: owns_ref?(session, ref)
  def claims?(_session, _message), do: false

  defp owns_ref?(session, ref) do
    Map.has_key?(session.jobs.refs, ref) or Map.has_key?(session.pose_sources, ref)
  end

  @doc "A session moves to another group only without a job: no reply follows it."
  @impl Valimc.Player.Host
  def movable?(session), do: session.jobs.active == %{}

  @doc "A session that moved here watches the groups its pose was sampled from."
  @impl Valimc.Player.Host
  def adopted(%{pose_sources: sources} = session) when sources == %{}, do: session

  def adopted(session),
    do:
      Valimc.Player.Movement.monitor_pose_sources(
        %{session | pose_sources: %{}},
        Map.values(session.pose_sources)
      )

  @doc """
  A session ends: its view and jobs are released and the cursor and grid
  drop (vanilla's `removed` of the open menu for a player who disconnected).
  Returns the state its last frame saves (`Valimc.Player.Host`).
  """
  @impl Valimc.Player.Host
  def terminate(state) do
    # A sleeper leaving frees its bed (`ServerPlayer.disconnect`).
    state =
      if state.phase == :play,
        do: Valimc.Player.Sleep.stop(state, true, teleport: false),
        else: state

    # Its vehicle goes with it, unless another player rides it (VMC-046a4).
    state = Valimc.Player.Riding.quit(state)
    Menus.retire_container_view(state)
    # A merchant trading with the player stops (VMC-044b2).
    Valimc.Player.Merchant.stop(state)
    Jobs.cancel_all(state.jobs)

    if state.phase == :play do
      Valimc.Player.Maps.leave(state)
      Statistics.award(state.player.uuid, :leave_game)
      %{state | mining: nil} |> return_items() |> Statistics.settle()
    else
      state
    end
  end

  defp return_items(state) do
    with :alive <- state.life_stage,
         {:ok, inventory, stacks} <- Inventory.disconnect(state.inventory),
         {:ok, state} <- Items.drop(state, inventory, stacks) do
      state
    else
      _ -> state
    end
  end

  # `/save-all` (VMC-010b): the player's file as soon as its frames are durable.
  def info(:save_player_now, %{storage: %Valimc.Player.Storage{} = storage} = state),
    do: {:noreply, %{state | storage: Valimc.Player.Storage.request_checkpoint(storage)}}

  def info(:save_player_now, state), do: {:noreply, state}

  # An entity's melee hit on this player (VMC-037n, `Player.Hurt`).
  def info({:hurt, hit}, %{phase: :play} = state),
    do: guard(state, fn -> {:noreply, Valimc.Player.Hurt.struck(state, hit)} end)

  # A parrot of the section `key` sits down on this player (VMC-043h).
  def info({:perch, key, uuid}, %{phase: :play} = state),
    do: guard(state, fn -> {:noreply, Valimc.Player.Shoulders.land(state, key, uuid)} end)

  # So many who ride nothing share this player's place (VMC-097i).
  def info({:crammed, afoot}, %{phase: :play} = state),
    do: guard(state, fn -> {:noreply, Vitals.apply_cramming(state, afoot)} end)

  # What this player's own hit on another did (VMC-037r).
  def info({:struck, blow, outcome}, %{phase: :play} = state),
    do: guard(state, fn -> {:noreply, Valimc.Player.Attack.landed(state, blow, outcome)} end)

  def info({:boss_packet, packet}, %{phase: :play} = state) do
    Valimc.Protocol.Codec.send_packets(state, [packet])
    {:noreply, state}
  end

  # A raid's victory makes this player a Hero of the Village (VMC-044e1),
  # in the raid's dimension only (VMC-044e2).
  # What this player did in another group's sections (VMC-052a).
  def info({:statistics, changes}, state),
    do: {:noreply, Statistics.apply_changes(state, changes)}

  # What happened to it there (VMC-052c).
  def info({:advancements, events}, state),
    do: {:noreply, Advancements.apply_events(state, events)}

  def info({:raid_hero, dimension, amplifier}, %{phase: :play} = state) do
    {id, rung} = Valimc.World.Raids.hero_effect(amplifier)

    if state.player.game_mode.current == :spectator or state.player.dimension != dimension or
         state.life_stage != :alive do
      {:noreply, state}
    else
      Statistics.award(state.player.uuid, :raid_win)
      Advancements.trigger(state.player.uuid, :hero_of_the_village)

      case Valimc.Player.Vitals.apply_effect(state, id, rung) do
        {:ok, _, state} -> {:noreply, state}
        _ -> {:noreply, state}
      end
    end
  end

  def info({:dragon_contact, hit, push, wing}, %{phase: :play} = state),
    do:
      guard(state, fn -> {:noreply, Valimc.Player.Hurt.dragon_contact(state, hit, push, wing)} end)

  # What the player's projectiles and others' bring back (VMC-037o).
  def info({:ender_pearl, landing}, %{phase: :play} = state),
    do: guard(state, fn -> {:noreply, Valimc.Player.Projectiles.pearl(state, landing)} end)

  def info({:pearl, uuid, where}, %{phase: :play} = state),
    do: {:noreply, Valimc.Player.Pearls.report(state, uuid, where)}

  def info({:splash, actions, template}, %{phase: :play} = state),
    do:
      guard(state, fn ->
        {:noreply, Valimc.Player.Projectiles.splash(state, actions, template)}
      end)

  # What an enchantment of an item of `by` does to the player (VMC-008c4).
  def info({:enchanted, action, by}, %{phase: :play, life_stage: :alive} = state),
    do: guard(state, fn -> {:noreply, Valimc.Player.Enchantments.act(state, action, by)} end)

  # A conduit's power and a geyser's push (VMC-045d).
  def info({:soaked, actions}, %{phase: :play} = state),
    do: guard(state, fn -> {:noreply, Valimc.Player.Projectiles.soaked(state, actions)} end)

  def info(:geyser, %{phase: :play} = state),
    do: {:noreply, update_in(state.player.motion, &Valimc.Player.Motion.cushioned/1)}

  # A firework rocket that pushed the player went off (VMC-046e).
  def info({:rocket_burst, uuid}, %{phase: :play} = state),
    do: {:noreply, Valimc.Player.Gliding.burst(state, uuid)}

  def info(:arrow_hit_player, %{phase: :play} = state),
    do: {:noreply, Valimc.Player.Projectiles.arrow_hit(state)}

  def info({:fought, ref}, %{phase: :play} = state),
    do: {:noreply, Valimc.Player.Fights.dealt(state, ref)}

  # Cancelling geometry retires its reference; a result already in this mailbox
  # must never become a new player input or crash a healthy connection.
  def info({ref, _}, state) when is_reference(ref), do: {:noreply, state}

  def info({:DOWN, ref, :process, _, _}, state), do: {:noreply, forget_pose_source(state, ref)}

  # The player's part of its group's tick (`Valimc.Player.Host.tick/1`), after
  # the world's, as vanilla ticks its connections after its levels.
  def info(:tick, %{phase: :play, simulation_clock: %TickClock{} = clock} = state) do
    guard(state, fn ->
      state =
        if state.player_ticks == :manual do
          state
        else
          {next, late} = TickClock.step(clock, System.monotonic_time(:millisecond))
          player_tick(state, next, late)
        end

      {:noreply, movement_tick(state)}
    end)
  end

  def info(:tick, state), do: {:noreply, state}

  # A tick by hand (tests): each token runs once.
  def info(
        {:player_tick, token},
        %{phase: :play, simulation_clock: %TickClock{} = clock} = state
      ) do
    guard(state, fn ->
      case TickClock.advance(clock, token, System.monotonic_time(:millisecond)) do
        {:ok, next, late, _delay} -> {:noreply, player_tick(state, next, late)}
        {:early, next, _delay} -> {:noreply, %{state | simulation_clock: next}}
        :stale -> {:noreply, state}
      end
    end)
  end

  def info({:player_tick, _}, state), do: {:noreply, state}

  def info(:publish_movement, %{phase: :play} = state),
    do: guard(state, fn -> {:noreply, movement_tick(state)} end)

  def info(:publish_movement, state), do: {:noreply, state}

  # The session entered play at its group (`Valimc.Net.Link`): a cursor
  # or grid left from a lost connection returns, and a death continues.
  def info(:entered, state),
    do:
      guard(state, fn ->
        state =
          case Inventory.disconnect(state.inventory) do
            {:ok, _, []} ->
              state

            {:ok, inventory, stacks} ->
              case Items.drop(state, inventory, stacks) do
                {:ok, state} -> CreativeInventory.resync_inventory(state)
                :error -> state
              end

            _ ->
              state
          end

        # A player saved asleep gets up (`readAdditionalSaveData`, VMC-040a).
        state = Valimc.Player.Sleep.stop(state, true)
        {:noreply, Vitals.continue_life(state)}
      end)

  # Play input from the connection (`Valimc.Net.Link`), applied in arrival
  # order between the group's ticks, as vanilla's server thread runs queued
  # packet tasks between ticks. The time they take is the player's to spend:
  # see `info({:input_mark, _}, _)`.
  def info({:inputs, inputs}, state),
    do: run_inputs(state, Inputs.take(state.input_queue, inputs))

  # What was left of those after one that did something to others: anything
  # the client sent since comes after it.
  def info({:inputs_left, inputs}, state), do: run_inputs(state, inputs)

  # The connection sends no more input than fits its window until this mark
  # returns (`Valimc.Net.Link`, VMC-057a). A player whose input has used up
  # its share of the group's time waits for its next ticks.
  def info({:input_mark, mark}, state) do
    if state.input_spent < @input_share,
      do: send(state.connection, {:input_mark, mark, Latency.now()})

    {:noreply, %{state | input_held: if(state.input_spent < @input_share, do: nil, else: mark)}}
  end

  # A clicked sign's command (VMC-051a).
  def info({:sign_command, position, command}, %{phase: :play} = state),
    do: {:noreply, Valimc.Session.Commands.command(state, {:sign, position, command})}

  # An unresolved book opened or put on a lectern (VMC-051b).
  def info({:resolve_book, hand}, %{phase: :play} = state),
    do: guard(state, fn -> {:noreply, Valimc.Session.Books.open(state, hand)} end)

  def info({:resolve_lectern_book, position, book}, %{phase: :play} = state),
    do: guard(state, fn -> {:noreply, Valimc.Session.Books.lectern(state, position, book)} end)

  # Region events of a dimension the player no longer is in are stale (VMC-026b);
  # those of its own dimension apply as they are.
  def info({:event, {:in_dimension, dimension, event}}, state) do
    if dimension == Valimc.World.Dimension.current(),
      do:
        guard(state, fn ->
          {:noreply, Events.session(state, event)}
        end),
      else: {:noreply, state}
  end

  # An untagged region event is the overworld's, stale for a player elsewhere.
  def info({:event, event}, state) do
    if is_tuple(event) and elem(event, 0) in @region_events and
         Valimc.World.Dimension.current() != :overworld,
       do: {:noreply, state},
       else:
         guard(state, fn ->
           {:noreply, Events.session(state, event)}
         end)
  end

  # Enough players slept through the night (VMC-040a): the environment
  # owner woke this one.
  def info({:sleep, :woken}, %{phase: :play} = state),
    do:
      guard(state, fn ->
        {:noreply, Valimc.Player.Sleep.stop(state, false, notify: false)}
      end)

  # An explosion near the player (VMC-050a), from its group.
  def info({:explosion, explosion, count}, state),
    do: {:noreply, Valimc.Player.Explosions.hit(state, explosion, count)}

  # An explosion's push of what the player steers, from its group.
  def info({:mount_pushed, mount, impulse}, state),
    do: {:noreply, Valimc.Player.Explosions.mount_pushed(state, mount, impulse)}

  # A mace's smash beside the player (VMC-037q), from its group.
  def info({:smash, smash}, state),
    do: {:noreply, Valimc.Player.Explosions.smash(state, smash)}

  # Its vehicle (VMC-046a2): where it sits, each tick, and losing it.
  def info({:ride, ride}, %{phase: :play} = state),
    do: guard(state, fn -> {:noreply, Valimc.Player.Riding.follow(state, ride)} end)

  # A dispenser's armour (VMC-097i).
  def info({:dressed, stack}, %{phase: :play} = state),
    do: guard(state, fn -> {:noreply, Valimc.Player.Wearing.dress(state, stack)} end)

  def info({:stranded, left}, %{phase: :play} = state),
    do: guard(state, fn -> {:noreply, Valimc.Player.Riding.stranded(state, left)} end)

  # The mob it rides became another (VMC-046f2).
  def info({:remount, from, onto}, %{phase: :play} = state),
    do: guard(state, fn -> {:noreply, Valimc.Player.Riding.remount(state, from, onto)} end)

  # Its minecart landed after a fall (VMC-046b2).
  def info({:vehicle_landed, fall}, %{phase: :play} = state),
    do: guard(state, fn -> {:noreply, Valimc.Player.Riding.landed(state, fall)} end)

  # Its vehicle's portal found where it leads (VMC-046a4).
  def info({:vehicle_travel, travel}, %{phase: :play} = state),
    do: guard(state, fn -> {:noreply, Valimc.Player.Riding.travel(state, travel)} end)

  # Moving blocks' pushes near the player (VMC-048b), from its group.
  def info({:piston_pushes, pushes}, state),
    do: {:noreply, Valimc.Player.Pistons.push(state, pushes)}

  def info({:shulker_push, area, delta}, state),
    do: {:noreply, Valimc.Player.Displacement.push(state, area, delta)}

  # An anvil or a stalactite landing (VMC-050a2), from its group.
  def info({:falling_block, box, amount, source}, state),
    do: {:noreply, Valimc.Player.Explosions.falling_block(state, box, amount, source)}

  # Snow grown under the player (VMC-039d), from its group.
  def info({:raised, slabs}, state),
    do: {:noreply, Valimc.Player.Trampling.raise(state, slabs)}

  def info(message, state) do
    Logger.warning("Connection ignored unexpected message: #{inspect(message, limit: 8)}")
    {:noreply, state}
  end

  defp run_inputs(state, inputs) do
    started = System.monotonic_time(:microsecond)

    with {:noreply, state} <- inputs(state, inputs) do
      spent = System.monotonic_time(:microsecond) - started
      {:noreply, %{state | input_spent: min(state.input_spent + spent, @input_debt)}}
    end
  end

  # A packet that ends the session leaves what those before it did. What one
  # did to players acts before the next is read.
  defp inputs(state, []), do: {:noreply, state}

  defp inputs(state, [{id, payload} | rest]) do
    with {:noreply, state} <-
           guard(state, fn -> {:noreply, Valimc.Session.Play.handle(state, id, payload)} end) do
      if rest != [] and
           Valimc.Player.Host.after_effects(state.player.uuid, {:inputs_left, rest}) == :ok,
         do: {:noreply, state},
         else: inputs(state, rest)
    end
  end

  defp release_input(%{input_spent: 0} = state), do: state

  defp release_input(state) do
    state = %{state | input_spent: max(state.input_spent - @input_share, 0)}

    if state.input_held && state.input_spent < @input_share do
      send(state.connection, {:input_mark, state.input_held, Latency.now()})
      %{state | input_held: nil}
    else
      state
    end
  end

  defp player_tick(state, next, late) do
    Metrics.add(:player_ticks)
    if late > 0, do: Metrics.add(:player_tick_lateness_ms, late)

    living = Valimc.Living.tick(state.player.living, state.life_stage == :alive)
    ended = state.player.living.health.death_ticks < 20 and living.health.death_ticks == 20
    player = %{state.player | living: living}
    # The death animation's end removes the body (`tickDeath`): its effects act.
    if ended, do: Vitals.death_effects(%{state | player: player})

    state = %{
      state
      | player: player,
        simulation_clock: next,
        simulation_due: true,
        air_policy: Valimc.Living.Air.policy(player.living.effects),
        # Base-step damage precedes expiry; retain only its relevant level
        # while bounded geometry samples coalesce to the latest admitted tick.
        environment_effects: Map.take(player.living.effects, [@resistance])
    }

    idle!(state)

    state
    |> Vitals.tick_burning()
    |> Vitals.tick_effects()
    |> Vitals.apply_void_damage()
    |> Vitals.apply_wall_damage()
    |> ItemUse.tick_item_use()
    |> Valimc.Player.Attack.tick()
    |> Valimc.Player.Impulse.tick()
    |> Valimc.Player.Cooldowns.tick()
    |> Valimc.Player.Enchantments.tick()
    |> Vitals.tick_food()
    |> Vitals.reset_effect_fall()
    |> Valimc.Player.Omens.tick()
    |> Valimc.Player.Warnings.tick()
    |> Valimc.Player.Noise.tick()
    |> Mining.tick_mining()
    |> Menus.check_table_menu()
    |> Valimc.Player.Sleep.tick()
    |> Valimc.Player.Shoulders.tick()
    |> Valimc.Player.Lodged.tick()
    |> Vitals.continue_life()
    |> Valimc.Player.Riding.tick()
    |> Valimc.Player.Floating.tick()
    |> Valimc.Player.Pearls.tick()
    |> Valimc.Player.Camera.tick()
    |> Valimc.Player.Portals.tick()
    |> Valimc.Player.Travel.tick()
    |> Statistics.tick()
    |> Advancements.tick()
    |> Valimc.Player.Scores.tick()
    |> Valimc.Player.Maps.tick()
    |> Valimc.Player.Compasses.tick()
    |> Movement.sample_pose()
  end

  # What follows the player's movement each tick: input and equipment, the
  # pose, its own flags, and the items and orbs it touches.
  defp movement_tick(state) do
    state = release_input(state)

    # What stands around it changed: its pose is sampled again.
    state =
      if Valimc.World.Changes.beside?(state.player.x, state.player.z),
        do: %{state | pose_generation: state.pose_generation + 1},
        else: state

    state =
      Movement.update_player_input(
        ItemUse.publish_equipment(state),
        Input.tick(state.player.input)
      )
      |> Movement.sample_pose()

    state =
      if state.player_flags_view != Valimc.Player.Packets.shared_flags(state.player) do
        send_packets(state, [Valimc.Player.Packets.player_flags(state.player)])
        %{state | player_flags_view: Valimc.Player.Packets.shared_flags(state.player)}
      else
        state
      end

    # Its own effect swirls, which it sees from behind.
    particles = Valimc.Living.Effects.particles(state.player.living.effects)

    state =
      if state.effect_particles_view != particles do
        send_packets(state, [Valimc.Player.Packets.player_effect_particles(state.player)])
        %{state | effect_particles_view: particles}
      else
        state
      end

    state |> touch() |> Valimc.Player.Waypoint.tick()
  end

  @doc "A group the pose was sampled from went down: the pose is sampled again."
  def forget_pose_source(state, ref) do
    if Map.has_key?(state.pose_sources, ref) do
      %{
        state
        | pose_sources: Map.delete(state.pose_sources, ref),
          pose_generation: state.pose_generation + 1,
          pose_checked: nil
      }
    else
      state
    end
  end

  # VMC-010c: a player idle longer than `idle_timeout` minutes is kicked.
  defp idle!(state) do
    idle = Valimc.World.Settings.get(:idle_timeout)

    if idle > 0 and System.monotonic_time(:millisecond) - state.last_action > idle * 60_000,
      do:
        reject(
          state,
          Valimc.Text.encode(Valimc.Text.translatable("multiplayer.disconnect.idling"))
        )
  end

  # The items, arrows and orbs within reach of a pickup.
  defp touch(state) do
    case World.touches(state.player.dimension, touched_chunks(state.player)) do
      views when views == %{} ->
        state

      views ->
        state
        |> Items.pickup(views)
        |> Valimc.Player.Projectiles.pickup(views)
        |> Items.collect_experience(views)
    end
  end

  # The chunks of what its box, a block wider, may touch: a player is 0.6 wide
  # and such an entity half a block at most. What it rides may be larger.
  defp touched_chunks(%{vehicle: %{}, x: x, z: z}),
    do: Grid.chunk_keys(x - 16, z - 16, x + 16, z + 16)

  defp touched_chunks(%{x: x, z: z} = player) do
    reach = 1.5 + Valimc.Living.PlayerBody.scale(player) / 2
    Grid.chunk_keys(x - reach, z - reach, x + reach, z + reach)
  end
end
