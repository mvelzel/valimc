defmodule Valimc.PlayerStepsTest do
  use ExUnit.Case, async: true
  alias Valimc.Data.{AiFacts, Blocks}
  alias Valimc.Player.Steps

  defp state(name), do: Blocks.default_state(name)

  defp step(name, loud, high) do
    %{sound: sound, volume: volume, pitch: pitch} = AiFacts.step_sound(state(name))
    {sound, volume * loud, pitch * high}
  end

  defp close?(ours, theirs) do
    length(ours) == length(theirs) and
      Enum.zip(ours, theirs)
      |> Enum.all?(fn {{s, v, p}, {t, w, q}} ->
        s == t and abs(v - w) < 1.0e-6 and abs(p - q) < 1.0e-6
      end)
  end

  test "a step sounds as its block, what covers it, or both" do
    stone = state("stone")
    assert close?(Steps.sounds({stone, 0}, nil), [step("stone", 0.15, 1.0)])

    assert close?(Steps.sounds({stone, state("snow")}, nil), [
             step("snow", 0.15, 1.0),
             step("stone", 0.05, 0.8)
           ])

    assert close?(Steps.sounds({stone, state("pink_petals")}, nil), [
             step("pink_petals", 0.15, 1.0)
           ])

    # In water the block alone, muffled.
    assert close?(Steps.sounds({stone, state("snow")}, 0.2), [step("stone", 0.05, 0.8)])
    assert Steps.sounds(nil, 0.2) == []
    assert Steps.sounds({state("water"), 0}, 0.2) == []
  end

  test "a splash past a quarter is the high-speed one" do
    assert Steps.splash(0.249) == "minecraft:entity.player.splash"
    assert Steps.splash(0.25) == "minecraft:entity.player.splash.high_speed"
  end

  test "crystal chimes at most once a second, louder while it goes on" do
    amethyst = state("amethyst_block")
    assert Steps.chime({0, 0.0}, amethyst, 19) == nil
    assert Steps.chime({0, 0.0}, state("stone"), 40) == nil
    assert_in_delta Steps.chime({0, 0.0}, amethyst, 40), 0.07, 1.0e-9

    assert_in_delta Steps.chime({40, 0.07}, amethyst, 60),
                    0.07 * :math.pow(0.997, 20) + 0.07,
                    1.0e-9

    assert Steps.chime({40, 1.0}, amethyst, 60) == 1.0
  end
end
