defmodule Valimc.Data.GameTests do
  @moduledoc """
  The tests data packs hold (`test_instance`, `GameTestInstance`) and what the world is to
  be like meanwhile (`test_environment`), from the registries in force
  (`Valimc.Data.Registries`), with the one of each that vanilla has.
  """
  alias Valimc.Data.{Registries, Tags}

  @tests "minecraft:test_instance"
  @environments "minecraft:test_environment"
  # Vanilla's own, `data/minecraft/test_instance` and `test_environment`; stage
  # `command_scripts` runs it on both servers.
  @vanilla %{
    @tests => %{
      "minecraft:always_pass" => %{
        "type" => "minecraft:function",
        "function" => "minecraft:always_pass",
        "environment" => "minecraft:default",
        "structure" => "minecraft:empty",
        "max_ticks" => 1,
        "setup_ticks" => 1,
        "required" => 0
      }
    },
    @environments => %{
      "minecraft:default" => %{"type" => "minecraft:all_of", "definitions" => []}
    }
  }
  @turns %{"none" => 0, "clockwise_90" => 1, "180" => 2, "counterclockwise_90" => 3}

  @doc "The IDs of the tests, in the order of their registry."
  def names, do: Registries.names(Tags.current(), @tests)

  @doc """
  The test `id`, or nil: `run` is `:blocks` or `{:function, id}`, `environment` an ID or
  what is written in its place, `turn` quarters clockwise.
  """
  def get(id) do
    with %{} = facts <- element(@tests, id) do
      %{
        id: id,
        run: if(facts["function"], do: {:function, facts["function"]}, else: :blocks),
        environment: facts["environment"],
        dimension: Map.get(facts, "dimension", "minecraft:overworld"),
        structure: facts["structure"],
        max_ticks: facts["max_ticks"],
        setup_ticks: Map.get(facts, "setup_ticks", 0),
        required: Map.get(facts, "required", 1) not in [0, false],
        turn: Map.fetch!(@turns, Map.get(facts, "rotation", "none")),
        max_attempts: Map.get(facts, "max_attempts", 1),
        required_successes: Map.get(facts, "required_successes", 1),
        sky_access: Map.get(facts, "sky_access", 0) not in [0, false],
        padding: Map.get(facts, "padding", 0),
        manual_only: Map.get(facts, "manual_only", 0) not in [0, false]
      }
    end
  end

  @doc "What an environment a test or another names is, as `{kind, facts}`; an `all_of` in its parts."
  def environment(name) when is_binary(name), do: @environments |> element(name) |> environment()

  def environment(%{"type" => "minecraft:all_of", "definitions" => parts}),
    do: Enum.flat_map(parts, &environment/1)

  def environment(%{"type" => "minecraft:" <> kind} = facts), do: [{kind, facts}]
  def environment(nil), do: []

  @doc "An environment's name as messages have it (`Holder.getRegisteredName`)."
  def environment_name(name) when is_binary(name), do: name
  def environment_name(_written_in_place), do: "[unregistered]"

  # What a pack has, else vanilla's, unless a pack took it away.
  defp element(registry, id) do
    tags = Tags.current()

    case Registries.elements(tags, registry) do
      %{^id => %{facts: facts}} -> facts
      _ -> if Registries.id(tags, registry, id) != nil, do: @vanilla[registry][id]
    end
  end
end
