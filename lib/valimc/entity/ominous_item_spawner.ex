defmodule Valimc.Entity.OminousItemSpawner do
  @moduledoc """
  What hangs over a player or a mob in an ominous trial (VMC-034u,
  `OminousItemSpawner`): it shows an item for a few seconds, tells that it is
  about to fall, and lets it go downwards: shot where a dispenser would shoot
  it, else dropped. Nothing moves, hurts or rides it.

  Its item and its delay are saved, how long it has been there is not: loaded
  again, it starts over.
  """
  alias Valimc.Entity.Body

  @type_name "minecraft:ominous_item_spawner"
  # `TICKS_BEFORE_ABOUT_TO_SPAWN_SOUND`.
  @warning 36

  @doc "Its type."
  def type, do: @type_name

  @doc "Its data and defaults."
  def data, do: %{item: nil, delay: 0, age: 0, world_tick: nil}

  @doc "One that lets `stack` go after `delay` ticks."
  def new(stack, delay) do
    {:ok, body} = Body.new(@type_name)
    %{body | data: %{body.data | item: stack, delay: delay}}
  end

  @doc "Its entity data beyond every entity's."
  def values(%Body{data: data}), do: [{:ominous_item, data.item, nil}]

  @doc """
  One tick of its `data`: `{data, :warn | nil}`, or `{:gone, stack}` with the
  item it lets go (nil for none).
  """
  def tick(%{delay: delay} = data) do
    age = data.age + 1

    cond do
      age >= delay -> {:gone, data.item}
      age == delay - @warning -> {%{data | age: age}, :warn}
      true -> {%{data | age: age}, nil}
    end
  end
end
