defmodule Valimc.Data.AiFacts do
  @moduledoc """
  What the Elixir side reads of `ai_facts.json` (`MobAiOracle facts`):
  `Mth.atan2`'s tables, the swing packet's fields after the entity id and
  the ids of what a sulfur cube's block changes (VMC-043m6).
  Native mobs read the whole file (`Valimc.Entity.MobFacts`).
  """
  use Valimc.Data.Facts, "registry/ai_facts.json"

  double = fn hex ->
    <<v::float-64>> = Base.decode16!(hex, case: :lower)
    v
  end

  @asin @facts["atan2"]["asin"] |> Enum.map(double) |> List.to_tuple()
  @cos @facts["atan2"]["cos"] |> Enum.map(double) |> List.to_tuple()
  @swing Base.decode16!(@facts["swing_fields"], case: :lower)

  @cube_modifiers for archetype <- @facts["sulfur_cube_archetypes"]["archetypes"],
                      modifier <- archetype["modifiers"],
                      uniq: true,
                      do: modifier["id"]

  @doc "The ids of the attribute modifiers sulfur cubes' archetypes add."
  def cube_modifiers, do: @cube_modifiers

  @doc "`Mth.atan2`'s `ASIN_TAB` or `COS_TAB`."
  def atan2_table(:asin), do: @asin
  def atan2_table(:cos), do: @cos

  @doc """
  `ClientboundSwingAnimationPacket`'s fields after the entity id for a swing
  of `hand` (`:main_hand` or `:off_hand`, the hand's id first).
  """
  def swing_fields(:main_hand), do: @swing

  def swing_fields(:off_hand) do
    <<0, rest::binary>> = @swing
    <<1, rest::binary>>
  end

  # `SwingAnimationType`'s ids.
  @types [:none, :whack, :stab]

  @doc "The swing animation named `name` (`SwingAnimationType.byName`), or nil."
  def swing_type(name), do: Enum.find(@types, &(Atom.to_string(&1) == name))

  @doc "The fields of a swing with an animation of its own, `duration` ticks long."
  def swing_fields(hand, type, duration) do
    hand = if hand == :off_hand, do: 1, else: 0
    [hand, Enum.find_index(@types, &(&1 == type)), varint(duration)]
  end

  defp varint(n) when n < 128, do: <<n>>
  defp varint(n), do: [<<1::1, n::7>> | varint(Bitwise.bsr(n, 7))]
end
