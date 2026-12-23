# Wolves between the oracles' rows and ours (VMC-043g), for `check_animals`
# and `check_wolves`: a scene's players are `<<1::64, n::64>>`, its mobs
# `<<id::64, 0::64>>`.
defmodule WolfRecords do
  alias Valimc.Protocol.ItemStack
  alias Valimc.Native

  @plain ~w(age in_love variant collar interested tame sitting ordered anger_end)

  @doc "A fresh wolf's `body` with a row's `data`, its health a tame or a wild one's."
  def put(body, data, health \\ nil) do
    own = for key <- @plain, Map.has_key?(data, key), into: %{}, do: {key(key), data[key]}
    own = Map.put(own, :owner, data["owner"] && <<1::64, data["owner"]::64>>)
    own = if s = data["sound_variant"], do: Map.put(own, :sound_variant, s), else: own
    maximum = if data["tame"], do: 40.0, else: 8.0
    living = body.mob.living
    living = %{living | health: %{living.health | maximum: maximum, value: health || maximum}}

    attributes =
      if data["tame"],
        do: %{"minecraft:max_health" => %{base: 40.0, modifiers: []}},
        else: body.mob.attributes

    equipment = if data["armor"], do: %{body: armor(data["armor"])}, else: %{}
    mob = %{body.mob | living: living, attributes: attributes, equipment: equipment}
    %{body | data: Map.merge(body.data, own), mob: mob}
  end

  @doc "What a row shows of the wolf `body`."
  def data(body) do
    data = body.data

    Map.new(@plain, &{&1, Map.fetch!(data, key(&1))})
    |> Map.merge(%{
      "owner" => with(<<1::64, n::64>> <- data.owner, do: n),
      "angry_at" =>
        case data.angry_at do
          <<1::64, n::64>> -> n
          <<id::64, 0::64>> -> id
          nil -> nil
        end,
      "armor" => with(%{} = armor <- body.mob.equipment[:body], do: worn(armor))
    })
  end

  def armor(damage), do: item("minecraft:wolf_armor", 1, damage)

  def item(name, count, damage \\ 0)
  def item("minecraft:air", _, _), do: nil

  def item(name, count, damage) do
    stack = ItemStack.new(name, count)

    if damage > 0,
      do: %{stack | components: Map.put(stack.components, "minecraft:damage", damage)},
      else: stack
  end

  def worn(stack), do: ItemStack.component(stack, "minecraft:damage") || 0

  @doc "A sensed player as a hit's attacker."
  def player(p),
    do: %{
      uuid: p.uuid,
      entity_id: p.id,
      player: true,
      type: "minecraft:player",
      mainhand: nil
    }

  @doc "Player `p` uses one `item` (a name, or nil) on wolf `id`: the events."
  def hand(ref, id, item, p) do
    ways = {p.mode == :creative, false, 0.0}
    who = {p.uuid, {p.x, p.y, p.z}, p.id, p.width, p.height}
    stack = item && ItemStack.new(item)

    case Native.mob_section_interact(ref, id, stack, who, ways, []) do
      {:ok, {{:done, _, _, events, _, _, _, _, _}, _, _}} -> events
      {:ok, {outcome, _, _}} when outcome in [:pass, :consume] -> []
    end
  end

  @doc """
  Player `p` with what it fought by `tick`, of its `acts` on the scene's
  `entries`: `hurt_by` (forgotten as a source after 100 ticks) and `hurt`.
  """
  def fights(p, acts, entries, tick) do
    last = fn what ->
      case Enum.filter(acts, &(&1["what"] == what and &1["tick"] <= tick)) do
        [] ->
          nil

        found ->
          act = List.last(found)
          {id, _} = Enum.at(entries, act["mob"])
          {{:mob, <<id::64, 0::64>>}, act["tick"] + 1}
      end
    end

    case {last.("hurt_by"), last.("hurt")} do
      {nil, nil} ->
        p

      {by, hurt} ->
        avenged = by != nil and tick + 1 - elem(by, 1) <= 100
        Map.put(p, :fights, %{hurt_by: by, avenged: avenged, hurt: hurt})
    end
  end

  @doc "The players a step's wolf struck."
  def hits(step), do: for({:attack, {:player, <<1::64, n::64>>}} <- step.effects, do: n)

  defp key(key), do: String.to_atom(key)
end
