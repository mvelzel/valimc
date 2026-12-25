defmodule Valimc.Data.Tags do
  @moduledoc """
  The tags in force: vanilla's, or what a world's data packs make of them
  (VMC-008b1). Every "is X in tag T" of the server comes from here.

  Tags are `%{registry => %{tag => entries}}`, the entries network ids
  (`priv/protocol/tags.json`), and names in the registries no client is told of
  (`priv/registry/server_tags.json`).

  A rule that names a tag declares what it makes of it with `tagged/2`:

      use Valimc.Data.Tags
      tagged sand(tags), do: MapSet.new(ids(tags, "block", "sand"))

  `sand()` is then a literal of the module as long as vanilla's tags are in
  force, for the price of one look at a term that is not there. For the tags of
  packs the same expression is worked out before they are in force
  (`prepare/1`), and all such values change in one step (`publish/1`), which
  `Valimc.Commands.Datapacks` does between the ticks of the groups. The
  expression may use the module's attributes and other modules, not the
  module's own functions.

  What packs make of the registries whose entries tags hold is in there too, under
  `:registries` (`Valimc.Data.Registries`).

  A module attribute made from tags would keep vanilla's; `test/pack_tags_test.exs`
  refuses it.
  """
  use Valimc.Data.Facts, file: "protocol/tags.json", as: :networked
  use Valimc.Data.Facts, file: "registry/server_tags.json", as: :server
  alias Valimc.Data.Blocks

  @key __MODULE__
  @vanilla Map.merge(@networked, @server["tags"])
  # Tags vanilla asks for and has no file of (`BlockTags`).
  @unfiled ["minecraft:consumable_does_not_teleport_to"]

  defmacro __using__(_opts) do
    # Now, not in the module's body: `tagged/2` notes its values before that runs.
    Module.register_attribute(__CALLER__.module, :tagged_values, accumulate: true)

    quote do
      import Valimc.Data.Tags, only: [tagged: 2, ids: 3, block_states: 2]
      @before_compile Valimc.Data.Tags
    end
  end

  @doc "Defines the private function `name/0`, whose value follows the tags in force."
  defmacro tagged({name, _, [tags]}, do: value) do
    literal = :"tagged_#{name}"
    Module.put_attribute(__CALLER__.module, :tagged_values, {name, tags, value})

    quote do
      # A function, so that its variables stay out of the module's body.
      Module.put_attribute(
        __MODULE__,
        unquote(literal),
        (fn unquote(tags) -> unquote(value) end).(Valimc.Data.Tags.vanilla())
      )

      defp unquote(name)() do
        case :persistent_term.get(unquote(@key), nil) do
          nil -> unquote({:@, [], [{literal, [], nil}]})
          %{{__MODULE__, unquote(name)} => value} -> value
        end
      end
    end
  end

  defmacro __before_compile__(env) do
    values = env.module |> Module.get_attribute(:tagged_values) |> Enum.reverse()

    clauses =
      for {name, tags, value} <- values do
        quote do
          def __tagged__(unquote(name), unquote(tags)), do: unquote(value)
        end
      end

    quote do
      @doc false
      def __tagged__, do: unquote(Enum.map(values, &elem(&1, 0)))
      @doc false
      unquote_splicing(clauses)
    end
  end

  @doc "Vanilla's tags."
  def vanilla, do: @vanilla

  @doc "The tags in force, or those `reading/2` puts in their place."
  def current, do: Process.get(@key) || in_force()

  @doc "The tags in force for the server, whatever this process reads by."
  def in_force do
    case :persistent_term.get(@key, nil) do
      nil -> @vanilla
      %{tags: tags} -> tags
    end
  end

  @doc """
  The entries of vanilla's tag `tag` of `registry` (both without namespace) in
  `tags`; empty where packs left it out. A tag vanilla does not have raises.
  """
  def ids(tags, registry, tag) do
    registry = "minecraft:" <> registry
    tag = "minecraft:" <> tag

    case tags do
      %{^registry => %{^tag => ids}} ->
        ids

      _ ->
        is_map_key(Map.fetch!(@vanilla, registry), tag) or tag in @unfiled or
          raise "vanilla has no tag #{tag}"

        []
    end
  end

  @doc "The part of `tags` whose entries are network ids: every registry a client is told of."
  def networked(tags), do: Map.drop(tags, [:registries | unquote(Map.keys(@server["tags"]))])

  @doc """
  Every tag of `registry` as a set, under what `key` makes of its name;
  vanilla's that packs left out are empty.
  """
  def sets(tags, registry, key) do
    registry = "minecraft:" <> registry

    @vanilla[registry]
    |> Map.new(fn {tag, _ids} -> {tag, []} end)
    |> Map.merge(Map.get(tags, registry, %{}))
    |> Map.new(fn {tag, ids} -> {key.(tag), MapSet.new(ids)} end)
  end

  @doc "The states of every block in vanilla's block tag `tag`."
  def block_states(tags, tag),
    do: for(id <- ids(tags, "block", tag), state <- Blocks.states(Blocks.name(id)), do: state)

  @doc "`tags` with every tag vanilla has, empty where packs left it out: for facts made of them."
  def complete(tags) do
    Map.merge(@vanilla, tags, fn _registry, vanilla, now ->
      vanilla |> Map.new(fn {tag, _ids} -> {tag, []} end) |> Map.merge(now)
    end)
  end

  @doc """
  Runs `fun` with `tags` as `current/0` in this process: what is read from packs
  before their tags are in force. `tagged/2` values stay those in force.
  """
  def reading(tags, fun) do
    before = Process.put(@key, tags)

    try do
      fun.()
    after
      if before, do: Process.put(@key, before), else: Process.delete(@key)
    end
  end

  @doc "What `publish/1` puts in force for `tags`: every `tagged/2` value of the server."
  def prepare(tags) when tags == @vanilla, do: nil

  def prepare(tags) do
    for module <- Application.spec(:valimc, :modules),
        Code.ensure_loaded?(module) and function_exported?(module, :__tagged__, 0),
        name <- module.__tagged__(),
        into: %{tags: tags},
        do: {{module, name}, module.__tagged__(name, tags)}
  end

  @doc "Puts what `prepare/1` gave in force; readers see all of it or none."
  def publish(nil) do
    :persistent_term.erase(@key)
    :ok
  end

  def publish(%{tags: _} = prepared), do: :persistent_term.put(@key, prepared)
end
