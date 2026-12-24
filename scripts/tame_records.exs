# Tame animals (wolves of VMC-043g, cats, ocelots and parrots of VMC-043h) and foxes, pandas and
# polar bears (VMC-043i) and sulfur cubes (VMC-043m6) between the oracles'
# rows and ours, for `check_animals` and `check_tame`: a scene's players are `<<1::64, n::64>>`, its mobs
# `<<id::64, 0::64>>`.
defmodule TameRecords do
  alias Valimc.Protocol.ItemStack
  alias Valimc.Native

  # What a row shows of each type as our data has it.
  @tamable ~w(age in_love tame sitting ordered)
  @plain %{
    "minecraft:wolf" => @tamable ++ ~w(variant collar interested anger_end),
    "minecraft:cat" => @tamable ++ ~w(variant collar lying relax crouching sprinting),
    "minecraft:parrot" => @tamable ++ ~w(variant),
    "minecraft:ocelot" => ~w(age in_love trusting crouching sprinting),
    "minecraft:fox" =>
      ~w(age in_love variant sitting crouching interested pouncing asleep faceplanted defending),
    "minecraft:panda" =>
      ~w(age in_love main_gene hidden_gene unhappy sneezes eating sneezing rolling sitting on_back),
    "minecraft:polar_bear" => ~w(age in_love standing anger_end),
    # VMC-046d3.
    "minecraft:nautilus" => @tamable ++ ~w(dash),
    "minecraft:zombie_nautilus" => @tamable ++ ~w(dash variant),
    "minecraft:sulfur_cube" => ~w(size age age_locked fuse pickup_timer),
    # VMC-046d4.
    "minecraft:happy_ghast" => ~w(age in_love still_timeout)
  }

  @doc "Whether `type` is one of these."
  def type?(type), do: is_map_key(@plain, type)

  @doc "The most health one of `type` has, `tame` or wild."
  def maximum("minecraft:wolf", tame), do: if(tame, do: 40.0, else: 8.0)
  def maximum("minecraft:parrot", _), do: 6.0
  def maximum("minecraft:panda", _), do: 20.0
  def maximum("minecraft:polar_bear", _), do: 30.0
  def maximum("minecraft:nautilus", _), do: 15.0
  def maximum("minecraft:zombie_nautilus", _), do: 15.0
  def maximum("minecraft:sulfur_cube", size), do: (size || 2) * 4.0
  def maximum("minecraft:happy_ghast", _), do: 20.0
  def maximum(_feline, _), do: 10.0

  @doc "A fresh `body` with a row's `data`, its health a tame or a wild one's."
  def put(body, data, health \\ nil) do
    own =
      for key <- @plain[body.type], Map.has_key?(data, key), into: %{}, do: {key(key), data[key]}

    own =
      if is_map_key(data, "owner"),
        do: Map.put(own, :owner, data["owner"] && <<1::64, data["owner"]::64>>),
        else: own

    own = if s = data["sound_variant"], do: Map.put(own, :sound_variant, s), else: own

    own =
      if is_map_key(data, "trusted"),
        do: Map.put(own, :trusted, for(n <- data["trusted"], do: <<1::64, n::64>>)),
        else: own

    own = if data["fuse"], do: Map.put(own, :max_fuse, max(data["fuse"], 0)), else: own
    own = if data["bred"], do: Map.put(own, :bred, true), else: own
    gene = gene(data["main_gene"], data["hidden_gene"])
    maximum = if gene == "weak", do: 10.0, else: maximum(body.type, data["tame"] || data["size"])
    living = body.mob.living
    living = %{living | health: %{living.health | maximum: maximum, value: health || maximum}}

    attributes =
      cond do
        data["tame"] == true and body.type == "minecraft:wolf" ->
          %{"minecraft:max_health" => %{base: 40.0, modifiers: []}}

        gene == "weak" ->
          %{"minecraft:max_health" => %{base: 10.0, modifiers: []}}

        data["size"] ->
          %{"minecraft:max_health" => %{base: maximum, modifiers: []}}

        # `Panda.setAttributes`: a lazy one's float speed.
        gene == "lazy" ->
          speed = Valimc.Data.Float32.round(0.07)
          %{"minecraft:movement_speed" => %{base: speed, modifiers: []}}

        true ->
          body.mob.attributes
      end

    equipment =
      cond do
        data["armor"] -> %{body: armor(data["armor"])}
        data["block"] -> %{body: item(data["block"], 1)}
        data["stew"] -> %{mainhand: stew(data["holds"], data["stew"])}
        data["holds"] -> %{mainhand: item(data["holds"], 1)}
        body.type =~ ~r/nautilus|happy_ghast/ -> worn_by(data)
        true -> %{}
      end

    mob = %{body.mob | living: living, attributes: attributes, equipment: equipment}
    %{body | data: Map.merge(body.data, own), mob: mob}
  end

  @doc "What a row shows of `body`."
  def data(body) do
    data = body.data

    Map.new(@plain[body.type], &{&1, Map.fetch!(data, key(&1))})
    |> Map.merge(owner(data))
    |> Map.merge(own(body))
  end

  # The gene a panda shows: a brown or weak main one only by both.
  defp gene(main, hidden) when main in ["brown", "weak"],
    do: if(main == hidden, do: main, else: "normal")

  defp gene(main, _hidden), do: main

  defp owner(%{owner: owner}), do: %{"owner" => with(<<1::64, n::64>> <- owner, do: n)}
  defp owner(_), do: %{}

  defp own(%{type: "minecraft:wolf", data: data} = body) do
    %{
      "angry_at" => whom(data.angry_at),
      "armor" => with(%{} = armor <- body.mob.equipment[:body], do: worn(armor))
    }
  end

  defp own(%{type: "minecraft:fox", data: data} = body) do
    effects =
      for {id, [rung | _]} <- Enum.sort(body.mob.living.effects),
          do: [id, elem(rung, 0), elem(rung, 1)]

    body
    |> holds()
    |> Map.merge(%{
      "trusted" => for(<<1::64, n::64>> <- data.trusted, do: n),
      "effects" => effects
    })
    |> Map.merge(stewed(body.mob.equipment[:mainhand]))
  end

  defp own(%{type: "minecraft:panda"} = body), do: holds(body)
  defp own(%{type: "minecraft:polar_bear", data: data}), do: %{"angry_at" => whom(data.angry_at)}

  defp own(%{type: type} = body) when type in ~w(minecraft:nautilus minecraft:zombie_nautilus) do
    Map.put(kept(body), "saddle", is_map(body.mob.equipment[:saddle]))
  end

  defp own(%{type: "minecraft:sulfur_cube", mob: mob}) do
    held = mob.equipment[:body]
    %{"block" => held && Valimc.Protocol.ItemTypes.item(held.item_id)["name"]}
  end

  defp own(%{type: "minecraft:happy_ghast"} = body), do: kept(body)

  defp own(_body), do: %{}

  # Its air, what it wears and its home.
  defp kept(body) do
    home = with {{x, y, z}, radius} <- Map.get(body.mob, :home), do: [x, y, z, radius]
    worn = held(body.mob.equipment[:body])
    %{"air" => body.mob.living.air_supply, "worn" => worn, "home" => home}
  end

  defp held(nil), do: nil

  defp held(stack),
    do: [Valimc.Protocol.ItemTypes.item(stack.item_id)["name"], stack.count, worn(stack)]

  # A nautilus's saddle and armour, a happy ghast's harness.
  defp worn_by(data) do
    for {slot, [name, count, damage]} <- [
          saddle: data["saddle"] && ["minecraft:saddle", 1, 0],
          body: data["worn"]
        ],
        into: %{},
        do: {slot, item(name, count, damage)}
  end

  defp whom(<<1::64, n::64>>), do: n
  defp whom(<<id::64, 0::64>>), do: id
  defp whom(nil), do: nil

  # A child's data alone has nothing in its mouth.
  # A suspicious stew's effects, each `[name, ticks]` in a row.
  defp stew(name, effects) do
    effects = for [id, ticks] <- effects, do: {id, ticks}
    %{item(name, 1) | components: %{"minecraft:suspicious_stew_effects" => effects}}
  end

  defp stewed(%{components: %{"minecraft:suspicious_stew_effects" => effects}}),
    do: %{"stew" => for({id, ticks} <- effects, do: [id, ticks])}

  defp stewed(_), do: %{}

  defp holds(body) do
    held = body.mob.equipment[:mainhand]
    %{"holds" => held && Valimc.Protocol.ItemTypes.item(held.item_id)["name"]}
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

  @doc "Player `p` uses one `item` (a name, or nil) on animal `id`: the events."
  def hand(ref, id, item, p) do
    ways = {p.mode == :creative, false, 0.0, true}
    who = {p.uuid, {p.x, p.y, p.z}, p.id, p.width, p.height}
    stack = item && ItemStack.new(item)

    case Native.mob_section_interact(ref, id, stack, who, ways, []) do
      {:ok, {{:done, _, _, events, _, _, _, _, _, _}, _, _}} -> events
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

  @doc "The players a step's animal struck."
  def hits(step), do: for({:attack, {:player, <<1::64, n::64>>}} <- step.effects, do: n)

  defp key(key), do: String.to_atom(key)
end
