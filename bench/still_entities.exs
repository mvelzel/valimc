# What entities that stand still cost a tick (VMC-051c): a section ticked by
# hand with nothing in it, and with COUNT hung item frames (paintings,
# displays and the like share their path), alone and with one item falling
# through the same chunk every tick.
#
#   MIX_ENV=bench mix run --no-start bench/still_entities.exs OUT.json [COUNT] [TICKS] [TYPE]
#
# The four cases run in turn, twenty rounds, in one VM; each reports the median
# round's microseconds, the fastest's and the owner's reductions per tick. The
# generator is off, so the difference between the cases is the entities.
Code.require_file("test/support/client.ex")

defmodule Bench.StillEntities do
  alias Valimc.Data.Blocks
  alias Valimc.Entity.Creation
  alias Valimc.Protocol.ItemStack
  alias Valimc.World.Region

  @rounds 20

  def prepare(key, count, type) do
    {:ok, owner} = Valimc.TestWorld.owner(key)
    :ok = Valimc.TestScope.simulate(owner, key)
    {rx, rz} = key

    # Walls of stone in rows of 48 by 16, two blocks apart, inside one section.
    cells =
      for i <- 0..(count - 1)//1,
          do:
            {rx * 128 + 32 + rem(i, 48), 70 + rem(div(i, 48), 16),
             rz * 128 + 33 + div(i, 768) * 2}

    for batch <- Enum.chunk_every(cells, 64) do
      wall = Map.new(batch, fn {x, y, z} -> {{x, y, z - 1}, Blocks.default_state("stone")} end)
      {:ok, seen} = Region.observe_blocks(owner, Map.keys(wall))
      {:ok, _} = Region.set_blocks(owner, seen.fence, wall)
    end

    for batch <- cells |> Enum.with_index(1) |> Enum.chunk_every(100) do
      records =
        for {{x, y, z}, i} <- batch do
          at = {x + 0.5, y + 0.5, z + 0.5}
          {:ok, [{record, nil}]} = Creation.summoned(type, tags(type), at)
          %{record | uuid: <<rx::32, rz::32, i::64>>}
        end

      :ok = Region.drop_items(owner, records)
    end

    # A section that plans adopts them after its plan.
    Valimc.TestWait.until(fn -> entities(owner) == count end)
    {:ok, _} = Region.step(owner, 120)
    owner
  end

  defp tags("minecraft:item_frame"), do: %{"Facing" => {:byte, 3}}
  defp tags(_), do: %{}

  defp entities(owner) do
    store = Valimc.TestRegion.section(owner).entities.store
    Enum.count(store.entries, &match?({_, %{body: %{}}}, &1))
  end

  # An item with a slow fall over nothing: it moves every tick.
  def drop(owner, {rx, rz}) do
    {:ok, _} =
      Region.create_item(owner, ItemStack.new("dirt"), {rx * 128 + 40.5, 300.0, rz * 128 + 60.5})
  end

  def measure(owner, ticks) do
    {pid, _} = owner
    :erlang.garbage_collect(pid)
    {:reductions, before} = Process.info(pid, :reductions)

    {us, _} =
      :timer.tc(fn -> for _ <- 1..div(ticks, 20), do: {:ok, _} = Region.step(owner, 20) end)

    {:reductions, later} = Process.info(pid, :reductions)
    {us / ticks, (later - before) / ticks}
  end

  def run(out, count, ticks, type) do
    base = Path.join(System.tmp_dir!(), "valimc-still-#{System.os_time()}")

    for {key, value} <- [
          world_path: base,
          port: 0,
          console: false,
          generator: :flat,
          item_simulation: true,
          region_ticks: :manual
        ],
        do: Application.put_env(:valimc, key, value)

    {:ok, _} = Application.ensure_all_started(:valimc)
    :ok = Valimc.TestScope.start()

    cases = [
      {"empty", {300, 300}, 0, false},
      {"still", {310, 300}, count, false},
      {"item alone", {320, 300}, 0, true},
      {"item among still", {330, 300}, count, true}
    ]

    owners = for {name, key, n, item} <- cases, do: {name, key, prepare(key, n, type), item}

    samples =
      for _ <- 1..@rounds, {name, key, owner, item} <- owners do
        if item, do: drop(owner, key)
        {name, measure(owner, ticks)}
      end

    report =
      for {name, _, _, _} <- cases do
        {times, reductions} = Enum.unzip(for {^name, sample} <- samples, do: sample)

        %{
          case: name,
          us_per_tick: median(times),
          fastest: Float.round(Enum.min(times), 1),
          reductions_per_tick: median(reductions)
        }
      end

    File.write!(out, JSON.encode!(%{type: type, count: count, ticks: ticks, cases: report}))
    for row <- report, do: IO.inspect(row)
    Application.stop(:valimc)
    File.rm_rf!(base)
  end

  defp median(list), do: list |> Enum.sort() |> Enum.at(div(length(list), 2)) |> Float.round(1)
end

[out | rest] = System.argv()
count = String.to_integer(Enum.at(rest, 0, "1000"))
ticks = String.to_integer(Enum.at(rest, 1, "200"))
Bench.StillEntities.run(out, count, ticks, Enum.at(rest, 2, "minecraft:item_frame"))
