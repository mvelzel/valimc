defmodule Valimc.Data.AnimalFacts do
  @moduledoc """
  What the Elixir side reads of the animals' facts
  (`priv/registry/animal_facts.json`, `AnimalOracle facts`): the sounds of
  monsters a parrot imitates (VMC-043h). Native mobs read the whole file
  (`Valimc.Entity.MobFacts`).
  """
  use Valimc.Data.Facts, "registry/animal_facts.json"

  @parrot_sounds @facts["parrot_sounds"]

  @doc "The sound a parrot makes for each monster it imitates (`MOB_SOUND_MAP`), by type."
  def parrot_sounds, do: @parrot_sounds
end
