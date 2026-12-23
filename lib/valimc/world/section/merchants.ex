defmodule Valimc.World.Section.Merchants do
  @moduledoc """
  Villagers' and wandering traders' trades in the section that holds them
  (VMC-044b): their offers, drawn when first asked and after a level, with an
  exploration map's structure search queued one at a time; and the changes a
  zombie's kill and a cure make to a villager (VMC-044c3).
  """
  import Valimc.World.Section
  alias Valimc.Native
  alias Valimc.Entity.{ExperienceOrbs, Store}
  alias Valimc.World.{Clock, Jobs}
  alias Valimc.World.Scoreboard.Feed

  @villager "minecraft:villager"
  @trader "minecraft:wandering_trader"
  @spawn_egg Valimc.Protocol.ItemTypes.id("villager_spawn_egg")

  # `Villager.mobInteract` and `WanderingTrader.mobInteract`: a busy,
  # sleeping or dead merchant (or a spawn egg) passes; a baby villager is
  # unhappy; offers are made when first asked; without offers a villager
  # is unhappy (main hand) and the use is taken; otherwise it trades with
  # the player, whose session opens the menu (`merchant` in the reply).
  def merchant_interact(state, %{native: ref, body: %{type: type}, entity: e}, id, request)
      when type in [@villager, @trader] do
    villager = type == @villager
    {view, state} = merchant_act(state, ref, id, :view)
    taken = {:ok, %{hand: :keep, swing: false, others: nil}}

    cond do
      match?(%{item_id: @spawn_egg}, request.item) or not view.alive or view.trading != nil or
        (villager and view.sleeping) or (not villager and view.baby) ->
        :pass

      villager and view.baby ->
        {_, state} = merchant_act(state, ref, id, :unhappy)
        {:merchant, taken, state}

      true ->
        case ensure_offers(state, ref, id, e, view) do
          {:pending, state} ->
            {:merchant, taken, state}

          {[], state} ->
            state =
              if villager and Map.get(request, :hand, :main) == :main,
                do: elem(merchant_act(state, ref, id, :unhappy), 1),
                else: state

            {:merchant, taken, state}

          {_offers, state} ->
            {_, state} =
              merchant_act(state, ref, id, {:start, request.player, Map.get(request, :hero)})

            # `updateSpecialPrices` priced them for the player.
            {%{offers: offers}, state} = merchant_act(state, ref, id, :view)

            trade = %{
              uuid: e.uuid,
              villager: villager,
              offers: offers,
              level: if(villager, do: view.level, else: 1),
              xp: if(villager, do: view.xp, else: 0),
              title: merchant_title(view)
            }

            {:merchant, {:ok, %{hand: :keep, swing: not villager, others: nil, merchant: trade}},
             state}
        end
    end
  end

  def merchant_interact(_state, _entry, _id, _request), do: :pass

  # `getDisplayName`: its name, else its profession's or the trader's.
  defp merchant_title(%{custom_name: name}) when name != nil, do: name

  defp merchant_title(%{type: @villager, profession: "minecraft:" <> profession}),
    do: Valimc.Text.translatable("entity.minecraft.villager." <> profession)

  defp merchant_title(_view), do: Valimc.Text.translatable("entity.minecraft.wandering_trader")

  def merchant_act(state, ref, id, action) do
    case Native.mob_section_merchant(ref, id, action) do
      {:ok, {result, events, {position, row}}} ->
        {result,
         put_entities(state, Store.native_change(state.entities.store, id, position, row, events))}

      _ ->
        {{:error, :missing}, state}
    end
  end

  defp merchant_of(view, {x, y, z}, level) do
    %{
      profession: if(view.type == @villager, do: view.profession),
      level: level,
      # A wandering trader has no villager variant: no predicate holds.
      villager_type: view.villager_type || "",
      position: {x, y, z}
    }
  end

  # `getOffers`: made at its level the first time (`updateTrades`).
  defp ensure_offers(state, _ref, _id, _e, %{offers: offers}) when is_list(offers),
    do: {offers, state}

  defp ensure_offers(state, ref, id, e, view) do
    level = if view.type == @villager, do: view.level, else: 0
    merchant = merchant_of(view, {e.x, e.y, e.z}, level)

    # A merchant already waiting for its map's search asks for no second one.
    if Enum.any?(state.trade_waiting, &(&1.uuid == e.uuid and not &1.append)) do
      {:pending, start_trade_locate(state)}
    else
      case draw_offers(state, %{uuid: e.uuid, merchant: merchant, answers: [], append: false}) do
        {:ok, offers, state} ->
          {_, state} = merchant_act(state, ref, id, {:offers, offers})
          {offers, state}

        {:pending, state} ->
          {:pending, state}
      end
    end
  end

  # `increaseMerchantCareer`'s `updateTrades`: the new level's offers join.
  def level_up_offers(state, ref, id, uuid, at, traded) do
    {view, state} = merchant_act(state, ref, id, :view)
    merchant = merchant_of(view, at, traded.level)

    case draw_offers(state, %{uuid: uuid, merchant: merchant, answers: [], append: true}) do
      {:ok, more, state} ->
        offers = traded.offers ++ more
        {_, state} = merchant_act(state, ref, id, {:offers, offers})
        {offers, state}

      {:pending, state} ->
        {traded.offers, state}
    end
  end

  # A draw, or a structure search queued for its exploration map.
  defp draw_offers(state, waiting) do
    case Valimc.World.Trades.draw(waiting.merchant, waiting.answers) do
      {:ok, offers} ->
        {:ok, offers, state}

      {:locate, tag, radius} ->
        {:pending, queue_trade_locate(state, Map.put(waiting, :tag, {tag, radius}))}

      {:error, reason} ->
        require Logger
        Logger.warning("Merchant offers not drawn: #{inspect(reason)}")
        {:pending, state}
    end
  end

  defp queue_trade_locate(state, waiting) do
    waiting = %{waiting | tag: elem(waiting.tag, 0)} |> Map.put(:radius, elem(waiting.tag, 1))

    if length(state.trade_waiting) >= 64 do
      state
    else
      start_trade_locate(%{state | trade_waiting: state.trade_waiting ++ [waiting]})
    end
  end

  # The first waiting merchant's search, one at a time. A search the workers
  # had no room for starts with a later tick's.
  def start_trade_locate(%{trade_waiting: [waiting | _]} = state) do
    if Jobs.running?(state.jobs, :trade_locate) do
      state
    else
      dimension = state.dimension
      members = Valimc.Blocks.Loot.structure_tag(waiting.tag)
      {x, y, z} = waiting.merchant.position
      origin = {floor(x), floor(y), floor(z)}
      radius = min(waiting.radius, 100)

      work = fn ->
        case Valimc.Worldgen.Locate.nearest(dimension, members, origin, radius) do
          {:ok, {x, y, z, _id}} -> {:ok, {x, y, z}}
          result -> result
        end
      end

      case start_job(state, :trade_locate, work,
             supervisor: Valimc.TransferWorkers,
             deadline: 60_000,
             data: %{uuid: waiting.uuid}
           ) do
        {:ok, state} -> state
        {:error, _} -> state
      end
    end
  end

  def start_trade_locate(state), do: state

  # The draw again with the answers so far; offers made join the merchant,
  # if it is still here and still wants them.
  def waiting_draw(state, waiting) do
    state =
      case draw_offers(state, Map.delete(waiting, :tag) |> Map.delete(:radius)) do
        {:ok, offers, state} -> place_offers(state, waiting, offers)
        {:pending, state} -> state
      end

    start_trade_locate(state)
  end

  defp place_offers(state, waiting, offers) do
    store = state.entities.store

    with {:ok, {_, id, _}} <- Store.find(store, waiting.uuid),
         %{native: ref} when ref != nil <- store.entries[id] do
      {view, state} = merchant_act(state, ref, id, :view)

      cond do
        waiting.append and is_list(view.offers) ->
          elem(merchant_act(state, ref, id, {:offers, view.offers ++ offers}), 1)

        not waiting.append and view.offers == nil ->
          elem(merchant_act(state, ref, id, {:offers, offers}), 1)

        true ->
          state
      end
    else
      _ -> state
    end
  end

  # `shouldRestock`'s `getOffers`: a merchant without offers draws them now,
  # with the demand updates a new day's catch-up owes them (VMC-044b3).
  def offers_wanted({uuid, owed}, state) do
    store = state.entities.store

    with false <- Enum.any?(state.trade_waiting, &(&1.uuid == uuid)),
         {:ok, {_, id, _}} <- Store.find(store, uuid),
         %{native: ref, entity: e} when ref != nil <- store.entries[id],
         {%{offers: nil} = view, state} <- merchant_act(state, ref, id, :view),
         {offers, state} when is_list(offers) <- ensure_offers(state, ref, id, e, view) do
      owed_offers =
        Enum.reduce(1..owed//1, offers, fn _, o -> Valimc.Menus.Offers.update_demand(o) end)

      if owed > 0,
        do: elem(merchant_act(state, ref, id, {:offers, owed_offers}), 1),
        else: state
    else
      {:pending, state} -> state
      {_view, %{} = state} -> state
      _ -> state
    end
  end

  # `convertVillagerToZombieVillager` (VMC-044c3): the killed villager
  # becomes a zombie villager with its villager data, finalized flag,
  # gossip, offers (drawn now if it had none, as `getOffers` would) and
  # experience; it leaves no death drops.
  def zombify(state, uuids) do
    special = special_difficulty()

    Enum.reduce(uuids, state, fn uuid, state ->
      store = state.entities.store

      with {:ok, {_, id, _}} <- Store.find(store, uuid),
           %{kind: :mob, native: ref, entity: e} when ref != nil <- store.entries[id],
           {view, state} <- merchant_act(state, ref, id, :view),
           {offers, state} when is_list(offers) <- zombified_offers(state, ref, id, e, view),
           %{revision: revision} = entry <- state.entities.store.entries[id],
           {:ok, record} <-
             converted(
               entry,
               id,
               :crypto.strong_rand_bytes(16),
               "minecraft:zombie_villager",
               special,
               {e.x, e.y, e.z}
             ) do
        {:ok, villager} = merchant_data(ref, id)

        record = %{
          record
          | data: %{
              record.data
              | villager: {villager.villager_type, villager.profession, villager.level},
                finalized: villager.finalized,
                gossips: villager.gossips,
                offers: offers,
                xp: villager.xp
            },
            mob: Map.put(record.mob, :finalize, :zombified)
        }

        store = state.entities.store

        case Store.remove(store, store.epoch, id, revision) do
          {:ok, next} ->
            Feed.inherit(record.uuid, e.uuid)
            state = publish_item_views(%{state | entities: %{state.entities | store: next}})
            adopt_drops(state, [record])

          _ ->
            state
        end
      else
        _ -> state
      end
    end)
  end

  # A mob's whole family data, read from its section.
  defp merchant_data(ref, id) do
    case Native.mob_section_merchant(ref, id, :data) do
      {:ok, {%{} = data, _, _}} -> {:ok, data}
      _ -> :error
    end
  end

  defp zombified_offers(state, ref, id, e, view) do
    case ensure_offers(state, ref, id, e, view) do
      {:pending, state} -> {[], state}
      other -> other
    end
  end

  # `ZombieVillager.finishConversion` (VMC-044c3): the zombie villager
  # becomes a villager with its villager data, gossip, offers and
  # experience, its picked-up gear dropped and the rest gone; the curer's
  # cure gossip, Nausea and the cure's level event.
  def cure(state, cured) do
    special = special_difficulty()

    Enum.reduce(cured, state, fn {id, player}, state ->
      store = state.entities.store

      with %{kind: :mob, native: ref, entity: e, revision: revision} = entry when ref != nil <-
             store.entries[id],
           {:ok, zombie} <- merchant_data(ref, id),
           {:ok, record} <-
             converted(
               entry,
               id,
               :crypto.strong_rand_bytes(16),
               "minecraft:villager",
               special,
               {e.x, e.y, e.z}
             ),
           {:ok, next} <- Store.remove(store, store.epoch, id, revision) do
        {type, profession, level} = zombie.villager

        kept =
          for {slot, stack} <- record.mob.equipment,
              stack != nil,
              Map.get(Map.get(record.mob, :drop_chances, %{}), slot, 0.085) > 1.0,
              do: stack

        record = %{
          record
          | data: %{
              record.data
              | villager_type: type,
                profession: profession,
                level: level,
                finalized: zombie.finalized,
                gossips: zombie.gossips,
                offers: zombie.offers,
                xp: zombie.xp
            },
            mob:
              record.mob
              |> Map.put(:equipment, Map.new(record.mob.equipment, fn {k, _} -> {k, nil} end))
              |> Map.delete(:drop_chances)
              |> Map.put(:can_pick_up_loot, true)
              |> Map.put(:finalize, :conversion)
        }

        Feed.inherit(record.uuid, e.uuid)
        state = publish_item_views(%{state | entities: %{state.entities | store: next}})
        state = adopt_drops(state, [record])

        state =
          case Store.find(state.entities.store, record.uuid) do
            {:ok, {_, new_id, _}} ->
              %{native: new_ref} = state.entities.store.entries[new_id]
              elem(merchant_act(state, new_ref, new_id, {:cured, player}), 1)

            _ ->
              state
          end

        state =
          if kept == [],
            do: state,
            else: mob_drops(state, for(stack <- kept, do: {{e.x, e.y, e.z}, stack}))

        Valimc.World.publish(
          route_key(state),
          {:level_events, [{{floor(e.x), floor(e.y), floor(e.z)}, 1027, 0}]}
        )

        Valimc.Player.Advancements.trigger(player, :cured_zombie_villager)
        state
      else
        _ -> state
      end
    end)
  end

  defp special_difficulty do
    {difficulty, _} = Clock.difficulty()
    level = elem({:peaceful, :easy, :normal, :hard}, difficulty.level)

    Valimc.Living.LocalDifficulty.special(
      Valimc.Living.LocalDifficulty.at(level, Clock.day_ticks())
    )
  end

  # `rewardTradeXp`'s orb, half a block up.
  def traded_orb(state, _at, nil), do: state

  def traded_orb(state, {x, y, z}, pop),
    do: create_group_body(state, ExperienceOrbs.single({x, y + 0.5, z}, pop))
end
