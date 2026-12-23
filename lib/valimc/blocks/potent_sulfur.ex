defmodule Valimc.Blocks.PotentSulfur do
  @moduledoc """
  Potent sulfur (`PotentSulfurBlockEntity`, VMC-045d), pure: the surface of the
  water above one, whom the gas there reaches, the column a geyser throws
  things up in and how long it rests and erupts. Which of its states it has
  follows from its neighbours as any block's does (the shape facts).
  """
  alias Valimc.Data.{BlockFacts, Blocks, EffectTypes, Xoroshiro}
  alias Valimc.Physics.Clip

  @kinds for state <- Blocks.states("potent_sulfur"),
             {"potent_sulfur_state", kind} <- Blocks.properties(state),
             into: %{},
             do: {state, String.to_atom(kind)}
  @states Map.new(@kinds, fn {state, kind} -> {kind, state} end)
  @first @kinds |> Map.keys() |> Enum.min()
  @last @kinds |> Map.keys() |> Enum.max()

  # The deepest water it works through and the cells its column can have.
  @deepest 4
  @reach 6 * @deepest
  @water Blocks.states("water")
  # What neither the gas nor a geyser gets through, one bit a state.
  @blocked (for state <- 0..(BlockFacts.count() - 1), into: <<>> do
              {shape, _} = Clip.collider(state, {0, 0, 0})
              open = shape.boxes == [] or BlockFacts.air?(state) or state in @water
              <<if(open, do: 0, else: 1)::1>>
            end)

  @nausea {:add, EffectTypes.id("nausea"), [{80, 0, true, true, true}]}
  @salt -904_011_478
  # `0.3F` and `0.2F`.
  @speed 0.30000001192092896
  @force 0.20000000298023224

  defguard sulfur?(state) when state in @first..@last

  @doc "The kind of a state: `:dry`, `:wet`, `:dormant`, `:erupting` or `:continuous`."
  def kind(state), do: Map.fetch!(@kinds, state)
  def state(kind), do: Map.fetch!(@states, kind)
  def reach, do: @reach
  def nausea, do: @nausea

  @doc "Whether the gas and a geyser pass a cell of `state` (`isGeyserPassableBlock`)."
  def open?(state) do
    skip = state
    <<_::bitstring-size(^skip), blocked::1, _::bitstring>> = @blocked
    blocked == 0
  end

  @doc """
  `findNoxiousGasSourceBlock`: how many blocks of water stand on it below the
  open cell its gas comes from, of the `cells` above it upward; nil where there
  is none.
  """
  def depth(cells), do: depth(cells, 0)

  defp depth([state | above], depth) when depth <= @deepest do
    cond do
      not open?(state) -> nil
      source?(state) -> depth(above, depth + 1)
      true -> depth
    end
  end

  defp depth(_, _), do: nil

  defp source?(state) do
    fluid = BlockFacts.fluid(state)
    fluid.kind == :water and fluid.source
  end

  @doc """
  The box a geyser under `depth` blocks of water throws things up in, and the
  upward speed from which on it adds none (`LAUNCH_ENTITY_TICKER`).
  """
  def column({x, y, z}, cells, depth) do
    height = cells |> Enum.take(6 * depth) |> Enum.take_while(&open?/1) |> length()
    # `expandTowards` of a column of nothing goes down a block.
    {low, high} = if height == 0, do: {y, y + 2}, else: {y + 1, y + 1 + height}
    {{x * 1.0, low * 1.0, z * 1.0, x + 1.0, high * 1.0, z + 1.0}, @speed + depth * 0.1}
  end

  @doc "What a geyser adds to an upward speed."
  def force, do: @force

  @doc "The box the gas at the open cell `{x, y, z}` looks for living things in."
  def cloud({x, y, z}), do: {x - 2.5, y * 1.0, z - 2.5, x + 3.5, y + 1.0, z + 3.5}

  @doc """
  `canBeReachedByNoxiousGas`: whether the gas at the cell `source` reaches eyes
  at `eye`, just over the water and in sight; `block` reads a state (nil for a
  cell that cannot be read).
  """
  def reaches?({sx, sy, sz}, {x, y, z} = eye, block) do
    {dx, dy, dz} = {x - sx - 0.5, y - sy - 0.5, z - sz - 0.5}
    below = {x, y - 1.0, z}
    at = cell(eye)

    dx * dx + dy * dy + dz * dz <= 9.0 and passes?(block.(at), &open?/1) and
      passes?(block.(cell(below)), &source?/1) and
      Clip.clip({sx + 0.5, sy - 0.5, sz + 0.5}, below, :none, block, :collider).miss
  end

  defp passes?(nil, _), do: false
  defp passes?(state, open?), do: open?.(state)

  defp cell({x, y, z}), do: {floor(x), floor(y), floor(z)}

  @doc """
  `SERVER_WAITING_COUNTDOWN_TICKER`, once a second: the countdown (seconds left,
  none at 0 or less) of a dormant or erupting one after it. It takes its turn
  at 0. A new one follows from the world's `seed`, its place and the water.
  """
  def countdown(kind, countdown, position, depth, seed) when countdown <= 0,
    do: max(turn(kind, position, depth, seed), 0) |> tick()

  def countdown(_kind, countdown, _position, _depth, _seed), do: tick(countdown)

  defp tick(0), do: 0
  defp tick(countdown), do: countdown - 1

  defp turn(kind, position, depth, seed) do
    random = Xoroshiro.new(Bitwise.bxor(seed, @salt)) |> Xoroshiro.at(position)

    if kind == :dormant do
      {draw, _} = Xoroshiro.next_int(random, 16)
      10 * (depth - 1) + 15 + draw
    else
      {draw, _} = random |> Xoroshiro.skip() |> Xoroshiro.next_int(2)
      depth - 1 + 1 + draw
    end
  end

  @doc "The kind that follows `kind` as its countdown ends."
  def next(:dormant), do: :erupting
  def next(:erupting), do: :dormant
end
