defmodule Valimc.Commands.Predicates do
  @moduledoc """
  Predicates as commands ask them (VMC-053r3): `execute if|unless predicate` and a
  selector's `predicate`, a pack's by its name or one written in the command. They are
  loot conditions (`Valimc.Commands.LootData.Conditions`), asked of an entity and a place.
  """
  alias Valimc.Commands.LootData
  alias Valimc.Commands.LootData.{Conditions, Context}
  alias Valimc.Data.JavaRandom
  alias Valimc.Text
  alias Valimc.Text.Error

  @doc "The names of all predicates."
  def ids, do: LootData.ids(:predicate)

  @doc "`{:ok, test}`, `{:error, reason}` for one that cannot be answered, or nil."
  def get(id), do: LootData.find(:predicate, id)

  @doc "`ResourceOrIdArgument.lootPredicate`: a test, and the reader after it."
  def parse(reader, context), do: LootData.parse(reader, :predicate, context)

  @doc "The test a condition's JSON describes, `{:ok, test}` or `{:error, reason}`."
  def read(json), do: LootData.read(:predicate, Text.from_json(json))

  @doc """
  Whether `test` holds for `%{entity, origin, dimension}`: an entity as a selector picks
  it (`Valimc.Commands.Targets`) or nil, and a place. `fields` is the saved compound of
  the entity where the caller has it. A test that cannot be answered is a command's error.
  """
  def holds?(test, %{entity: entity, origin: origin, dimension: dimension}, fields \\ nil) do
    context = %{
      origin: origin,
      dimension: dimension,
      entities: if(entity, do: %{"this" => entity}, else: %{})
    }

    asked = fn ->
      if fields, do: Context.known(entity, fields)
      Conditions.test?(test, context)
    end

    case LootData.evaluate({:legacy, JavaRandom.create()}, asked) do
      {:ok, holds, _random} -> holds
      {:error, reason} -> Error.refuse!("This predicate cannot be used: #{reason}")
    end
  end
end
