defmodule Valimc.World.Section.Waypoints do
  @moduledoc """
  The section's mobs on the locator bar (VMC-097g). A mob's transmit range is
  0 until a command or a file gives it one, so only those whose own is changed
  are looked at (`Native.mob_section_waypoints/1`); a section without any pays
  that one look a tick.

  `waypoints` holds the rows this section wrote (`Valimc.World.Waypoints`), by
  entity id. The row of a mob that left it stays for some ticks: the section
  it went to writes its own over it by then, and its watchers see no gap. One
  that died is gone at once.
  """
  import Valimc.World.Section
  alias Valimc.Data.{EffectTypes, HostileFacts, UUID}
  alias Valimc.Entity.{Body, NativeBody, Tags}
  alias Valimc.Living.{Armor, Attributes}
  alias Valimc.Native
  alias Valimc.World.Waypoints

  @range "minecraft:waypoint_transmit_range"
  @linger 5

  @doc "Bring the rows of the section's mobs up to date."
  def publish(state) do
    case {state.waypoints, transmitting(state)} do
      {old, []} when old == %{} ->
        state

      {old, found} ->
        source = {:section, route_key(state)}
        new = Map.new(found, &row(state, source, &1))

        for {id, {row, _, _}} <- new,
            not match?(%{^id => {^row, _, _}}, old),
            do: Waypoints.put(row)

        %{state | waypoints: Map.merge(leaving(state, source, old, new), new)}
    end
  end

  # What this section wrote of mobs that transmit here no more.
  defp leaving(state, source, old, new) do
    for {id, {row, alive, left}} <- old, not is_map_key(new, id), reduce: %{} do
      kept ->
        if alive and left > 0 and not is_map_key(state.entities.store.views, id) do
          Map.put(kept, id, {row, alive, left - 1})
        else
          Waypoints.delete(elem(row, 0), source)
          kept
        end
    end
  end

  defp transmitting(%{entities: %{store: %{native: nil}}}), do: []

  defp transmitting(%{entities: %{store: store}}) do
    for {id, base, own, effects} <- Native.mob_section_waypoints(store.native.ref),
        view = store.views[id],
        %{x: x, y: y, z: z} = store.entries[id].entity,
        range = range(base, own, effects, view.body),
        range > 0,
        do: {id, range, %{view | at: {x, y, z}}}
  end

  defp range(base, own, effects, body) do
    worn =
      for {slot, stack} <- NativeBody.equipment(body),
          {@range, id, amount, op} <- Armor.modifiers(stack, slot),
          do: {id, amount, op}

    under =
      for {effect, amplifier} <- effects,
          {@range, id, amount, op} <-
            HostileFacts.effect_modifiers(EffectTypes.name(effect), amplifier),
          do: {id, amount, op}

    Attributes.value(@range, base || 0.0, worn ++ under ++ own)
  end

  defp row(state, source, {id, range, %{uuid: uuid, body: body} = view}) do
    own = icon(body)
    icon = Waypoints.icon(own, UUID.to_string(uuid))
    riders = riders(state.entities.store.views, body)

    key =
      {{state.dimension, uuid}, source, {id, 0, own}, range, view.at, range, false, icon, riders}

    {id, {key, body.alive, @linger}}
  end

  @doc "The own icon of a mob."
  def icon(%{preserved: nil}), do: Waypoints.default_icon()

  def icon(%{preserved: text}) do
    if String.contains?(text, "locator_bar_icon"),
      do: Waypoints.read_icon(Tags.fields(text)["locator_bar_icon"]),
      else: Waypoints.default_icon()
  end

  # The players on it and on the mobs that ride it (`hasIndirectPassenger`).
  defp riders(views, body) do
    {passengers, _} = Body.riding(body)
    on_top = for id <- passengers, %{body: %NativeBody{} = rider} <- [views[id]], do: rider

    for({uuid, _, _} <- body.players, do: uuid) ++ Enum.flat_map(on_top, &riders(views, &1))
  end

  @doc "The patch of a mob's kept text for `/waypoint modify`'s `change`."
  def patch(body, change) do
    fields = Tags.fields(body.preserved)

    fields =
      case body |> icon() |> Waypoints.change_icon(change) |> Waypoints.write_icon() do
        nil -> Map.delete(fields, "locator_bar_icon")
        tag -> Map.put(fields, "locator_bar_icon", tag)
      end

    if text = Tags.text(fields), do: %{preserved: text}, else: %{clear: [:preserved]}
  end
end
