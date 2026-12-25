defmodule Valimc.Protocol.Instruments do
  @moduledoc """
  Goat horn instruments (VMC-043k2, `Instrument`): each one's sound, range in
  blocks, use time in ticks and wear, and which ones goats give.
  `scripts/AnimalOracle.java` writes the facts.
  """
  use Valimc.Data.Tags
  alias Valimc.Data.{Facts, TagFacts}
  alias Valimc.Protocol.{ItemStack, ItemTypes, LootComponents}

  @file_name "protocol/instruments.json"
  @external_resource Facts.path(@file_name)
  tagged(instruments(tags),
    do:
      Map.new(TagFacts.read!(@file_name, tags)["instruments"], fn {name, i} ->
        {name,
         %{
           name: name,
           sound: i["sound"],
           range: i["range"],
           ticks: i["ticks"],
           damage: i["damage"]
         }}
      end)
  )

  @component "minecraft:instrument"

  @doc "The instrument `stack` plays, or nil."
  def of(%ItemStack{} = stack), do: instruments()[name(stack)]
  def of(_), do: nil

  # A horn without one of its own plays its item's.
  defp name(stack) do
    cond do
      MapSet.member?(stack.removed, @component) ->
        nil

      own = stack.components[@component] ->
        own

      bytes = ItemTypes.defaults(stack.item_id).values[@component] ->
        {name, <<>>} = LootComponents.take_instrument(bytes)
        name

      true ->
        nil
    end
  end

  @doc "The instruments of a plain and a screaming goat's horns under `tags`, and a bare horn's."
  def goats(tags),
    do:
      @file_name
      |> TagFacts.read!(tags)
      |> Map.take(["regular", "screaming", "default"])
end
