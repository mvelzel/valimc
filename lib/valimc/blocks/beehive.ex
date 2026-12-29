defmodule Valimc.Blocks.Beehive do
  @moduledoc """
  Beehives and bee nests (`BeehiveBlock`, VMC-043j2): how full of honey a
  state is, where its front faces, and whether a campfire's smoke calms the
  bees in one.
  """
  alias Valimc.Blocks.Campfire
  alias Valimc.Data.Blocks
  alias Valimc.Physics.Clip

  @names ~w(beehive bee_nest)
  @steps %{
    "north" => {0, 0, -1},
    "south" => {0, 0, 1},
    "west" => {-1, 0, 0},
    "east" => {1, 0, 0}
  }
  @hives for name <- @names,
             state <- Blocks.states(name),
             properties = Map.new(Blocks.properties(state)),
             into: %{},
             do:
               {state,
                {String.to_integer(properties["honey_level"]),
                 Map.fetch!(@steps, properties["facing"])}}
  @full 5
  # Scaffolding is solid to what is no entity (`CollisionContext.empty`).
  @scaffolding Map.new(Blocks.states("scaffolding"), &{&1, true})
  # `CampfireBlock.SHAPE_VIRTUAL_POST`: what stops the smoke.
  @post {0.375, 0.0, 0.375, 0.625, 1.0, 0.625}

  unless map_size(@hives) == 48, do: raise("Wrong beehive states")

  def hive?(state), do: is_map_key(@hives, state)

  @doc "The honey level of a hive's state; nil for any other block's."
  def honey(state) do
    case @hives do
      %{^state => {honey, _}} -> honey
      _ -> nil
    end
  end

  @doc "Whether shears or a bottle take the honey of a block of `state`."
  def full?(state), do: honey(state) == @full

  @doc """
  The hive's state after a bee brought nectar (`random` draws below its
  argument): one level more, rarely two.
  """
  def filled(state, random) do
    level = honey(state)

    if level < @full,
      do: with_honey(state, min(@full, level + if(random.(100) == 0, do: 2, else: 1))),
      else: state
  end

  def with_honey(state, level) do
    properties = Map.new(Blocks.properties(state))

    Blocks.state(
      Blocks.name(Blocks.block_id(state)),
      Map.put(properties, "honey_level", "#{level}")
    )
  end

  @doc "The step from a hive to the cell its bees come out into."
  def facing(state), do: elem(Map.fetch!(@hives, state), 1)

  @doc "Whether bees come out into the cell in front, holding `state`: nothing there collides."
  def open?(state, _cell) when is_map_key(@scaffolding, state), do: false
  def open?(state, cell), do: elem(Clip.collider(state, cell), 0).boxes == []

  @doc """
  `CampfireBlock.isSmokeyPos`: whether a lit campfire is within five blocks
  below `position`, with nothing in the smoke's way but what stands right on
  it. `read` gives a cell's state, or nil.
  """
  def smokey?({x, y, z}, read) do
    Enum.reduce_while(1..5, false, fn down, _ ->
      cell = {x, y - down, z}
      state = read.(cell) || 0

      cond do
        Campfire.smokes?(state) -> {:halt, true}
        stops?(state, cell) -> {:halt, Campfire.smokes?(read.({x, y - down - 1, z}) || 0)}
        true -> {:cont, false}
      end
    end)
  end

  defp stops?(state, _cell) when is_map_key(@scaffolding, state), do: true

  defp stops?(state, cell) do
    {%{boxes: boxes}, {ox, _, oz}} = Clip.collider(state, cell)
    {x0, y0, z0, x1, y1, z1} = @post

    Enum.any?(boxes, fn {a0, b0, c0, a1, b1, c1} ->
      a0 + ox < x1 and a1 + ox > x0 and b0 < y1 and b1 > y0 and c0 + oz < z1 and c1 + oz > z0
    end)
  end
end
