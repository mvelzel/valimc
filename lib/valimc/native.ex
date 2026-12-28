defmodule Valimc.Native do
  @moduledoc """
  Rust NIFs from `native/valimc_nif`, compiled into this Mix build's private assets
  (release profile; dev and test skip LTO, see `config/config.exs`). The stubs
  follow the crate's modules: region, light, codec, sys, worldgen, loot, and the
  parity NIFs that only dev, test and bench builds have (the `parity` cargo feature).

  Results: `{:ok, value}`, or `:ok` without one; an expected failure is
  `{:error, atom}`; a broken invariant raises. A region resource is changed only by
  the process that created it (`{:error, :not_owner}` otherwise). Positions travel
  as packed big-endian binaries (`native/valimc_nif/src/region.rs`).

  Scheduling: normal-scheduler NIFs stay under about 1 ms for any input; worldgen
  NIFs are dirty and live callers make them from `Valimc.Worldgen.Pool`, the
  generation jobs through their low-priority background twins (VMC-081c); a NIF
  with a dirty twin is called through `dispatch/3`.
  """

  # Erlang loses messages otherwise (docs/architecture.md, Processes that wait).
  @compile :no_recv_opt
  use Rustler,
    otp_app: :valimc,
    crate: "valimc_nif",
    path: "native/valimc_nif",
    mode: :release,
    skip_compilation?: true

  for path <-
        ["native/Cargo.toml", "native/Cargo.lock"] ++
          Path.wildcard("native/*/Cargo.toml") ++ Path.wildcard("native/*/src/**/*"),
      File.regular?(path) do
    @external_resource path
  end

  # A normal scheduler runs one NIF call for at most about this long.
  @budget_ns 1_000_000

  # NIFs with a dirty twin: worst-case nanoseconds per unit (VMC-077b) and the
  # twin. Disk NBT per input byte (terms included); LZ4 per output byte; block
  # changes per change; block updates (VMC-077m) per
  # change, action or due tick (and per chunk a run's random phase draws in). Neither a light update's cost nor a block update
  # cascade's is bounded by its input: past 64 positions a light update runs
  # dirty, past 500 changes block updates do, and on a normal scheduler Rust
  # stops either at a budget of work and drops it (`{:error, :too_large}`) for
  # the caller to run dirty (VMC-077c).
  @twins %{
    nbt_read: {8, :nbt_read_dirty},
    lz4_decode_stream: {0.5, :lz4_decode_stream_dirty},
    # Per byte of a packet, what a chunk's take.
    zlib_compress: {2, :zlib_compress_dirty},
    set_blocks: {40, :set_blocks_dirty},
    block_updates: {2_000, :block_updates_dirty},
    light_update: {15_625, :light_update_dirty},
    # Per cell an item tick scans (`Physics.Kernel.items/4` estimates them):
    # 110 µs for a scan of 1,024 cells of fences, walls and stairs (VMC-077l).
    physics_items: {120, :physics_items_dirty},
    # An orb tick scans as an item tick does.
    physics_orbs: {120, :physics_orbs_dirty},
    # Per supplied cell a mob ticker's view decodes (oracles and benches;
    # published rows decode nothing), VMC-043e.
    physics_mobs_begin: {100, :physics_mobs_begin_dirty},
    # Per cell one mob's step scans: its move, fluid, footing and contact
    # scans, as an item's (VMC-015i).
    physics_mobs_step: {120, :physics_mobs_step_dirty},
    # A primed TNT or falling block scans as an item does (VMC-050a).
    physics_block_bodies: {120, :physics_block_bodies_dirty},
    # A boat or minecart reads the cells around it several times over
    # (VMC-046a1, VMC-046b2).
    physics_boats: {120, :physics_boats_dirty},
    physics_carts: {120, :physics_carts_dirty},
    # Per cell a projectile tick's ray and fluid scans read (VMC-037o).
    physics_projectiles: {120, :physics_projectiles_dirty},
    # Per cell its fluid, collision and water scans read (VMC-034q).
    physics_hooks: {120, :physics_hooks_dirty},
    # Per simulated chunk: its categories' starts and packs, with the
    # despawn checks over resident inputs (`World.Spawning`, VMC-081g2).
    mob_world_spawn: {2_000, :mob_world_spawn_dirty},
    # Per mob: its tracker and its entry in its chunk's sheet (VMC-100).
    mob_sections_track: {600, :mob_sections_track_dirty},
    # Per node a path search may visit (VMC-041b): its
    # neighbours' path types over the mob's box, each a few block reads; a
    # zombie's search that visits all 560 took at most 0.86 ms.
    path_find: {2_500, :path_find_dirty},
    # Per mob of a section's native tick (VMC-081d): its ageing-free turn
    # (sense, think, kernel step, vitals) and its change report, 4 to 5 µs
    # with a p99 of 10; a villager counts as two (`mob_section_weight/1`,
    # VMC-086). Not sooner: a dirty call costs the tick 50 µs and a core
    # without its caches.
    mob_section_tick: {10_000, :mob_section_tick_dirty},
    # Per record decoded, checked and shown as a row (VMC-086).
    mob_section_insert: {28_000, :mob_section_insert_dirty},
    # Per generated column installed from its handle (VMC-081c2): its light
    # crossing its faces into the known chunks beside it, about 50 µs on the
    # development Mac; a ring chunk sent as an image without light is lit
    # alone first (about twice that).
    put_columns: {200_000, :put_columns_dirty},
    halo_put: {200_000, :halo_put_dirty}
  }

  @doc """
  Call the NIF `name` with `args` on a normal scheduler when its worst-case cost
  for `units` (its unit in `@twins`) fits the budget of about 1 ms, else its
  dirty twin.
  """
  def dispatch(name, units, args) do
    {ns, dirty} = Map.fetch!(@twins, name)
    apply(__MODULE__, if(units * ns > @budget_ns, do: dirty, else: name), args)
  end

  ## Region

  def region_new(_cx, _cz, _size, _layers, _budget), do: :erlang.nif_error(:nif_not_loaded)
  # The ticks players spent near its chunks (VMC-097j).
  def region_inhabited(_region), do: :erlang.nif_error(:nif_not_loaded)
  def region_inhabited_set(_region, _chunks), do: :erlang.nif_error(:nif_not_loaded)
  def region_give(_region, _to), do: :erlang.nif_error(:nif_not_loaded)
  def region_may_hold_portals(_region), do: :erlang.nif_error(:nif_not_loaded)
  def get_blocks(_region, _positions), do: :erlang.nif_error(:nif_not_loaded)
  def read_box(_region, _min, _max), do: :erlang.nif_error(:nif_not_loaded)
  def set_pistons(_region, _kept, _gone), do: :erlang.nif_error(:nif_not_loaded)

  def physics_pistons(_view, _pushes, _bodies, _states, _border, _authoritative \\ true),
    do: :erlang.nif_error(:nif_not_loaded)

  def chunk_pistons(_region, _cx, _cz), do: :erlang.nif_error(:nif_not_loaded)
  def set_blocks(_region, _changes), do: :erlang.nif_error(:nif_not_loaded)
  def set_blocks_dirty(_region, _changes), do: :erlang.nif_error(:nif_not_loaded)

  def encode_chunk(_region, _chunk, _biome, _bits, _biome_bits, _window),
    do: :erlang.nif_error(:nif_not_loaded)

  def chunk_find(_region, _cx, _cz, _states), do: :erlang.nif_error(:nif_not_loaded)
  def touched_chunks(_region), do: :erlang.nif_error(:nif_not_loaded)

  def set_random_ticking(_region, _ticking, _rules, _owner),
    do: :erlang.nif_error(:nif_not_loaded)

  def set_counted_states(_region, _classes), do: :erlang.nif_error(:nif_not_loaded)
  def counted_chunks(_regions, _class), do: :erlang.nif_error(:nif_not_loaded)

  def dump_column(_region, _cx, _cz, _default_biome), do: :erlang.nif_error(:nif_not_loaded)
  def biome_zoom(_zoom_seed, _x, _y, _z), do: :erlang.nif_error(:nif_not_loaded)

  ## Published chunk snapshots (VMC-077p)

  def snapshot_publish(_region, _chunks, _revision), do: :erlang.nif_error(:nif_not_loaded)
  def snapshot_get(_snapshot, _x, _y, _z), do: :erlang.nif_error(:nif_not_loaded)

  def snapshot_blocks(_snapshots, _positions, _outside),
    do: :erlang.nif_error(:nif_not_loaded)

  def snapshot_holds(_snapshots, _low, _high, _states),
    do: :erlang.nif_error(:nif_not_loaded)

  def snapshot_column(_snapshot, _x, _z), do: :erlang.nif_error(:nif_not_loaded)
  def snapshot_biome(_snapshot, _qx, _qy, _qz), do: :erlang.nif_error(:nif_not_loaded)
  def snapshot_find(_snapshot, _states), do: :erlang.nif_error(:nif_not_loaded)
  def snapshot_highest_filled(_snapshot, _below), do: :erlang.nif_error(:nif_not_loaded)
  def snapshot_revisions(_snapshot), do: :erlang.nif_error(:nif_not_loaded)
  def map_draw(_colours, _snapshots, _holder, _markers), do: :erlang.nif_error(:nif_not_loaded)

  def ease(_name, _points, _alpha), do: :erlang.nif_error(:nif_not_loaded)

  def biome_temperature(_temperature, _frozen, _x, _y, _z, _sea_level),
    do: :erlang.nif_error(:nif_not_loaded)

  def region_light(_region, _positions), do: :erlang.nif_error(:nif_not_loaded)

  def region_biome(_region, _zoom_seed, _position, _default_biome),
    do: :erlang.nif_error(:nif_not_loaded)

  def fill_biomes(_region, _chunks, _box, _biome, _filter, _default),
    do: :erlang.nif_error(:nif_not_loaded)

  def encode_biomes(_region, _cx, _cz, _default, _bits, _window),
    do: :erlang.nif_error(:nif_not_loaded)

  def column_image(_region, _cx, _cz), do: :erlang.nif_error(:nif_not_loaded)
  def put_column_image(_region, _cx, _cz, _image), do: :erlang.nif_error(:nif_not_loaded)

  ## Light

  def block_facts_init(_columns), do: :erlang.nif_error(:nif_not_loaded)

  ## Block rules (VMC-077m)

  def rules_new(_facts), do: :erlang.nif_error(:nif_not_loaded)

  def block_updates(_region, _siblings, _rules, _absent, _packed),
    do: :erlang.nif_error(:nif_not_loaded)

  def block_updates_dirty(_region, _siblings, _rules, _absent, _packed),
    do: :erlang.nif_error(:nif_not_loaded)

  def random_ticks(_rules, _sections, _packed), do: :erlang.nif_error(:nif_not_loaded)

  def rules_support_cases(_rules, _updates, _states), do: :erlang.nif_error(:nif_not_loaded)

  def rules_scene(_rules, _floor, _sets), do: :erlang.nif_error(:nif_not_loaded)
  def rules_placement_cases(_rules, _cases), do: :erlang.nif_error(:nif_not_loaded)

  def block_place(_region, _siblings, _rules, _absent, _outputs, _click),
    do: :erlang.nif_error(:nif_not_loaded)

  def fluid_scene(_rules, _cells, _actions, _ticks, _seed, _world),
    do: :erlang.nif_error(:nif_not_loaded)

  def piston_scene(_rules, _cells, _actions, _ticks, _seed),
    do: :erlang.nif_error(:nif_not_loaded)

  def piston_pushes(_cells, _moving, _ticking, _bodies, _states),
    do: :erlang.nif_error(:nif_not_loaded)

  def redstone_scene(_rules, _cells, _script, _ticks, _seed, _tnt),
    do: :erlang.nif_error(:nif_not_loaded)

  def growth_scene(_rules, _cells, _actions, _ticks, _seed, _sky),
    do: :erlang.nif_error(:nif_not_loaded)

  def growth_trees(_rules, _worldgen, _cases), do: :erlang.nif_error(:nif_not_loaded)

  def light_sky(_region, _sky), do: :erlang.nif_error(:nif_not_loaded)
  def light_init(_region, _absent), do: :erlang.nif_error(:nif_not_loaded)
  def light_update(_region, _positions), do: :erlang.nif_error(:nif_not_loaded)
  def light_update_dirty(_region, _positions), do: :erlang.nif_error(:nif_not_loaded)
  def light_image(_region, _cx, _cz, _sections), do: :erlang.nif_error(:nif_not_loaded)
  def light_column_image(_image, _sky), do: :erlang.nif_error(:nif_not_loaded)
  def halo_put(_region, _chunks), do: :erlang.nif_error(:nif_not_loaded)
  def halo_put_dirty(_region, _chunks), do: :erlang.nif_error(:nif_not_loaded)
  def halo_set(_region, _edits), do: :erlang.nif_error(:nif_not_loaded)
  def ring_columns(_region, _chunks), do: :erlang.nif_error(:nif_not_loaded)
  def column_handle(_image), do: :erlang.nif_error(:nif_not_loaded)
  def column_handle_background(_tag, _image, _packet), do: :erlang.nif_error(:nif_not_loaded)
  def carriers_install(_states), do: :erlang.nif_error(:nif_not_loaded)
  def chunk_carriers(_region, _cx, _cz), do: :erlang.nif_error(:nif_not_loaded)
  def chunk_prepared(_region, _cx, _cz, _spec), do: :erlang.nif_error(:nif_not_loaded)
  def put_columns(_region, _handles), do: :erlang.nif_error(:nif_not_loaded)
  def put_columns_dirty(_region, _handles), do: :erlang.nif_error(:nif_not_loaded)

  ## Physics (VMC-077l: items, obstruction, the border; VMC-077l2: players)

  def physics_border_clear(_border, _subject, _body), do: :erlang.nif_error(:nif_not_loaded)

  def physics_obstructs(_state, _position, _context, _bodies),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_items(_view, _items, _border, _world), do: :erlang.nif_error(:nif_not_loaded)
  def physics_orbs(_view, _orbs, _border, _world), do: :erlang.nif_error(:nif_not_loaded)

  def physics_mobs_begin(_view, _mobs, _players, _border, _colliders \\ []),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_mobs_begin_dirty(_view, _mobs, _players, _border, _colliders \\ []),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_mobs_step(_ticker, _index, _mob), do: :erlang.nif_error(:nif_not_loaded)
  def physics_mobs_step_dirty(_ticker, _index, _mob), do: :erlang.nif_error(:nif_not_loaded)

  def physics_mobs_displace(_ticker, _index, _mob, _delta),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_mobs_goal_position(_ticker, _index, _mob),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_displace(_view, _body, _delta, _boxes, _border, _authoritative),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_mobs_collider(_ticker, _index, _position, _box),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_mobs_finish(_ticker), do: :erlang.nif_error(:nif_not_loaded)

  ## Native mobs (VMC-081d)

  def dragon_oracle_flight(_flight, _target, _phase, _wall, _no_ai),
    do: :erlang.nif_error(:nif_not_loaded)

  def dragon_oracle_paths(_scene, _closest, _finds), do: :erlang.nif_error(:nif_not_loaded)
  def dragon_oracle_phases(_phases, _op, _scene), do: :erlang.nif_error(:nif_not_loaded)
  def dragon_oracle_actor(_section, _id, _op, _scene), do: :erlang.nif_error(:nif_not_loaded)

  def mob_record_facts(_facts), do: :erlang.nif_error(:nif_not_loaded)
  def mob_record_roundtrip(_facts, _record), do: :erlang.nif_error(:nif_not_loaded)

  # A section's native mobs (`Valimc.Entity.NativeMobs`).
  def mob_section_install(_facts), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_new(_sx, _sz), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_give(_section, _to), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_info(_section), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_insert(_section, _entries, _written), do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_insert_dirty(_section, _entries, _written),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_weight(_section), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_row(_record), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_fresh(_type), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_fresh_sized(_type, _size, _yaw), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_removed(_section, _id, _griefing), do: :erlang.nif_error(:nif_not_loaded)
  def effect_removal(_ids, _cell, _seed), do: :erlang.nif_error(:nif_not_loaded)
  def effect_infested(_seed, _pitch, _yaw), do: :erlang.nif_error(:nif_not_loaded)
  def mob_finalize(_entries, _randoms), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_types, do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_leashable, do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_leadable(_section, _id), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_properties(_section, _id), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_waypoints(_section), do: :erlang.nif_error(:nif_not_loaded)

  def mob_sections_beside(_sections, _places, _reach),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_records(_section, _ids), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_take(_section, _ids), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_put(_section, _parcel, _id, _hops), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_remove(_section, _ids), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_cut(_section, _full), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_baseline(_section), do: :erlang.nif_error(:nif_not_loaded)

  def mob_world_new, do: :erlang.nif_error(:nif_not_loaded)

  def mob_sleep_install(_flags, _floor_states, _floors, _beds),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_seek(_section, _world, _id, _view, _owner),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_world_set(_world, _changes), do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_tick(_section, _source, _tick, _mask, _random, _extra),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_tick_dirty(_section, _source, _tick, _mask, _random, _extra),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_sections_tick(_world, _tick, _calls), do: :erlang.nif_error(:nif_not_loaded)

  ## A connection's entities (VMC-100)

  def observer_forward(_frames, _tracked, _threshold), do: :erlang.nif_error(:nif_not_loaded)
  def observer_retrack(_tracked, _changes), do: :erlang.nif_error(:nif_not_loaded)
  def observer_seen(_sights, _me), do: :erlang.nif_error(:nif_not_loaded)
  def observer_changed(_old, _new), do: :erlang.nif_error(:nif_not_loaded)

  def locator_bar, do: :erlang.nif_error(:nif_not_loaded)

  def locator_bar_tick(_bar, _rows, _me, _packet, _threshold),
    do: :erlang.nif_error(:nif_not_loaded)

  def locator_bar_clear(_bar, _packet, _threshold), do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_age_tick(_section, _tick, _budget, _min_y),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_sections_age(_sections, _tick, _min_y), do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_school(_section, _id, _leader, _school), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_body(_section, _id), do: :erlang.nif_error(:nif_not_loaded)
  def mobs_contacts(_sections), do: :erlang.nif_error(:nif_not_loaded)

  def mob_sections_track(_calls, _ids), do: :erlang.nif_error(:nif_not_loaded)
  def mob_sections_track_dirty(_calls, _ids), do: :erlang.nif_error(:nif_not_loaded)

  def tracker_parity(_tracked, _ids, _states, _changes),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_settle(_section, _kept), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_hurt(_section, _id, _hit), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_hit(_section, _id, _hit, _push), do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_kill(_section, _id), do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_dragon_crystal(_section, _world, _level, _id, _shattered, _arena),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_push(_section, _id, _impulse), do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_blast(_section, _id, _source, _amount, _impulse, _attacker),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_name(_section, _id, _name), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_patch(_section, _id, _patch), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_equip(_section, _id, _slot, _stack), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_set_slot(_section, _id, _slot, _stack), do: :erlang.nif_error(:nif_not_loaded)
  # A horse's menu (VMC-046c3).
  def mob_section_mount(_section, _id), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_load(_section, _id, _changes), do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_sync(_section, _id, _stance, _cooldown),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_cooldown(_section, _id, _ticks), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_effect(_section, _id, _action), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_deaths(_section, _ids), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_age(_section, _ages, _commit), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_mobs(_section), do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_interact(
        _section,
        _id,
        _item,
        _player,
        {_infinite, _sneak, _height, _main},
        _loot
      ),
      do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_leash(_section, _id, _leash), do: :erlang.nif_error(:nif_not_loaded)

  # Spawn eggs (VMC-043f).
  def mob_section_egg(_section, _id, _world, _random), do: :erlang.nif_error(:nif_not_loaded)
  def mob_record_patch(_record, _patch), do: :erlang.nif_error(:nif_not_loaded)
  def mob_record_size(_record), do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_convert(_section, _id, _uuid, _to, _special),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_split(_section, _id), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_data(_section, _id, _key, _value), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_tear(_section, _id, _by), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_mob_hit(_section, _id, _target), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_oracle_new, do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_oracle_put(_section, _id, _record, _health),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_oracle_brain(_section, _id, _random, _gates, _sensors),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_oracle_brain_view(_section, _id), do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_oracle_villager(_section, _id, _brain, _timing),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_oracle_path(_section, _id), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_oracle_set(_section, _id, _change), do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_oracle_prepare(_section, _id, _body_yaw, _leash),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_oracle_act(_section, _id, _what), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_oracle_tentacle(_section, _id, _speed), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_oracle_bee(_section, _id, _waits), do: :erlang.nif_error(:nif_not_loaded)
  def mob_stand_up_parity(_view, _head, _facing, _yaw), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_oracle_minds(_section, _ids), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_oracle_mind(_section, _id), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_oracle_health(_section, _id), do: :erlang.nif_error(:nif_not_loaded)

  # A fresh native mob through a script of effect operations (the `mob_effects` stage).
  def mob_effect_parity(_type, _ops), do: :erlang.nif_error(:nif_not_loaded)

  # One native mob's body for the vanilla stages: kernel input, hooks, travel traces.
  def mob_oracle_body_kernel(_record), do: :erlang.nif_error(:nif_not_loaded)

  def mob_oracle_body_opening(_face, _previous, _current, _at),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_oracle_body_turn(_section, _id, _hook, _scene), do: :erlang.nif_error(:nif_not_loaded)
  def mob_oracle_body_travel(_view, _mobs, _ticks), do: :erlang.nif_error(:nif_not_loaded)

  # Spawns, breedings and packs of mobs made as the AI stages' oracles make them.
  def mob_oracle_ai_spawn(_record, _scene, _loot, _death), do: :erlang.nif_error(:nif_not_loaded)
  def mob_oracle_ai_egg(_parent, _random), do: :erlang.nif_error(:nif_not_loaded)
  def mob_oracle_ai_breed(_parent, _partner, _random), do: :erlang.nif_error(:nif_not_loaded)
  def mob_oracle_ai_finalize(_entries, _randoms), do: :erlang.nif_error(:nif_not_loaded)
  # What a type's family registers for its AI, for the `mob_list` stage.
  def mob_oracle_ai_list(_type, _data), do: :erlang.nif_error(:nif_not_loaded)

  ## Path search (VMC-041b)

  def path_facts_init(_types, _flags), do: :erlang.nif_error(:nif_not_loaded)
  def path_find(_view, _requests), do: :erlang.nif_error(:nif_not_loaded)
  def path_find_dirty(_view, _requests), do: :erlang.nif_error(:nif_not_loaded)
  def physics_orbs_dirty(_view, _orbs, _border, _world), do: :erlang.nif_error(:nif_not_loaded)

  def physics_items_dirty(_view, _items, _border, _world),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_explosion(_view, _center, _radius, _seed, _span, _resist),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_exposure(_view, _center, _bodies), do: :erlang.nif_error(:nif_not_loaded)

  def physics_block_bodies(_view, _bodies, _border, _fast_lava),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_boats(_request), do: :erlang.nif_error(:nif_not_loaded)
  def physics_boats_dirty(_request), do: :erlang.nif_error(:nif_not_loaded)
  # Fishing hooks (VMC-034q): one cast, and one tick of each.
  def physics_hook_cast(_feet, _eye, _look, _lure, _random),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_hooks(_request), do: :erlang.nif_error(:nif_not_loaded)
  def physics_hooks_dirty(_request), do: :erlang.nif_error(:nif_not_loaded)
  def physics_carts(_rules, _request), do: :erlang.nif_error(:nif_not_loaded)
  def physics_carts_dirty(_rules, _request), do: :erlang.nif_error(:nif_not_loaded)

  # A display's transformation (VMC-051c3): a quaternion brought to length one,
  # the turn by an angle about an axis, and a matrix's `{translation, left
  # rotation, scale, right rotation}`; nil where that is no finite number.
  def transformation_rotation(_quaternion), do: :erlang.nif_error(:nif_not_loaded)
  def transformation_about(_angle, _axis), do: :erlang.nif_error(:nif_not_loaded)
  def transformation_parts(_rows), do: :erlang.nif_error(:nif_not_loaded)

  # A player's vehicle (VMC-046a2): its driver's move, the place a rider gets
  # off to, a section's vehicles that are not mobs and where players sit.
  def vehicle_drive(_view, _driven, _target, _extra), do: :erlang.nif_error(:nif_not_loaded)

  def vehicle_exit(_view, _position, _size, _rider, _way, _extra),
    do: :erlang.nif_error(:nif_not_loaded)

  def vehicle_seat(_type, _rider, _position, _yaw, _seat), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_mounts(_section, _mounts), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_board(_section, _id, _vehicle, _force), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_hand_over(_section, _id, _uuid), do: :erlang.nif_error(:nif_not_loaded)
  # Players on mobs (VMC-046c2).
  def mob_section_seat(_section, _id, _player, _force), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_unseat(_section, _id, _player), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_hold(_section, _id, _player, _items), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_boost(_section, _id, _player), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_seats(_section, _ids), do: :erlang.nif_error(:nif_not_loaded)
  def mob_section_jump(_section, _id, _player), do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_drive(_section, _id, _player, _view, _move, _extra),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_alight(_section, _id, _to), do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_land(_section, _id, _state, _distance),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_projectiles(_view, _projectiles, _targets, _border, _fast_lava),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_projectiles_dirty(_view, _projectiles, _targets, _border, _fast_lava),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_block_bodies_dirty(_view, _bodies, _border, _fast_lava),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_player_query(_player, _target, _flags), do: :erlang.nif_error(:nif_not_loaded)

  def physics_player_move(_view, _player, _target, _flags, _border, _entities \\ []),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_player_rest(_view, _player, _border, _entities \\ []),
    do: :erlang.nif_error(:nif_not_loaded)

  ## Natural spawning (VMC-042a)

  @doc "Puts the facts installed since the start in force in one step (`Valimc.World.TagSwap`)."
  def facts_commit, do: :erlang.nif_error(:nif_not_loaded)
  @doc "Frees the facts replaced longer than a minute ago; how many are left."
  def facts_retire, do: :erlang.nif_error(:nif_not_loaded)
  def spawn_facts_install(_facts), do: :erlang.nif_error(:nif_not_loaded)
  def mob_world_spawn(_world, _request), do: :erlang.nif_error(:nif_not_loaded)
  def mob_world_spawn_dirty(_world, _request), do: :erlang.nif_error(:nif_not_loaded)
  def mob_world_spawn_set(_world, _reset, _changes), do: :erlang.nif_error(:nif_not_loaded)

  def mob_world_trial_mob(_world, _environment, _players, _mob, _random),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_world_spawners(_world), do: :erlang.nif_error(:nif_not_loaded)

  ## Raids (VMC-044e1)

  def mob_world_raids_tick(_world, _raids, _request), do: :erlang.nif_error(:nif_not_loaded)
  def raid_new(_id, _center, _difficulty), do: :erlang.nif_error(:nif_not_loaded)
  def raid_absorb_omen(_record, _amplifier), do: :erlang.nif_error(:nif_not_loaded)

  ## Bells (VMC-044e5)

  def mob_world_bell_ring(_world, _bell, _position, _time), do: :erlang.nif_error(:nif_not_loaded)
  def mob_world_bell_tick(_world, _bell, _position), do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_bell_ring(_section, _bell, _position, _time),
    do: :erlang.nif_error(:nif_not_loaded)

  def mob_section_bell_tick(_section, _bell, _position), do: :erlang.nif_error(:nif_not_loaded)

  def spawn_position_ok(_region, _siblings, _absent, _environment, _kind, _pos, _reach),
    do: :erlang.nif_error(:nif_not_loaded)

  def spawn_patrol(_region, _siblings, _absent, _environment, _muster, _random),
    do: :erlang.nif_error(:nif_not_loaded)

  def spawn_generated(_region, _siblings, _absent, _environment, _creature_chance, _chunks),
    do: :erlang.nif_error(:nif_not_loaded)

  ## Native mob facts (VMC-081d)

  def mob_facts_init(_facts, _terms), do: :erlang.nif_error(:nif_not_loaded)
  def mob_living_facts_init(_facts), do: :erlang.nif_error(:nif_not_loaded)

  # The enchantment engine (VMC-037q, `valimc_nif::enchant`).
  def enchant_value(_hook, _enchantments, _ctx, _random, _value),
    do: :erlang.nif_error(:nif_not_loaded)

  def enchant_questions(_component, _enchantments), do: :erlang.nif_error(:nif_not_loaded)
  def enchant_asks, do: :erlang.nif_error(:nif_not_loaded)

  def enchant_unconditioned(_hook, _enchantments, _value), do: :erlang.nif_error(:nif_not_loaded)

  def enchant_equipment_drops(_enchanted, _enchantments, _ctx, _random, _chance),
    do: :erlang.nif_error(:nif_not_loaded)

  def enchant_protection(_equipment, _ctx, _random), do: :erlang.nif_error(:nif_not_loaded)
  def enchant_immune(_equipment, _ctx, _random), do: :erlang.nif_error(:nif_not_loaded)

  def enchant_wear(_enchantments, _item, _cost, _answers, _random),
    do: :erlang.nif_error(:nif_not_loaded)

  def enchant_wear_drawn(_enchantments, _item, _cost, _floats),
    do: :erlang.nif_error(:nif_not_loaded)

  def enchant_slots(_name), do: :erlang.nif_error(:nif_not_loaded)
  def enchant_modifiers(_enchantments, _slot), do: :erlang.nif_error(:nif_not_loaded)

  def enchant_post_attack(_enchanted, _enchantments, _slot, _ctx, _random),
    do: :erlang.nif_error(:nif_not_loaded)

  def enchant_entity(_hook, _enchantments, _slot, _ctx, _random),
    do: :erlang.nif_error(:nif_not_loaded)

  def enchant_location(_slot, _enchantments, _active, _ctx, _random),
    do: :erlang.nif_error(:nif_not_loaded)

  def enchant_stop_location(_slot, _enchantments, _active), do: :erlang.nif_error(:nif_not_loaded)
  def enchant_flags(_enchantments), do: :erlang.nif_error(:nif_not_loaded)
  def enchant_count_with(_hook, _enchantments, _slot), do: :erlang.nif_error(:nif_not_loaded)
  def enchant_charging_sounds(_enchantments), do: :erlang.nif_error(:nif_not_loaded)
  def enchant_trident_sound(_enchantments), do: :erlang.nif_error(:nif_not_loaded)

  def enchant_disk_positions(_position, _offset, _radius, _height),
    do: :erlang.nif_error(:nif_not_loaded)

  ## Codec

  def nbt_read(_bytes, _byte_limit, _nodes, _depth), do: :erlang.nif_error(:nif_not_loaded)
  def nbt_read_dirty(_bytes, _byte_limit, _nodes, _depth), do: :erlang.nif_error(:nif_not_loaded)
  def zlib_compress(_iodata), do: :erlang.nif_error(:nif_not_loaded)
  def zlib_compress_dirty(_iodata), do: :erlang.nif_error(:nif_not_loaded)
  def lz4_decode_stream(_bytes, _max), do: :erlang.nif_error(:nif_not_loaded)
  def lz4_decode_stream_dirty(_bytes, _max), do: :erlang.nif_error(:nif_not_loaded)
  def column_image_of(_sections), do: :erlang.nif_error(:nif_not_loaded)
  def set_saved_biomes(_saved, _live), do: :erlang.nif_error(:nif_not_loaded)
  def column_layers_image(_layers, _biome), do: :erlang.nif_error(:nif_not_loaded)
  def pack_paletted(_values, _min_bits), do: :erlang.nif_error(:nif_not_loaded)

  ## Sys

  def fsync_dir(_path), do: :erlang.nif_error(:nif_not_loaded)
  def full_sync(_path), do: :erlang.nif_error(:nif_not_loaded)
  def lock_file(_path), do: :erlang.nif_error(:nif_not_loaded)
  def unlock_file(_lock), do: :erlang.nif_error(:nif_not_loaded)
  def set_open_files_limit(_target), do: :erlang.nif_error(:nif_not_loaded)

  ## Worldgen

  def worldgen_registry(_facts), do: :erlang.nif_error(:nif_not_loaded)
  def worldgen_new(_registry, _seed, _settings), do: :erlang.nif_error(:nif_not_loaded)
  def worldgen_memory(_state), do: :erlang.nif_error(:nif_not_loaded)
  def worldgen_spawn_origin(_state), do: :erlang.nif_error(:nif_not_loaded)
  def worldgen_end_pillars(_state, _seed), do: :erlang.nif_error(:nif_not_loaded)
  def worldgen_end_spikes(_seed), do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_columns(_state, _biome_source, _protocol_biomes, _chunks),
    do: :erlang.nif_error(:nif_not_loaded)

  # The generation scheduler's chunks and starts (VMC-077n).
  def gen_starts_new, do: :erlang.nif_error(:nif_not_loaded)
  def gen_starts_stats(_starts), do: :erlang.nif_error(:nif_not_loaded)
  def gen_starts_snapshot(_starts), do: :erlang.nif_error(:nif_not_loaded)
  def gen_starts_restore(_snapshot), do: :erlang.nif_error(:nif_not_loaded)
  def gen_terrain(_state, _biome_source, _starts, _x, _z), do: :erlang.nif_error(:nif_not_loaded)

  def gen_decorate(_state, _biome_source, _starts, _center, _cells),
    do: :erlang.nif_error(:nif_not_loaded)

  def gen_encode(_cell), do: :erlang.nif_error(:nif_not_loaded)
  def gen_cells_bytes(_cells), do: :erlang.nif_error(:nif_not_loaded)
  def gen_decode(_state, _encoded), do: :erlang.nif_error(:nif_not_loaded)

  def gen_reference(_state, _biome_source, _area, _structures),
    do: :erlang.nif_error(:nif_not_loaded)

  def gen_full(_state, _cell, _protocol_biomes), do: :erlang.nif_error(:nif_not_loaded)

  # Their background twins (VMC-081c): each sends `{tag, :ok, value}` or
  # `{tag, :raise, reason}` to the caller; `background/1` waits for it.
  def background_threads(_threads, _nice), do: :erlang.nif_error(:nif_not_loaded)

  def gen_terrain_background(_tag, _state, _biome_source, _starts, _x, _z),
    do: :erlang.nif_error(:nif_not_loaded)

  def gen_decorate_background(_tag, _state, _biome_source, _starts, _center, _cells),
    do: :erlang.nif_error(:nif_not_loaded)

  def gen_encode_background(_tag, _cell), do: :erlang.nif_error(:nif_not_loaded)
  def gen_decode_background(_tag, _state, _encoded), do: :erlang.nif_error(:nif_not_loaded)

  def gen_reference_background(_tag, _state, _source, _area, _structures),
    do: :erlang.nif_error(:nif_not_loaded)

  def gen_full_background(_tag, _state, _cell, _protocol_biomes, _sky),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Run a background twin (`start` gets the tag to call it with) and wait for
  `{:ok, value}`, as the dirty NIF returns it; a failure raises as it would.
  """
  def background(start) do
    tag = make_ref()
    :ok = start.(tag)

    receive do
      {^tag, :ok, value} -> {:ok, value}
      {^tag, :raise, reason} -> :erlang.error(reason)
    end
  end

  def worldgen_structure_locate(_state, _biome_source, _structures, _pos, _radius, _known),
    do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_biome_locate(_state, _biome_source, _biomes, _pos),
    do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_map_outline(_state, _biome_source, _centre, _scale, _y, _water),
    do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_own_template(_entry), do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_template_size(_state, _biome_source, _id),
    do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_place_plan(_state, _biome_source, _target),
    do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_grow(_state, _biome_source, _rules, _pos, _chunks, _base, _seed),
    do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_place(_state, _biome_source, _target, _chunks, _base, _seed, _rules),
    do: :erlang.nif_error(:nif_not_loaded)

  ## Loot (VMC-072a, entity drops VMC-037n)

  def loot_registry(_tables, _registries), do: :erlang.nif_error(:nif_not_loaded)

  def loot_table_offers(_registry, _item, _bookcases, _seed),
    do: :erlang.nif_error(:nif_not_loaded)

  def loot_table_enchant(_registry, _item, _seed, _slot, _cost),
    do: :erlang.nif_error(:nif_not_loaded)

  def loot_enchant_options(_registry, _source, _item, _enchantable, _cost, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def loot_fill(_registry, _table, _seed, _opening, _size, _answers),
    do: :erlang.nif_error(:nif_not_loaded)

  def loot_items(_registry, _table, _seed, _opening, _answers),
    do: :erlang.nif_error(:nif_not_loaded)

  def loot_entity(_registry, _table, _seed, _opening, _death, _biome),
    do: :erlang.nif_error(:nif_not_loaded)

  def loot_block(_registry, _table, _seed, _origin, _block),
    do: :erlang.nif_error(:nif_not_loaded)

  # A merchant's trading (VMC-044b2).
  def mob_section_merchant(_ref, _id, _action), do: :erlang.nif_error(:nif_not_loaded)

  # Villager trades (VMC-044b1).
  def loot_sequence(_seed, _salt, _id), do: :erlang.nif_error(:nif_not_loaded)

  def loot_trades(_registry, _set, _state, _villager_type, _origin, _answers),
    do: :erlang.nif_error(:nif_not_loaded)

  def loot_trade_sets(_registry, _profession, _level), do: :erlang.nif_error(:nif_not_loaded)

  # A mob's initial body and eye fluid samples, before its first travel tick.
  def physics_fluids(_view, _body), do: :erlang.nif_error(:nif_not_loaded)

  ## Parity and benchmarks (dev, test and bench builds)

  def spawn_scene(_case, _biome, _types), do: :erlang.nif_error(:nif_not_loaded)
  def spawn_spawner_scene(_case, _biome, _type), do: :erlang.nif_error(:nif_not_loaded)

  def spawn_trial_scene(_case, _biome, _difficulty, _bodies, _mob, _random),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  def spawn_reinforcement_scene(_case, _biome, _kind, _at, _chance, _randoms),
    do: :erlang.nif_error(:nif_not_loaded)

  def spawn_patrol_scene(_case, _biome, _kind, _pos, _size, _random),
    do: :erlang.nif_error(:nif_not_loaded)

  def spawn_despawn(_type, _difficulty, _distance, _persistent),
    do: :erlang.nif_error(:nif_not_loaded)

  def raid_scene_run(_case, _biome, _record, _steps), do: :erlang.nif_error(:nif_not_loaded)

  def physics_player_parity(_op, _args), do: :erlang.nif_error(:nif_not_loaded)

  # Only in the instrumented build `scripts/check_vanilla.py` runs its checks on.
  def native_functions_run, do: :erlang.nif_error(:nif_not_loaded)

  # The kernel's entry points one by one, for the oracle checks.
  def physics_scene(_packed), do: :erlang.nif_error(:nif_not_loaded)

  def physics_move(_view, _body, _movement, _context, _extra, _footing),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_colliding(_view, _boxes, _context, _extra, _subject),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_fluid_eyes(_view, _body, _eye), do: :erlang.nif_error(:nif_not_loaded)
  def physics_flow(_view, _position), do: :erlang.nif_error(:nif_not_loaded)

  def physics_current(_view, _body, _velocity, _flags),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_sweep(_from, _to, _body, _stop), do: :erlang.nif_error(:nif_not_loaded)

  def physics_respond(_velocity, _moved_y, _collisions, _bounce, _drag),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_parity_clip(_colliders, _axis, _body, _delta, _raw),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_parity_move(_colliders, _body, _movement), do: :erlang.nif_error(:nif_not_loaded)

  def physics_parity_step(_initial, _steps, _body, _movement, _max_step, _grounded),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_parity_heights(_colliders, _body, _max_step, _skip),
    do: :erlang.nif_error(:nif_not_loaded)

  def physics_parity_box_shape(_body), do: :erlang.nif_error(:nif_not_loaded)
  def physics_parity_intersects(_a, _b), do: :erlang.nif_error(:nif_not_loaded)
  def physics_parity_shape(_state, _position, _context), do: :erlang.nif_error(:nif_not_loaded)
  def physics_parity_moving(_position, _moving, _noclip), do: :erlang.nif_error(:nif_not_loaded)
  def physics_parity_colliders(_view, _body, _context), do: :erlang.nif_error(:nif_not_loaded)
  def physics_parity_new_collision(_old, _colliders), do: :erlang.nif_error(:nif_not_loaded)

  def put_column(_region, _cx, _cz, _sections), do: :erlang.nif_error(:nif_not_loaded)
  def heap_bytes(_region), do: :erlang.nif_error(:nif_not_loaded)
  def snapshot_resident(_region, _snapshots), do: :erlang.nif_error(:nif_not_loaded)

  def light_columns(_images, _min_cx, _min_cz, _chunks_x, _chunks_z),
    do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_random_trace(_kind, _seed, _ops), do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_noise_samples(_random, _noise, _params, _points, _volumes),
    do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_density_samples(_state, _function, _cached, _ops),
    do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_chunk_biomes(_state, _preset, _chunks), do: :erlang.nif_error(:nif_not_loaded)
  def worldgen_closest_biomes(_state, _preset, _target), do: :erlang.nif_error(:nif_not_loaded)
  def worldgen_fill_terrain(_state, _chunks), do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_build_terrain(_state, _biome_source, _carve, _chunks),
    do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_decorate(_state, _biome_source, _centre, _order, _features),
    do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_decorate_structures(_state, _biome_source, _centre, _order, _structures),
    do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_shape_cases(_registry, _cases), do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_decoration_time(_state, _biome_source, _origin, _size, _order, _features),
    do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_structure_state(_state, _biome_source), do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_structure_starts(_state, _biome_source, _chunks),
    do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_structure_window(_state, _biome_source, _origin, _size),
    do: :erlang.nif_error(:nif_not_loaded)

  def gen_inspect(_cells), do: :erlang.nif_error(:nif_not_loaded)

  def worldgen_structure_time(_state, _biome_source, _origin, _size),
    do: :erlang.nif_error(:nif_not_loaded)
end
