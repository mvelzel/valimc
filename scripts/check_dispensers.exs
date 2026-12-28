# VMC-034z: a dispenser of a live section against vanilla's own
# (`DispenserOracle cases`): what comes of one of every item in the registry
# before air, and of what changes the block in front before blocks that take
# it or not: the cell in front, the sounds, level and game events and splashes,
# what flies out and what the slots hold then. Then the arrows' data.
Code.require_file("test/support/client.ex")

defmodule Check.Dispensers do
  alias Valimc.Blocks.Dispensing
  alias Valimc.Data.{Blocks, NBT}
  alias Valimc.Protocol.{Data, ItemStack, Particles, Wire}
  alias Valimc.World.{BlockBatch, GameEvents, Region, Section}

  @at {40, 70, 40}
  # Where the oracle's stands.
  @theirs {4, 70, -9}
  @steps {{0, -1, 0}, {0, 1, 0}, {0, 0, -1}, {0, 0, 1}, {-1, 0, 0}, {1, 0, 0}}
  @facings ~w(down up north south west east)
  @sound Data.id(:play, :clientbound, "sound")
  @particles Data.id(:play, :clientbound, "level_particles")
  @splash Particles.id("minecraft:splash")
  @events Map.new(Valimc.Data.GameEvents.names(), &{&1, "minecraft:#{&1}"})

  def stack(hex) do
    {:ok, stack} = ItemStack.decode(Base.decode16!(hex, case: :lower))
    stack
  end

  @doc "What our dispenser does with a case, in the group's process."
  def use(owner, row) do
    facing = row["facing"]
    {x, y, z} = @at
    {dx, dy, dz} = elem(@steps, facing)
    {fx, fy, fz} = front = {x + dx, y + dy, z + dz}
    machine = %{"facing" => Enum.at(@facings, facing), "triggered" => "false"}
    around = for {dx, dy, dz} <- Tuple.to_list(@steps), do: {{x + dx, y + dy, z + dz}, 0}

    cells =
      Map.new(around)
      |> Map.merge(%{{fx, fy - 1, fz} => row["below"] || 0, front => row["front"]})
      |> Map.put(@at, Blocks.state("dispenser", machine))

    slots = [row["stack"] | List.duplicate(if(row["full"], do: ItemStack.new("stone", 64)), 8)]
    slots = List.to_tuple(slots)
    state = owner |> set(Map.new(cells, fn {at, _} -> {at, 0} end)) |> set(cells)
    [{key, %{resource: section}}] = Map.to_list(state.sections)
    section = put_in(section.containers.entries[@at].slots, slots)
    before = section.entities
    stands = Section.read_block(section, front)

    if stands != row["front"],
      do: raise("#{stands} stands for #{inspect(Map.delete(row, "log"))}")

    Process.put({GameEvents, :index}, %{cells: near(), moving: %{}})
    draw_first(slots)
    __MODULE__.mark(row)
    section = Section.Machines.dispense(section, [@at])
    __MODULE__.mark(nil)
    Process.delete({GameEvents, :index})
    GameEvents.take()

    entities =
      for {id, entry} <- section.entities.store.entries,
          not is_map_key(before.store.entries, id),
          do: entry

    held = section.containers.entries
    left = Tuple.to_list(held[@at].slots)
    left = left |> Enum.take(if(row["full"], do: 1, else: 9)) |> Enum.reject(&is_nil/1)

    box =
      with %{slots: slots} <- held[front],
           "shulker_box" <- shulker(section, front) do
        {:compound, tag} = Section.BlockData.tag(section, front)
        {Tuple.to_list(slots), tag["CustomName"]}
      else
        _ -> nil
      end

    below = if dy < 1, do: Section.read_block(section, {fx, fy - 1, fz})
    cells = {Section.read_block(section, front), below}
    result = %{cells: cells, left: left, out: entities, box: box}
    send(Process.get(:check), {:used, result})
    empty = &Map.update!(&1, :slots, fn slots -> Tuple.duplicate(nil, tuple_size(slots)) end)
    emptied = Map.new(held, fn {at, entry} -> {at, empty.(entry)} end)
    section = put_in(%{section | entities: before}.containers.entries, emptied)
    put_in(state.sections[key].resource, section)
  end

  defp shulker(section, at) do
    name = Blocks.name(Blocks.block_id(Section.read_block(section, at)))
    if String.ends_with?(name, "shulker_box"), do: "shulker_box"
  end

  # Something that hears all of it.
  defp near, do: Map.new(for(x <- 1..3, y <- 3..5, z <- 1..3, do: {x, y, z}), &{&1, [ear()]})
  defp ear, do: {{nil, @at}, @at, 256, nil}

  # The draw of the slot is not what is asked: it falls on the first.
  defp draw_first(slots) do
    Enum.find(1..10_000, fn seed ->
      :rand.seed(:exsss, seed)
      hit = Dispensing.random_slot(slots, &(:rand.uniform(&1) - 1)) == 0
      :rand.seed(:exsss, seed)
      hit
    end)
  end

  defp set(state, cells) do
    [{_, %{resource: %{epoch: epoch, revision: revision}}}] = Map.to_list(state.sections)
    {:ok, batch} = BlockBatch.prepare(cells)
    message = {:set_blocks, epoch, revision, batch}
    {:reply, {:ok, _}, state} = Region.handle_call(message, {self(), make_ref()}, state)
    state
  end

  def mark(_row), do: :ok

  def trace(pid) do
    any = [{:_, [], []}]

    for mfa <- [
          {__MODULE__, :mark, 1},
          {GameEvents, :emit_at, 4},
          {Valimc.World, :publish, 2}
        ],
        {:module, _} = Code.ensure_loaded(elem(mfa, 0)),
        do: 1 = :erlang.trace_pattern(mfa, any, [:local])

    :erlang.trace(pid, true, [:call])
  end

  @doc "What the group's process told between its marks, in the oracle's rows."
  def told(pid) do
    ref = :erlang.trace_delivered(pid)
    told(pid, ref, false, [])
  end

  defp told(pid, ref, on, rows) do
    receive do
      {:trace, ^pid, :call, {__MODULE__, :mark, [row]}} -> told(pid, ref, row != nil, rows)
      {:trace, ^pid, :call, _} when not on -> told(pid, ref, on, rows)
      {:trace, ^pid, :call, {_, f, args}} -> told(pid, ref, on, rows ++ rows(f, args))
      {:trace_delivered, ^pid, ^ref} -> Enum.sort(rows)
    end
  end

  defp rows(:emit_at, [name, at, _, _]), do: [["game", @events[name] || name | cell(at, @at)]]

  defp rows(:publish, [_, {:level_events, events}]),
    do: for({at, type, data} <- events, do: ["level", type] ++ cell(at, @at) ++ [data])

  defp rows(:publish, [_, event]) when elem(event, 0) == :sound, do: packet(elem(event, 3))
  defp rows(:publish, _), do: []

  defp cell({x, y, z}, {ox, oy, oz}), do: [x - ox, y - oy, z - oz]

  defp packet({@sound, payload}) do
    {0, rest} = payload |> IO.iodata_to_binary() |> Wire.take_varint()
    {name, <<0, rest::binary>>} = Wire.take_string(rest)

    {source,
     <<x::signed-32, y::signed-32, z::signed-32, volume::float-32, pitch::float-32, _::64>>} =
      Wire.take_varint(rest)

    [["sound", name, source] ++ cell({x / 8, y / 8, z / 8}, @at) ++ [volume, pitch(name, pitch)]]
  end

  defp packet({@particles, payload}) do
    {@splash, rest} = payload |> IO.iodata_to_binary() |> Wire.take_varint()

    <<_::16, _::float-64, y::float-64, _::float-64, dx::float-32, dy::float-32, dz::float-32,
      speed::float-32, speed::float-32, speed::float-32, count, 0>> = rest

    [["particles", y - elem(@at, 1), count, dx, dy, dz, speed]]
  end

  # These sound as the level's random has it.
  @random %{
    "minecraft:item.flintandsteel.use" => {0.8, 1.2},
    "minecraft:entity.blaze.shoot" => {0.8, 1.2},
    "minecraft:entity.wind_charge.throw" => {1 / 3, 0.5}
  }
  defp pitch(name, pitch) when is_map_key(@random, name) do
    {least, most} = @random[name]
    if pitch >= least and pitch <= most, do: :any, else: pitch
  end

  defp pitch(_name, pitch), do: pitch

  @doc "Vanilla's rows of a case, its places from the dispenser's."
  def theirs(row) do
    {ox, oy, oz} = @theirs

    Enum.sort(
      for told <- row["log"] do
        case told do
          ["level", type, x, y, z, data] ->
            ["level", type, x - ox, y - oy, z - oz, data]

          ["game", name, x, y, z] ->
            ["game", name, x - ox, y - oy, z - oz]

          ["sound", name, source, x, y, z, volume, pitch] ->
            pitch = pitch(name, Valimc.Data.Float32.round(pitch))
            source = Enum.find_index(~w(master music record weather block), &(&1 == source))
            ["sound", name, source, x - ox, y - oy, z - oz, volume, pitch]

          ["particles", "minecraft:splash", _x, y, _z, count, a, b, c, speed] ->
            ["particles", y - oy, count, a, b, c, speed]
        end
      end
    )
  end

  @doc "The cells in front and below that as vanilla leaves them."
  def written(row) do
    {x, y, z} = @theirs
    {dx, dy, dz} = elem(@steps, row["facing"])
    {x, y, z} = {x + dx, y + dy, z + dz}
    cells = %{{x, y, z} => row["front"], {x, y - 1, z} => row["below"] || 0}
    cells = for [x, y, z, state] <- row["writes"], into: cells, do: {{x, y, z}, state}
    # Above it, that is the dispenser.
    {cells[{x, y, z}], if(dy < 1, do: cells[{x, y - 1, z}])}
  end

  def text(nil), do: nil

  def text({:string, text}), do: text

  def nbt(hex) do
    {:ok, {:compound, fields}} = NBT.decode(Base.decode16!(hex, case: :lower))
    fields
  end
