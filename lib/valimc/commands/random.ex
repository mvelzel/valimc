defmodule Valimc.Commands.Random do
  @moduledoc """
  `/random` (`RandomCommand`, VMC-053q4): a value of a range, from a random of
  its own or from one of the world's sequences (`Valimc.World.RandomSequences`),
  and those sequences started over.
  """
  require Logger
  alias Valimc.Commands.{Feedback, Source}
  alias Valimc.Data.Xoroshiro
  alias Valimc.Text
  alias Valimc.Text.Error
  alias Valimc.World.RandomSequences

  @int_max 2_147_483_647

  def random(%{"range" => range, literals: [mode]} = arguments, source) do
    min = range.min || -@int_max - 1
    max = range.max || @int_max

    cond do
      max == min -> Error.fail!("commands.random.error.range_too_small")
      max - min >= @int_max -> Error.fail!("commands.random.error.range_too_large")
      true -> :ok
    end

    value = min + draw(arguments["sequence"], max - min + 1)

    if mode == "roll" do
      text = [Source.display_name(source), value, min, max]
      announce(Text.translatable("commands.random.roll", text))
    else
      say(source, "sample", value)
    end

    value
  end

  def random(%{literals: ["reset", "*"]} = arguments, source) do
    count = RandomSequences.clear(how(arguments))
    say(source, "reset.all", count)
    count
  end

  def random(%{"sequence" => id, literals: ["reset"]} = arguments, source) do
    :ok = RandomSequences.reset(id, how(arguments))
    say(source, "reset", id)
    1
  end

  def suggest(_path, _arguments, _source), do: {:resources, RandomSequences.ids()}

  defp how(%{"seed" => salt} = arguments),
    do: %{
      salt: salt,
      world_seed: Map.get(arguments, "includeWorldSeed", true),
      id: Map.get(arguments, "includeSequenceId", true)
    }

  defp how(_arguments), do: nil

  defp draw(nil, bound), do: :rand.uniform(bound) - 1

  defp draw(id, bound) do
    case RandomSequences.with(id, &Xoroshiro.next_int(&1, bound)) do
      {:ok, value} -> value
      {:error, _} -> Error.refuse!("The random sequence is busy")
    end
  end

  # `broadcastSystemMessage`: every player, and the log.
  defp announce(message) do
    Valimc.Player.PlayerList.broadcast({:chat, Text.encode(message)})
    Logger.info(Text.Render.string(message))
  end

  defp say(source, key, argument),
    do:
      Feedback.success(
        source,
        Text.translatable("commands.random.#{key}.success", [argument]),
        false
      )
end
