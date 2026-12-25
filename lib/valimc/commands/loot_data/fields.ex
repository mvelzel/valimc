defmodule Valimc.Commands.LootData.Fields do
  @moduledoc """
  Reading loot data: a file's JSON or a command's SNBT, both as a tag.

  What is not as vanilla's codec wants it throws `{:refused, reason}`, which
  `Valimc.Commands.LootData.read/2` turns into an error. A name of another
  element stays one, `{:ref, registry, id}`.
  """
  alias Valimc.Commands.LootData.{Floats, Registries}
  alias Valimc.Data.NBT
  alias Valimc.Protocol.ItemData
  alias Valimc.Text.Identifier

  @doc "Stops the reading with `reason`."
  def refuse!(reason), do: throw({:refused, reason})

  @doc """
  JSON as a tag (`JsonOps.convertTo`): a whole number as the smallest type that
  holds it, another as a float if that loses nothing.
  """
  def tag(text) when is_binary(text), do: {:string, text}
  def tag(flag) when is_boolean(flag), do: {:byte, if(flag, do: 1, else: 0)}
  def tag(list) when is_list(list), do: list |> Enum.map(&tag/1) |> NBT.list()

  def tag(%{} = map),
    do: {:compound, for({key, value} <- map, value != nil, into: %{}, do: {key, tag(value)})}

  def tag(n) when n in -128..127, do: {:byte, n}
  def tag(n) when n in -32_768..32_767, do: {:short, n}
  def tag(n) when n in -2_147_483_648..2_147_483_647, do: {:int, n}

  def tag(n) when n in -9_223_372_036_854_775_808..9_223_372_036_854_775_807,
    do: {:long, n}

  def tag(n) when is_integer(n), do: NBT.double(n * 1.0)

  def tag(n) when is_float(n) do
    case <<n::float-32>> do
      <<^n::float-32>> = bits -> {:float, bits}
      _ -> NBT.double(n)
    end
  end

  def tag(nil), do: {:string, ""}

  @doc "The fields of a compound."
  def fields!({:compound, fields}), do: fields
  def fields!(_tag), do: refuse!("it is not a compound")

  @doc "What `read` makes of the field `key`, which has to be there."
  def required!(fields, key, read) do
    case fields do
      %{^key => tag} -> within(key, read, tag)
      _ -> refuse!("No key #{key}")
    end
  end

  @doc "What `read` makes of the field `key`, or `default` without it."
  def optional!(fields, key, default, read) do
    case fields do
      %{^key => tag} -> within(key, read, tag)
      _ -> default
    end
  end

  defp within(key, read, tag) do
    read.(tag)
  catch
    {:refused, reason} -> refuse!("#{key}: #{reason}")
  end

  @doc "The type of a compound without its namespace, and its fields."
  def typed!(tag) do
    fields = fields!(tag)
    {required!(fields, "type", &(&1 |> id!() |> short())), fields}
  end

  @doc "An identifier, with its namespace."
  def id!({:string, text}) do
    case Identifier.parse(text) do
      {:ok, id} -> id
      _ -> refuse!("#{text} is no identifier")
    end
  end

  def id!(_tag), do: refuse!("it is not a name")

  def short("minecraft:" <> name), do: name
  def short(name), do: name

  def string!({:string, text}), do: text
  def string!(_tag), do: refuse!("it is not a string")

  def flag!({type, value}) when type in [:byte, :short, :int, :long], do: value != 0
  def flag!(_tag), do: refuse!("it is not true or false")

  # A number of another type is cut to an int, as a codec's `Number.intValue`.
  def int!(tag), do: NBT.to_integer(tag, 32) || refuse!("it is not a number")

  @doc "A whole number within `range`."
  def int!(tag, range) do
    value = int!(tag)
    if value in range, do: value, else: refuse!("#{value} is not within #{inspect(range)}")
  end

  @doc "A float, rounded as Java's."
  def float!(tag) do
    case NBT.to_double(tag) do
      nil -> refuse!("it is not a number")
      value -> Floats.round(value)
    end
  end

  @doc "What `read` makes of each entry of a list."
  def list!({:list, _} = list, read), do: list |> NBT.items() |> Enum.map(read)
  def list!({:int_array, _} = tag, read), do: tag |> array(32) |> Enum.map(read)
  def list!({:byte_array, _} = tag, read), do: tag |> array(8) |> Enum.map(read)
  def list!({:long_array, _} = tag, read), do: tag |> array(64) |> Enum.map(read)
  def list!(_tag, _read), do: refuse!("it is not a list")

  defp array({_, bytes}, 8), do: for(<<n::signed-8 <- bytes>>, do: {:byte, n})
  defp array({_, bytes}, 32), do: for(<<n::signed-32 <- bytes>>, do: {:int, n})
  defp array({_, bytes}, 64), do: for(<<n::signed-64 <- bytes>>, do: {:long, n})

  @doc "One of `names`."
  def one_of!(tag, names) do
    name = string!(tag)
    if name in names, do: name, else: refuse!("#{name} is none of #{Enum.join(names, ", ")}")
  end

  @doc "An element of `registry`, by its name or written here (`RegistryCodecs.holder`)."
  def holder!({:string, _} = tag, registry, _read), do: {:ref, registry, id!(tag)}
  def holder!(tag, _registry, read), do: read.(tag)

  @doc "Elements of `registry`: a tag of them, or one or a list of `holder!/3`'s."
  def holders!({:string, "#" <> name}, registry, _read),
    do: {:tagged, registry, id!({:string, name})}

  def holders!({:list, _} = list, registry, read),
    do: list!(list, &holder!(&1, registry, read))

  def holders!(tag, registry, read), do: [holder!(tag, registry, read)]

  # ## Items and components

  @doc "The name of an item there is."
  def item!(tag), do: Registries.name!(tag, "minecraft:item")

  @doc "The name of an enchantment there is."
  def enchantment!(tag), do: Registries.name!(tag, "minecraft:enchantment")

  @doc "The name of a data component there is."
  def component!(tag), do: Registries.name!(tag, "minecraft:data_component_type")

  @doc "The value of the component `name` that a tag describes."
  def component_value!(name, tag) do
    case ItemData.decode_component(name, tag) do
      {:ok, value} -> value
      {:error, reason} -> refuse!("#{name}: #{reason}")
      _ -> refuse!("#{name} is not supported")
    end
  end
end
