defmodule Valimc.Commands.Structures do
  @moduledoc """
  What structure blocks and jigsaw blocks do (`StructureBlockEntity`,
  `JigsawBlockEntity.generate`, VMC-054c): saving a box as a structure of the
  world (`Valimc.Worldgen.OwnTemplates`), placing one, finding a box between its
  corners and growing the pieces of a pool.

  It runs in a process of its own, as a player's command (`run/2`) or in a
  group's runner (`triggered/2`), reads the block again from its owner, and reads
  and writes the world as `/clone` and `/place` do.
  """
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Blocks.{Jigsaw, StructureBlock}
  alias Valimc.Commands.{EntityData, Feedback, Place, Source, Targets}
  alias Valimc.Data.{Blocks, Grid, NBT}
  alias Valimc.Text
  alias Valimc.Text.Error
  alias Valimc.World.{BoxEdit, Region}
  alias Valimc.Worldgen.{OwnTemplates, StructureFile}

  @void Blocks.id("structure_void")
  @air Blocks.default_state("air")
  # How far a save block looks for its corners.
  @corners 80
  # The most levels a jigsaw's screen asks for.
  @levels 20
  @rotations %{
    "NONE" => "none",
    "CLOCKWISE_90" => "clockwise_90",
    "CLOCKWISE_180" => "180",
    "COUNTERCLOCKWISE_90" => "counterclockwise_90"
  }
  @mirrors %{"NONE" => "none", "LEFT_RIGHT" => "left_right", "FRONT_BACK" => "front_back"}

  @doc "What a player's button asks: `{:structure_block, action, position}` or `{:jigsaw_generate, ...}`."
  def run(%Source{} = source, {:structure_block, action, position}) do
    with {key, arguments} <- press(source, action, position),
         do: Feedback.tell(source.player, Text.translatable(key, arguments))

    :ok
  end

  def run(%Source{} = source, {:jigsaw_generate, position, levels, keep}) do
    with {state, %Jigsaw{} = jigsaw} <- at(source.dimension, position),
         true <- Place.pool?(jigsaw.pool) do
      levels = levels |> max(0) |> min(@levels)
      what = %{pool: jigsaw.pool, target: jigsaw.target, levels: levels, keep: keep}
      Error.catching(fn -> Place.put_jigsaw!(source, what, Jigsaw.front(position, state)) end)
    end

    :ok
  end

  @doc "What a button of the structure block at `position` does: the message it gives, or nil."
  def press(source, action, position) do
    with %StructureBlock{name: name} = block when name != nil <- block(source, position) do
      case act(action, source, position, block) do
        true -> {success(action), [name]}
        :prepared -> {"structure_block.load_prepare", [name]}
        false -> failure(action, name)
      end
    else
      _ -> nil
    end
  end

  defp success(:save), do: "structure_block.save_success"
  defp success(:load), do: "structure_block.load_success"
  defp success(:detect), do: "structure_block.size_success"

  defp failure(:save, name), do: {"structure_block.save_failure", [name]}
  defp failure(:load, name), do: {"structure_block.load_not_found", [name]}
  defp failure(:detect, _name), do: {"structure_block.size_failure", []}

  defp act(:save, source, position, %{mode: :save} = block),
    do: save(source.dimension, position, block, true)

  defp act(:load, source, position, %{mode: :load, size: size} = block) do
    case template(source.dimension, block.name) do
      nil -> false
      %{size: ^size} = template -> place(source, position, block, template)
      template -> if told(source.dimension, position, template), do: :prepared, else: false
    end
  end

  defp act(:detect, source, position, %{mode: :save} = block),
    do: detect(source.dimension, position, block)

  defp act(_action, _source, _position, _block), do: false

  @doc "The structure block at `position` was given power (`StructureBlock.trigger`)."
  def triggered(dimension, position) do
    source = %Source{level: 2, dimension: dimension, position: position, silent: true}

    case block(source, position) do
      %StructureBlock{name: nil} ->
        :ok

      %StructureBlock{mode: :save} = block ->
        save(dimension, position, block, false)

      %StructureBlock{mode: :load} = block ->
        with %{} = template <- template(dimension, block.name),
             do: place(source, position, block, template)

      %StructureBlock{mode: :corner, name: name} ->
        OwnTemplates.forget(name)

      _ ->
        :ok
    end

    :ok
  end

  # ---- The block ----

  defp block(source, position) do
    with {_state, %StructureBlock{} = block} <- at(source.dimension, position),
         do: block,
         else: (_ -> nil)
  end

  defp at(dimension, {x, _, z} = position) do
    case EntityData.owned(section(dimension, x, z), &Region.builder_block(&1, position)) do
      {:ok, found} -> found
      _ -> nil
    end
  end

  defp section(dimension, x, z), do: Grid.section(dimension, Grid.chunk_key(x, z))

  defp change(dimension, {x, _, z} = position, fields) do
    edit = &Region.edit_builder_block(&1, position, :structure, fields)
    match?({:ok, %{}}, EntityData.owned(section(dimension, x, z), edit))
  end

  # `loadStructureInfo`.
  defp told(dimension, position, template),
    do: change(dimension, position, %{size: template.size, author: template.author})

  # ---- Loading ----

  # The structure `name` of the world or a pack, else vanilla's, which nobody signed.
  defp template(dimension, name) do
    with nil <- OwnTemplates.get(name),
         size when size != nil <- Place.pack_size(dimension, name),
         do: %{size: size, author: "?"}
  end

  defp place(source, position, block, template) do
    told(source.dimension, position, template)

    how = %{
      id: block.name,
      rotation: @rotations[block.rotation],
      mirror: @mirrors[block.mirror],
      integrity: StructureBlock.integrity(block),
      seed: block.seed,
      strict: block.strict,
      entities: not block.ignore_entities
    }

    # What cannot be placed (an empty structure) is loaded all the same.
    Error.catching(fn -> Place.put_template!(source, how, moved(position, block.offset)) end)
    true
  end

  defp moved({x, y, z}, {dx, dy, dz}), do: {x + dx, y + dy, z + dz}

  # ---- Saving ----

  defp save(dimension, position, %{size: size} = block, file) do
    how = %{ignore_entities: block.ignore_entities, author: block.author, file: file}
    save(dimension, block.name, moved(position, block.offset), size, how)
  end

  @doc """
  Saves the box of `size` from `min` on as the structure `name` (`saveStructure`): whether
  it could. `ignore_entities` leaves entities out and `without` blocks, by their IDs.
  """
  def save(dimension, name, {x0, y0, z0} = min, {w, h, d} = size, how) do
    # A box of nothing leaves the structure as it was, or an empty one.
    template =
      if w < 1 or h < 1 or d < 1,
        do: {:ok, if(template(dimension, name) == nil, do: StructureFile.empty())},
        else: filled(dimension, min, {x0 + w - 1, y0 + h - 1, z0 + d - 1}, size, how)

    case template do
      {:ok, nil} -> true
      {:ok, template} -> OwnTemplates.put(name, template, how[:author] || "", how[:file] != false)
      _ -> false
    end
  end

  @doc "The size of the structure `id`, or nil where there is none."
  def size(dimension, id), do: with(%{size: size} <- template(dimension, id), do: size)

  # `StructureTemplate.fillFromWorld`.
  defp filled(dimension, min, max, size, how) do
    left = [@void | Map.get(how, :without, [])]

    with {:ok, states} <- read(dimension, min, max),
         kept = Map.reject(states, fn {_, state} -> Blocks.block_id(state) in left end),
         with_data = for({at, state} <- kept, Types.native?(state), do: at),
         {:ok, data} <- BoxEdit.data(dimension, with_data) do
      blocks = for {at, state} <- kept, do: {from(at, min), state, saved(data[at])}
      entities = if how.ignore_entities, do: [], else: entities(dimension, min, max)
      {:ok, StructureFile.new(size, blocks, entities)}
    end
  end

  # Above and below the world there is air.
  defp read(dimension, {x0, y0, z0}, {x1, y1, z1}) do
    {low, high} = {max(y0, Grid.min_y()), min(y1, Grid.max_y())}

    inside =
      if low > high,
        do: {:ok, %{}},
        else: BoxEdit.read(dimension, {x0, low, z0}, {x1, high, z1})

    with {:ok, states} <- inside do
      outside = for y <- y0..y1, y not in low..high//1, x <- x0..x1, z <- z0..z1, do: {x, y, z}
      {:ok, Enum.reduce(outside, states, &Map.put(&2, &1, @air))}
    end
  end

  defp from({x, y, z}, {x0, y0, z0}), do: {x - x0, y - y0, z - z0}

  defp saved({:compound, fields}), do: {:compound, Map.drop(fields, ~w(x y z))}
  defp saved(nil), do: nil

  # `fillEntityList`: whatever touches the box but players. One that rides
  # another saves nothing of its own, its vehicle has it.
  defp entities(dimension, {x0, y0, z0} = min, {x1, y1, z1}) do
    found = Targets.touching(dimension, min, {x1 + 1, y1 + 1, z1 + 1})
    read = found |> Enum.uniq_by(& &1.uuid) |> EntityData.read()

    riding =
      for {_, {:compound, fields}} <- read, uuid <- riders(fields), into: MapSet.new(), do: uuid

    for {entity, {:compound, fields}} <- read do
      {x, y, z} = at = {entity.x - x0, entity.y - y0, entity.z - z0}

      block =
        case fields["block_pos"] do
          {:int_array, <<bx::signed-32, by::signed-32, bz::signed-32>>}
          when entity.type == "minecraft:painting" ->
            from({bx, by, bz}, min)

          _ ->
            {floor(x), floor(y), floor(z)}
        end

      fields =
        if MapSet.member?(riding, entity.uuid),
          do: %{},
          else: Map.put(fields, "id", {:string, entity.type})

      {at, block, fields}
    end
  end

  defp riders(%{"Passengers" => {:list, _} = list}) do
    for {:compound, fields} <- NBT.items(list),
        uuid <- [own_id(fields) | riders(fields)],
        uuid != nil,
        do: uuid
  end

  defp riders(_fields), do: []

  defp own_id(%{"UUID" => {:int_array, <<uuid::binary-16>>}}), do: uuid
  defp own_id(_fields), do: nil

  # ---- Finding a box ----

  defp detect(dimension, {x, _, z} = position, block) do
    min = {x - @corners, Grid.min_y(), z - @corners}
    max = {x + @corners, Grid.max_y(), z + @corners}

    corners =
      for section <- sections(dimension, min, max),
          {:ok, found} <- [
            EntityData.owned(section, &Region.structure_corners(&1, min, max, block.name))
          ],
          corner <- found,
          do: corner

    case StructureBlock.detected(position, corners) do
      {offset, size} -> change(dimension, position, %{offset: offset, size: size})
      nil -> false
    end
  end

  defp sections(dimension, {x0, _, z0}, {x1, _, z1}) do
    {cx0, cz0} = Grid.chunk_key(x0, z0)
    {cx1, cz1} = Grid.chunk_key(x1, z1)

    Enum.uniq(for cx <- cx0..cx1, cz <- cz0..cz1, do: Grid.section(dimension, {cx, cz}))
  end
end
