defmodule Valimc.Commands.Place do
  @moduledoc """
  `/place feature|jigsaw|structure|template` (VMC-053), vanilla's
  `PlaceCommand` on the live world.

  The world generator plans the placement (`Native.worldgen_place_plan`): the
  chunks vanilla checks are loaded and every chunk it uses. Their region owners
  give their column images, the generator places into proto chunks made from
  them with a random seeded here (vanilla uses the level's random), and the
  blocks and block entities that changed are written back through the region
  owners, fenced at the revision the images were read at.

  The structures the world saved itself and those of its packs
  (`Valimc.Worldgen.OwnTemplates`, VMC-054c) go ahead of vanilla's here, and structure blocks and jigsaw
  blocks place through the same code (`put_template!/3`, `put_jigsaw!/3`).
  """
  alias Valimc.Data.Grid
  require Logger
  import Bitwise, only: [<<<: 2]
  alias Valimc.World.BoxEdit
  alias Valimc.Text.Error
  alias Valimc.Commands.{Feedback, Source}
  alias Valimc.Text
  alias Valimc.Native
  alias Valimc.Commands.EntityData, as: Entities
  alias Valimc.Entity.{Body, EntityData, Hanging, Store}
  alias Valimc.Text.{Reader, Snbt}
  alias Valimc.Worldgen.OwnTemplates

  @template_ids Valimc.Worldgen.Facts.templates()
  @pool_ids Valimc.Worldgen.Facts.template_pools()
  @structure_ids Valimc.Worldgen.Facts.structures()

  @doc "`PlaceCommand.SUGGEST_TEMPLATES`: every template id, the world's own among them."
  def suggest(["place", "template", "template"], _arguments, _source),
    do: {:resources, Enum.uniq(OwnTemplates.list() ++ @template_ids)}

  def suggest(_path, _arguments, _source), do: {:resources, []}

  @doc "`/place feature|jigsaw|structure|template …`."
  def place(%{literals: [kind | _]} = arguments, source) do
    case kind do
      "feature" -> feature(arguments, source)
      "jigsaw" -> jigsaw(arguments, source)
      "structure" -> structure(arguments, source)
      "template" -> template(arguments, source)
    end
  end

  # ---- feature ----

  defp feature(%{"feature" => id} = arguments, source) do
    pos = position(source, arguments["pos"])
    place!(source, {"feature", [id], 0, 1.0, false}, pos, "commands.place.feature.failed")
    {x, y, z} = pos
    Feedback.success(source, Text.translatable("commands.place.feature.success", [id, x, y, z]))
    1
  end

  # ---- jigsaw ----

  defp jigsaw(%{"pool" => pool, "target" => target, "max_depth" => depth} = arguments, source) do
    unless pool?(pool), do: Error.fail!("commands.place.jigsaw.invalid", [pool])
    pos = position(source, arguments["position"])
    put_jigsaw!(source, %{pool: pool, target: target, levels: depth, keep: false}, pos)

    {x, y, z} = pos
    Feedback.success(source, Text.translatable("commands.place.jigsaw.success", [x, y, z]))
    1
  end

  @doc "Whether there is a template pool `id`."
  def pool?(id), do: id in @pool_ids

  @doc """
  Places the pieces of `pool` that join a jigsaw named `target` at `position`
  in the source's dimension (`JigsawPlacement.generateJigsaw`), or fails.
  """
  def put_jigsaw!(source, %{pool: pool, target: target, levels: levels, keep: keep}, position) do
    spec = {"jigsaw", [pool, target], levels, 1.0, keep}
    place!(source, spec, position, "commands.place.jigsaw.failed", own: OwnTemplates.all())
  end

  # ---- structure ----

  defp structure(%{"structure" => id} = arguments, source) do
    unless id in @structure_ids, do: Error.fail!("commands.place.structure.invalid", [id])
    pos = position(source, arguments["pos"])
    place!(source, {"structure", [id], 0, 1.0, false}, pos, "commands.place.structure.failed")
    {x, y, z} = pos
    Feedback.success(source, Text.translatable("commands.place.structure.success", [id, x, y, z]))
    1
  end

  # ---- template ----

  defp template(%{"template" => id} = arguments, source) do
    pos = position(source, arguments["pos"])

    put_template!(
      source,
      %{
        id: id,
        rotation: Map.get(arguments, "rotation", "none"),
        mirror: Map.get(arguments, "mirror", "none"),
        integrity: Map.get(arguments, "integrity", 1.0) * 1.0,
        seed: Map.get(arguments, "seed", 0),
        strict: "strict" in arguments.literals,
        entities: true
      },
      pos
    )

    {x, y, z} = pos

    Feedback.success(
      source,
      Text.translatable("commands.place.template.success", [id, x, y, z])
    )

    1
  end

  @doc """
  Places the template `id`, the world's own or a pack's, at `position` in the
  source's dimension (`StructureTemplate.placeInWorld`), or fails.
  """
  def put_template!(source, %{id: id, rotation: rotation, mirror: mirror} = how, position) do
    names = [id, rotation, mirror] ++ if(how.entities, do: [], else: ["bare"])
    # `StructureBlockEntity.createRandom`: seed 0 is the current time.
    seed = if how.seed == 0, do: System.system_time(:millisecond), else: how.seed

    place!(
      source,
      {"template", names, 0, how.integrity, how.strict},
      position,
      "commands.place.template.failed",
      seed: seed,
      invalid: {"commands.place.template.invalid", [id]},
      own: own(id)
    )
  end

  defp own(id), do: with(%{handle: handle} <- OwnTemplates.get(id), do: [{id, handle}]) || []

  @doc "The size of the packs' template `id`, or nil."
  def pack_size(dimension, id) do
    if id in @template_ids do
      {state, biome_source} = generator!(dimension, "template")
      generate!(fn -> Native.worldgen_template_size(state, biome_source, id) end)
    end
    |> case do
      {:ok, size} -> size
      nil -> nil
    end
  end

  # ---- placement ----

  defp position(source, nil) do
    {x, y, z} = source.position
    {floor(x), floor(y), floor(z)}
  end

  defp position(source, coordinates), do: Source.block_in_world!(source, coordinates)

  # `seed`: the random's, drawn without one; `invalid`: how it fails without
  # such a template; `own`: the world's own templates it may use.
  defp place!(source, spec, pos, failed, opts \\ []) do
    {state, biome_source} = generator!(source.dimension, elem(spec, 0))
    own = Keyword.get(opts, :own, [])

    case generate!(fn -> Native.worldgen_place_plan(state, biome_source, spec, pos, own) end) do
      {:ok, :invalid} ->
        {key, arguments} = opts[:invalid]
        Error.fail!(key, arguments)

      {:ok, :failed} ->
        Error.fail!(failed)

      {:ok, :too_large} ->
        Error.refuse!("Placing failed (the placement spans too many chunks)")

      # The area holds the chunks vanilla checks; any of them not loaded
      # refuses the placement.
      {:ok, {:chunks, _checked, area}} ->
        chunks = chunks(area)
        images = images!(source, chunks)
        input = for {cx, cz} = c <- chunks, do: {cx, cz, Map.fetch!(images, c)}
        seed = opts[:seed] || :rand.uniform(1 <<< 62)

        rules = Valimc.World.BlockRules.native()

        case generate!(fn ->
               Native.worldgen_place(
                 state,
                 biome_source,
                 spec,
                 pos,
                 input,
                 base(),
                 seed,
                 rules,
                 own
               )
             end) do
          {:ok, nil} ->
            Error.fail!(failed)

          {:ok, {blocks, entities, mobs}} ->
            write!(source, blocks, entities, strict(spec))
            add!(source, mobs)
            source
        end
    end
  end

  # A jigsaw's pieces come with their shapes known; a template updates what is around
  # it unless it is strict.
  defp strict({"jigsaw", _, _, _, _keep}), do: :known
  defp strict({"template", _, _, _, strict}), do: strict
  defp strict(_spec), do: false

  # The generator's calls run as generation jobs (VMC-077b's pool), never in
  # the command's own process.
  defp generate!(fun) do
    case Valimc.Worldgen.Pool.run(fun, 50_000) do
      {:ok, result} -> result
      {:error, reason} -> Error.refuse!("Placing failed (#{inspect(reason)})")
    end
  end

  # The executing dimension's generation (VMC-077a).
  defp generator!(dimension, kind) do
    case Valimc.World.Spec.generation(Valimc.World.Spec.current(), dimension) do
      {:ok, %{kind: :noise} = spec} ->
        {:ok, state} =
          generate!(fn ->
            Valimc.Worldgen.Generator.worldgen(spec.seed, spec.noise_settings, spec.facts)
          end)

        {state, spec.biome_source}

      # Flat worlds (ValiMC's profile and flat presets): plains features and
      # templates; their heights are not noise terrain, which structures need.
      _flat when kind == "structure" ->
        Error.refuse!("Placing structures in flat worlds is not supported yet")

      # A jigsaw needs the structure registry, which fixed biome sources lack;
      # it reads the overworld's only for template pools and level bounds.
      _flat when kind == "jigsaw" ->
        {:ok, state} = generate!(fn -> Valimc.Worldgen.Generator.worldgen(0) end)
        {state, "minecraft:overworld"}

      _flat ->
        {:ok, state} = generate!(fn -> Valimc.Worldgen.Generator.worldgen(0) end)
        {state, "fixed:minecraft:plains"}
    end
  end

  defp chunks({{x0, z0}, {x1, z1}}), do: for(z <- z0..z1, x <- x0..x1, do: {x, z})

  # Column images by chunk, read from the running owners (unloaded otherwise).
  defp images!(source, chunks) do
    chunks
    |> Enum.group_by(&Grid.region_key/1)
    |> Enum.reduce(%{}, fn {key, group}, images ->
      with {:ok, owner} <-
             Valimc.World.existing_owner(Grid.section(source.dimension, key, :section)),
           {:ok, %{images: read}} <- Valimc.World.Region.column_images(owner, group) do
        Map.merge(images, read)
      else
        _ -> Error.fail!("argument.pos.unloaded")
      end
    end)
  end

  defp base do
    for y <- Grid.min_y()..Grid.max_y(),
        do: Valimc.World.Chunk.base(y)
  end

  # The entities placement added (VMC-042b), adopted by the groups owning
  # their sections as a summoned body is.
  defp add!(source, entities) do
    {turned, generated} = Enum.split_with(entities, & &1.turned)

    records =
      Enum.flat_map(turned, &template_entity/1) ++
        Valimc.Worldgen.FullChunk.entity_records([%{entities: generated}])

    records
    |> Enum.group_by(&Grid.section(source.dimension, Grid.chunk_key(&1.x, &1.z)))
    |> Enum.each(fn {section, records} ->
      with {:ok, _} <- Valimc.World.owner(section),
           :ok <- Entities.owned(section, &Valimc.World.Region.add_entities(&1, records)) do
        :ok
      else
        _ -> Logger.warning("/place left out #{length(records)} entities in #{inspect(section)}")
      end
    end)
  end

  # `StructureTemplate.placeEntities`: loaded from what the template saved,
  # another entity than the one saved, turned with the template.
  defp template_entity(%{nbt: nbt, position: {x, y, z} = position, turned: turned} = entity) do
    with {:ok, {{:compound, %{"id" => {:string, id}} = fields}, _}} <-
           Error.catching(fn -> Snbt.parse_compound(Reader.new(nbt)) end),
         type = if(String.contains?(id, ":"), do: id, else: "minecraft:" <> id),
         true <- Valimc.Data.EntityTypes.fetch(type) != nil,
         {_yaw, pitch} = rotation(fields),
         fields =
           fields
           |> Map.drop(~w(id UUID Pos))
           |> Map.put("Rotation", {:list, {:float, [float(entity.yaw), pitch]}}),
         {:ok, made} <- EntityData.made(type, fields, position, :crypto.strong_rand_bytes(16)) do
      for {record, _team} <- made do
        if Hanging.hanging?(record[:type]),
          do: hang(record, turned, {floor(x), floor(y), floor(z)}),
          else: record
      end
    else
      _ ->
        Logger.warning("A structure's entity at #{inspect(position)} left out")
        []
    end
  end

  defp float(value), do: <<value::float-32>>

  defp rotation(%{"Rotation" => {:list, {:float, [yaw, pitch]}}}), do: {yaw, pitch}
  defp rotation(_fields), do: {float(0.0), float(0.0)}

  # `HangingEntity.rotate` and `mirror`, then `setPos`, which hangs it where it
  # is. Its position is settled from both when it is taken in.
  defp hang(%{data: %{facing: facing} = data} = record, {quarters, mirror}, cell) do
    facing =
      if Hanging.horizontal?(facing),
        do: facing |> quarters(quarters) |> mirrored(mirror),
        else: facing

    data = %{data | facing: facing, cell: cell}
    {:ok, body} = Body.restore(%{record | data: data})
    {body, {x, y, z}} = Hanging.settle(body, {record.x, record.y, record.z})
    Store.body_record(body, record.uuid, {x, y, z})
  end

  defp quarters(facing, quarters), do: Hanging.turned(rem(Hanging.turn(facing) + quarters, 4))

  # LEFT_RIGHT turns north and south around, FRONT_BACK west and east.
  defp mirrored(facing, 1) when facing in [2, 3], do: 5 - facing
  defp mirrored(facing, 2) when facing in [4, 5], do: 9 - facing
  defp mirrored(facing, _mirror), do: facing

  # One box edit over every region the placement touches, its block entity
  # records with their blocks (VMC-077o): all of it or none. Vanilla's
  # placement writes the level as it is, so nothing is compared. A `strict`
  # one starts no updates.
  defp write!(source, blocks, entities, strict) do
    entries =
      case Valimc.Worldgen.FullChunk.block_entities(entities, %{}) do
        {:ok, entries} -> entries
        {:error, reason} -> Error.refuse!("Placing failed (#{inspect(reason)})")
      end

    records = BoxEdit.by_region(entries)

    parts =
      Map.new(BoxEdit.by_region(Map.new(blocks)), fn {key, edits} ->
        {key, %{edits: edits, entries: Map.get(records, key, %{}), strict: strict}}
      end)

    case BoxEdit.commit(source.dimension, parts) do
      :ok -> :ok
      {:error, :unloaded} -> Error.fail!("argument.pos.unloaded")
      {:error, reason} -> Error.refuse!("Placing could not change the world (#{inspect(reason)})")
    end
  end
end
