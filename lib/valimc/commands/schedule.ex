defmodule Valimc.Commands.Schedule do
  @moduledoc "`/schedule` (`ScheduleCommand`, VMC-053r1) over `Valimc.Commands.GameLoop`."
  alias Valimc.Commands.{Feedback, Functions, GameLoop, Source}
  alias Valimc.Text
  alias Valimc.Text.Error

  # `clear` takes no `#`, so it finds no tag.
  def suggest(["schedule", "clear" | _], _arguments, _source),
    do: {:resources, Enum.reject(GameLoop.scheduled(), &String.starts_with?(&1, "#"))}

  def suggest(_path, _arguments, _source), do: {:resources, Functions.names()}

  @doc "Puts a function or tag off, or drops what was put off."
  def schedule(%{"function" => id, literals: ["clear"]}, source) do
    count = GameLoop.clear(id)
    if count == 0, do: Error.fail!("commands.schedule.cleared.failure", [id])
    Feedback.success(source, Text.translatable("commands.schedule.cleared.success", [count, id]))
    count
  end

  def schedule(%{"function" => {kind, id} = name, "time" => time} = arguments, source) do
    functions =
      case Functions.named(name) do
        {:ok, functions} -> functions
        {:error, error} -> Error.throw!(error)
      end

    if time == 0, do: Error.fail!("commands.schedule.same_tick")

    if kind == :function and match?([%{parameters: [_ | _]}], functions),
      do: Error.fail!("commands.schedule.macro")

    at = Source.game_time(source) + time
    replace = "append" not in arguments.literals
    GameLoop.schedule(if(kind == :tag, do: "#" <> id, else: id), at, replace)

    Feedback.success(
      source,
      Text.translatable("commands.schedule.created.#{kind}", [id, time, {:long, at}])
    )

    Integer.mod(at, 2_147_483_647)
  end
end