end

alias Check.Dispensers, as: D
alias Valimc.Blocks.Dispensing
alias Valimc.Entity.{EntityTag, Projectile}
alias Valimc.Protocol.ItemStack

[filename] = System.argv()
facts = JSON.decode!(File.read!(filename))
base = Path.join(System.tmp_dir!(), "valimc-dispensers-#{System.pid()}")
System.at_exit(fn _ -> File.rm_rf(base) end)

for {key, value} <- [
      world_path: base,
      port: 0,
      generator: :flat,
      region_ticks: :manual,
      random_tick_speed: 0,
      console: false
    ],
    do: Application.put_env(:valimc, key, value)

{:ok, _} = Application.ensure_all_started(:valimc)
Logger.configure(level: :error)
{:ok, {pid, _}} = Valimc.World.owner({:overworld, 0, 0})
parent = self()

:sys.replace_state(pid, fn state ->
  Process.put(:check, parent)
  state
end)

D.trace(pid)

halt = fn what, row, got, want ->
  row = Map.drop(row, ["log"])
  IO.puts("#{what} of #{inspect(row, limit: 40)}\n  ours:    #{inspect(got, limit: 60)}")
  IO.puts("  vanilla: #{inspect(want, limit: 60)}")
  File.rm_rf(base)
  System.halt(1)
