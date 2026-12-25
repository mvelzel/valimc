defmodule Valimc.Data.GameEvents do
  @moduledoc """
  Vanilla's game events (VMC-051e, `VibrationOracle facts`): how a vibration
  of each sounds to a sensor (its frequency, 0 for none) and which listeners
  its tags let hear it. Events are named by atoms of their registry names.
  """
  use Valimc.Data.Facts, "physics/game_events.json"
  use Valimc.Data.Tags

  @names Enum.map(@facts["events"], fn [name | _] -> String.to_atom(name) end)
  @frequencies Map.new(@facts["events"], fn [name, n | _] -> {String.to_atom(name), n} end)

  tagged(heard(tags),
    do:
      Map.new(
        [
          vibrations: "vibrations",
          shrieker: "shrieker_can_listen",
          warden: "warden_can_listen",
          allay: "allay_can_listen",
          sneaking: "ignore_vibrations_sneaking"
        ],
        fn {key, tag} ->
          {key, MapSet.new(ids(tags, "game_event", tag), &Enum.at(@names, &1))}
        end
      )
  )

  @pitches @facts["resonance"]
           |> Enum.map(fn bits ->
             <<pitch::float-32>> = <<bits::32>>
             pitch
           end)
           |> List.to_tuple()
  @resonances 1..15 |> Enum.map(&:"resonate_#{&1}") |> List.to_tuple()

  @doc "Every event, in registry order."
  def names, do: @names

  @doc "The frequency of `event`'s vibration, 0 when sensors do not know it."
  def frequency(event), do: Map.fetch!(@frequencies, event)

  @doc """
  Whether `event` is in a tag: `:vibrations` (sensors), `:shrieker`,
  `:warden` and `:allay` (what each can listen to), or `:sneaking` (ignored
  of an entity that steps carefully).
  """
  def in?(event, tag), do: event in Map.fetch!(heard(), tag)

  @doc "The event amethyst answers a vibration of `frequency` with, and its pitch."
  def resonance(frequency) when frequency in 1..15,
    do: {elem(@resonances, frequency - 1), elem(@pitches, frequency)}

  @doc "The event of a registry name (`minecraft:step`), or nil."
  def named("minecraft:" <> name), do: Enum.find(@names, &(Atom.to_string(&1) == name))
  def named(_), do: nil
end
