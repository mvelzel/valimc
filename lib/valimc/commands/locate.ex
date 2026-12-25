defmodule Valimc.Commands.Locate do
  @moduledoc """
  `/locate structure` (VMC-053o): vanilla's `findNearestMapStructure`
  (`Valimc.Worldgen.Locate`), with `LocateCommand`'s messages. Structure ids and tags are generated facts.
  `/locate poi` (VMC-053r5) looks through the chunks there are, those on disk too.
  """
  alias Valimc.Data.Grid
  alias Valimc.World.Pois
  alias Valimc.Data.Float32
  require Logger
  alias Valimc.Text.Error
  alias Valimc.Commands.Feedback
  alias Valimc.Text

  # `POI_SEARCH_RADIUS`
  @poi_radius 256

  @doc "`/locate structure|biome|poi`."
  def locate(%{literals: ["structure"]} = arguments, source), do: structure(arguments, source)
  def locate(%{literals: ["biome"]} = arguments, source), do: biome(arguments, source)

  def locate(%{:literals => ["poi"], "poi" => asked}, source) do
    {printable, types} =
      case asked do
        {:resource, id} ->
          {id, [id]}

        {:tag, id, members} ->
          {"#" <> id, members}
      end

    {x, y, z} = source.position
    pos = {floor(x), floor(y), floor(z)}
    started = System.monotonic_time(:millisecond)
    found = Pois.closest(source.dimension, types, pos, @poi_radius)
    elapsed = System.monotonic_time(:millisecond) - started

    case found do
      nil ->
        Error.fail!("commands.locate.poi.not_found", [printable])

      {type, at} ->
        name = if match?({:tag, _, _}, asked), do: "#{printable} (#{type})", else: printable
        show(source, pos, at, "commands.locate.poi.success", false, name, elapsed)
    end
  end

  # `/locate structure <structure>`: a structure id or `#tag`.
  defp structure(%{"structure" => target}, source) do
    {printable, members} =
      case target do
        {:key, id} ->
          {id, if(MapSet.member?(Valimc.Commands.Facts.structures(), id), do: [id])}

        {:tag_key, id} ->
          {"#" <> id, Valimc.Protocol.Registries.tag("minecraft:worldgen/structure", id)}
      end

    unless members, do: Error.fail!("commands.locate.structure.invalid", [printable])

    {x, y, z} = source.position
    pos = {floor(x), floor(y), floor(z)}
    started = System.monotonic_time(:millisecond)

    # The executing dimension's own generation (VMC-028: presets, a single
    # biome, data packs; VMC-077a: the source's dimension). A world created
    # without structures finds none (`generate-structures`).
    found =
      case Valimc.Worldgen.Locate.nearest(source.dimension, members, pos) do
        {:ok, found} ->
          found

        {:error, :no_structures} ->
          Error.fail!("commands.locate.structure.not_found", [printable])

        {:error, :flat} ->
          Error.refuse!("This flat preview world has no structures")

        {:error, reason} ->
          Error.refuse!("Locating structures failed (#{inspect(reason)})")
      end

    elapsed = System.monotonic_time(:millisecond) - started

    case found do
      nil ->
        Error.fail!("commands.locate.structure.not_found", [printable])

      {fx, fy, fz, id} ->
        name = if match?({:tag_key, _}, target), do: "#{printable} (#{id})", else: printable
        show(source, pos, {fx, fy, fz}, "commands.locate.structure.success", false, name, elapsed)
    end
  end

  @doc "`LocateCommand.showLocateResult`: the message, the log line and the distance."
  def show(source, {sx, sy, sz}, {fx, fy, fz}, key, include_y, name, elapsed_ms) do
    distance =
      if include_y,
        do: mth_sqrt((sx - fx) ** 2 + (sy - fy) ** 2 + (sz - fz) ** 2) |> floor(),
        else:
          mth_sqrt(int32(int32((fx - sx) * (fx - sx)) + int32((fz - sz) * (fz - sz)))) |> floor()

    shown_y = if include_y, do: Integer.to_string(fy), else: "~"

    coordinates =
      Text.translatable("chat.square_brackets", [
        Text.translatable("chat.coordinates", [fx, shown_y, fz])
      ])
      |> Text.style([
        {"color", "green"},
        {"click_event", Text.suggest_command("/tp @s #{fx} #{shown_y} #{fz}")},
        {"hover_event",
         {:compound,
          %{
            "action" => {:string, "show_text"},
            "value" => Text.translatable("chat.coordinates.tooltip")
          }}}
      ])

    Feedback.success(source, Text.translatable(key, [name, coordinates, distance]), false)
    Logger.info("Locating element #{name} took #{elapsed_ms} ms")
    distance
  end

  # `Mth.sqrt(float)`: the argument and the root are both floats.
  defp mth_sqrt(value), do: Float32.round(:math.sqrt(Float32.round(value * 1.0)) * 1.0)

  defp int32(value) do
    <<wrapped::signed-32>> = <<value::32>>
    wrapped
  end

  # `/locate biome <biome>` in a flat world, whose only biome is plains.
  defp biome(%{"biome" => biome}, source) do
    unless Valimc.World.Spec.generation(Valimc.World.Spec.current(), source.dimension) == nil,
      do:
        Error.throw!(%Error{
          message: Text.literal("Locating biomes in generated worlds is not supported yet")
        })

    {printable, found} =
      case biome do
        {:resource, id} -> {id, id == "minecraft:plains"}
        {:tag, id, members} -> {"#" <> id, plains_id() in members}
      end

    unless found, do: Error.fail!("commands.locate.biome.not_found", [printable])
    {x, y, z} = source.position
    min_y = Grid.min_y()

    {bx, by, bz} =
      {floor(x), floor(y) |> max(min_y + 1) |> min(Grid.max_y() + 1), floor(z)}

    name = if match?({:tag, _, _}, biome), do: "#{printable} (minecraft:plains)", else: printable

    coordinates =
      Text.translatable("chat.square_brackets", [
        Text.translatable("chat.coordinates", [bx, Integer.to_string(by), bz])
      ])
      |> Text.style([
        {"color", "green"},
        {"click_event", Text.suggest_command("/tp @s #{bx} #{by} #{bz}")},
        {"hover_event",
         {:compound,
          %{
            "action" => {:string, "show_text"},
            "value" => Text.translatable("chat.coordinates.tooltip")
          }}}
      ])

    Feedback.success(
      source,
      Text.translatable("commands.locate.biome.success", [name, coordinates, 0]),
      false
    )

    0
  end

  defp plains_id,
    do: Valimc.Protocol.Data.registry_id("minecraft:worldgen/biome", "minecraft:plains")
end
