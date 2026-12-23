defmodule Valimc.Commands.ScoreHolders do
  @moduledoc """
  The `score_holder` argument (VMC-052b), vanilla's `ScoreHolderArgument`: a
  selector, `*`, a UUID or a name, resolved to the holders of
  `Valimc.World.Scoreboard.Names` when the command runs. A name need not be
  online, or a player at all; one starting with `#` never is.
  """
  alias Valimc.Commands.{Source, Targets}
  alias Valimc.Text.{Error, Reader, Selector}
  alias Valimc.World.Scoreboard
  alias Valimc.World.Scoreboard.Names

  @doc "Parse: `{:selector, selector}`, `:wildcard`, `{:uuid, uuid, text}` or `{:name, text}`."
  def parse(%{"amount" => amount}, reader, allow_selectors) do
    if Reader.at?(reader, ?@) do
      {selector, reader} = Selector.parse(reader, allow_selectors)

      if amount == "single" and selector.max_results > 1,
        do: Error.fail_at!("argument.entity.toomany", [], reader)

      {{:selector, selector}, reader}
    else
      {text, reader} = Reader.take_while(reader, &(&1 != ?\s))
      {name(text), reader}
    end
  end

  defp name("*"), do: :wildcard
  defp name("#" <> _ = text), do: {:name, text}

  defp name(text) do
    case Valimc.Data.UUID.parse(text) do
      {:ok, uuid} -> {:uuid, uuid, text}
      _ -> {:name, text}
    end
  end

  @doc "The holders an argument names; `*` is every holder the board knows."
  def all(source, argument) do
    case argument do
      :wildcard ->
        case Scoreboard.holders() do
          [] -> Error.fail!("argument.scoreHolder.empty")
          names -> Enum.map(names, &Names.name_holder/1)
        end

      {:selector, selector} ->
        source |> Targets.required_any(selector) |> Enum.map(&holder/1)

      {:uuid, uuid, text} ->
        case Targets.by_id(source, uuid) do
          nil -> [Names.name_holder(text)]
          entity -> [holder(entity)]
        end

      {:name, "#" <> _ = text} ->
        [Names.name_holder(text)]

      {:name, text} ->
        wanted = String.downcase(text)

        case Enum.find(Targets.online(), &(String.downcase(&1.name) == wanted)) do
          nil -> [Names.name_holder(text)]
          player -> [holder(player)]
        end
    end
  end

  @doc "The one holder an argument names (`getName`); `*` is none."
  def one(_source, :wildcard), do: Error.fail!("argument.scoreHolder.empty")
  def one(source, argument), do: source |> all(argument) |> hd()

  @doc "The holder of a source's or a selector's entity."
  def holder(%{kind: :body} = body), do: Names.entity_holder(body.type, body.uuid, body.display)
  def holder(%{name: name, uuid: uuid}), do: Names.player_holder(name, uuid)

  @doc "A holder's name in feedback, dressed by the team it is on now."
  def feedback(holder), do: Names.feedback(holder, Scoreboard.team_of(holder.name))

  @doc "What the server suggests for a `score_holder` node: selectors and online names."
  def suggest(%Source{} = source) do
    selectors = if source.level >= 2, do: ~w(@p @a @r @s @e @n), else: []
    selectors ++ Enum.map(Targets.online(), & &1.name)
  end
end
