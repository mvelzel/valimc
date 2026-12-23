defmodule Valimc.Player.Progression do
  @moduledoc "A player's durable XP; immutable award proofs stay with regions."
  alias Valimc.Player.Experience
  defstruct experience: %Experience{}

  def valid?(%__MODULE__{experience: xp}), do: Experience.valid?(xp)
  def valid?(_), do: false
end
