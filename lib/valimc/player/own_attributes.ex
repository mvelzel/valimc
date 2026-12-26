defmodule Valimc.Player.OwnAttributes do
  @moduledoc """
  `/attribute` on a player (VMC-053q6): its base values and modifiers, kept in
  its living state, and what its equipment, effects, sprint and game mode add.
  What it wears is kept there by the piece that gives it (`refresh/1`), so that a
  command can take a modifier away until that piece changes, as in vanilla.
  """
  alias Valimc.Living
  alias Valimc.Living.{Armor, Attributes, Durability, Health, OwnAttributes, Weapons}
  alias Valimc.Data.{EffectTypes, HostileFacts}
  alias Valimc.Player.{PlayerList, Vitals}

  # `Player.createAttributes`.
  @known MapSet.new(Weapons.player_attributes())
  # Sent with what the player wears.
  @worn Armor.attribute_names()

  @doc "`{answer, state}`, the answers of `Region.attribute/4`."
  def run(state, name, op) do
    player = state.player
    known = name in @known

    result =
      known &&
        OwnAttributes.run(player.living.attributes, name, op, base(name), derived(state, name))

    case result do
      false ->
        {{:error, :no_attribute}, state}

      {:changed, own} ->
        {{:ok, nil}, state |> put(%{player.living | attributes: own}) |> publish(name)}

      # What the next tick gives again is there still.
      {:error, :derived} ->
        {:remove, id} = op

        if List.keymember?(mode(player), id, 1) do
          {{:ok, nil}, state}
        else
          own = OwnAttributes.take_away(player.living.attributes, name, id)
          {{:ok, nil}, state |> put(%{player.living | attributes: own}) |> publish(name)}
        end

      answer ->
        {answer, state}
    end
  end

  defp put(state, living) do
    player = %{state.player | living: living}
    PlayerList.update(state.connection, player)
    %{state | player: player}
  end

  @doc """
  What the player wears and what the ground under it gives (Soul Speed) as its attributes have
  it, brought up to date: a piece that changed takes its modifiers with it, the new one gives
  its own (`LivingEntity.collectEquipmentChanges`).
  """
  def refresh(%{player: %{living: living}} = state) do
    ground = Map.get(state, :enchant_location, %{modifiers: %{}}).modifiers

    changed =
      for {slot, piece} <- [{:ground, ground} | Map.to_list(Armor.equipment(state.inventory))],
          {before, gave} = Map.get(living.worn_by, slot, {nil, []}),
          before != piece,
          do: {slot, piece, gave, gives(piece, slot)}

    if changed == [] do
      state
    else
      worn_by =
        for {slot, piece, _, gives} <- changed,
            into: living.worn_by,
            do: {slot, {piece, gives}}

      gone = for {_, _, gave, _} <- changed, {name, {id, _, _}} <- gave, do: {name, id}
      given = for {_, _, _, gives} <- changed, one <- gives, do: one
      worn = Enum.reduce(gone, living.worn, fn {name, id}, worn -> without(worn, name, id) end)

      worn =
        Enum.reduce(given, worn, fn {name, {id, _, _} = modifier}, worn ->
          worn |> without(name, id) |> Map.update(name, [modifier], &(&1 ++ [modifier]))
        end)

      own =
        OwnAttributes.renew(
          living.attributes,
          gone ++ for({name, {id, _, _}} <- given, do: {name, id})
        )

      now = %{living | worn: worn, worn_by: worn_by, attributes: own}

      if worn == living.worn and own == living.attributes do
        %{state | player: %{state.player | living: now}}
      else
        state = put(state, now)
        if state.phase == :play, do: publish_changed(state, living), else: state
      end
    end
  end

  defp gives(nil, _slot), do: []

  defp gives(ground, :ground),
    do: for({name, modifiers} <- ground, modifier <- modifiers, do: {name, modifier})

  defp gives(stack, slot) do
    if Durability.broken?(stack),
      do: [],
      else:
        for({name, id, amount, op} <- Armor.modifiers(stack, slot), do: {name, {id, amount, op}})
  end

  defp without(worn, name, id) do
    case worn do
      %{^name => modifiers} ->
        case List.keydelete(modifiers, id, 0) do
          [] -> Map.delete(worn, name)
          left -> %{worn | name => left}
        end

      _ ->
        worn
    end
  end

  # What a client is told of, once for each packet.
  defp publish_changed(%{player: %{living: now}} = state, before) do
    [before, now] = Enum.map([before, now], &Living.attributes/1)

    Map.keys(Map.merge(before, now))
    |> Enum.filter(&(before[&1] != now[&1]))
    |> Enum.uniq_by(&packet/1)
    |> Enum.reduce(state, &publish(&2, &1))
  end

  defp packet(name) when name in @worn, do: :worn
  defp packet("minecraft:max_absorption"), do: :absorption
  defp packet("minecraft:entity_interaction_range"), do: :reach
  defp packet("minecraft:block_interaction_range"), do: :reach
  defp packet("minecraft:waypoint_" <> _), do: :waypoint
  defp packet(_), do: :effects

  @doc "The value of attribute `name`."
  def value(state, name) do
    {base, modifiers} = whole(state, name)
    Attributes.value(name, base, modifiers)
  end

  @doc "Attribute `name` as a client is told of it, `{id, base, modifiers}`."
  def attribute(state, "minecraft:" <> short = name) do
    {base, modifiers} = whole(state, name)
    {Attributes.fetch(short)["id"], base, modifiers}
  end

  @doc "The attributes that follow from what the player wears and has of its own (`Armor.attributes/2`)."
  def worn(state),
    do: Armor.attributes(Armor.equipment(state.inventory), Living.attributes(state.player.living))

  defp whole(state, name),
    do:
      OwnAttributes.merge(state.player.living.attributes, name, base(name), derived(state, name))

  defp base(name), do: Weapons.player_base(name)

  defp publish(state, name) when name in @worn do
    worn = worn(state)

    Valimc.Protocol.Codec.send_packets(state, [
      Valimc.Living.Packets.armor_attributes(state.player.entity_id, worn)
    ])

    %{state | armor_view: worn}
  end

  # A lower maximum takes from what there is (`onAttributeUpdated`).
  defp publish(state, "minecraft:max_absorption") do
    %{living: living} = player = state.player

    absorption =
      Health.reconcile_absorption(
        living.absorption,
        living.effects,
        nil,
        Living.attributes(living)
      )

    Vitals.publish_effect_attributes(%{
      state
      | player: %{player | living: %{living | absorption: absorption}}
    })
  end

  defp publish(state, name)
       when name in ["minecraft:entity_interaction_range", "minecraft:block_interaction_range"] do
    Valimc.Protocol.Codec.send_packets(state, [
      Valimc.Living.Packets.interaction_attributes(state.player)
    ])

    state
  end

  # The next tick has them (`Valimc.Player.Waypoint`).
  defp publish(state, "minecraft:waypoint_" <> _), do: state
  defp publish(state, _name), do: Vitals.publish_effect_attributes(state)

  # The modifiers vanilla keeps on the attribute itself.
  defp derived(%{player: player}, name) do
    effects =
      for {effect, [{_, amplifier, _, _, _} | _]} <- player.living.effects,
          {^name, id, amount, op} <-
            HostileFacts.effect_modifiers(EffectTypes.name(effect), amplifier),
          do: {id, amount, op}

    sprint =
      if name == "minecraft:movement_speed" and Attributes.sprinting?(player.input.shared_flags),
        do: [Attributes.sprint()],
        else: []

    Map.get(player.living.worn, name, []) ++
      effects ++ sprint ++ for({^name, id, amount, op} <- mode(player), do: {id, amount, op})
  end

  # What the player's state gives it anew each tick.
  defp mode(player) do
    creative =
      if player.game_mode.current == :creative,
        do: [
          {"minecraft:entity_interaction_range", "minecraft:creative_mode_entity_range", 2.0, 0},
          {"minecraft:block_interaction_range", "minecraft:creative_mode_block_range", 0.5, 0}
        ],
        else: []

    # `ServerPlayer.updatePlayerAttributes`.
    crouch =
      if player.pose == :crouching,
        do: [
          {"minecraft:waypoint_transmit_range", "minecraft:waypoint_transmit_range_crouch", -1.0,
           2}
        ],
        else: []

    frost =
      for {id, amount, op} <- Valimc.Player.Movement.frost(player),
          do: {"minecraft:movement_speed", id, amount, op}

    creative ++ crouch ++ frost
  end
end
