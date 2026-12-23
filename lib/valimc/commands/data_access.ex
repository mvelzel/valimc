defmodule Valimc.Commands.DataAccess do
  @moduledoc """
  The compounds commands read and change (`DataAccessor`, VMC-053q1): a block
  entity's, an entity's or a command storage's, for `/data`, `/execute store`,
  `/execute if data` and `nbt` text.

  The owner of a block or an entity reads and writes it, one call each: a
  change is computed here and put back whole (a block's) or as the names that
  changed (an entity's), so what ticked in between is kept. A storage is
  changed in its owner at once.
  """
  alias Valimc.Commands.{EntityData, Source, Targets}
  alias Valimc.Data.Grid
  alias Valimc.Text
  alias Valimc.Text.{Error, NbtText}
  alias Valimc.World.{BoxEdit, CommandStorage, Region}

  @doc """
  The accessor of what the parsed argument `target` of a `kind` (`entity`,
  `block` or `storage`) names, checked as vanilla's providers check it.
  """
  def at("storage", id, _source), do: {:storage, id}
  def at("entity", selector, source), do: {:entity, Targets.single_any(source, selector)}

  def at("block", coordinates, source) do
    position = Source.block_loaded!(source, coordinates)
    access = {:block, source.dimension, position}
    if block(access) == nil, do: Error.fail!("commands.data.block.invalid")
    access
  end

  @doc "The compound."
  def read!({:storage, id}), do: CommandStorage.get(id)
  def read!({:entity, entity}), do: EntityData.read!(entity)

  def read!({:block, _, _} = access),
    do: block(access) || Error.fail!("commands.data.block.invalid")

  defp block({:block, dimension, position}) do
    case BoxEdit.data(dimension, [position]) do
      {:ok, data} -> data[position]
      _ -> Error.fail!("argument.pos.unloaded")
    end
  end

  @doc """
  Changes the compound with `fun`, which returns `{:ok, compound, count}` or
  `{:error, error, compound}`: the count, or the error thrown. A count of 0
  writes nothing.
  """
  # Vanilla changes the compound of a storage that exists in place, so what a
  # failing change did before it failed stays.
  def change!({:storage, id}, fun) do
    CommandStorage.change(id, fn old ->
      case fun.(old) do
        {:ok, tag, count} when count > 0 -> {{:ok, count}, tag}
        {:ok, tag, _} -> {{:ok, 0}, if(empty?(old), do: old, else: tag)}
        {:error, error, tag} -> {{:error, error}, if(empty?(old), do: old, else: tag)}
      end
    end)
    |> case do
      {:ok, count} -> count
      {:error, error} -> Error.throw!(error)
    end
  end

  def change!(access, fun) do
    old = read!(access)

    case fun.(old) do
      {:ok, _tag, 0} -> 0
      {:ok, tag, count} -> with(:ok <- write!(access, old, tag), do: count)
      {:error, error, _tag} -> Error.throw!(error)
    end
  end

  defp empty?(tag), do: tag == {:compound, %{}}

  defp write!({:entity, entity}, old, tag), do: EntityData.write!(entity, old, tag)

  defp write!({:block, dimension, {x, _, z} = position}, _old, tag) do
    with {:ok, owner} <-
           Valimc.World.existing_owner(Grid.section(dimension, Grid.chunk_key(x, z))),
         :ok <- Region.put_block_data(owner, position, tag) do
      :ok
    else
      {:error, :no_block_entity} -> Error.fail!("commands.data.block.invalid")
      _ -> Error.fail!("argument.pos.unloaded")
    end
  end

  # ## Messages

  @doc "`getModifiedSuccess`, which names an entity as it is now."
  def modified({:entity, entity}),
    do: message("modified", {:entity, Targets.live(entity) || entity}, [])

  def modified(access), do: message("modified", access, [])

  @doc "`getPrintSuccess` of a tag."
  def query(access, tag), do: message("query", access, [NbtText.component(tag)])

  @doc "`getPrintSuccess` of a scaled number."
  def scaled(access, path, scale, value),
    do:
      Text.translatable(
        "commands.data.#{elem(access, 0)}.get",
        [path.text] ++ names(access) ++ [scale, value]
      )

  defp message(name, access, more),
    do: Text.translatable("commands.data.#{elem(access, 0)}.#{name}", names(access) ++ more)

  defp names({:storage, id}), do: [id]
  defp names({:entity, entity}), do: [Source.display_name(entity)]
  defp names({:block, _, {x, y, z}}), do: [x, y, z]
end
