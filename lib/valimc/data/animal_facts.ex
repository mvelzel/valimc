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

  @parrot_sounds @facts["parrot_sounds"]

  @doc "The sound a parrot makes for each monster it imitates (`MOB_SOUND_MAP`), by type."
  def parrot_sounds, do: @parrot_sounds

  @doc """
  The chance of a cat's gift at `ticks` of the overworld clock (the day
  timeline's `cat_waking_up_gift_chance`: each keyframe holds until the next,
  looping).
  """
  def cat_gift(ticks) do
    t = Integer.mod(ticks, @gift_period)
    {_, last} = List.last(@gift_frames)

    Enum.reduce(@gift_frames, last, fn {at, value}, held ->
      if t >= at, do: value, else: held
    end)
    |> Valimc.Data.Float32.round()
  end
end