end

# What needs a whole server in vanilla's own code, known by its behaviour.
served =
  Map.new(~w(water_bucket lava_bucket tnt wither_skeleton_skull), &{&1, true})
  |> Map.merge(Map.new(Valimc.Data.BucketFacts.types(), fn {_, %{"item" => i}} -> {i, true} end))

served =
  Map.new(served, fn {name, _} -> {String.replace_prefix(name, "minecraft:", ""), true} end)

{needs, items} = Enum.split_with(facts["items"], &is_map_key(&1, "needs"))

for %{"item" => name} = row <- needs,
    not is_map_key(served, name),
    not Dispensing.spawn_egg?(ItemStack.new(name)),
    do: halt.("Nothing known", row, Dispensing.behaviours(ItemStack.new(name)), row["needs"])

if length(needs) + length(items) != Valimc.Protocol.ItemTypes.count() - 1,
  do: raise("Not the whole registry")

items = for row <- items, do: Map.put(row, "stack", ItemStack.new(row["item"]))
changes = for row <- facts["changes"], do: Map.put(row, "stack", D.stack(row["item"]))

for row <- items ++ changes do
  :sys.replace_state(pid, &D.use(&1, row), :infinity)

  ours =
    receive do
      {:used, result} -> result
    end

  same = fn what, got, want -> if got != want, do: halt.(what, row, got, want) end
  same.("Cells", ours.cells, D.written(row))
  same.("Events", D.told(pid), D.theirs(row))
  same.("Slots", ours.left, Enum.map(row["slots"], &D.stack/1))

  out =
    for entry <- ours.out do
      case entry do
        %{kind: :item, stack: stack} -> stack
        %{body: %{type: type}} -> type
      end
    end

  want =
    for given <- row["out"],
        do: if(String.starts_with?(given, "minecraft:"), do: given, else: D.stack(given))

  same.("What flies out", Enum.sort(out), Enum.sort(want))

  if held = row["held"] do
    {slots, name} = ours.box
    got = for {stack, i} <- Enum.with_index(slots), stack != nil, do: [i, stack]
    same.("Box", got, for([i, hex] <- held, do: [i, D.stack(hex)]))
    same.("Name", D.text(name), row["name"])
  end
end

for row <- facts["arrows"] do
  stack = D.stack(row["item"])
  same = fn what, got, want -> if got != want, do: halt.(what, row, got, want) end
  same.("Arrow", Projectile.arrow_of(stack), row["type"])
  save = D.nbt(row["save"])
  {patch, _left} = EntityTag.read(row["type"], Map.drop(save, ["Pos"]))
  fresh = Projectile.new(row["type"], nil, stack)
  body = EntityTag.apply(fresh, patch)
  written = body |> EntityTag.write() |> Map.take(["Duration", "item", "pickup", "damage"])
  same.("Data", written, Map.take(save, ["Duration", "item", "pickup", "damage"]))

  if given = row["gives"] do
    ["minecraft:" <> name | rung] = given
    want = [{Valimc.Data.EffectTypes.id(name), List.to_tuple(rung)}]
    same.("Effect", Projectile.effects(body), want)
  end
end

File.rm_rf(base)

IO.puts(
  "PASS: a dispenser does with #{length(items)} items (#{length(needs)} by their behaviour), in " <>
    "#{length(facts["changes"])} places and with #{length(facts["arrows"])} arrows what vanilla's does"
)
