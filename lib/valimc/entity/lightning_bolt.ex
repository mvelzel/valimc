defmodule Valimc.Entity.LightningBolt do
  @moduledoc """
  A lightning bolt (VMC-039d), as vanilla's `LightningBolt` ticks on the
  server: it strikes on its first tick (fire where it stands and around it on
  normal and hard, a lightning rod powered, copper cleaned), flashes one to
  three times, each flash setting fire where it stands again, and hurts
  everything around it on both ticks of a flash. One that only shows
  (`visual`: a skeleton trap's) neither burns nor hurts; it still powers a
  rod and cleans copper. The thunder and the flashes are the clients' own.
  """
  alias Valimc.Data.JavaRandom
  alias Valimc.Entity.Body

  @type_name "minecraft:lightning_bolt"

  @doc "The bolt's type."
  def type, do: @type_name

  @doc "Its data as its constructor draws it, from a fresh random."
  def data, do: data(JavaRandom.create())

  @doc "Its data as its constructor draws it from `random`: its seed, then its flashes."
  def data(random) do
    {_seed, random} = JavaRandom.next_long(random)
    {flashes, random} = JavaRandom.between(random, 1, 3)

    %{
      world_tick: nil,
      life: 2,
      flashes: flashes,
      random: random,
      visual: false,
      # The mooshrooms it changed: each only once (`lastLightningBoltUUID`).
      turned: [],
      # What advancements ask (VMC-052c): the player whose trident called it,
      # the fires it set and the entities it struck.
      cause: nil,
      fires: 0,
      struck: []
    }
  end

  @doc "A new bolt that only shows or not, called by the player `cause`."
  def new(visual \\ false, cause \\ nil) do
    {:ok, body} = Body.new(@type_name)
    %{body | data: %{body.data | visual: visual, cause: cause}}
  end

  @doc """
  One server tick of a bolt's `data` at `position`: `{data, actions, hits?}`,
  data nil once it is gone. `spreads?` tells whether fire may spread around
  its cell, `strikes_fire?` whether the difficulty is normal or hard. The
  actions run in the block rules in order: `{:spark, cell}` (fire there),
  then `{:conduct, cell}` (what it struck). `hits?`: it hurts everything in
  `box/1` this tick.
  """
  def tick(data, position, spreads?, strikes_fire?) do
    burns? = spreads? and not data.visual
    cell = cell(position)

    {data, actions} =
      if data.life == 2 do
        {data, fires} = if strikes_fire?, do: fires(data, cell, 4, burns?), else: {data, []}
        {data, fires ++ [{:conduct, struck(position)}]}
      else
        {data, []}
      end

    data = %{data | life: data.life - 1}
    {data, fires} = flash(data, cell, burns?)
    {data, actions ++ fires, data != nil and data.life >= 0 and not data.visual}
  end

  defp flash(%{life: life} = data, _cell, _burns?) when life >= 0, do: {data, []}
  defp flash(%{flashes: 0}, _cell, _burns?), do: {nil, []}

  defp flash(data, cell, burns?) do
    {wait, random} = JavaRandom.next_int(data.random, 10)
    data = %{data | random: random}

    if data.life < -wait do
      {_seed, random} = JavaRandom.next_long(random)
      fires(%{data | flashes: data.flashes - 1, life: 1, random: random}, cell, 0, burns?)
    else
      {data, []}
    end
  end

  # `spawnFire`: its own cell, then `more` cells beside it.
  defp fires(data, _cell, _more, false), do: {data, []}

  defp fires(data, {x, y, z} = cell, more, true) do
    {beside, random} =
      Enum.map_reduce(1..more//1, data.random, fn _, random ->
        {dx, random} = JavaRandom.next_int(random, 3)
        {dy, random} = JavaRandom.next_int(random, 3)
        {dz, random} = JavaRandom.next_int(random, 3)
        {{x + dx - 1, y + dy - 1, z + dz - 1}, random}
      end)

    {%{data | random: random}, for(at <- [cell | beside], do: {:spark, at})}
  end

  @doc """
  Whether fire may spread around a bolt at `position`
  (`ServerLevel.canSpreadFireAround`): one of `players` within `radius`
  blocks of its cell's corner, or no limit (-1).
  """
  def spreads?(_position, -1, _players), do: true

  def spreads?(position, radius, players) do
    {x, y, z} = cell(position)

    Enum.any?(players, fn {px, py, pz} ->
      {dx, dy, dz} = {px - x, py - y, pz - z}
      dx * dx + dy * dy + dz * dz < radius * radius
    end)
  end

  @doc "The box in which it hurts (`DAMAGE_RADIUS`, its six blocks of height between)."
  def box({x, y, z}), do: {x - 3.0, y - 3.0, z - 3.0, x + 3.0, y + 9.0, z + 3.0}

  @doc "The box in which whom it did not strike has seen it (`DETECTION_RADIUS`)."
  def seen_box({x, y, z}), do: {x - 15.0, y - 15.0, z - 15.0, x + 15.0, y + 21.0, z + 15.0}

  @doc "The cell it stands in."
  def cell({x, y, z}), do: {floor(x), floor(y), floor(z)}

  # `getStrikePosition`: the cell just under its feet.
  defp struck({x, y, z}), do: {floor(x), floor(y - 1.0e-6), floor(z)}
end
