defmodule Valimc.World.Region do
  alias Valimc.Data.{Grid, ProfileWork}
  use GenServer

  @moduledoc """
  A group process (VMC-077j): the owner of a connected set of 8 × 8 sections
  of one dimension, each a `Valimc.World.RegionData` with its own blocks,
  entities, log stream and published table. The section stays the unit of
  storage, generation and light; the group is the unit of ownership, time and
  durability:

  - **Routing.** Callers hold `{pid, epoch}` per section (`World.owner/1`,
    the Directory's row). A call or message names its section by that epoch,
    by a chunk or position of it, or by key, and the group runs it on that
    section's state.
  - **Time.** One tick runs every section, in key order, with one tick number
    (`Valimc.World.GameTick`, the world clock's game time), so groups that
    merge need no offsets.
  - **Locality.** Block rules run across the group's sections (each section
    hands its siblings' stores to the engine) and stop only at the group's
    edge; a run's changes in a sibling apply before the group's next cut.
  - **Durability.** The group cuts every section's changes at once and sends
    them as one record of the write-ahead log (`Log.commit_group/4`): a
    change that spans sections is durable whole or not at all.
  - **Transfer.** One protocol moves sections and players (VMC-077y, see
    `transfer/4`): adopt once every frame sent is durable, held, release.
    A section keeps its epoch; its store, table and route go to the target.
  - **Strays.** What names a section the group does not hold goes on by the
    Directory's route (`elsewhere/3`); only the regionizer retires groups.

  A section is admitted into a group of its own; the regionizer merges and
  splits groups. A group that crashes takes its sections down; each is
  admitted again from its log.
  """

  # Erlang loses messages otherwise (docs/architecture.md, Processes that wait).
  @compile :no_recv_opt
  alias Valimc.Native

  alias Valimc.World.{
    BlockBatch,
    BlockRules,
    Blocks,
    Footsteps,
    GameEvents,
    Hearts,
    GameTick,
    GroupHeap,
    LoadTurns,
    Listening,
    MobTurns,
    Outbox,
    Raids,
    RegionData,
    RegionStorage,
    Scoreboard,
    Spawning,
    TickClock,
    TickPipeline,
    TickedBlocks,
    Trials,
    Vaults
  }

  alias Valimc.World.Section.{Fleet, Rules}
  alias Valimc.Entity.{NativeMobs, Store, Tracking}
  alias Valimc.Storage.Log
  alias Valimc.Player.Host

  # The commit timer cuts every section once in this many (`handle_info(:commit, _)`).
  @sweep_commits 2
  # Cutting frames takes at most one part in so many of a group's time: a group whose
  # commits take long cuts them less often than every `commit_ms`.
  @commit_share 20

  # A group starts with its first section, by key `{dimension, sx, sz}`, or empty.
  def start_link({:empty, dimension}),
    do: GenServer.start_link(__MODULE__, {:empty, dimension})

  def start_link({{_, _, _} = section, token}),
    do:
      GenServer.start_link(__MODULE__, {section, token},
        name: {:via, Registry, {Valimc.RegionRegistry, section}}
      )

  def child_spec({section, token}),
    do: %{
      id: {__MODULE__, section},
      start: {__MODULE__, :start_link, [{section, token}]},
      restart: :temporary,
      shutdown: 20_000
    }

  @doc """
  Hand `keys` (all of `source`'s sections by default) to the group `target`,
  with the players standing in them, at `source`'s next tick boundary once
  their frames are durable: `{:ok, moved}`, the keys it still held and
  handed over (one it no longer holds unloaded after it was named), or
  `{:error, reason}`. Only the regionizer moves sections.
  """
  def hand_over(source, target, keys \\ :all) when is_pid(source) and is_pid(target),
    do: GenServer.call(source, {:hand_over, target, keys}, 30_000)

  @doc """
  Move `keys` (`{sx, sz}`) of group `pid` of `dimension` into a new group:
  `{:ok, new_pid, moved}`, or `{:ok, nil, []}` when `pid` holds none of them
  any more (the new group then stops at once).
  """
  def split(pid, dimension, keys) when is_pid(pid) and is_list(keys) do
    with {:ok, target} <-
           DynamicSupervisor.start_child(
             Valimc.RegionSupervisor,
             %{
               id: make_ref(),
               start: {__MODULE__, :start_link, [{:empty, dimension}]},
               restart: :temporary,
               shutdown: 20_000
             }
           ) do
      case safe_hand_over(pid, target, keys) do
        {:ok, [_ | _] = moved} ->
          {:ok, target, moved}

        other ->
          DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, target)
          with {:ok, []} <- other, do: {:ok, nil, []}
      end
    end
  end

  defp safe_hand_over(source, target, keys) do
    hand_over(source, target, keys)
  catch
    :exit, reason -> {:error, {:hand_over, reason}}
  end

  @doc """
  A call to a group. Inside one of this group's session callbacks
  (`Valimc.Player.Host`) a call to the group itself runs inline, as a plain
  call inside the owner.
  """
  def call(pid, message, timeout) when pid == self() do
    case Valimc.Player.Host.inline(&inline_call(&1, message)) do
      {:ok, reply} -> reply
      :none -> GenServer.call(pid, message, timeout)
    end
  end

  # A group that stopped before it read the call (it retired after its
  # sections moved) never ran it: it goes to the route of the epoch it names.
  def call(pid, message, timeout) do
    GenServer.call(pid, message, timeout)
  catch
    :exit, {reason, _} = exit when reason in [:noproc, :normal] ->
      epoch = if is_tuple(message) and tuple_size(message) >= 2, do: elem(message, 1)

      case Valimc.World.Directory.epoch_owner(epoch) do
        owner when is_pid(owner) and owner != pid -> GenServer.call(owner, message, timeout)
        _ -> exit(exit)
      end
  end

  @doc "The keys of the sections group `pid` owns."
  def sections(pid), do: call(pid, :sections, budget(pid, 5000))

  def flush(pid), do: call(pid, :flush, budget(pid, 15_000))

  @doc """
  The calling process holds a `type` ticket (`Valimc.World.Tickets`) over
  `chunks` of section `key`; an empty list withdraws it. Asynchronous; a
  later call of the same type replaces it. A `holder` other than a process
  (`Valimc.World.Hold`) takes timed types only.
  """
  def ticket(owner, key, type, chunks, holder \\ self())

  def ticket({pid, _epoch}, key, type, chunks, holder),
    do: ticket(pid, key, type, chunks, holder)

  def ticket(pid, key, type, chunks, holder) when is_pid(pid) do
    send(pid, {:ticket, key, holder, type, chunks})
    :ok
  end

  @doc """
  Nobody wants section `key` of the group `pid`, loaded to checkpoint what the
  log holds of it: it unloads as soon as it is idle, unless a ticket comes.
  """
  def unwanted(pid, key) when is_pid(pid) do
    send(pid, {:unwanted, key})
    :ok
  end

  @doc """
  Several tickets of the caller for sections of the group `pid`, as one
  message: `[{key, type, chunks}]` (a view's tickets per group).
  """
  def tickets(pid, entries) when is_pid(pid) and is_list(entries) do
    send(pid, {:tickets, self(), entries})
    :ok
  end

  # Owner call budgets (and the deadlines requests carry) scale with
  # `owner_call_scale`: 1 in play; tests on a loaded host raise it, and pin it back to
  # 1 for an owner whose timeout they exercise (VMC-073).
  defp budget(pid, ms), do: ms * Valimc.config(:owner_call_scale, pid)

  @doc """
  `:ok` once `chunks` of the owner's region are generated (VMC-075), waiting at
  most `timeout` ms; `{:error, reason}` otherwise.
  """
  def await_chunks({pid, _epoch}, chunks, timeout) do
    call(pid, {:await_chunks, chunks}, max(timeout, 0))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:chunk_generating)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  `Raids.createOrExtendRaid` at block `pos` with a Raid Omen of `amplifier`
  (VMC-044e1; a player's omen comes through `raid_omen_here/4` or
  `apply_raid_omen/2`): the group's raid there,
  or a new one, absorbs the omen and its record joins its centre's section
  in the group's next frame. `{:ok, record}`, `:none` with the `raids` rule
  off, or `{:error, :elsewhere}` when the centre's section is not this
  group's.
  """
  def raid_omen({pid, _epoch}, pos, amplifier),
    do: call(pid, {:raid_omen, pos, amplifier}, budget(pid, 1000))

  @doc """
  A Raid Omen delivered from another group (VMC-044e2): `request` (`%{source,
  sequence, dimension, position, amplifier, spectator}`) is classified
  against the omen receipts of the section that holds its position
  (`Valimc.World.Raids.classify_omen/2`); a new one is applied
  (`createOrExtendRaid`) and its receipt recorded in the same frame. The
  reply, `{:ok, :applied | :rejected}`, comes once that frame is durable;
  a duplicate is answered from its receipt the same way.
  """
  def apply_raid_omen({pid, epoch}, request),
    do: call(pid, {:raid_omen_in, epoch, request}, budget(pid, 6000))

  @doc """
  A Raid Omen that acts in this group (VMC-044e2), on the group's state
  inside one of its session callbacks (`Valimc.Player.Host.inline/1`):
  `{result, state}`, `result` as `raid_omen/3`'s, or `:elsewhere` when block
  `pos` of `dimension` is not in one of this group's sections. The raid
  goes to its centre's section, or to the position's when the centre's is
  not the group's.
  """
  def raid_omen_here(state, dimension, {x, _, z} = pos, amplifier) do
    key = Grid.region_key(Grid.chunk_key(x, z))

    if state.dimension == dimension and Map.has_key?(state.sections, key),
      do: place_raid_omen(state, pos, amplifier, key),
      else: {:elsewhere, state}
  end

  @doc "Run `ticks` region ticks now, in order (deterministic tests; `:manual` owners)."
  def step({pid, _epoch}, ticks \\ 1),
    do: call(pid, {:step, ticks}, budget(pid, 10_000))

  @doc """
  The live preserved block entity at `position` (`%{type: id, nbt: binary}`,
  an end gateway's exit for one, VMC-026b4), or nil.
  """
  def block_entity({pid, epoch}, position) when is_pid(pid) and is_reference(epoch) do
    call(pid, {:block_entity, epoch, position}, 1000)
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_query_timeout)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  The item a pick of the block at `position` gives, with the block's data when
  `data` (VMC-005d): `{:ok, stack}`, or `{:ok, nil}` for a block without one.
  """
  def picked_block({pid, epoch}, position, data)
      when is_pid(pid) and is_reference(epoch) and is_boolean(data) do
    call(pid, {:picked_block, epoch, position, data}, 1000)
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_query_timeout)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  The full compounds of the block entities at `positions` (VMC-053q1,
  `Valimc.World.Section.BlockData.whole/2`): `{:ok, %{position => tag}}`,
  without the positions that have none.
  """
  def block_data({pid, epoch}, positions)
      when is_pid(pid) and is_reference(epoch) and is_list(positions) do
    call(pid, {:block_data, epoch, positions}, budget(pid, 1000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_query_timeout)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc "Loads the block entity at `position` from `compound` (`Section.BlockData.replace/3`)."
  def put_block_data({pid, epoch}, position, {:compound, _} = compound)
      when is_pid(pid) and is_reference(epoch) do
    call(pid, {:put_block_data, epoch, position, compound}, budget(pid, 1000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_entity_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  Add or replace preserved block entities (`position => {type_id, nbt}`, each
  of the type its block creates); they join the owner's next frame.
  """
  def put_block_entities({pid, epoch}, entries)
      when is_pid(pid) and is_reference(epoch) and is_map(entries) do
    call(pid, {:put_block_entities, epoch, entries}, 7000)
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_entity_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc "Read one owner-local block revision; this observation does not authorize later mutations."
  def observe_blocks(owner, positions, expected_revision \\ :any)

  def observe_blocks({pid, epoch}, positions, expected_revision)
      when is_pid(pid) and is_reference(epoch) do
    if Valimc.World.Section.valid_block_query?(positions, expected_revision) do
      call(
        pid,
        {:observe_blocks, epoch, positions, expected_revision},
        budget(pid, 250)
      )
    else
      {:error, :invalid_block_query}
    end
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_query_timeout)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  def observe_blocks(_, _, _), do: {:error, :invalid_block_query}

  @doc "A chunk's current light image (VMC-022c), for diagnostics and tests."
  def light_image({pid, epoch}, chunk) when is_pid(pid) and is_reference(epoch),
    do: call(pid, {:light_image, epoch, chunk}, budget(pid, 1000))

  @doc "`/fillbiome` in this region's `chunks` (VMC-053j4): `{:ok, changed_cells}`."
  def fill_biomes({pid, epoch}, chunks, box, biome, filter)
      when is_pid(pid) and is_reference(epoch) do
    call(pid, {:fill_biomes, epoch, chunks, box, biome, filter}, budget(pid, 2000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:biome_fill_timeout)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc "Column images of this region's `chunks` for `/place` (VMC-053)."
  def column_images({pid, epoch}, chunks) when is_pid(pid) and is_reference(epoch) do
    call(pid, {:column_images, epoch, chunks}, budget(pid, 2000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:column_query_timeout)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc "Retire only the specified connection's current view in this owner incarnation."
  def unsubscribe_container({pid, epoch}, connection, ref)
      when is_pid(pid) and is_reference(epoch) and is_pid(connection) and is_reference(ref) do
    pid = Valimc.World.Directory.epoch_owner(epoch) || pid
    # Who closes it is heard doing so once the section gets to it (VMC-051e).
    send(pid, {:resource, epoch, {:container_unsubscribe, connection, ref, GameEvents.actor()}})
    :ok
  end

  @doc "The states of a box of this region, x fastest (`Valimc.World.BoxEdit`)."
  def read_box({pid, epoch}, min, max) when is_pid(pid) and is_reference(epoch) do
    call(pid, {:read_box, epoch, min, max}, budget(pid, 1000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_query_timeout)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  What an explosion finds in the block entities at `positions`: `{:ok,
  position => entry}` with a container's entry or `%{}`, without the positions
  whose blocks stay. `frees_bees` lets the bees out of the hives among them.
  """
  def blown_contents({pid, epoch}, positions, frees_bees) when is_pid(pid) do
    call(pid, {:blown_contents, epoch, positions, frees_bees}, budget(pid, 2000))
  catch
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  A wind charge's burst reaches the blocks at `positions` of this owner
  (VMC-043m5, `onExplosionHit`): `:ok` or `{:error, reason}`.
  """
  def gust({pid, epoch}, positions) when is_pid(pid) do
    call(pid, {:gust, epoch, positions}, budget(pid, 2000))
  catch
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc "Check and lock a box edit's part in this owner (`Valimc.World.BoxEdit`)."
  def prepare_box(
        {pid, epoch},
        token,
        edits,
        expected,
        entries,
        entities \\ [],
        spill \\ false,
        data \\ {%{}, %{}, false}
      )
      when is_pid(pid) do
    call(
      pid,
      {:prepare_box, epoch, token, edits, expected, entries, entities, spill, data},
      budget(pid, 2000)
    )
  catch
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  Commit a prepared box edit part (`:retry` while a write is in flight):
  `{:ok, positions}`, those whose block entity its data changed.
  """
  def commit_box({pid, epoch}, token, entries) when is_pid(pid) do
    call(pid, {:commit_box, epoch, token, entries}, budget(pid, 7000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  Run the `steps` of a prepared box edit (`Valimc.World.BlockRules`' `:step`
  and `:settle`) in this owner's group, which ends the prepared parts there:
  `{:ok, keys, results, positions}`, the group's sections, a result for each
  step (0 for one elsewhere) and where this owner's part changed the data of a
  block entity. `:retry`, with nothing changed, while a write is in flight.
  """
  def run_box({pid, epoch}, token, steps) when is_pid(pid) do
    call(pid, {:run_box, epoch, token, steps}, budget(pid, 7000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc "The block entities of a part whose steps ran in another section of its group."
  def load_box({pid, epoch}, edited, data) when is_pid(pid) do
    call(pid, {:load_box, epoch, edited, data}, budget(pid, 7000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc "Release a prepared box edit part."
  def abort_box({pid, epoch}, token) when is_pid(pid) do
    call(pid, {:abort_box, epoch, token}, budget(pid, 1000))
  catch
    :exit, _ -> :ok
  end

  @doc """
  Commit a prepared owner-local block batch if the observation it was planned on
  (`revision`: an observation's section `fence`, or its region revision) is still
  current. Returns the new region revision. No cross-owner atomicity.
  """
  def set_blocks({pid, epoch}, revision, edits)
      when is_pid(pid) and is_reference(epoch) and (is_map(revision) or is_integer(revision)) do
    with {:ok, batch} <- BlockBatch.prepare(edits),
         do: call(pid, {:set_blocks, epoch, revision, batch}, budget(pid, 1000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  def set_blocks(_, _, _), do: {:error, :invalid_block_batch}

  @doc """
  `set_blocks/3` whose block entity blocks at `entity_positions` may be types
  ValiMC does not model: the caller writes their records next
  (`put_block_entities/2`), as `/place` does (VMC-053).
  """
  def set_blocks({pid, epoch}, revision, edits, entity_positions)
      when is_pid(pid) and is_reference(epoch) and is_struct(entity_positions, MapSet) do
    with {:ok, batch} <- BlockBatch.prepare(edits),
         do:
           call(
             pid,
             {:set_blocks, epoch, revision, batch, entity_positions},
             budget(pid, 1000)
           )
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  What placing `item` at `position` writes (VMC-029d), the click's inputs
  `values` (`Valimc.Blocks.Placement.target/3`): `{:ok, [{position, state}]}`
  or `{:error, :refused}` when vanilla places nothing.
  """
  def placement({pid, epoch}, item, values, position)
      when is_pid(pid) and is_reference(epoch) and is_integer(item) and is_list(values) do
    call(pid, {:placement, epoch, item, values, position}, budget(pid, 1000))
  catch
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  Internal placement commit; caller must freshly admit its player and held
  item. `data` is what the item gives one of the placed blocks, `{position,
  compound}` (`Valimc.Blocks.BlockData.compound/4`), or nil.
  """
  def place_block(owner, revision, batch, deadline, data \\ nil)

  def place_block({pid, epoch}, revision, %BlockBatch{} = batch, deadline, data)
      when is_pid(pid) and is_reference(epoch) and (is_map(revision) or is_integer(revision)) and
             is_integer(deadline) and (data == nil or is_map_key(batch.edits, elem(data, 0))) do
    call(pid, {:place_block, epoch, revision, batch, deadline, data}, budget(pid, 1000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  def place_block(_, _, _, _, _), do: {:error, :invalid_placement}

  @doc """
  Place both halves of a bed that lies over a section's line: `writes` as
  `placement/4` gave them for `click`, `{item, values, target}`, at the
  target's section and `revision`. `{:ok, results}` or `{:error, reason}`,
  nothing placed.
  """
  def place_pair({pid, epoch}, revision, click, writes, deadline)
      when is_pid(pid) and is_reference(epoch) and is_list(writes) do
    call(pid, {:place_pair, epoch, revision, click, writes, deadline}, budget(pid, 1000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc "Place an End crystal; the hosted caller admits the player and held stack."
  def place_crystal({pid, epoch}, position, player_boxes),
    do: call(pid, {:place_crystal, epoch, position, player_boxes}, budget(pid, 1000))

  @doc """
  Put a new boat or minecart (`record`, `Store.body_record/3`'s) in the
  world, a boat unless blocks or entities of the group are in its box
  (VMC-046a1): `:ok` or `{:error, reason}`. The hosted caller admits the
  player and held stack.
  """
  def place_vehicle({pid, epoch}, record),
    do: call(pid, {:place_vehicle, epoch, record}, budget(pid, 1000))

  @doc """
  Hang a painting or an item frame (VMC-051c1): `request` is `%{type, cell,
  facing, stack, operator}`. `:ok`, `:consumed` where it does not fit, or
  `{:error, reason}`. The hosted caller admits the player and held stack.
  """
  def hang({pid, epoch}, request), do: call(pid, {:hang, epoch, request}, budget(pid, 1000))

  @doc """
  Put an armour stand in a cell (VMC-051c2): `request` is `%{cell, stack,
  yaw, operator}`. `:ok` or `{:error, reason}`. The hosted caller admits the
  player and held stack.
  """
  def place_stand({pid, epoch}, request),
    do: call(pid, {:place_stand, epoch, request, []}, budget(pid, 1000))

  @doc """
  Lay a cushion (VMC-034r): `request` is `%{cell, position, yaw, stack,
  operator}`. `:ok`, or `{:error, :no_place}` where it cannot lie.
  """
  def lay_cushion({pid, epoch}, request),
    do: call(pid, {:lay_cushion, epoch, request}, budget(pid, 1000))

  @doc "A player's use of `item` on frame `uuid`: `{:ok, taken}`, or `:pass`."
  def use_frame({pid, epoch}, uuid, item),
    do: call(pid, {:use_frame, epoch, uuid, item}, budget(pid, 1000))

  @doc """
  `player`'s attack (`:attack`) or use (`:interaction`) of interaction `uuid`,
  which it remembers: `{:ok, response}`, whether it answers to them.
  """
  def touch_entity({pid, epoch}, uuid, how, player),
    do: call(pid, {:touch_entity, epoch, uuid, how, player}, budget(pid, 1000))

  @doc "The stack the pick button gives of the painting or frame `uuid`: `{:ok, stack}`."
  def picked_entity({pid, epoch}, uuid),
    do: call(pid, {:picked_entity, epoch, uuid}, budget(pid, 1000))

  @doc """
  A player's `action` on the vehicle `uuid` it rides or gets on (VMC-046a2,
  `Valimc.World.Section.Riding.handle/3` lists them and their replies);
  `:gone` too when the owner is not there.
  """
  def ride(owner, uuid, action), do: vehicle(owner, {:ride, uuid, action})

  @doc """
  A player's `action` on the chest of vehicle `uuid` (VMC-046a3,
  `Valimc.World.Section.Cargo.handle/3`); `:gone` for one not here.
  """
  def cargo(owner, uuid, action), do: vehicle(owner, {:cargo, uuid, action})

  defp vehicle(nil, _request), do: :gone

  defp vehicle({pid, epoch}, {kind, uuid, action}) do
    call(pid, {kind, epoch, uuid, action}, budget(pid, 1000))
    |> case do
      {:retry, _} -> :gone
      {:error, _} -> :gone
      reply -> reply
    end
  catch
    :exit, _ -> :gone
  end

  @doc """
  Honeycomb used on the block at `position` (VMC-032c4, `HoneycombItem.useOn`):
  `{:ok, positions}`, the cell waxed and a joined chest's other half, or
  `{:ok, []}` when the block takes no wax.
  """
  def wax({pid, epoch}, position) when is_pid(pid) and is_reference(epoch) do
    call(pid, {:wax, epoch, position}, budget(pid, 1000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  A spawn egg on the spawner at `position` (VMC-043f): its next mob becomes
  `mob`, with the entity data `tags`. `{:error, :missing}` where the block
  is no spawner.
  """
  def set_spawner({pid, epoch}, position, mob, tags) when is_pid(pid) and is_map(tags) do
    call(pid, {:set_spawner, epoch, position, mob, tags}, budget(pid, 1000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  A brush of a player with `luck` on side `face` of the suspicious block at
  `position` (VMC-034t, `Section.Brushing.brush/4`): `{:ok, %{done, table}}`,
  whether it was the last and the loot table it opened, if any.
  """
  def brush({pid, epoch}, position, face, luck) when is_pid(pid) and face in 0..5 do
    call(pid, {:brush, epoch, position, face, luck}, budget(pid, 1000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  The effects chosen in the menu of the beacon at `position` (VMC-045b1), ids
  or nil: `:ok`, `{:error, :invalid_effects}` where its levels do not allow
  them, `{:error, :missing}` where the block is no beacon.
  """
  def set_beacon({pid, epoch}, position, primary, secondary) when is_pid(pid) do
    call(pid, {:set_beacon, epoch, position, primary, secondary}, budget(pid, 1000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  A bottle takes a dragon's breath (VMC-005e): `{:ok, taken?}`, whether a
  cloud of a living dragon met `box` and shrank.
  """
  def breathe({pid, epoch}, box) when is_pid(pid) do
    call(pid, {:breathe, epoch, box}, budget(pid, 1000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  Reel in the fishing hook `uuid` (VMC-034q, `Section.Fishing.reel/3`) of an
  angler at `position` with `luck`: `{:ok, %{wear, items,
  hooked, caught, entity}}`, `:missing` when it is gone, or a retryable error.
  """
  def reel({pid, epoch}, uuid, %{position: _, luck: _} = angler) when is_pid(pid) do
    call(pid, {:reel, epoch, uuid, angler}, budget(pid, 1000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  A player (`uuid`) hit (`:punch`) or stood on (`:step`) the block at
  `position` (VMC-005e): note blocks, redstone ore and dragon eggs react.
  """
  def touch_block({pid, epoch}, position, how, uuid)
      when is_pid(pid) and how in [:punch, :step] do
    call(pid, {:touch, epoch, position, how, uuid}, budget(pid, 1000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  A player's bucket in the owner of `action`'s cell (VMC-031a), run by the
  block rules: `{:empty, position, fluid, retry, secondary}` (`BucketItem.
  emptyContents`) or `{:pickup, position}` (`BucketPickup.pickupBlock`); or
  bone meal, `{:bone_meal, position, face, corals?}` (VMC-039a, VMC-039b).
  `{:ok, result}`: for a bucket emptied 0 (it could not), 1 (placed) or 2
  (evaporated); for a pickup 0 (nothing) or the item's index + 1
  (`Valimc.Blocks.Fluids.pickup_item/1`); for bone meal 0 (not a target), 1
  (used), 2 (used, and the generator grows at the cell: a sapling's tree, a
  grass block's grass and flowers, `Valimc.World.Growth.start/2`) or 3
  (used, and a copy of the block dropped).
  """
  def bucket({pid, epoch}, action) when is_pid(pid) and is_reference(epoch) do
    call(pid, {:bucket, epoch, action}, budget(pid, 1000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  Block edits of a command, a debug stick or a portal in one rule run, each `{:edit, cell, from, to, nil, options}` as
  `Valimc.World.BlockRules` takes it, in the owner's section: `{:ok,
  results}`, 1 per edit that changed its cell, else 0.
  """
  def edit_blocks({pid, epoch}, edits) when is_pid(pid) and is_reference(epoch) do
    call(pid, {:edit_blocks, epoch, edits}, budget(pid, 1000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  Turtle eggs at `cell` crushed by a player (`TurtleEggBlock.destroyEgg`, one
  chance in `odds`, VMC-043e): `:ok` (also when nothing broke).
  """
  def crush_egg({pid, epoch}, cell, odds) when is_pid(pid) and is_reference(epoch) do
    call(pid, {:crush_egg, epoch, cell, odds}, budget(pid, 1000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc "One fresh creative destruction through the owner, including its owned metadata journal."
  def destroy_block({pid, epoch}, revision, position, deadline) do
    call(pid, {:destroy_block, epoch, revision, position, deadline}, budget(pid, 1000))
  catch
    :exit, {:timeout, _} -> Valimc.Data.Error.retry(:block_commit_uncertain)
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  @doc """
  The `block_entity_data` packet of a live imported block entity at `position`
  (`{:ok, packet | nil}`): a refused change resends it after the block, since
  the client dropped the block entity when it predicted the change (VMC-021e1).
  """
  def block_entity_update({pid, epoch}, position) do
    call(pid, {:block_entity_update, epoch, position}, budget(pid, 250))
  catch
    :exit, _ -> {:ok, nil}
  end

  @doc "Send current clicked/adjacent corrections from the same sender as owner block publications."
  def correct_blocks({pid, epoch}, positions, connection) when is_pid(connection) do
    call(pid, {:correct_blocks, epoch, positions, connection}, budget(pid, 250))
  catch
    :exit, _ -> Valimc.Data.Error.retry(:region_unavailable)
  end

  # Scene-only API: these operations never consume a player inventory.
  def create_item({pid, epoch}, stack, position),
    do: call(pid, {:create_item, epoch, stack, position}, budget(pid, 6000))

  def replace_item({pid, epoch, id, revision}, stack),
    do: call(pid, {:replace_item, epoch, id, revision, stack}, budget(pid, 6000))

  def remove_item({pid, epoch, id, revision}),
    do: call(pid, {:remove_item, epoch, id, revision}, budget(pid, 6000))

  @doc """
  A block menu's grant for the player whose connection is `viewer`
  (VMC-077i3, `Valimc.Menus.MenuAccess`): the decision, at once.
  """
  def menu({pid, epoch}, viewer, position, grant),
    do: call(pid, {:menu, epoch, viewer, position, grant}, budget(pid, 1000))

  @doc """
  The sign `sign` a player (by uuid) just placed at `position`: whether its
  editor opens for the player (VMC-051a).
  """
  def sign_placed({pid, epoch}, position, sign, player),
    do: call(pid, {:sign_placed, epoch, position, sign, player}, budget(pid, 1000))

  @doc "A player's text for a side of a sign: whether the owner wrote it."
  def edit_sign({pid, epoch}, position, side, lines, player),
    do: call(pid, {:edit_sign, epoch, position, side, lines, player}, budget(pid, 1000))

  @doc """
  An operator's edit of a command block (VMC-053r2): `{:ok, works?}`, whether
  command blocks work, or `{:ok, nil}` where there is none.
  """
  def edit_command_block({pid, epoch}, position, update),
    do: call(pid, {:command_block, epoch, position, {:edit, update}}, budget(pid, 1000))

  @doc "`{:ok, {state, record} | nil}`: the structure block or jigsaw block at `position` (VMC-054c)."
  def builder_block({pid, epoch}, position),
    do: call(pid, {:builder_blocks, epoch, {:at, position}}, budget(pid, 1000))

  @doc """
  `fields` of the `:structure` or `:jigsaw` block at `position` changed: `{:ok,
  record}`, or `{:ok, nil}` where there is none.
  """
  def edit_builder_block({pid, epoch}, position, kind, fields),
    do: call(pid, {:builder_blocks, epoch, {:edit, position, kind, fields}}, budget(pid, 1000))

  @doc "`{:ok, positions}` of the corner structure blocks named `name` from `min` to `max`."
  def structure_corners({pid, epoch}, min, max, name),
    do: call(pid, {:builder_blocks, epoch, {:corners, min, max, name}}, budget(pid, 1000))

  @doc """
  What the test blocks in `boxes` (`[{key, {min, max}}]`) say: `{:ok, [{key, position, mode,
  triggered?, message}]}` (VMC-053r7), or a retry before the end of `tick` there. Those
  that log may be triggered again after it.
  """
  def test_blocks({pid, epoch}, boxes, tick),
    do: call(pid, {:builder_blocks, epoch, {:tested, boxes, tick}}, budget(pid, 1000))

  @doc "The start block at `position` begins its test: `{:ok, whether there is one}`."
  def start_test({pid, epoch}, position),
    do: call(pid, {:builder_blocks, epoch, {:start, position}}, budget(pid, 1000))

  @doc "The book on a lectern resolved (VMC-051b), while `book` is still the one there."
  def lectern_book({pid, epoch}, position, book, resolved),
    do: call(pid, {:lectern_book, epoch, position, book, resolved}, budget(pid, 1000))

  @doc """
  A click in the container menu at `position` that `viewer`'s view `ref`
  shows (`Valimc.World.ContainerClicks`): `{:ok, inventory, entry, learned}`.
  """
  def container_click({pid, epoch}, viewer, ref, position, actor, click),
    do:
      call(pid, {:container_click, epoch, viewer, ref, position, actor, click}, budget(pid, 1000))

  @doc """
  A survival break of the block at `position` (VMC-029e): `writes` maps each
  cell it changes to `{expected, new}` (the broken cell first among them),
  and `records` are its drops and experience orbs. `breaker` is the player's
  uuid and the tool: a hive's bees turn on them.
  """
  def mine_block({pid, epoch}, position, writes, records, breaker \\ %{uuid: nil, tool: nil})
      when is_map_key(writes, position),
      do: call(pid, {:mine_block, epoch, position, writes, records, breaker}, budget(pid, 1000))

  @doc """
  A player's drop (VMC-077i3): the section adopts the entity `records`, after
  a running item plan if one runs.
  """
  def drop_items({pid, epoch}, records),
    do: call(pid, {:drop_items, epoch, records}, budget(pid, 1000))

  @doc """
  Entities a command makes (VMC-053q2): the section adopts the `records` now,
  or `{:error, {:retry, _}}` while a plan runs.
  """
  def add_entities({pid, epoch}, records),
    do: call(pid, {:add_entities, epoch, records}, budget(pid, 1000))

  @doc """
  A player's pickup: what fits `inventory` of the item `uuid` the player
  (`actor`) touches. `{:ok, inventory, taken}` or `{:error, reason}`.
  """
  def take_item({pid, epoch}, actor, uuid, inventory),
    do: call(pid, {:take_item, epoch, actor, uuid, inventory}, budget(pid, 1000))

  @doc """
  A player's (`actor`) pickup of the stuck arrow `uuid` it touches (VMC-037o):
  `{:ok, inventory}` with it added, or `{:error, reason}`.
  """
  def take_arrow({pid, epoch}, actor, uuid, inventory),
    do: call(pid, {:take_arrow, epoch, actor, uuid, inventory}, budget(pid, 1000))

  @doc """
  The tame parrot `uuid` sits down on its owner's (`actor`) shoulder
  (VMC-043h): `{:ok, record}` with the parrot gone from the section, or
  `{:error, reason}`.
  """
  def take_parrot({pid, epoch}, actor, uuid),
    do: call(pid, {:take_parrot, epoch, actor, uuid}, budget(pid, 1000))

  @doc "A shoulder's parrot stands in the section again: `:ok`, or `{:error, reason}`."
  def release_parrot({pid, epoch}, record),
    do: call(pid, {:release_parrot, epoch, record}, budget(pid, 1000))

  @doc """
  `Projectile.deflect(AIM_DEFLECT)` of projectile `uuid` by a player's attack
  (VMC-037o): it flies along `look`, owned by `owner`. `:ok` or `{:error, reason}`.
  """
  def deflect_projectile({pid, epoch}, uuid, look, owner),
    do: call(pid, {:deflect_projectile, epoch, uuid, look, owner}, budget(pid, 1000))

  @doc "A player's XP pickup: one unit of the orb `uuid` of `value` it touches."
  def take_orb({pid, epoch}, actor, uuid, value),
    do: call(pid, {:take_orb, epoch, actor, uuid, value}, budget(pid, 1000))

  @doc """
  A hit on body `uuid` of a section (VMC-037n): `{:ok, outcome}` (see
  `RegionData.hurt_entity/3`) or `{:error, reason}`.
  """
  def hurt_entity({pid, epoch}, uuid, hit),
    do: call(pid, {:hurt_entity, epoch, uuid, hit}, budget(pid, 1000))

  @doc """
  A shield blocked mob `uuid`'s hit struck from `from` on a player at `at`
  (VMC-044d5, `blockedByItem`: a ravager's stun): `{:ok, push}` with the
  push the player takes (nil for none), or `{:error, reason}`.
  """
  def blocked_by_item({pid, epoch}, uuid, from, at),
    do: call(pid, {:hit_answer, epoch, uuid, {:blocked_by_item, from, at}}, budget(pid, 1000))

  @doc """
  Mob `uuid`'s hit on a player took (VMC-043j1: what its sting does to a
  bee): `{:ok, _}` or `{:error, reason}`.
  """
  def hit_taken({pid, epoch}, uuid),
    do: call(pid, {:hit_answer, epoch, uuid, {:hit_taken}}, budget(pid, 1000))

  @doc "Mob `uuid`'s hit killed a player: it heals by `amount` (a wither's skull)."
  def feed({pid, epoch}, uuid, amount),
    do: call(pid, {:hit_answer, epoch, uuid, {:heal, amount}}, budget(pid, 1000))

  @doc """
  A player's use of an item on the animal `uuid` of a section (VMC-043c,
  `Valimc.Entity.Animals.Interaction`): `{:ok, %{hand, swing, others}}`,
  `:pass`, `:consume` or `:refused` (it would explode, and TNT does not).
  """
  def interact_entity({pid, epoch}, uuid, request),
    do: call(pid, {:interact_entity, epoch, uuid, request}, budget(pid, 1000))

  @doc """
  A player's act the section's mobs react to before they next think
  (VMC-043d): `{:anger, {:player, uuid}, seen}` when it opens or breaks what
  piglins guard (`PiglinAi.angerNearbyPiglins`), `{:died, {:player, uuid},
  block}` when it dies (`tellNeutralMobsThatIDied`). `:ok`; nothing answers.
  """
  def mob_event({pid, epoch}, event) do
    send(pid, {:resource, epoch, {:mob_event, event}})
    :ok
  end

  @doc "A wither killed a player at `at`: it leaves a wither rose (VMC-045b2b)."
  def wither_rose({pid, epoch}, at) do
    send(pid, {:resource, epoch, {:wither_rose, at}})
    :ok
  end

  @doc """
  Player `uuid` is about to break the creaking heart at `position`
  (`Valimc.World.Hearts.blame/2`), known before the break that follows.
  """
  def heart_struck({pid, epoch}, position, uuid),
    do: call(pid, {:heart_struck, epoch, position, uuid}, budget(pid, 1000))

  @doc """
  A player's use of the fence knot `uuid` (VMC-043c3, `Valimc.Entity.Leashes`):
  `{:ok, %{hand, swing, others}}` or `:pass`.
  """
  def interact_knot({pid, epoch}, uuid, request),
    do: call(pid, {:interact_knot, epoch, uuid, request}, budget(pid, 1000))

  @doc "A boat's use as far as leads go (VMC-097b), as `interact_knot/3`."
  def interact_boat({pid, epoch}, uuid, request),
    do: call(pid, {:interact_boat, epoch, uuid, request}, budget(pid, 1000))

  @doc """
  A merchant's trading (VMC-044b2): `:view`, `:stop`, `{:updated, valid}`
  or `{:trade, index, player}`, `{:ok, result}` or `{:error, reason}`.
  """
  def merchant({pid, epoch}, uuid, action),
    do: call(pid, {:merchant, epoch, uuid, action}, budget(pid, 1000))

  @doc "A name tag's `name` (a text component) on the mob `uuid`: `:ok` (VMC-042a)."
  def name_entity({pid, epoch}, uuid, name),
    do: call(pid, {:name_entity, epoch, uuid, name}, budget(pid, 1000))

  @doc """
  The compounds of the entities `uuids` that are here (`/data`, VMC-053q1):
  `{:ok, %{uuid => fields}}`, riders under their vehicle's `Passengers`.
  """
  def entity_data({pid, epoch}, uuids),
    do: call(pid, {:entity_data, epoch, uuids}, budget(pid, 1000))

  @doc "What bolt `uuid` did so far: `{:ok, {blocks it set on fire, whom it struck}}` or `:gone`."
  def lightning({pid, epoch}, uuid),
    do: call(pid, {:lightning, epoch, uuid}, budget(pid, 1000))

  @doc """
  Loads the compound `fields` over entity `uuid` (`Entity.load`), one that
  read back as `old` when it was changed: what the entity itself changed since
  stays. `{:ok, position}`, where it goes to or nil.
  """
  def put_entity_data({pid, epoch}, uuid, old, fields),
    do: call(pid, {:put_entity_data, epoch, uuid, old, fields}, budget(pid, 1000))

  @doc "Whether `chunk` is generated and ticks its entities (`/execute if loaded`): `{:ok, bool}`."
  def ticks_chunk({pid, epoch}, chunk),
    do: call(pid, {:ticks_chunk, epoch, chunk}, budget(pid, 1000))

  @doc "`/tag` (`{:add, tag}`, `{:remove, tag}`) on entities: `{:ok, [changed uuid]}`."
  def tag_entities({pid, epoch}, uuids, action),
    do: call(pid, {:tag_entities, epoch, uuids, action}, budget(pid, 1000))

  @doc """
  A command's `operation` on the slots of `{:block, position}` or `{:entity, uuid}`
  (`Valimc.World.Section.Slots.run/3`): `{:ok, reply}` or `{:error, reason}`.
  """
  def slots({pid, epoch}, target, operation),
    do: call(pid, {:slots, epoch, target, operation}, budget(pid, 1000))

  @doc """
  The item in `slot` of the mob `uuid` as `fun` changes it: `fun.(stack)` is
  `{:ok, stack, reply}`, or what the call answers instead. `{:ok, reply}`.
  """
  def change_entity_slot({pid, epoch}, uuid, slot, fun),
    do: call(pid, {:change_entity_slot, epoch, uuid, slot, fun}, budget(pid, 1000))

  @doc """
  `op` (`t:Valimc.Living.OwnAttributes.op/0`) on attribute `name` of the living mob
  `uuid`: `{:ok, answer}` (nil for a change) or `{:error, reason}`.
  """
  def attribute({pid, epoch}, uuid, name, op),
    do: call(pid, {:attribute, epoch, uuid, name, op}, budget(pid, 1000))

  @doc """
  `/waypoint modify` on the living mob `uuid` (`Valimc.World.Waypoints.change_icon/2`):
  `{:ok, nil}` or `{:error, reason}`.
  """
  def waypoint_icon({pid, epoch}, uuid, change),
    do: call(pid, {:waypoint_icon, epoch, uuid, change}, budget(pid, 1000))

  @doc "The properties loot tables read of the living mob `uuid`: `{:ok, [{name, value}]}`."
  def loot_properties({pid, epoch}, uuid),
    do: call(pid, {:loot_properties, epoch, uuid}, budget(pid, 1000))

  @doc """
  What only the owner of block `cell` knows of it (VMC-053r4b, `LocationPredicate`): `{:ok,
  %{brightness, structures, raids}}`, the names of the structures of which a piece is
  there, among those a region keeps, and the raids centred in its section.
  """
  def place({pid, epoch}, cell), do: call(pid, {:place, epoch, cell}, budget(pid, 1000))

  @doc "Shows `event` (`Valimc.Entity.Body.event_packet/3`) of the mob `uuid`."
  def entity_event({pid, epoch}, uuid, event),
    do: call(pid, {:entity_event, epoch, uuid, event}, budget(pid, 1000))

  @doc """
  The player `uuid` at `position` lets go of the mobs it leads around
  `center` (VMC-043j3).
  """
  def let_go({pid, epoch}, uuid, position, center),
    do: call(pid, {:let_go, epoch, uuid, position, center}, budget(pid, 1000))

  @doc "`/kill` of the entities `uuids` of a section: `{:ok, killed}` (VMC-043a)."
  def kill_entities({pid, epoch}, uuids),
    do: call(pid, {:kill_entities, epoch, uuids}, budget(pid, 1000))

  @doc "The entities `uuids` of its section are gone, without a death: `{:ok, how many}`."
  def discard_entities({pid, epoch}, uuids),
    do: call(pid, {:discard_entities, epoch, uuids}, budget(pid, 1000))

  @doc """
  `/effect` on the mobs `uuids` of a section: `{:add, id, rung}`,
  `{:remove, id}` or `{:clear}`; `{:ok, changed_uuids}`.
  """
  def effect_entities({pid, epoch}, uuids, action),
    do: call(pid, {:effect_entities, epoch, uuids, action}, budget(pid, 1000))

  @doc """
  A teleport of the entity `uuid` of a section to `position` (nil: where it
  is), facing
  `rotation` (`{yaw, pitch}`) or as it faced (nil): `:ok` once it moved or its
  handoff left (VMC-043a).
  """
  def move_entity({pid, epoch}, uuid, position, rotation, kept \\ nil),
    do: call(pid, {:move_entity, epoch, uuid, position, rotation, kept}, budget(pid, 1000))

  @doc "Trusted same-owner pairs; reply follows one durable replacement/removal commit."
  def merge_items({pid, epoch}, pairs),
    do:
      call(
        pid,
        {:merge_items, epoch, pairs, System.monotonic_time(:millisecond) + budget(pid, 250)},
        budget(pid, 6000)
      )

  @doc "Trusted accepted steps; caller must supply fresh geometry and retain the returned fences."
  def advance_items({pid, epoch}, steps),
    do:
      call(
        pid,
        {:advance_items, epoch, steps, System.monotonic_time(:millisecond) + budget(pid, 250)},
        budget(pid, 6000)
      )

  @doc "Trusted accepted ordinary motion; coalesced persistence may roll back motion after a crash."
  def publish_item_motion({pid, epoch}, steps),
    do:
      call(
        pid,
        {:publish_item_motion, epoch, steps,
         System.monotonic_time(:millisecond) + budget(pid, 250)},
        budget(pid, 2000)
      )

  def find_item({pid, epoch}, uuid),
    do: call(pid, {:find_item, epoch, uuid}, budget(pid, 5000))

  @doc "Trusted accepted border steps; success means durable withdrawal, with asynchronous delivery."
  def handoff_items({pid, epoch}, destination, steps),
    do:
      call(
        pid,
        {:handoff_items, epoch, destination, steps,
         System.monotonic_time(:millisecond) + budget(pid, 250)},
        budget(pid, 6000)
      )

  @doc "Internal entity handoff inbox; delivery must follow a durably committed source intent."
  def apply_entity_handoff({pid, epoch}, transfer),
    do: call(pid, {:entity_handoff, epoch, transfer}, budget(pid, 6000))

  ## Group

  @impl true
  def init({:empty, dimension}) do
    Process.flag(:trap_exit, true)
    Outbox.open()
    Valimc.World.Dimension.put(dimension)
    {:ok, new_state(dimension, nil)}
  end

  def init({{dimension, sx, sz}, token}) do
    Process.flag(:trap_exit, true)
    Outbox.open()
    # The group, and everything it routes, works in its sections' dimension.
    Valimc.World.Dimension.put(dimension)
    key = {sx, sz}
    {:ok, new_state(dimension, key), {:continue, {:load, key, token}}}
  end

  defp heap(%{players: players, heap_limit: limit} = state) do
    words = GroupHeap.words(map_size(players), Valimc.config(:region_min_heap_words))

    case GroupHeap.follow(limit, words) do
      ^limit -> state
      limit -> %{state | heap_limit: limit}
    end
  end

  defp new_state(dimension, anchor) do
    %{
      dimension: dimension,
      # What `GroupHeap.follow/2` gave last.
      heap_limit: false,
      sections: %{},
      epochs: %{},
      owners: %{},
      # What the block rules of one section read of the others: key =>
      # %{blocks, absent, busy} (VMC-077j).
      peers: %{},
      # The sections whose stores hold a leash knot (VMC-081j), so a mob
      # tick learns whether its group has any without asking each.
      knotted: MapSet.new(),
      # Those with a vehicle or another body that others stand against.
      fleet: %Fleet{},
      # Those whose stores a plan holds.
      busy: MapSet.new(),
      # Transfers sent, not yet held: ref => %{target, monitor, players}.
      transfers: %{},
      # Transfers waiting until every frame sent is durable (`send_ready/1`).
      outgoing: [],
      retiring: false,
      # Calls for sections elsewhere, relayed (`elsewhere/3`): request => caller.
      relays: :gen_server.reqids_new(),
      # A full collection is due once the sections handed in are adopted.
      collect: false,
      # The key whose log stripe the group commits to.
      route: anchor && {:region, dimension, anchor},
      stripe: nil,
      # Sections changed since the last cut (`commit_frames/2`).
      touched: MapSet.new(),
      tick_clock: nil,
      # `:manual` groups (tests) tick only through `step/2`, numbered on their own.
      manual: false,
      tick_timer: nil,
      # Until when messages go before a due tick (`tick_if_due/1`).
      tick_rest: nil,
      # Ticks the players of a `:manual` group, whose own are stepped.
      players_timer: nil,
      tick_steps: nil,
      commit_timer: nil,
      commit_ms: RegionStorage.commit_ms(),
      commits: 0,
      # Players this group hosts (`Valimc.Player.Host`): uuid => entry.
      players: %{},
      # What `track_players/1` last gave the sections of them.
      player_rows: {nil, nil, nil},
      # How what moves near a listener steps (`Footsteps`, VMC-051e): uuid => strides.
      strides: %{},
      # Players that left, until their file holds their last frame: uuid => storage.
      player_leaving: %{},
      player_routes: %{},
      # Natural spawning's randoms (VMC-042a), nil where it is off.
      spawning: if(Spawning.enabled?(anchor), do: Spawning.new()),
      # What its sections' native mobs read of the group (VMC-081d,
      # `Native.mob_world_set/2`), and what it was last given.
      mob_world: mob_world(),
      mob_world_seen: %{}
    }
  end

  # Mobs read redstone power by the block rules (a sulfur cube, VMC-043m6).
  defp mob_world do
    Valimc.World.BlockRules.native()
    Valimc.Native.mob_world_new()
  end

  # The routing key of this group's section `{sx, sz}`.
  defp section(state, {sx, sz}), do: {state.dimension, sx, sz}

  @impl true
  def handle_continue(message, state),
    do: ProfileWork.callback(:load, fn -> told(owner_continue(message, state)) end)

  defp owner_continue({:load, key, token}, state) do
    started = System.monotonic_time(:microsecond)
    resource = LoadTurns.take(fn -> RegionData.load(state.dimension, key) end)
    resource = Valimc.World.LightHalo.hello(resource)
    Valimc.Data.Metrics.add(:region_loads)

    Valimc.Data.Metrics.add(
      :region_load_microseconds,
      System.monotonic_time(:microsecond) - started
    )

    case Valimc.World.Directory.publish(section(state, key), token, %{
           publication: resource.publication,
           epoch: resource.epoch
         }) do
      :ok ->
        if Valimc.config(:regionizer, key),
          do: Valimc.World.Regionizer.loaded(state.dimension, key, self())

        {:noreply, state |> put_section(key, token, resource) |> start_clock()}

      {:error, reason} ->
        {:stop, reason, put_section(state, key, token, resource)}
    end
  end

  defp put_section(state, key, token, resource) do
    resource = RegionData.shared(resource)

    resource = %{
      resource
      | storage: %{resource.storage | route: state.route || resource.storage.owner}
    }

    %{
      state
      | sections: Map.put(state.sections, key, %{resource: resource, admission: token}),
        peers: peer(state.peers, key, resource),
        touched: MapSet.put(state.touched, key),
        epochs: Map.put(state.epochs, resource.epoch, key),
        owners: Map.put(state.owners, resource.storage.owner, key),
        route: state.route || resource.storage.owner
    }
  end

  defp drop_section(state, key) do
    {%{resource: resource}, sections} = Map.pop(state.sections, key)
    GameEvents.section(key, %{})

    %{
      state
      | sections: sections,
        peers: Map.delete(state.peers, key),
        knotted: MapSet.delete(state.knotted, key),
        fleet: Fleet.mark(state.fleet, key, false),
        busy: MapSet.delete(state.busy, key),
        epochs: Map.delete(state.epochs, resource.epoch),
        owners: Map.delete(state.owners, resource.storage.owner)
    }
  end

  # The group's tick and commit timers start with its first section; its
  # sections continue at the group's tick.
  defp start_clock(%{tick_clock: nil} = state) do
    key = state.sections |> Map.keys() |> Enum.min()
    now = System.monotonic_time(:millisecond)
    manual = Valimc.config(:region_ticks, key) != :timer
    tick = state.sections[key].resource.game_tick
    tick = if manual, do: tick, else: max(GameTick.current(), tick)
    clock = %{TickClock.new(make_ref(), now) | tick: tick}
    timer = if not manual, do: Process.send_after(self(), {:tick, clock.token}, 50)
    commit_ms = Valimc.config(:region_commit_ms, key)
    commit = Process.send_after(self(), :commit, commit_ms)

    %{
      state
      | tick_clock: clock,
        manual: manual,
        tick_timer: timer,
        commit_timer: commit,
        commit_ms: commit_ms
    }
    |> rebase(key)
  end

  defp start_clock(state), do: state

  defp rebase(state, key),
    do:
      put_resource(
        state,
        key,
        RegionData.rebase(state.sections[key].resource, state.tick_clock.tick)
      )

  # A section handed in continues at the group's tick, or the group at the
  # section's when that is later: numbers never go back for a section (its
  # entity frames and scheduled ticks are numbered by them).
  defp catch_up(state, key) do
    tick = state.sections[key].resource.game_tick

    if tick > state.tick_clock.tick do
      state = %{state | tick_clock: %{state.tick_clock | tick: tick}}
      Enum.reduce(Map.keys(state.sections), state, &rebase(&2, &1))
    else
      rebase(state, key)
    end
  end

  # The next tick's number: the world's game tick, never behind the group's.
  defp next_tick(%{manual: true, tick_clock: clock}), do: clock.tick + 1
  defp next_tick(%{tick_clock: clock}), do: max(clock.tick + 1, GameTick.current())

  @impl true
  def handle_call(message, from, state),
    do:
      ProfileWork.callback(call_kind(message), fn ->
        result = owner_call(message, from, state)
        Outbox.flush()
        result
      end)

  @impl true
  def handle_info(message, state) do
    case ProfileWork.callback(info_kind(message), fn -> told(owner_info(message, state)) end) do
      {:noreply, state} -> tick_if_due(state)
      other -> other
    end
  end

  # What a callback sends to connections goes out after it (`Outbox`).
  defp told(result) do
    Outbox.settle()
    result
  end

  # A due tick goes before the messages that wait, as vanilla's server handles
  # packets between ticks: a group with more to do than time falls behind on
  # its players' packets, whose connections then read no more of them, not on
  # its ticks (VMC-057b). After a tick messages get as long as it took, so
  # ticks longer than their interval leave the players half the time.
  defp tick_if_due(%{tick_rest: rest, tick_timer: timer} = state)
       when timer != nil and rest != nil do
    now = System.monotonic_time(:millisecond)

    if now >= rest and now >= state.tick_clock.deadline do
      Outbox.flush()
      tick = {:tick, state.tick_clock.token}
      ProfileWork.callback(:tick, fn -> told(owner_info(tick, state)) end)
    else
      {:noreply, state}
    end
  end

  defp tick_if_due(state), do: {:noreply, state}

  defp call_kind({:host_player, _}), do: :player
  defp call_kind({:player_call, _, _}), do: :player
  defp call_kind({:player_routed, _}), do: :player
  defp call_kind({:player_left, _, _}), do: :player
  defp call_kind(_), do: :call

  defp info_kind({:tick, _}), do: :tick
  defp info_kind(:commit), do: :commit
  defp info_kind({:player, _, _}), do: :player
  defp info_kind({:passed, _, _}), do: :player
  defp info_kind({:player_checkpointed, _, _, _, _}), do: :player
  defp info_kind({:player_closed, _, _}), do: :player
  defp info_kind({:generated, _, _}), do: :generation
  defp info_kind({:generated, _, _, _}), do: :generation
  defp info_kind({:halo, _, _}), do: :light
  defp info_kind({:resource, _, _}), do: :resource
  defp info_kind({:adopt, _, _, _, _}), do: :transfer
  defp info_kind({:held, _}), do: :transfer
  defp info_kind({:refused, _}), do: :transfer
  defp info_kind(:collect), do: :gc
  defp info_kind(_), do: :other

  ## Calls

  defp owner_call({:owner, key}, from, state) do
    case state.sections do
      %{^key => %{resource: resource}} -> {:reply, {:ok, {self(), resource.epoch}}, state}
      _ -> elsewhere(state, {:key, key}, {:call, from, {:owner, key}})
    end
  end

  # A connection's player enters play here (`Valimc.Player.Host`).
  defp owner_call({:host_player, session}, _from, state),
    do: {:reply, :ok, state |> Host.host(session) |> watch_players()}

  defp owner_call({:player_routed, uuid}, from, state) do
    GenServer.reply(from, :ok)
    state |> Host.routed(uuid) |> retire()
  end

  defp owner_call({:player_call, uuid, message}, from, state),
    do: {:noreply, Host.call(state, uuid, message, from)}

  defp owner_call({:player_left, uuid, reason}, from, state),
    do: {:noreply, Host.left(state, uuid, reason, from)}

  defp owner_call(:sections, _from, state),
    do: {:reply, state.sections |> Map.keys() |> Enum.sort(), state}

  defp owner_call({:raid_omen, pos, amplifier}, _from, state) do
    {reply, state} = place_raid_omen(state, pos, amplifier, nil)
    {:reply, reply, state}
  end

  # Deterministic stepping: run `ticks` group ticks now, in order.
  defp owner_call({:step, ticks}, _from, state) when is_integer(ticks) and ticks in 1..1200 do
    state =
      Enum.reduce(1..ticks, state, fn _, acc ->
        clock = %{acc.tick_clock | tick: next_tick(acc)}
        now = System.monotonic_time(:millisecond)
        ProfileWork.tick(fn -> run_tick(%{acc | tick_clock: clock}, clock.tick, now) end)
      end)
      |> heap()

    {:reply, {:ok, state.tick_clock.tick}, commit_frames(state)}
  end

  defp owner_call(:flush, _from, state) do
    state = commit_frames(state, true)

    {state, reply} =
      Enum.reduce(Map.keys(state.sections), {state, :ok}, fn key, {acc, reply} ->
        case section_call(acc, key, :flush, nil) do
          {:reply, acc, :ok} -> {acc, reply}
          {:reply, acc, other} -> {acc, other}
          {_, acc, _} -> {acc, reply}
        end
      end)

    {:reply, reply, state}
  end

  # The reply waits until the sections' frames are durable (`send_ready/1`).
  defp owner_call({:hand_over, target, keys}, from, state) do
    if target == self() or not Process.alive?(target),
      do: {:reply, {:error, :invalid_handoff}, state},
      else: {:noreply, state |> commit_frames(true) |> queue({:sections, from, target, keys})}
  end

  defp owner_call(message, from, state) do
    case target(message, state) do
      {:section, key} -> section_result(section_call(state, key, message, from), from)
      other -> elsewhere(state, other, {:call, from, message})
    end
  end

  # The section a message names: by epoch (most), by chunk, or by key.
  defp target({:chunk, chunk}, state), do: by_key(state, Grid.region_key(chunk))

  defp target({:await_chunks, [chunk | _]}, state),
    do: by_key(state, Grid.region_key(chunk))

  defp target(message, state) when is_tuple(message) and tuple_size(message) >= 2 do
    epoch = elem(message, 1)

    case state.epochs do
      %{^epoch => key} -> {:section, key}
      _ -> {:epoch, epoch}
    end
  end

  defp target(_message, _state), do: :none

  defp by_key(state, key) do
    if Map.has_key?(state.sections, key), do: {:section, key}, else: {:key, key}
  end

  defp section_call(state, key, message, from)
       when is_tuple(message) and elem(message, 0) in [:menu, :container_click] do
    {x, y, z} = position = elem(message, if(elem(message, 0) == :menu, do: 3, else: 4))

    # A chest and the cells its other half may stand in.
    keys =
      [position, {x - 1, y, z}, {x + 1, y, z}, {x, y, z - 1}, {x, y, z + 1}]
      |> Enum.map(fn {x, _, z} -> Grid.region_key(Grid.chunk_key(x, z)) end)

    case Valimc.World.ChestMenus.handle(
           Map.new(Map.take(state.sections, [key | keys]), fn {key, section} ->
             {key, section.resource}
           end),
           key,
           message
         ) do
      {:reply, reply, resources} ->
        next =
          Enum.reduce(resources, state, fn {part, resource}, acc ->
            put_resource(acc, part, resource)
          end)

        {:reply, next, reply}

      :pass ->
        section_data_call(state, key, message, from)
    end
  end

  defp section_call(state, key, {:place_crystal, epoch, position, boxes}, from) do
    # Placement reads the group's authoritative entries inside this callback.
    boxes =
      boxes ++
        for(
          {_key, %{resource: resource}} <- state.sections,
          {_, entry} <- resource.entities.store.entries,
          do: Valimc.World.Explosion.box(entry)
        ) ++ player_boxes(state)

    section_data_call(state, key, {:place_crystal, epoch, position, boxes}, from)
  end

  defp section_call(state, key, {:place_stand, epoch, request, []}, from),
    do:
      section_data_call(
        state,
        key,
        {:place_stand, epoch, request, player_boxes(state)},
        from
      )

  defp section_call(state, key, {:place_vehicle, epoch, record}, from),
    do: section_data_call(state, key, {:place_vehicle, epoch, record, Host.bodies(state)}, from)

  # A Raid Omen from another group (VMC-044e2): applied once per player and
  # sequence, its receipt in the section's frame with the raid; the reply
  # waits for that frame (the group cuts every touched section together).
  defp section_call(state, key, {:raid_omen_in, epoch, request}, from) do
    resource = state.sections[key].resource

    with true <- epoch == resource.epoch,
         {:ok, digest} <- Raids.omen_digest(request, Valimc.World.Section.route_key(resource)) do
      case Raids.classify_omen(resource.omen_receipts, request, digest) do
        :new ->
          {result, state} =
            if request.spectator do
              {:rejected, state}
            else
              case place_raid_omen(state, request.position, request.amplifier, key) do
                {{:ok, raid}, state} ->
                  Raids.triggered(raid, request.source)
                  {:applied, state}

                {_, state} ->
                  {:rejected, state}
              end
            end

          resource = state.sections[key].resource
          receipts = Raids.record_omen(resource.omen_receipts, request, digest, result)
          resource = %{resource | omen_receipts: receipts}
          omen_reply(state, key, resource, from, {:ok, result})

        {:duplicate, result} ->
          omen_reply(state, key, resource, from, {:ok, result})

        {:error, reason} ->
          {:reply, state, {:error, reason}}
      end
    else
      false -> {:reply, state, Valimc.Data.Error.retry(:stale_owner)}
      error -> {:reply, state, error}
    end
  end

  defp section_call(state, key, message, from), do: section_data_call(state, key, message, from)

  # `createOrExtendRaid` at block `pos` (VMC-044e1, e2): the group's raid
  # there, or a new one, absorbs the omen and its record joins its centre's
  # section, else `fallback`'s (nil: `{:error, :elsewhere}`). A raid already
  # kept elsewhere in the group stays where it is.
  defp place_raid_omen(state, pos, amplifier, fallback) do
    resources = Map.values(state.sections) |> Enum.map(& &1.resource)
    raids = for r <- resources, {_, record} <- r.raids, do: record
    {difficulty, _} = Valimc.World.Clock.difficulty()
    world = Raids.world(state.dimension, resources)

    with {:ok, record} <-
           Raids.create_or_extend(world, raids, pos, amplifier, difficulty.level),
         {x, _, z} = record.center,
         center = Grid.region_key(Grid.chunk_key(x, z)),
         key when key != nil <-
           if(Map.has_key?(state.sections, center), do: center, else: fallback) do
      key =
        Enum.find_value(state.sections, key, fn {k, s} ->
          if Map.has_key?(s.resource.raids, record.id), do: k
        end)

      resource = state.sections[key].resource

      state =
        put_resource(state, key, %{resource | raids: Map.put(resource.raids, record.id, record)})

      {{:ok, record}, state}
    else
      :none -> {:none, state}
      _ -> {{:error, :elsewhere}, state}
    end
  end

  defp omen_reply(state, key, resource, from, reply) do
    resource = RegionData.wait_durable(resource, [{:reply, from, reply}])
    {:noreply, put_resource(state, key, resource), nil}
  end

  defp player_boxes(state) do
    for {_, %{session: %{player: player}}} <- state.players,
        player.game_mode.current != :spectator,
        player.living.health.value > 0 do
      {:ok, geometry} =
        Valimc.Living.PlayerBody.geometry(player)

      geometry.box
    end
  end

  defp section_data_call(state, key, message, from) do
    resource = RegionData.settled(enter(state, key), message)
    {kind, resource, rest} = split_result(RegionData.handle_call(message, from, resource))

    {kind, state |> put_resource(key, resource) |> deliver_rules(key), rest}
  end

  defp split_result({:reply, reply, resource}), do: {:reply, resource, reply}
  defp split_result({:noreply, resource}), do: {:noreply, resource, nil}
  defp split_result({:stop, reason, resource}), do: {:stop, resource, reason}

  defp put_resource(state, key, resource) do
    # Peers are a callback-local projection. Retaining them here roots old
    # versions of every sibling store; enter/2 supplies current peers next time.
    resource = %{resource | siblings: %{}}
    %{^key => section} = sections = state.sections
    %{peers: peers, knotted: knotted, fleet: fleet, busy: busy, touched: touched} = state
    store = resource.entities.store
    state = %{state | sections: %{sections | key => %{section | resource: resource}}}

    # Most of this is as it was, and the group's state is wide.
    state
    |> renew(:peers, peers, peer(peers, key, resource))
    |> renew(
      :knotted,
      knotted,
      marked(knotted, key, Store.has_type?(store, "minecraft:leash_knot"))
    )
    |> renew(:fleet, fleet, Fleet.mark(fleet, key, Valimc.World.Section.fleet?(store)))
    |> renew(:busy, busy, marked(busy, key, Valimc.World.Section.planning?(resource)))
    |> renew(:touched, touched, touch(touched, key, section.resource, resource))
  end

  defp renew(state, field, was, now),
    do: if(:erts_debug.same(was, now), do: state, else: Map.put(state, field, now))

  # What was `entered` and came back the very same is as it is.
  defp put_changed(state, key, entered, resource),
    do:
      if(:erts_debug.same(entered, resource), do: state, else: put_resource(state, key, resource))

  # Mostly a section is in the set, or out of it, as it was.
  defp marked(set, key, in?) do
    cond do
      MapSet.member?(set, key) == in? -> set
      in? -> MapSet.put(set, key)
      true -> MapSet.delete(set, key)
    end
  end

  # A section whose storage and stored parts are what they were has nothing
  # for the next cut (VMC-077w): a tick that changed nothing touches nothing.
  defp touch(touched, key, old, new) do
    if old.storage === new.storage and old.scheduled_ticks === new.scheduled_ticks and
         old.entities.store === new.entities.store and old.containers === new.containers and
         old.block_entities === new.block_entities and old.comparators === new.comparators and
         old.arena === new.arena and old.raids === new.raids and
         old.omen_receipts === new.omen_receipts,
       do: touched,
       else: MapSet.put(touched, key)
  end

  # A section's state as its code runs: with what it reads of its siblings
  # and its group's native mob world. All but the siblings it mostly has still.
  defp enter(state, key) do
    %{^key => %{resource: resource}} = state.sections
    %{mob_world: world, knotted: knotted, fleet: fleet, busy: busy} = state

    case resource do
      %{mob_world: ^world, knotted: ^knotted, fleet: ^fleet, busy: ^busy} ->
        %{resource | siblings: state.peers}

      _ ->
        %{
          resource
          | siblings: state.peers,
            mob_world: world,
            knotted: knotted,
            fleet: fleet,
            busy: busy
        }
    end
  end

  defp peer(peers, key, resource) do
    absent = resource.generation.absent
    busy = Valimc.World.Section.planning?(resource)

    # What the block rules read of it besides its cells: its comparators'
    # outputs and its containers (VMC-048a).
    comparators = resource.comparators
    containers = resource.containers
    # The POI tickets its villagers hold (VMC-044a1).
    pois = resource.poi_claims
    entities = resource.entities.store
    arena = resource.arena
    # What its sculk sensors heard and its hearts tell, for the comparators
    # beside them (VMC-051e, VMC-043m4).
    sensors = Valimc.World.Section.Rules.signals(resource)
    # Who has its containers open, for the golems at them (VMC-043m3).
    viewers = resource.container_viewers
    # Its command blocks, which a condition asks (VMC-053r2).
    block_entities = resource.block_entities
    # How full its hives are, for the bees that look for one (VMC-043j2).
    hives = resource.hives.counts

    case peers do
      %{
        ^key => %{
          absent_set: ^absent,
          busy: ^busy,
          comparators: ^comparators,
          containers: ^containers,
          container_viewers: ^viewers,
          block_entities: ^block_entities,
          pois: ^pois,
          entities: ^entities,
          arena: ^arena,
          sensors: ^sensors,
          hives: ^hives
        }
      } ->
        peers

      _ ->
        Map.put(peers, key, %{
          blocks: resource.blocks,
          publication: resource.publication,
          absent_set: absent,
          absent: MapSet.to_list(absent),
          busy: busy,
          comparators: comparators,
          containers: containers,
          container_viewers: viewers,
          block_entities: block_entities,
          pois: pois,
          entities: entities,
          arena: arena,
          sensors: sensors,
          hives: hives,
          arena_spikes: resource.arena_spikes
        })
    end
  end

  # What a section's call did to its siblings (block-rule changes, entities
  # moved, a donor to merge) applies before the group's next cut, so it
  # commits with the call's own changes; what that sends back applies too.
  defp deliver_rules(state, key) do
    case state.sections do
      %{^key => %{resource: %{sibling_effects: [_ | _] = effects} = resource}} ->
        state = put_resource(state, key, %{resource | sibling_effects: []})

        Enum.reduce(effects, state, fn {sibling, effect}, acc ->
          cond do
            sibling == :players ->
              deliver_players(acc, effect)

            Map.has_key?(acc.sections, sibling) ->
              # A section whose own part of the tick is still to come is in the
              # tick already: what the effect schedules there counts from it.
              entered = enter(acc, sibling)
              entered = %{entered | game_tick: max(entered.game_tick, resource.game_tick)}

              acc
              |> put_resource(sibling, RegionData.apply_sibling(entered, effect))
              |> deliver_rules(sibling)

            true ->
              acc
          end
        end)

      _ ->
        state
    end
  end

  # A section's call that concerns the group's players (VMC-050a): an
  # explosion goes to each hosted player of its dimension within 64 blocks,
  # whose session takes its hit and packet (`Valimc.Player.Explosions`); a
  # landing anvil to each of its dimension, whose session checks its box.
  # Where riders' vehicles are, and vehicles they lost (VMC-046a2): to each
  # rider's session, wherever it is hosted; a projectile's hit to the one hit.
  defp deliver_players(state, {:riders, riders}) do
    Enum.reduce(riders, state, fn {uuid, ride}, acc ->
      Host.info(acc, uuid, {:ride, ride})
    end)
  end

  defp deliver_players(state, {:hit, uuid, hit}), do: Host.info(state, uuid, {:hurt, hit})

  defp deliver_players(state, {:vehicle_travel, players, travel}) do
    Enum.reduce(players, state, &Host.info(&2, &1, {:vehicle_travel, travel}))
  end

  defp deliver_players(state, {:mount_pushed, player, mount, impulse}),
    do: Host.info(state, player, {:mount_pushed, mount, impulse})

  defp deliver_players(state, {:remount, player, from, onto}),
    do: Host.info(state, player, {:remount, from, onto})

  defp deliver_players(state, {:dressed, player, stack}),
    do: Host.info(state, player, {:dressed, stack})

  defp deliver_players(state, {:stranded, players, left}) do
    Enum.reduce(players, state, &Host.info(&2, &1, {:stranded, left}))
  end

  defp deliver_players(state, {:vehicle_landed, players, {_block, _distance} = fall}) do
    Enum.reduce(players, state, &Host.info(&2, &1, {:vehicle_landed, fall}))
  end

  defp deliver_players(state, {:falling_block, _box, _amount, _source} = message) do
    Enum.reduce(state.players, state, fn {uuid, %{session: %{player: player}}}, acc ->
      if player.dimension == state.dimension, do: Host.info(acc, uuid, message), else: acc
    end)
  end

  # Snow that grew under players of its dimension (VMC-039d) lifts them.
  defp deliver_players(state, {:raised, _slabs} = message) do
    Enum.reduce(state.players, state, fn {uuid, %{session: %{player: player}}}, acc ->
      if player.dimension == state.dimension, do: Host.info(acc, uuid, message), else: acc
    end)
  end

  # Moving blocks' pushes (VMC-048b) go to each hosted player of their
  # dimension near them, whose session moves its own body as vanilla's
  # server moves a player (its client moves itself alike).
  defp deliver_players(state, {:piston_pushes, dimension, pushes}) do
    Enum.reduce(state.players, state, fn {uuid, %{session: %{player: player}}}, acc ->
      near =
        player.dimension == dimension and
          Enum.any?(pushes, fn {{x, y, z}, _, _, _, landed} ->
            not landed and abs(player.x - x - 0.5) <= 4.0 and abs(player.y - y - 0.5) <= 5.0 and
              abs(player.z - z - 0.5) <= 4.0
          end)

      if near, do: Host.info(acc, uuid, {:piston_pushes, pushes}), else: acc
    end)
  end

  defp deliver_players(state, {:shulker_push, dimension, {x0, y0, z0, x1, y1, z1} = area, delta}) do
    Enum.reduce(state.players, state, fn {uuid, %{session: %{player: p}}}, acc ->
      near =
        p.dimension == dimension and p.x >= x0 - 2 and p.x <= x1 + 2 and
          p.y >= y0 - 3 and p.y <= y1 + 3 and p.z >= z0 - 2 and p.z <= z1 + 2

      if near, do: Host.info(acc, uuid, {:shulker_push, area, delta}), else: acc
    end)
  end

  # A mace's smash knockback (VMC-037q) goes to each hosted player of its
  # dimension near the target, whose session pushes itself.
  defp deliver_players(state, {:smash, %{center: {cx, cy, cz}}} = message) do
    Enum.reduce(state.players, state, fn {uuid, %{session: %{player: player}}}, acc ->
      dx = player.x - cx
      dy = player.y - cy
      dz = player.z - cz

      if player.dimension == state.dimension and dx * dx + dy * dy + dz * dz <= 16.0,
        do: Host.info(acc, uuid, message),
        else: acc
    end)
  end

  defp deliver_players(state, {:explosion, %{center: {cx, cy, cz}}, _} = message) do
    Enum.reduce(state.players, state, fn {uuid, %{session: %{player: player}}}, acc ->
      dx = player.x - cx
      dy = player.y - cy
      dz = player.z - cz

      if player.dimension == state.dimension and dx * dx + dy * dy + dz * dz < 4096.0,
        do: Host.info(acc, uuid, message),
        else: acc
    end)
  end

  defp section_result({:reply, state, reply}, _from), do: {:reply, reply, after_callback(state)}
  defp section_result({:noreply, state, _}, _from), do: {:noreply, after_callback(state)}
  defp section_result({:stop, state, reason}, _from), do: {:stop, reason, state}

  # A session's call to its own group (`call/3`): it runs as the group would
  # run it. A reply the group sends itself at once is taken from the mailbox;
  # one that waits for durability cannot be made inline.
  defp inline_call(state, {:owner, key}) do
    case state.sections do
      %{^key => %{resource: resource}} -> {{:ok, {self(), resource.epoch}}, state}
      _ -> {Valimc.Data.Error.retry(:stale_owner), state}
    end
  end

  defp inline_call(state, message) do
    dimension = Valimc.World.Dimension.put(state.dimension)

    try do
      case target(message, state) do
        {:section, key} ->
          tag = make_ref()

          case section_call(state, key, message, {self(), tag}) do
            {:reply, state, reply} ->
              {reply, after_callback(state)}

            {:noreply, state, _} ->
              receive do
                {^tag, reply} -> {reply, after_callback(state)}
              after
                0 -> raise ArgumentError, "inline owner call waits: #{inspect(elem(message, 0))}"
              end
          end

        _ ->
          {Valimc.Data.Error.retry(:stale_owner), state}
      end
    after
      Valimc.World.Dimension.put(dimension)
    end
  end

  # A message for a section this group does not hold goes on by the
  # Directory's current route; one that has none is answered as for a stale
  # owner. A call is relayed, so this group, which its caller watches, stays
  # until the answer passed through (`relayed/2`).
  defp elsewhere(state, target, message) do
    pid = route_of(state, target)

    case message do
      {:call, from, _} when pid == nil ->
        GenServer.reply(from, Valimc.Data.Error.retry(:stale_owner))
        {:noreply, state}

      {:call, from, call} ->
        relays = :gen_server.reqids_add(:gen_server.send_request(pid, call), from, state.relays)
        {:noreply, %{state | relays: relays}}

      {:info, info} ->
        if pid, do: send(pid, info)
        {:noreply, state}
    end
  end

  defp relayed(state, message) do
    case :gen_server.check_response(message, state.relays, true) do
      {result, from, relays} ->
        retry = Valimc.Data.Error.retry(:region_unavailable)
        GenServer.reply(from, with({:reply, reply} <- result, do: reply, else: (_ -> retry)))
        {:ok, %{state | relays: relays}}

      _ ->
        :none
    end
  end

  defp route_of(state, {:key, {sx, sz}}),
    do: other(Valimc.World.Directory.lookup({state.dimension, sx, sz}))

  defp route_of(_state, {:epoch, epoch}),
    do: other(Valimc.World.Directory.epoch_owner(epoch))

  defp route_of(_state, _), do: nil

  defp other({pid, _, _}), do: other(pid)
  defp other(pid) when is_pid(pid) and pid != self(), do: pid
  defp other(_), do: nil

  ## Messages

  defp owner_info({:player, uuid, message}, state),
    do: {:noreply, Host.info(state, uuid, message)}

  defp owner_info({:passed, from, message}, state),
    do: {:noreply, Host.passed(state, from, message)}

  defp owner_info({:player_checkpointed, uuid, ref, seq, result}, state),
    do: {:noreply, Host.checkpointed(state, uuid, ref, seq, result)}

  defp owner_info({:player_closed, uuid, _result}, state),
    do: state |> Host.closed(uuid) |> retire()

  # A session's job timer or task reply (`Valimc.Player.Jobs`) comes to the
  # group that started it.
  defp owner_info({:job_timeout, _, _} = message, state), do: claim(state, message)
  defp owner_info({ref, _} = message, state) when is_reference(ref), do: claim(state, message)

  # A relayed call's answer (`elsewhere/3`) goes to its caller.
  defp owner_info({[:alias | _], _} = message, state) do
    case relayed(state, message) do
      {:ok, state} -> retire(state)
      :none -> claim(state, message)
    end
  end

  defp owner_info({:tick, token}, %{tick_clock: %{token: token}} = state) do
    now = System.monotonic_time(:millisecond)

    case TickClock.advance(state.tick_clock, token, now) do
      :stale ->
        {:noreply, state}

      {:early, clock, delay} ->
        {:noreply, schedule_tick(state, clock, delay)}

      {:ok, clock, late, delay} ->
        clock = %{clock | tick: next_tick(state)}

        # A frozen game (`/tick freeze`) runs only the steps it is granted.
        case Valimc.World.TickRate.run?(state.tick_steps) do
          {true, steps} ->
            Valimc.Data.Metrics.add(:region_ticks)
            Valimc.Data.Metrics.add(:region_late_milliseconds, late)
            started = System.monotonic_time(:nanosecond)

            result =
              ProfileWork.tick(fn ->
                %{state | tick_clock: clock, tick_steps: steps}
                |> run_tick(clock.tick, now)
                |> tick_players()
                |> lifecycle(delay, now)
              end)

            # Lifecycle includes transfer and commit preparation. A retired or
            # manually stepped owner must not reappear as a stalled tick source.
            case result do
              {:noreply, %{tick_timer: timer}} when not is_nil(timer) ->
                Valimc.World.TickRate.sample(System.monotonic_time(:nanosecond) - started, late)

              _ ->
                Valimc.Data.ProfileTicks.inactive()
            end

            result

          {false, steps} ->
            # Its players tick on, as vanilla's connections do.
            %{state | tick_steps: steps, tick_clock: %{clock | tick: state.tick_clock.tick}}
            |> tick_players()
            |> lifecycle(delay, now)
        end
    end
  end

  defp owner_info({:tick, _}, state), do: {:noreply, state}

  defp owner_info(:tick_players, state),
    do: {:noreply, watch_players(tick_players(%{state | players_timer: nil}))}

  # The commit timer cuts the sections changed since the last cut; once a
  # second every section, for what is due by time alone (item motion, a
  # checkpoint): a timer's cost follows what changed (VMC-077w).
  defp owner_info(:commit, state) do
    started = System.monotonic_time(:millisecond)
    sweep = rem(state.commits, @sweep_commits) == 0

    keys =
      if sweep,
        do: Map.keys(state.sections),
        else: Enum.filter(state.touched, &Map.has_key?(state.sections, &1))

    state =
      Enum.reduce(keys, state, fn key, acc ->
        put_resource(acc, key, RegionData.commit_tick(acc.sections[key].resource))
      end)

    spent = System.monotonic_time(:millisecond) - started
    pause = max(state.commit_ms, spent * (@commit_share - 1))
    timer = Process.send_after(self(), :commit, pause)
    state = %{state | commits: state.commits + 1}
    state = commit_frames(%{state | commit_timer: timer}, :players)
    {:noreply, if(state.players == %{}, do: state, else: Host.checkpoints(state))}
  end

  # A section's worker ended (`Valimc.World.Jobs`): reached like its reports.
  defp owner_info({{:resource, epoch, :job_down}, ref, :process, _, reason}, state),
    do: owner_info({:resource, epoch, {:job_down, ref, reason}}, state)

  defp owner_info({:resource, epoch, message} = info, state) do
    case state.epochs do
      %{^epoch => key} -> section_info(state, key, message)
      _ -> elsewhere(state, {:epoch, epoch}, {:info, info})
    end
  end

  defp owner_info({:ticket, key, holder, type, chunks} = info, state)
       when (is_pid(holder) or is_tuple(holder)) and is_atom(type) and is_list(chunks) do
    if Map.has_key?(state.sections, key),
      do: section_info(state, key, {:ticket, holder, type, chunks}),
      else: elsewhere(state, {:key, key}, {:info, info})
  end

  defp owner_info({:unwanted, key} = info, state) do
    if Map.has_key?(state.sections, key),
      do: section_info(state, key, :unwanted),
      else: elsewhere(state, {:key, key}, {:info, info})
  end

  # A view's tickets for this group's sections in one message: one commit
  # after all of them.
  defp owner_info({:tickets, holder, entries}, state) when is_pid(holder) and is_list(entries) do
    entries
    |> Enum.reduce({:noreply, state}, fn
      {key, type, chunks}, {:noreply, acc} when is_atom(type) and is_list(chunks) ->
        if Map.has_key?(acc.sections, key),
          do: section_apply(acc, key, {:ticket, holder, type, chunks}),
          else: elsewhere(acc, {:key, key}, {:info, {:ticket, key, holder, type, chunks}})

      _, result ->
        result
    end)
    |> case do
      {:noreply, state} -> {:noreply, after_callback(state)}
      stop -> stop
    end
  end

  # A delivery of full chunks from the generation scheduler (VMC-077w): each
  # section installs its chunks in one pass, the column handles its siblings'
  # rings get apply once per sibling, and then the scheduler may send the
  # next delivery. The group's commit timer cuts the columns with everything
  # else of its interval (VMC-081c2). Its credit is the account's it was sent to
  # (`credit`): sections that moved take it along, and their new group
  # acknowledges it once it installed them.
  defp owner_info({:generated, scheduler, deliveries}, state),
    do: owner_info({:generated, scheduler, deliveries, self()}, state)

  defp owner_info({:generated, scheduler, deliveries, credit}, state)
       when is_pid(scheduler) and is_list(deliveries) do
    {state, effects, strays} =
      Enum.reduce(deliveries, {state, [], %{}}, fn {key, epoch, fulls} = delivery,
                                                   {acc, effects, strays} ->
        case acc.epochs do
          %{^epoch => ^key} ->
            message = {:generated, scheduler, fulls}
            {:noreply, resource} = RegionData.handle_info(message, enter(acc, key))
            acc = put_resource(acc, key, %{resource | sibling_effects: []})
            {acc, effects ++ resource.sibling_effects, strays}

          _ ->
            case route_of(acc, {:epoch, epoch}) do
              nil -> {acc, effects, strays}
              pid -> {acc, effects, Map.update(strays, pid, [delivery], &[delivery | &1])}
            end
        end
      end)

    # One group takes the credit on; the others' parts carry none.
    case Enum.to_list(strays) do
      [] ->
        if credit, do: Valimc.Worldgen.Scheduler.delivered(scheduler, credit)

      [{pid, part} | rest] ->
        send(pid, {:generated, scheduler, Enum.reverse(part), credit})
        for {pid, part} <- rest, do: send(pid, {:generated, scheduler, Enum.reverse(part), nil})
    end

    {images, others} =
      Enum.split_with(effects, &match?({_, {:halo, {:images, _, _}}}, &1))

    halos =
      images
      |> Enum.group_by(&elem(&1, 0), fn {_, {:halo, {:images, _, list}}} -> list end)
      |> Enum.map(fn {key, lists} -> {key, {:halo, {:images, nil, Enum.concat(lists)}}} end)

    state =
      Enum.reduce(others ++ halos, state, fn {sibling, effect}, acc ->
        if Map.has_key?(acc.sections, sibling) do
          acc
          |> put_resource(sibling, RegionData.apply_sibling(enter(acc, sibling), effect))
          |> deliver_rules(sibling)
        else
          acc
        end
      end)

    {:noreply, state}
  end

  defp owner_info({:halo, key, payload} = info, state) do
    if Map.has_key?(state.sections, key),
      do: section_info(state, key, {:halo, payload}),
      else: elsewhere(state, {:key, key}, {:info, info})
  end

  # The log (VMC-077f): a record's acknowledgement names each section's or
  # player's frame in it; one commit after all of them. A transfer waiting for
  # frames to be durable is sent with the last one.
  defp owner_info({:storage_durable, acks}, state) when is_list(acks) do
    acks
    |> Enum.reduce({:noreply, state}, fn
      {{:player, uuid}, seq}, {:noreply, acc} ->
        {:noreply, Host.durable(acc, uuid, seq)}

      {owner, seq}, {:noreply, acc} ->
        case acc.owners do
          %{^owner => key} -> section_apply(acc, key, {:storage_durable, seq})
          _ -> {:noreply, acc}
        end

      _, stop ->
        stop
    end)
    |> case do
      {:noreply, state} -> {:noreply, state |> send_ready() |> after_callback()}
      stop -> stop
    end
  end

  defp owner_info({:storage_failed, _owner, _seq, reason}, state),
    do: {:stop, {:storage_failed, reason}, state}

  # The log stripe went down: frames sent may or may not be durable.
  defp owner_info({:DOWN, ref, :process, _, reason}, %{stripe: {_, ref, _}} = state) do
    if sending?(state),
      do: {:stop, {:storage_failed, {:log_down, reason}}, state},
      else: {:noreply, %{state | stripe: nil}}
  end

  # A relayed call's group, or a transfer's target before it held it,
  # stopped: the caller retries; the players resume here.
  defp owner_info({:DOWN, ref, :process, _, _} = info, state) do
    with :none <- relayed(state, info),
         nil <- Enum.find(state.transfers, fn {_, transfer} -> transfer.monitor == ref end) do
      case Host.claim(state, info) do
        {:ok, state} -> retire(state)
        :error -> {:noreply, state}
      end
    else
      {:ok, state} -> retire(state)
      {id, _} -> resume(state, id)
    end
  end

  # What a section watches stopped (`SectionMonitor`). One that moved watches it from there.
  defp owner_info({{:section_down, key}, _, :process, _, _} = info, state) do
    if Map.has_key?(state.sections, key),
      do: section_info(state, key, info),
      else: {:noreply, state}
  end

  # A transfer to this group; players alone only to their section's group.
  defp owner_info({:adopt, ref, from, sections, sessions}, state) do
    if sections == [] and not Enum.all?(sessions, &Host.home?(state, &1)) do
      send(from, {:refused, ref})
      {:noreply, state}
    else
      state = Enum.reduce(sections, %{state | retiring: false}, &adopt/2)
      state = sessions |> Enum.reduce(state, &Host.host(&2, &1)) |> watch_players()
      send(from, {:held, ref})
      state = if sections == [], do: state, else: collect_soon(state)

      {:noreply,
       if(state.tick_timer, do: state, else: schedule_tick(state, state.tick_clock, 50))}
    end
  end

  defp owner_info({:held, ref}, state) when is_map_key(state.transfers, ref) do
    {transfer, transfers} = Map.pop!(state.transfers, ref)
    Process.demonitor(transfer.monitor, [:flush])
    retire(Host.released(%{state | transfers: transfers}, transfer.players))
  end

  defp owner_info({:refused, ref}, state) when is_map_key(state.transfers, ref) do
    Process.demonitor(state.transfers[ref].monitor, [:flush])
    resume(state, ref)
  end

  # The regionizer retires this group: nothing is routed to it any more.
  # The next tick's natural spawns try for a wandering trader here (VMC-097d).
  defp owner_info({:trader_try, at}, %{spawning: %{traders: traders}} = state),
    do: {:noreply, put_in(state.spawning.traders, %{traders | try: at})}

  defp owner_info(:retire, state) do
    if idle?(state), do: {:stop, :normal, state}, else: {:noreply, %{state | retiring: false}}
  end

  # A section's state arrives as one large message; until a full collection
  # moves it out of the young heap, every minor collection copies it again
  # (twice the tick cost measured). One collection after a merge's adopts.
  defp owner_info(:collect, state) do
    :erlang.garbage_collect()
    {:noreply, %{state | collect: false}}
  end

  defp owner_info({:"ETS-TRANSFER", _table, _from, {:section, _key}}, state),
    do: {:noreply, state}

  # Untagged/stale callbacks never select a resource or change its data.
  defp owner_info(_, state), do: {:noreply, state}

  defp claim(state, message) do
    case Host.claim(state, message) do
      {:ok, state} -> {:noreply, state}
      :error -> {:noreply, state}
    end
  end

  defp section_info(state, key, message) do
    case section_apply(state, key, message) do
      {:noreply, state} -> {:noreply, after_callback(state)}
      stop -> stop
    end
  end

  defp section_apply(state, key, message) do
    case RegionData.handle_info(message, enter(state, key)) do
      {:noreply, resource} ->
        {:noreply, state |> put_resource(key, resource) |> deliver_rules(key)}

      {:stop, reason, resource} ->
        {:stop, reason, put_resource(state, key, resource)}
    end
  end

  ## Ticks and lifecycle

  defp run_tick(state, tick, now), do: Rules.ticking(fn -> tick_all(state, tick, now) end)

  defp tick_all(state, tick, now) do
    GameEvents.tick(tick)
    ProfileWork.workload(fn -> work_counts(state) end)
    state = Listening.before(state, listeners())
    state = ProfileWork.phase(:tracking, fn -> track_players(state) end)
    state = sign_editors(state)
    state = native_world(state, tick)
    state = ProfileWork.phase(:raids, fn -> run_raids(state, tick) end)
    state = ProfileWork.phase(:spawning, fn -> spawn_mobs(state, tick) end)

    state =
      if state.dimension == :the_end and Map.has_key?(state.sections, {0, 0}) do
        ProfileWork.phase(:arena, fn ->
          state
          |> put_resource(
            {0, 0},
            RegionData.dragon_arena_tick(enter(state, {0, 0}), Host.boss_players(state))
          )
          |> deliver_rules({0, 0})
        end)
      else
        state
      end

    keys = state.sections |> Map.keys() |> Enum.sort()

    state
    |> blocks(keys, tick)
    |> phases(TickPipeline.before_mobs(), keys, tick, now)
    |> entities(keys, now)
    |> phases(TickPipeline.after_mobs(), keys, tick, now)
    |> forget_gone(keys)
    |> listen(tick)
    |> Host.pass_events()
    |> tap(fn _ -> Scoreboard.Feed.flush() end)
  end

  # The block phase, as vanilla's level orders it: every section's scheduled
  # ticks, then every section's random ticks, then the blocks that look at
  # the sky. Most sections have none of the first and of the last, and most
  # random ticks do nothing: only the sections where they do are entered.
  defp blocks(state, keys, tick) do
    ProfileWork.phase(:blocks, fn ->
      state = %{
        state
        | sections:
            Map.new(state.sections, fn {key, section} ->
              {key, %{section | resource: RegionData.begin_tick(section.resource, tick)}}
            end)
      }

      state =
        Enum.reduce(keys, state, fn key, acc ->
          %{^key => %{resource: resource}} = acc.sections

          if RegionData.blocks_due?(resource, tick, acc.peers),
            do: within(acc, key, &RegionData.block_ticks(&1, tick)),
            else: acc
        end)

      state =
        ProfileWork.phase(:random_ticks, fn ->
          state
          |> random_ticks(keys)
          |> Enum.reduce(state, fn {key, seed}, acc ->
            within(acc, key, &RegionData.random_ticks(&1, seed))
          end)
        end)

      state
      |> sky_blocks(keys, tick, 20, :daylight, &RegionData.daylight_ticks/2)
      |> sky_blocks(
        keys,
        tick,
        Valimc.Blocks.Beacon.period(),
        :beacon,
        &RegionData.beacon_ticks/2
      )
    end)
  end

  defp random_ticks(state, keys) do
    drawing = for key <- keys, do: RegionData.drawing(state.sections[key].resource)

    if Enum.any?(drawing, fn {_, _, _, mask, _} -> mask != 0 end),
      do: BlockRules.random_ticks(drawing, Rules.drawing_input(enter(state, hd(keys)))),
      else: []
  end

  defp sky_blocks(state, _keys, tick, period, _class, _ticks) when rem(tick, period) != 0,
    do: state

  defp sky_blocks(state, keys, _tick, _period, class, ticks) do
    if class == :beacon or Valimc.World.Dimension.facts(state.dimension).sky_light do
      keys
      |> Enum.map(&state.sections[&1].resource.blocks)
      |> Blocks.counted_chunks(class)
      |> then(&Enum.zip(keys, &1))
      |> Enum.reduce(state, fn
        {_, []}, acc -> acc
        {key, chunks}, acc -> within(acc, key, &ticks.(&1, chunks))
      end)
    else
      state
    end
  end

  # The section `key` changed by `change`, and what that did to the others.
  defp within(state, key, change) do
    entered = enter(state, key)
    state |> put_changed(key, entered, change.(entered)) |> deliver_rules(key)
  end

  # The entity phase: each section up to its mobs' turns, the turns of all
  # (`MobTurns`), then each from there.
  defp entities(state, keys, now) do
    keys = Enum.reject(keys, &TickPipeline.idle?(state.sections[&1].resource, :entities))

    {steps, state} =
      ProfileWork.phase(:entities, fn ->
        aged = aged(state, keys)

        Enum.map_reduce(keys, state, fn key, acc ->
          entered = enter(acc, key)
          {resource, step} = RegionData.before_mobs(entered, now, aged[key])
          {{key, step}, acc |> put_changed(key, entered, resource) |> deliver_rules(key)}
        end)
      end)

    # What all sections did is in before any mob looks.
    {calls, state} =
      ProfileWork.phase(:mob_calls, fn ->
        Enum.flat_map_reduce(steps, state, fn
          {key, {:moving, _}}, acc ->
            entered = enter(acc, key)
            {resource, call} = RegionData.mob_turns(entered)
            {if(call, do: [{key, call}], else: []), put_changed(acc, key, entered, resource)}

          _, acc ->
            {[], acc}
        end)
      end)

    did = ProfileWork.phase(:mobs, fn -> MobTurns.run(calls, &GroupHeap.collect/1) end)

    ProfileWork.phase(:entities, fn ->
      steps
      |> Enum.reduce(state, fn
        {_, :idle}, acc -> acc
        {key, step}, acc -> within(acc, key, &RegionData.after_mobs(&1, step, did[key], now))
      end)
      |> contacts(steps)
      |> track(keys)
    end)
  end

  # The mobs' timers of all sections run in one call: what they told, by key.
  defp aged(state, keys) do
    calls = for key <- keys, call = RegionData.ageing(state.sections[key].resource), do: call

    case calls do
      [] ->
        %{}

      [{key, _, _} | _] ->
        %{game_tick: tick} = state.sections[key].resource
        floor = elem(Valimc.World.Dimension.bounds(state.dimension), 0)
        told = NativeMobs.age_all(calls, tick, floor)
        Map.new(calls, fn {key, _, _} -> {key, Map.get(told, key, [])} end)
    end
  end

  # Where every entity is now, its section's or another's.
  defp contacts(state, steps) do
    moved = for {key, step} <- steps, step != :idle, do: key
    first = if moved != [], do: enter(state, hd(moved))
    near = if first, do: Rules.contact_sections(first), else: []

    # Most have nobody who may touch a block.
    for key <- moved, near == :all or MapSet.member?(near, key), reduce: state do
      acc ->
        if Rules.contacting?(first, key, acc.sections[key].resource),
          do: within(acc, key, &RegionData.redstone_contacts/1),
          else: acc
    end
  end

  # What a section tracks and publishes touches nothing another reads. The
  # trackers of all their native mobs run in one call.
  defp track(state, keys) do
    {passes, sections} =
      Enum.flat_map_reduce(keys, state.sections, fn key, sections ->
        %{^key => section} = sections
        {resource, pass} = RegionData.track(section.resource)

        {if(pass, do: [{key, pass}], else: []),
         %{sections | key => %{section | resource: resource}}}
      end)

    followed = Tracking.follow(Enum.map(passes, &elem(&1, 1)))

    sections =
      for {{key, pass}, followed} <- Enum.zip(passes, followed), reduce: sections do
        %{^key => section} = sections ->
          resource = RegionData.tracked(section.resource, pass, followed)
          %{sections | key => %{section | resource: resource}}
      end

    %{state | sections: sections}
  end

  # Each phase takes every section before the next begins, as vanilla's level
  # does. A section it would change nothing in is not entered (VMC-081j: most
  # of a large view simulates nothing).
  defp phases(state, phases, keys, tick, now) do
    Enum.reduce(phases, state, fn phase, state ->
      ProfileWork.phase(phase, fn ->
        Enum.reduce(keys, state, fn key, acc ->
          %{^key => %{resource: resource}} = acc.sections

          if TickPipeline.idle?(resource, phase),
            do: acc,
            else: within(acc, key, &TickPipeline.run(&1, phase, tick, now))
        end)
      end)
    end)
  end

  # What was heard in the tick (VMC-051e), and the sculk that acts on it.
  defp listen(state, tick) do
    ProfileWork.phase(:listening, fn ->
      state = %{state | strides: footsteps(state, tick)}

      held = Map.put(listeners(), :held, TickedBlocks.held(state))

      state
      |> Hearts.tick(held)
      |> Trials.tick(tick, held)
      |> Vaults.tick(tick, held)
      |> Listening.tick(tick, listeners())
    end)
  end

  defp listeners do
    %{
      enter: &enter/2,
      within: &within/3
    }
  end

  defp footsteps(state, tick) do
    if GameEvents.listening?() do
      store = fn key ->
        with %{^key => s} <- state.sections, do: s.resource.entities.store, else: (_ -> nil)
      end

      Footsteps.tick(store, state.strides, state.dimension, tick)
    else
      %{}
    end
  end

  # The scoreboard lets go of the entities that left the world this tick.
  defp forget_gone(state, keys) do
    Enum.reduce(keys, state, fn key, state ->
      case state.sections[key].resource.entities.store do
        %{gone: []} ->
          state

        store ->
          {store, gone} = Store.take_gone(store)
          Enum.each(gone, &Scoreboard.Feed.removed/1)
          put_in(state.sections[key].resource.entities.store, store)
      end
    end)
  end

  # Counts are observations of the pre-tick workload, sampled with the phases.
  # Use the existing chunk index instead of scanning/serializing every body.
  defp work_counts(state) do
    Enum.reduce(
      state.sections,
      %{
        sections: map_size(state.sections),
        loaded_chunks: 0,
        active_chunks: 0,
        loaded_entities: 0,
        active_mobs: 0,
        hosted_players: map_size(state.players),
        # Sections by why they do not unload (VMC-081c1).
        unload: %{}
      },
      fn {_, section}, acc ->
        resource = section.resource
        store = resource.entities.store
        active = resource.tickets.simulated

        mobs = Valimc.Entity.Store.count_in_chunks(store, active, :mob)

        %{
          acc
          | loaded_chunks:
              acc.loaded_chunks + Grid.region_size() * Grid.region_size() -
                MapSet.size(resource.generation.absent),
            active_chunks: acc.active_chunks + MapSet.size(active),
            loaded_entities: acc.loaded_entities + map_size(store.entries),
            active_mobs: acc.active_mobs + mobs,
            unload: Map.update(acc.unload, RegionData.unload_blocker(resource), 1, &(&1 + 1))
        }
      end
    )
  end

  # Natural spawning and despawning (VMC-042a) over the group's sections,
  # before their entities tick, as vanilla's chunk source ticks before them.
  defp spawn_mobs(%{spawning: nil} = state, _tick), do: state
  defp spawn_mobs(state, _tick) when map_size(state.sections) == 0, do: state

  defp spawn_mobs(state, tick) do
    case Host.spawn_players(state) do
      [] ->
        state

      players ->
        resources = Map.new(state.sections, fn {key, s} -> {key, s.resource} end)

        # Every section's inputs stay resident in the group's MobWorld
        # (VMC-081g2); every section's mobs count for the caps.
        group = %{
          world: state.mob_world,
          sections: resources,
          players: players,
          rest: fn -> Host.rest_players(state) end,
          spawning: state.spawning,
          environment: Spawning.environment(state.dimension),
          dimension: state.dimension,
          game_time: tick
        }

        {spawning, plan, carts} = Spawning.plan(group)
        {resources, plan} = RegionData.spawn_packs(resources, plan)
        state = Enum.reduce(carts, state, &spawner_cart/2)

        Enum.reduce(plan, %{state | spawning: spawning}, fn {key, {records, discards, events}},
                                                            acc ->
          if Map.has_key?(acc.sections, key) do
            resource =
              RegionData.spawned(
                %{enter(acc, key) | ai_random: resources[key].ai_random},
                Enum.reverse(records),
                discards
              )

            if events != [],
              do: Valimc.World.Section.publish_level_events(resource, Enum.reverse(events))

            put_resource(acc, key, resource)
          else
            acc
          end
        end)
    end
  end

  # A spawner minecart's countdown (VMC-046b3).
  defp spawner_cart({key, id, delay, restarted}, state) do
    resource = Valimc.World.Section.Carts.counted(enter(state, key), id, delay, restarted)
    put_resource(state, key, resource)
  end

  # The group's raids (VMC-044e1), once a tick after its native mob world
  # takes the tick's level and before natural spawning; vanilla's `Raids`
  # ticks before the chunk source too. Its records go back to their
  # centres' sections, its raiders join theirs as natural spawns do, and
  # what it sends goes to the players by uuid, wherever they are hosted.
  defp run_raids(state, _tick) when map_size(state.sections) == 0, do: state
  defp run_raids(%{mob_world_seen: seen} = state, _tick) when map_size(seen) == 0, do: state

  defp run_raids(state, tick) do
    resources = Map.new(state.sections, fn {key, s} -> {key, s.resource} end)

    group = %{
      sections: resources,
      mob_world: state.mob_world,
      dimension: state.dimension,
      players: fn -> Host.raid_players(state) end,
      seen: state.spawning && Map.get(state.spawning, :seen)
    }

    case Raids.tick(group, tick) do
      nil ->
        state

      %{raids: raids, spawns: spawns, sends: sends, heroes: heroes, seen: seen} ->
        for {player, message} <- sends, do: send(self(), {:player, player, message})
        state = if state.spawning, do: put_in(state.spawning[:seen], seen), else: state

        Enum.reduce(Map.keys(state.sections), state, fn key, acc ->
          kept = Map.get(raids, key, %{})
          records = Map.get(spawns, key, [])
          resource = acc.sections[key].resource

          cond do
            records != [] ->
              resource = RegionData.spawned(enter(acc, key), records, [])
              put_resource(acc, key, %{resource | raids: kept})

            resource.raids === kept or (resource.raids == %{} and kept == %{}) ->
              acc

            true ->
              put_resource(acc, key, %{resource | raids: kept})
          end
        end)
        |> raid_heroes(heroes)
    end
  end

  # Hero of the Village (VMC-044e2) goes to the heroes, wherever they are
  # hosted, once the frame of the raid's victory is durable.
  defp raid_heroes(state, nil), do: state

  defp raid_heroes(state, {key, sends}) do
    key = if Map.has_key?(state.sections, key), do: key, else: hd(Map.keys(state.sections))
    waits = for {player, message} <- sends, do: {:effect, {:player_message, player, message}}
    put_resource(state, key, RegionData.after_durable(state.sections[key].resource, waits))
  end

  # Where a player has a container open: no cat sits on that chest (VMC-043h).
  defp open_containers(state) do
    for {_, %{resource: %{container_viewers: %{positions: positions}}}} <- state.sections,
        {position, {_, count}} <- positions,
        count > 0,
        do: position
  end

  # The group's native mob world (VMC-081d) once a tick, before its sections
  # tick: the level, and the players and sections where they changed. A
  # group without native mobs gives it nothing.
  defp native_world(state, tick) do
    natives =
      for {key, %{resource: resource}} <- state.sections,
          do: {key, resource.blocks.ref, native_ref(resource)}

    if Enum.all?(natives, fn {_, _, native} -> native == nil end) do
      state
    else
      seen = state.mob_world_seen

      sensed =
        case Enum.at(state.sections, 0) do
          {_, %{resource: resource}} -> resource.player_sensed
          nil -> []
        end

      sections = Enum.sort(natives)

      level =
        state.dimension
        |> Valimc.World.Section.Shots.native_level(tick)
        |> Map.merge(owners(state, Map.get(seen, :missed, [])))
        |> Map.put(:ears, Host.ears(state))
        |> Map.put(:open, open_containers(state))

      changes = %{level: level}

      changes =
        if Map.get(seen, :players) === sensed,
          do: changes,
          else:
            Map.put(
              changes,
              :players,
              for(p <- sensed, do: %{p | effects: Enum.to_list(p.effects)})
            )

      changes =
        if Map.get(seen, :sections) == sections,
          do: changes,
          else:
            Map.put(
              changes,
              :sections,
              for({{sx, sz}, region, native} <- sections, do: {sx, sz, region, native})
            )

      changes =
        if Map.has_key?(seen, :loot),
          do: changes,
          else: Map.put(changes, :loot, Valimc.Blocks.Loot.registry())

      # The teams (VMC-052b), when they or the players near changed.
      version = Scoreboard.teams_version()
      players = if version != 0, do: for(p <- sensed, do: p.uuid)
      teams = {version, players}

      changes =
        if Map.get(seen, :teams, {0, nil}) == teams,
          do: changes,
          else: Map.put(changes, :teams, Scoreboard.Allies.native(players || []))

      missed = Valimc.Native.mob_world_set(state.mob_world, changes)
      seen = %{players: sensed, sections: sections, loot: true, teams: teams, missed: missed}
      %{state | mob_world_seen: seen}
    end
  end

  # The owners tame animals miss among the players mobs sense: this group's
  # that are dead or spectate (`away`), and those of `missed` that another
  # group of the dimension hosts (VMC-097c).
  defp owners(state, []), do: %{away: Host.away(state), asked: [], abroad: []}

  defp owners(state, missed) do
    {watching, abroad} =
      Enum.split_with(Valimc.Player.PlayerList.among(missed, state.dimension), fn {_, mode} ->
        mode == :spectator
      end)

    %{
      away: Host.away(state) ++ for({uuid, _} <- watching, do: uuid),
      asked: missed,
      abroad: for({uuid, _} <- abroad, not Map.has_key?(state.players, uuid), do: uuid)
    }
  end

  defp native_ref(%{entities: %{store: %{native: %{ref: ref}}}}), do: ref
  defp native_ref(_resource), do: nil

  # Hosted players' trackers tick first; each section publishes the players
  # standing in it with its entities (VMC-077i4).
  # Open sign editors are few: only sections with one look at the players.
  defp sign_editors(state) do
    for {key, %{resource: %{block_entities: %{editors: editors}} = resource}} <- state.sections,
        editors != %{},
        reduce: state do
      acc -> put_resource(acc, key, Valimc.World.Section.Signs.tick(resource, Host.reach(acc)))
    end
  end

  defp track_players(state) do
    {state, published} = Host.track(state)

    # Rows as they were stay the terms they were: every section compares them.
    {targets, bodies, sensed} = state.player_rows
    targets = kept(targets, Host.targets(state))
    bodies = kept(bodies, Host.bodies(state))
    sensed = kept(sensed, Host.sensed(state))
    state = %{state | player_rows: {targets, bodies, sensed}}

    Enum.reduce(state.sections, state, fn {key, section}, acc ->
      resource = section.resource

      case Map.fetch(published, key) do
        {:ok, players} ->
          put_resource(acc, key, RegionData.players(resource, players, targets, bodies, sensed))

        :error
        when resource.player_views == %{} and resource.player_targets == targets and
               resource.player_bodies == bodies and resource.player_sensed == sensed ->
          acc

        :error ->
          put_resource(
            acc,
            key,
            RegionData.players(resource, {%{}, %{}}, targets, bodies, sensed)
          )
      end
    end)
  end

  defp kept(before, now), do: if(before === now, do: before, else: now)

  # An idle section without tickets unloads (VMC-077e): its route goes first,
  # then it saves what is volatile. Players outside the group's sections move
  # to their section's group; a group left with nothing retires. Each save
  # takes the group's time, so when many sections are due at once (their
  # players all left), those past `region_unload_ms` wait for the next tick.
  defp lifecycle(state, delay, now) do
    ProfileWork.phase(:lifecycle, fn -> tick_lifecycle(state, delay, now) end)
  end

  defp tick_lifecycle(state, delay, now) do
    tick = state.tick_clock.tick

    {state, _until} =
      Enum.reduce(Map.keys(state.sections), {state, nil}, fn key, {acc, until} ->
        case RegionData.lifecycle(acc.sections[key].resource, tick, now) do
          {:ok, resource} ->
            {put_resource(acc, key, resource), until}

          {:unload, resource} ->
            began = System.monotonic_time(:millisecond)
            acc = put_resource(acc, key, resource)

            if until == nil or began < until,
              do: {unload(acc, key), until || began + Valimc.config(:region_unload_ms, key)},
              else: {acc, until}
        end
      end)

    # A section's own save can take the acknowledgement a transfer waits for.
    state = send_ready(state)

    state =
      ProfileWork.phase(:transfers, fn ->
        Enum.reduce(Map.keys(state.players), state, &move_player(&2, &1))
      end)
      |> commit_frames()

    # The next tick is due at the clock's absolute deadline, counted from when
    # this one's work ended, not from when it began.
    remaining = ceil(state.tick_clock.deadline - System.monotonic_time(:millisecond))

    ended = System.monotonic_time(:millisecond)

    %{state | tick_rest: 2 * ended - now}
    |> heap()
    |> schedule_tick(state.tick_clock, max(0, min(delay, remaining)))
    |> retire()
  end

  defp unload(state, key) do
    entry = state.sections[key]
    route = section(state, key)

    case Valimc.World.Directory.retire(route, entry.admission) do
      :ok ->
        Valimc.Data.Metrics.add(:region_unloads)

        # Its raids' bars leave the players they show (VMC-044e2).
        for {player, message} <- Raids.unloaded(entry.resource.raids),
            do: send(self(), {:player, player, message})

        state = commit_frames(state, true)
        RegionData.terminate(:normal, state.sections[key].resource)
        :ets.delete(entry.resource.publication)
        Registry.unregister(Valimc.RegionRegistry, route)
        Valimc.World.Directory.retired(route)

        if Valimc.config(:regionizer, key),
          do: Valimc.World.Regionizer.unloaded(state.dimension, key, self())

        drop_section(state, key)

      {:error, _} ->
        state
    end
  end

  # A group with nothing left asks the regionizer to retire it, once until
  # it adopts again.
  defp idle?(state),
    do:
      state.sections == %{} and state.players == %{} and state.player_leaving == %{} and
        state.player_routes == %{} and
        state.transfers == %{} and state.outgoing == [] and
        :gen_server.reqids_size(state.relays) == 0

  defp retire(state) do
    cond do
      state.retiring or not idle?(state) ->
        {:noreply, state}

      Valimc.World.Regionizer.retire(state.dimension) == :ok ->
        {:noreply, %{state | retiring: true}}

      true ->
        {:stop, :normal, state}
    end
  end

  defp tick_players(state) do
    state =
      if state.players == %{},
        do: state,
        else: ProfileWork.phase(:players, fn -> Host.tick(state) end)

    Valimc.World.Changes.seen()
    state
  end

  # The players of a group whose ticks are stepped by hand tick on a timer.
  defp watch_players(%{manual: true, players_timer: nil, players: players} = state)
       when players != %{},
       do: %{state | players_timer: Process.send_after(self(), :tick_players, 50)}

  defp watch_players(state), do: state

  # A group with sections or players ticks on its timer, unless tests step it.
  defp schedule_tick(state, clock, delay) do
    if state.tick_timer, do: Process.cancel_timer(state.tick_timer)

    timer =
      if not state.manual and (state.sections != %{} or state.players != %{}) do
        Process.send_after(self(), {:tick, clock.token}, delay)
      else
        Valimc.Data.ProfileTicks.inactive()
        nil
      end

    %{state | tick_clock: clock, tick_timer: timer}
  end

  ## Commits

  # Every section's and hosted player's frames from one cut go out as one
  # record: when any has frames to send, the others' changes are cut too, so a
  # callback's changes to the world and to a player are durable together.
  # Frames are prepared at the end of each tick and by the commit timer, not
  # after each callback (VMC-081h): a frame a callback cut (an entity
  # handoff's, a generated chunk's) waits at most until the tick ends, and
  # the reply that waits on it too. A group whose ticks are stepped by hand
  # has no tick end and prepares them after each callback. Only sections
  # changed since the last cut (`touched`) can have any: a cut costs what
  # changed, not the group's size (VMC-077w); the commit timer sweeps every
  # section once a second. `cut` true cuts everything now; `:players` (the
  # commit timer) cuts the players' changes. While a transfer waits for what
  # moves to be durable, nothing more is cut (`send_ready/1`).
  defp after_callback(%{manual: true} = state), do: commit_frames(state)
  defp after_callback(state), do: state

  defp commit_frames(state, cut \\ false),
    do: ProfileWork.phase(:commit_prepare, fn -> prepare_frames(state, cut) end)

  defp prepare_frames(%{outgoing: [_ | _]} = state, _cut), do: state

  defp prepare_frames(state, cut) do
    keys = Enum.filter(state.touched, &Map.has_key?(state.sections, &1))

    pending? =
      cut == true or Enum.any?(keys, &(state.sections[&1].resource.storage.outbox != []))

    state =
      if (pending? or cut == :players) and state.players != %{}, do: Host.cut(state), else: state

    pending? = pending? or Host.pending?(state)

    cond do
      not pending? ->
        state

      true ->
        {frames, state} =
          Enum.reduce(keys, {[], state}, fn key, {frames, acc} ->
            resource = RegionData.cut(acc.sections[key].resource)
            {taken, storage} = RegionStorage.take(resource.storage)
            taken = for frame <- taken, do: {storage.base, frame}
            {[taken | frames], put_resource(acc, key, %{resource | storage: storage})}
          end)

        {players, state} = Host.take(state)
        frames = frames |> Enum.reverse() |> Enum.concat()
        send_frames(%{state | touched: MapSet.new()}, frames ++ players)
    end
  end

  # One record per world folder: one in play; tests give owners their own.
  defp send_frames(state, frames) do
    frames
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.reduce(state, fn {base, frames}, acc ->
      # The stripe watched, unless it went down and its monitor has not said so.
      known =
        case acc.stripe do
          {pid, _, ^base} -> if Process.alive?(pid), do: pid
          _ -> nil
        end

      watch_stripe(acc, base, Log.commit_group(base, acc.route, frames, self(), known))
    end)
  end

  defp watch_stripe(%{stripe: {pid, _, base}} = state, base, pid), do: state

  defp watch_stripe(state, base, pid) do
    with {_, ref, _} <- state.stripe, do: Process.demonitor(ref, [:flush])
    %{state | stripe: {pid, Process.monitor(pid), base}}
  end

  ## Transfers

  @doc false
  # A hosted player standing outside the group's sections moves to its
  # section's group once that exists (`Valimc.Player.Host`).
  def move_player(state, uuid) do
    if player_target(state, uuid) != nil and {:player, uuid} not in state.outgoing,
      do: state |> commit_frames(true) |> queue({:player, uuid}),
      else: state
  end

  defp player_target(state, uuid) do
    with section when section != nil <- Host.destination(state, uuid),
         {:ok, {pid, _}} when pid != self() <- Valimc.World.existing_owner(section),
         do: pid,
         else: (_ -> nil)
  end

  # A transfer is sent once every frame the group sent is durable, so no
  # acknowledgement follows a section or player; until then it sends nothing
  # more, and frames cut meanwhile go along.
  defp queue(state, request), do: send_ready(%{state | outgoing: state.outgoing ++ [request]})

  defp send_ready(%{outgoing: []} = state), do: state

  defp send_ready(state) do
    if sending?(state),
      do: state,
      else: Enum.reduce(state.outgoing, %{state | outgoing: []}, &send_transfer/2)
  end

  # Whether frames the group sent are not yet durable.
  defp sending?(state),
    do:
      Host.sending?(state) or
        Enum.any?(state.sections, fn {_, s} -> RegionStorage.sending?(s.resource.storage) end)

  # Keys the regionizer named from reports behind this group: one unloaded
  # since is not handed over.
  defp send_transfer({:sections, from, target, keys}, state) do
    keys =
      if keys == :all,
        do: Map.keys(state.sections),
        else: Enum.filter(keys, &Map.has_key?(state.sections, &1))

    cond do
      keys == [] ->
        GenServer.reply(from, {:ok, []})
        state

      Process.alive?(target) ->
        riders = if map_size(state.sections) == length(keys), do: :all, else: {:keys, keys}
        Valimc.Data.Metrics.add(:region_handoffs, length(keys))
        state = transfer(state, target, keys, riders)
        # After the adopt: the regionizer's next order comes behind it.
        GenServer.reply(from, {:ok, keys})
        state

      true ->
        GenServer.reply(from, {:error, :invalid_handoff})
        state
    end
  end

  defp send_transfer({:player, uuid}, state) do
    case player_target(state, uuid) do
      nil ->
        state

      pid ->
        Valimc.Data.Metrics.add(:player_handoffs)
        transfer(state, pid, [], {:players, [uuid]})
    end
  end

  # Sections `keys` and players `riders` (`Host.take_players/2`) go to
  # `target` in one message; the players stay the group's until held.
  defp transfer(state, target, keys, riders) do
    sections =
      for key <- keys do
        %{resource: resource, admission: token} = state.sections[key]
        :ok = Native.region_give(resource.blocks.ref, target)
        :ok = NativeMobs.give(resource.entities.store.native, target)
        give_publication(resource.publication, target, key)
        Registry.unregister(Valimc.RegionRegistry, section(state, key))
        {key, token, %{resource | siblings: %{}}}
      end

    {players, state} = Host.take_players(state, riders)

    ref = make_ref()
    sessions = for {_, %{entry: entry}} <- players, do: entry.session
    # What this group sent of them comes before what the target sends.
    Outbox.flush()
    send(target, {:adopt, ref, self(), sections, sessions})

    state =
      Enum.reduce(sections, state, fn {key, token, resource}, acc ->
        :ok =
          Valimc.World.Directory.move(section(acc, key), token, target, %{
            publication: resource.publication,
            epoch: resource.epoch
          })

        drop_section(acc, key)
      end)

    transfer = %{target: target, monitor: Process.monitor(target), players: players}
    %{state | transfers: Map.put(state.transfers, ref, transfer)}
  end

  # A target that died since it was named takes nothing: the section, durable by
  # now, is admitted again from its log (`Directory.move/4`).
  defp give_publication(table, target, key) do
    :ets.give_away(table, target, {:section, key})
  rescue
    error in ArgumentError ->
      if Process.alive?(target), do: reraise(error, __STACKTRACE__)
      :ets.delete(table)
  end

  # A section handed to this group continues at its tick and wants its
  # chunks from here.
  defp adopt({key, token, resource}, state) do
    state = put_section(state, key, token, RegionData.adopted(resource))
    {:ok, _} = Registry.register(Valimc.RegionRegistry, section(state, key), nil)

    if Valimc.config(:regionizer, key),
      do: Valimc.World.Regionizer.adopted(state.dimension, key, self())

    state = if state.tick_clock == nil, do: start_clock(state), else: catch_up(state, key)
    resource = Valimc.World.RegionGeneration.pump(state.sections[key].resource)
    put_resource(state, key, resource)
  end

  # The transfer `ref` failed before it was held: its players are this
  # group's again.
  defp resume(state, ref) do
    {transfer, transfers} = Map.pop!(state.transfers, ref)
    state = Host.resume(%{state | transfers: transfers}, transfer.players)
    state = if state.tick_timer, do: state, else: schedule_tick(state, state.tick_clock, 50)
    state |> commit_frames() |> retire()
  end

  defp collect_soon(%{collect: true} = state), do: state

  defp collect_soon(state) do
    send(self(), :collect)
    %{state | collect: true}
  end

  @impl true
  # A clean stop cuts every section's changes into one record first; each
  # section then saves (VMC-077f). A crash commits nothing more.
  def terminate(reason, state) do
    clean = reason in [:normal, :shutdown] or match?({:shutdown, _}, reason)
    state = %{state | outgoing: []}
    state = if clean, do: Host.stop_all(state, &commit_frames(&1, true)), else: state
    state = if clean and state.sections != %{}, do: commit_frames(state, true), else: state

    # Their checkpoints are written side by side: one after another, those of
    # some hundred sections take longer than a group gets to stop.
    for sections <- Enum.chunk_every(state.sections, 2 * System.schedulers_online()) do
      for {_, section} <- sections, do: RegionData.terminate(reason, section.resource)
      for {_, section} <- sections, do: RegionStorage.written(section.resource.storage)
    end

    Outbox.flush()
  end
end
