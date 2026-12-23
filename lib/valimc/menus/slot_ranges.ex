defmodule Valimc.Menus.SlotRanges do
  @moduledoc """
  The names commands give slots and the numbers behind them (`SlotRanges`,
  VMC-053q5). What a number means is its holder's (`Entity.getSlot`,
  `Container.getSlot`): a container counts from 0, a player's ender chest from
  200, a mob's bag from 300, a horse's from 500, and equipment has fixed ones.
  """

  @equipment %{
    98 => :mainhand,
    99 => :offhand,
    100 => :feet,
    101 => :legs,
    102 => :chest,
    103 => :head,
    105 => :body,
    106 => :saddle
  }

  numbered =
    for {prefix, first, size} <- [
          {"container.", 0, 54},
          {"hotbar.", 0, 9},
          {"inventory.", 9, 27},
          {"enderchest.", 200, 27},
          {"mob.inventory.", 300, 8},
          {"horse.", 500, 15},
          {"player.crafting.", 500, 4}
        ],
        range <-
          for(i <- 0..(size - 1), do: {"#{prefix}#{i}", [first + i]}) ++
            [{prefix <> "*", Enum.to_list(first..(first + size - 1))}],
        do: range

  @ranges Map.new(
            numbered ++
              [
                {"contents", [0]},
                {"weapon", [98]},
                {"weapon.mainhand", [98]},
                {"weapon.offhand", [99]},
                {"weapon.*", [98, 99]},
                {"armor.head", [103]},
                {"armor.chest", [102]},
                {"armor.legs", [101]},
                {"armor.feet", [100]},
                {"armor.body", [105]},
                {"armor.*", [103, 102, 101, 100, 105]},
                {"saddle", [106]},
                {"horse.chest", [499]},
                {"player.cursor", [499]}
              ]
          )

  @doc "The slot numbers of the range `name`, in order, or nil."
  def slots(name), do: @ranges[name]

  @doc "The names of all ranges, or of those of one slot."
  def names(:all), do: Map.keys(@ranges)
  def names(:single), do: for({name, [_]} <- @ranges, do: name)

  @doc "The equipment slot of a living entity that `slot` is, or nil."
  def equipment(slot), do: @equipment[slot]
end
