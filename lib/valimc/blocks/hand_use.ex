defmodule Valimc.Blocks.HandUse do
  @moduledoc """
  What a player's hand does to a plain block (VMC-005e): cakes are eaten and
  take a candle (`CakeBlock`, `CandleCakeBlock`), flower pots take and give a
  plant (`FlowerPotBlock`), cauldrons are filled, emptied and washed in
  (`CauldronInteractions`), redstone ore lights up, copper golem statues
  strike another pose or come to life (`CopperGolemStatueBlock`, VMC-043m2),
  and composters take an item or give their bone meal (`ComposterBlock`,
  VMC-043n2).
  `use/3` decides; the section changes the block
  (`Valimc.World.Section.Hands`) and the player's session its hand
  (`Valimc.Player.Hand`).
  """
  use Valimc.Data.Tags
  alias Valimc.Blocks.{BlockData, Composter, Placement, RedstoneOre}
  alias Valimc.Data.{BlockFacts, Blocks}
  alias Valimc.Protocol.{ItemStack, ItemTypes, PotionContents}

  @air Blocks.default_state("air")
  @cake Blocks.states("cake")
  @bites 0..6 |> Map.new(&{Blocks.state("cake", %{"bites" => "#{&1}"}), &1})
  @slices Map.new(@bites, fn {state, bites} -> {bites, state} end)

  # The cake each candle makes (`CandleCakeBlock.byCandle`).
  @cakes for block <- Blocks.classes()["CandleBlock"],
             name = Blocks.name(block),
             into: %{},
             do: {ItemTypes.id(name), Blocks.default_state(name <> "_cake")}
  @candle_cakes for {_, state} <- @cakes,
                    state <- Blocks.states(Blocks.name(Blocks.block_id(state))),
                    into: MapSet.new(),
                    do: state
  tagged(candles(tags), do: Map.take(@cakes, ids(tags, "item", "candles")))
  @lighters Enum.map(~w(flint_and_steel fire_charge), &ItemTypes.id/1)

  @pot Blocks.default_state("flower_pot")
  @plants for block <- 0..(Blocks.block_count() - 1),
              state = Blocks.states(Blocks.name(block)).first,
              Blocks.class(state) == "FlowerPotBlock" and state != @pot,
              into: %{},
              do: {state, BlockData.item(state)}
  @potted Map.new(@plants, fn {state, item} -> {item, state} end)

  @cauldron Blocks.default_state("cauldron")
  @lava Blocks.default_state("lava_cauldron")
  @layered for {kind, name} <- [water: "water_cauldron", snow: "powder_snow_cauldron"],
               level <- 1..3,
               into: %{},
               do: {Blocks.state(name, %{"level" => "#{level}"}), {kind, level}}
  @levels Map.new(@layered, fn {state, key} -> {key, state} end)
  @buckets %{
    ItemTypes.id("water_bucket") => {{:water, 3}, "minecraft:item.bucket.empty"},
    ItemTypes.id("lava_bucket") => {:lava, "minecraft:item.bucket.empty_lava"},
    ItemTypes.id("powder_snow_bucket") => {{:snow, 3}, "minecraft:item.bucket.empty_powder_snow"}
  }
  @filled %{
    {:water, 3} => {"water_bucket", "minecraft:item.bucket.fill"},
    :lava => {"lava_bucket", "minecraft:item.bucket.fill_lava"},
    {:snow, 3} => {"powder_snow_bucket", "minecraft:item.bucket.fill_powder_snow"}
  }
  @bucket ItemTypes.id("bucket")
  @bottle ItemTypes.id("glass_bottle")
  @potion ItemTypes.id("potion")
  @water Valimc.Data.PotionTypes.id("water")
  tagged(washable(tags), do: MapSet.new(ids(tags, "item", "cauldron_can_remove_dye")))
  @dye "minecraft:dyed_color"
  @patterns "minecraft:banner_patterns"
  @shulker_box ItemTypes.id("shulker_box")
  @dyed_boxes for block <- Blocks.classes()["ShulkerBoxBlock"],
                  id = ItemTypes.id(Blocks.name(block)),
                  id != @shulker_box,
                  into: MapSet.new(),
                  do: id

  @poses ~w(standing sitting running star)
  @statues for class <- ~w(CopperGolemStatueBlock WeatheringCopperGolemStatueBlock),
               id <- Blocks.classes()[class],
               state <- Blocks.states(Blocks.name(id)),
               props = Map.new(Blocks.properties(state)),
               into: %{},
               do:
                 {state,
                  Blocks.state(Blocks.name(id), %{
                    props
                    | "copper_golem_pose" =>
                        Enum.at(
                          @poses,
                          Enum.find_index(@poses, &(&1 == props["copper_golem_pose"])) - 3
                        )
                  })}
  @waxed_statues for {state, _} <- @statues,
                     Blocks.class(state) == "CopperGolemStatueBlock",
                     into: MapSet.new(),
                     do: state
  @bare_statues Blocks.states("copper_golem_statue")
  @composters Composter.states()
  tagged(axes(tags), do: ids(tags, "item", "axes"))
  @honeycomb ItemTypes.id("honeycomb")

  @usable [
            @cake,
            Map.keys(@statues),
            Map.keys(@layered),
            Map.keys(@plants),
            @composters,
            [@pot, @cauldron, @lava]
          ]
          |> Enum.flat_map(&Enum.to_list/1)
          |> MapSet.new()
          |> MapSet.union(@candle_cakes)

  @doc "Whether `state` is one this module knows a use of."
  def usable?(state), do: MapSet.member?(@usable, state) or RedstoneOre.ore?(state)

  @doc """
  What using `held` (or nil) on `state` does: `:pass` (the item's own use goes
  on), `:consume` (the use ends, nothing changes) or

  - `to`: the block then,
  - `hand`: `:keep`, `:one` (one is used up), `{:fill, stack}` and `{:wash,
    stack}` (`ItemUtils.createFilledResult`, limited in creative or not),
    `{:become, stack}`, `{:give, stack}`, `:wear`,
  - `stats`, `sound` (for everyone, or nil), `eat` (a slice), `spill` (the
    loot of the block before drops), `pass` (the item's use goes on after it),
    `golem` (a statue comes to life), `compost` (the data of a composter's
    fill event, or nil), `produce` (it gives its bone meal).

  `context` holds `:hand` (`useWithoutItem` is the main hand's), `:hungry`
  (`Player.canEat(false)`), `:submerged` (water above the block) and `:roll`
  (0..99, a composter's chance).
  """
  def use(state, held, context) do
    with :empty_hand <- use_item(state, held, context),
         do: if(context.hand == :main, do: use_hand(state, context), else: :pass)
  end

  ## `useItemOn`

  # An axe wakes a statue nothing has weathered; one waxed takes honeycomb as
  # any other touch.
  defp use_item(state, held, _) when is_map_key(@statues, state) do
    item = held && held.item_id
    waxed = MapSet.member?(@waxed_statues, state)

    cond do
      item in axes() and state in @bare_statues ->
        change(BlockFacts.fluid_remains(state), hand: :wear, golem: true)

      item in axes() or (item == @honeycomb and not waxed) ->
        :pass

      true ->
        change(:erlang.map_get(state, @statues),
          sound: "minecraft:entity.copper_golem_become_statue"
        )
    end
  end

  defp use_item(state, held, _) when is_map_key(@bites, state) do
    case held && candles()[held.item_id] do
      to when to != nil and :erlang.map_get(state, @bites) == 0 ->
        change(to, hand: :one, stats: [used(held)], sound: "minecraft:block.cake.add_candle")

      _ ->
        :empty_hand
    end
  end

  # A full one takes no more and still ends the use.
  defp use_item(state, held, context) when state in @composters do
    chance = Composter.chance(held)

    cond do
      chance == nil or Composter.ready?(state) ->
        :empty_hand

      Composter.takes?(state) ->
        {to, data} = Composter.fill(state, chance, context.roll)
        change(to, hand: :one, stats: [used(held)], compost: data)

      true ->
        :consume
    end
  end

  defp use_item(@pot, held, _) do
    case held && @potted[held.item_id] do
      nil -> :empty_hand
      to -> change(to, hand: :one, stats: [:pot_flower])
    end
  end

  defp use_item(state, held, _) when is_map_key(@plants, state),
    do: if(held != nil and is_map_key(@potted, held.item_id), do: :consume, else: :empty_hand)

  defp use_item(state, held, context) do
    cond do
      MapSet.member?(@candle_cakes, state) ->
        if held != nil and held.item_id in @lighters, do: :pass, else: :empty_hand

      RedstoneOre.ore?(state) ->
        change(RedstoneOre.lights(state) || state,
          pass: held != nil and Placement.block_item?(held.item_id)
        )

      held == nil ->
        :empty_hand

      true ->
        cauldron(content(state), held, context)
    end
  end

  defp content(@cauldron), do: :empty
  defp content(@lava), do: :lava
  defp content(state), do: @layered[state]

  defp cauldron(_content, %{item_id: item} = held, context) when is_map_key(@buckets, item) do
    {to, sound} = @buckets[item]

    if to != {:water, 3} and context.submerged do
      :consume
    else
      change(state(to),
        hand: {:fill, ItemStack.new("bucket")},
        stats: [:fill_cauldron, used(held)],
        sound: sound
      )
    end
  end

  defp cauldron(content, %{item_id: @bucket} = held, _) do
    case @filled[content] do
      nil ->
        :empty_hand

      {bucket, sound} ->
        change(@cauldron,
          hand: {:fill, ItemStack.new(bucket)},
          stats: [:use_cauldron, used(held)],
          sound: sound
        )
    end
  end

  defp cauldron({:water, level}, %{item_id: @bottle} = held, _) do
    change(lower(level),
      hand: {:fill, water_bottle()},
      stats: [:use_cauldron, used(held)],
      sound: "minecraft:item.bottle.fill"
    )
  end

  defp cauldron(content, %{item_id: @potion} = held, _)
       when content in [:empty, {:water, 1}, {:water, 2}] do
    if water_bottle?(held) do
      level = if content == :empty, do: 1, else: elem(content, 1) + 1

      change(state({:water, level}),
        hand: {:fill, ItemStack.new("glass_bottle")},
        stats: [:use_cauldron, used(held)],
        sound: "minecraft:item.bottle.empty"
      )
    else
      :empty_hand
    end
  end

  defp cauldron({:water, level}, held, _) do
    cond do
      MapSet.member?(washable(), held.item_id) and is_map_key(held.components, @dye) ->
        washed = %{held | components: Map.delete(held.components, @dye)}
        change(lower(level), hand: {:become, washed}, stats: [:clean_armor])

      match?([_ | _], held.components[@patterns]) ->
        washed =
          case Enum.drop(held.components[@patterns], -1) do
            [] -> %{held | components: Map.delete(held.components, @patterns)}
            left -> put_in(held.components[@patterns], left)
          end

        change(lower(level), hand: {:wash, %{washed | count: 1}}, stats: [:clean_banner])

      MapSet.member?(@dyed_boxes, held.item_id) ->
        washed = %{held | item_id: @shulker_box, count: 1}
        change(lower(level), hand: {:wash, washed}, stats: [:clean_shulker_box])

      true ->
        :empty_hand
    end
  end

  defp cauldron(_, _, _), do: :empty_hand

  ## `useWithoutItem`

  defp use_hand(state, %{hungry: hungry}) when is_map_key(@bites, state),
    do: if(hungry, do: eat(:erlang.map_get(state, @bites), []), else: :pass)

  defp use_hand(state, _) when state in @composters do
    if Composter.ready?(state), do: change(Composter.state(0), produce: true), else: :pass
  end

  defp use_hand(@pot, _), do: :consume

  defp use_hand(state, _) when is_map_key(@plants, state),
    do: change(@pot, hand: {:give, %ItemStack{item_id: :erlang.map_get(state, @plants)}})

  defp use_hand(state, %{hungry: hungry}) do
    if hungry and MapSet.member?(@candle_cakes, state), do: eat(0, spill: true), else: :pass
  end

  defp eat(bites, more) do
    change(Map.get(@slices, bites + 1, @air), [eat: true, stats: [:eat_cake_slice]] ++ more)
  end

  @doc "The water bottle a bottle becomes."
  def water_bottle do
    contents = %{PotionContents.empty() | potion: @water}
    %{ItemStack.new("potion") | components: %{"minecraft:potion_contents" => contents}}
  end

  @doc "Whether `stack` is a potion of plain water."
  def water_bottle?(%ItemStack{item_id: @potion} = stack),
    do: PotionContents.of(stack).potion == @water

  def water_bottle?(_), do: false

  @doc "Whether water stands in `state` (a cauldron below it takes no lava or snow)."
  def water?(state), do: BlockFacts.fluid(state).kind == :water

  defp change(to, more) do
    Map.merge(
      %{
        to: to,
        hand: :keep,
        stats: [],
        sound: nil,
        eat: false,
        spill: false,
        pass: false,
        golem: false,
        compost: nil,
        produce: false
      },
      Map.new(more)
    )
  end

  defp used(held), do: {:used, held.item_id}
  defp lower(1), do: @cauldron
  defp lower(level), do: state({:water, level - 1})
  defp state(:lava), do: @lava
  defp state(layers), do: @levels[layers]
end
