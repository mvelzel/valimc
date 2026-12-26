defmodule Valimc.Living.LocalDifficulty do
  @moduledoc """
  The difficulty where something happens (vanilla's `DifficultyInstance`,
  VMC-043b): the world's difficulty scaled up by the world's age, how long
  players spent in the chunk (its inhabited time) and the moon's brightness.
  Mobs read its effective value and special multiplier when they spawn
  (their equipment, enchantments and abilities) and when they hit.
  """
  alias Valimc.Data.Float32

  defstruct difficulty: :normal, effective: 0.0

  @type t :: %__MODULE__{}

  @levels %{peaceful: 0, easy: 1, normal: 2, hard: 3}

  # `DimensionType.MOON_BRIGHTNESS_PER_PHASE`
  @moon %{
    "full_moon" => 1.0,
    "waning_gibbous" => 0.75,
    "third_quarter" => 0.5,
    "waning_crescent" => 0.25,
    "new_moon" => 0.0,
    "waxing_crescent" => 0.25,
    "first_quarter" => 0.5,
    "waxing_gibbous" => 0.75
  }

  @doc """
  `new DifficultyInstance(base, totalGameTime, localGameTime,
  moonBrightness)`: `difficulty` an atom, the overworld clock's ticks, the
  chunk's inhabited ticks and the moon's brightness, all in float math.
  """
  def new(difficulty, total, inhabited, moon) do
    %__MODULE__{difficulty: difficulty, effective: effective(difficulty, total, inhabited, moon)}
  end

  @doc "How bright the moon is in a phase of its (`MoonPhase`)."
  def moon_brightness(phase), do: Map.fetch!(@moon, phase)

  defp effective(:peaceful, _total, _inhabited, _moon), do: 0.0

  defp effective(difficulty, total, inhabited, moon) do
    hard = difficulty == :hard

    global =
      clamp(Float32.round(Float32.round(Float32.round(total * 1.0) + -72_000.0) / 1_440_000.0))

    global = Float32.round(global * 0.25)
    scale = Float32.round(0.75 + global)

    local = clamp(Float32.round(Float32.round(inhabited * 1.0) / 3_600_000.0))
    local = Float32.round(local * if(hard, do: 1.0, else: 0.75))

    local = Float32.round(local + min(max(Float32.round(moon * 0.25), 0.0), global))
    local = if difficulty == :easy, do: Float32.round(local * 0.5), else: local
    scale = Float32.round(scale + local)
    Float32.round(@levels[difficulty] * scale)
  end

  defp clamp(v), do: min(max(v, 0.0), 1.0)

  @doc "`getSpecialMultiplier`: 0 below an effective 2, 1 above 4."
  def special(%__MODULE__{effective: e}) do
    cond do
      e < 2.0 -> 0.0
      e > 4.0 -> 1.0
      true -> Float32.round(Float32.round(e - 2.0) / 2.0)
    end
  end

  @doc "`getEffectiveDifficulty`."
  def effective(%__MODULE__{effective: e}), do: e
end
