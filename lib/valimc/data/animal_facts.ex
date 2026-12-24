defmodule Valimc.Data.AnimalFacts do
  @moduledoc """
  What the Elixir side reads of the animals' facts
  (`priv/registry/animal_facts.json`, `AnimalOracle facts`): how likely a cat
  brings its waking owner a gift, and the sounds of monsters a parrot
  imitates (VMC-043h). Native mobs read the whole file
  (`Valimc.Entity.MobFacts`).
  """
  use Valimc.Data.Facts, "registry/animal_facts.json"

  @gift_period @facts["cat_gift"]["period"]
  @gift_frames Enum.map(@facts["cat_gift"]["keyframes"], &{&1["ticks"], &1["value"]})

  @stay_period @facts["bees_stay"]["period"]
  @stay_frames Enum.map(@facts["bees_stay"]["keyframes"], &{&1["ticks"], &1["value"]})

  @parrot_sounds @facts["parrot_sounds"]

  @doc "The sound a parrot makes for each monster it imitates (`MOB_SOUND_MAP`), by type."
  def parrot_sounds, do: @parrot_sounds

  @doc """
  The chance of a cat's gift at `ticks` of the overworld clock (the day
  timeline's `cat_waking_up_gift_chance`: each keyframe holds until the next,
  looping).
  """
  def cat_gift(ticks) do
    held(@gift_frames, Integer.mod(ticks, @gift_period)) |> Valimc.Data.Float32.round()
  end

  @doc """
  Whether bees stay in their hives at `ticks` of the overworld clock (the
  day timeline's `bees_stay_in_hive`: its evening and night); in rain they
  do too, at any time.
  """
  def bees_stay?(ticks), do: held(@stay_frames, Integer.mod(ticks, @stay_period))

  defp held(frames, ticks) do
    {_, last} = List.last(frames)
    Enum.reduce(frames, last, fn {at, value}, held -> if ticks >= at, do: value, else: held end)
  end
end
