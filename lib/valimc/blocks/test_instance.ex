defmodule Valimc.Blocks.TestInstance do
  @moduledoc """
  Test instance blocks (`TestInstanceBlock`, `TestInstanceBlockEntity`, VMC-053r7), as
  pure rules over the compound vanilla saves for one: which test stands beside it, how
  large and how it is turned, and how its last run ended.

  Turns are quarters clockwise, 0 to 3. Where the test asks for a turn, room around it or
  the open sky, that comes from the test itself (`Valimc.Data.GameTests`), so the geometry
  here takes both; no such test is nil.
  """
  alias Valimc.Data.{Blocks, NBT}
  alias Valimc.Text.Identifier

  @block Blocks.id("test_instance_block")
  @turns {"none", "clockwise_90", "180", "counterclockwise_90"}
  @statuses %{"cleared" => :cleared, "running" => :running, "finished" => :finished}

  defstruct test: nil,
            size: {0, 0, 0},
            turn: 0,
            ignore_entities: false,
            status: :cleared,
            error: nil,
            errors: [],
            components: {:compound, %{}}

  def instance?(state), do: Blocks.block_id(state) == @block

  @doc "The quarters a rotation's name stands for, or nil."
  def turn(name), do: Enum.find(0..3, &(elem(@turns, &1) == name))

  @doc "The name of a turn by `quarters`."
  def turn_name(quarters), do: elem(@turns, rem(quarters, 4))

  @doc "The record a compound describes; no compound is a new block's."
  def read(nil, _state), do: %__MODULE__{}

  def read({:compound, fields}, _state) do
    record = data(fields["data"]) || %__MODULE__{}

    errors =
      with {:list, _} = list <- fields["errors"],
           markers = Enum.map(NBT.items(list), &marker/1),
           false <- nil in markers,
           do: markers,
           else: (_ -> [])

    components =
      with({:compound, _} = kept <- fields["components"], do: kept, else: (_ -> {:compound, %{}}))

    %{record | errors: errors, components: components}
  end

  # `Data.CODEC`: all of it or nothing.
  defp data({:compound, fields}) do
    with {:ok, test} <- test(fields["test"]),
         {_, _, _} = size <- triple(fields["size"]),
         {:string, name} <- fields["rotation"],
         turn when turn != nil <- turn(name),
         {_, value} = flag when is_number(value) <- fields["ignore_entities"],
         {:string, status} <- fields["status"],
         status when status != nil <- @statuses[status] do
      %__MODULE__{
        test: test,
        size: size,
        turn: turn,
        ignore_entities: NBT.to_integer(flag, 8) != 0,
        status: status,
        error: fields["error_message"]
      }
    else
      _ -> nil
    end
  end

  defp data(_), do: nil

  defp test(nil), do: {:ok, nil}
  defp test({:string, id}), do: Identifier.parse(id)
  defp test(_), do: :error

  defp marker({:compound, %{"pos" => pos, "text" => text}}) do
    with {_, _, _} = at <- triple(pos), do: {at, text}
  end

  defp marker(_), do: nil

  defp triple({:int_array, <<x::signed-32, y::signed-32, z::signed-32>>}), do: {x, y, z}

  defp triple({:list, _} = list) do
    with [_, _, _] = tags <- NBT.items(list),
         true <- Enum.all?(tags, fn {_, value} -> is_number(value) end),
         do: tags |> Enum.map(&NBT.to_integer(&1, 32)) |> List.to_tuple(),
         else: (_ -> nil)
  end

  defp triple(_), do: nil

  @doc "The compound vanilla saves for the block at `position` (`saveWithFullMetadata`)."
  def write(record, {x, y, z}) do
    data =
      optional(
        %{
          "size" => ints(record.size),
          "rotation" => {:string, turn_name(record.turn)},
          "ignore_entities" => {:byte, if(record.ignore_entities, do: 1, else: 0)},
          "status" => {:string, Atom.to_string(record.status)}
        },
        %{"test" => record.test && {:string, record.test}, "error_message" => record.error}
      )

    errors =
      for {at, text} <- record.errors, do: {:compound, %{"pos" => ints(at), "text" => text}}

    {:compound,
     optional(
       %{
         "id" => {:string, "minecraft:test_instance_block"},
         "x" => {:int, x},
         "y" => {:int, y},
         "z" => {:int, z},
         "components" => record.components,
         "data" => {:compound, data}
       },
       %{"errors" => if(errors != [], do: NBT.list(errors))}
     )}
  end

  defp optional(fields, more), do: for({k, v} <- more, v != nil, into: fields, do: {k, v})
  defp ints({x, y, z}), do: {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>}

  # ---- What stands beside it ----

  @doc "The quarters its structure is turned by."
  def turned(record, test), do: rem(record.turn + ((test && test.turn) || 0), 4)

  @doc "`{min, max}` of the structure of the block at `position` (`getStructureBoundingBox`)."
  def structure_box({x, y, z}, record, test) do
    room = room(test)
    {width, height, depth} = record.size
    odd = rem(turned(record, test), 2) == 1
    {width, depth} = if odd, do: {depth, width}, else: {width, depth}
    {x, y, z} = min = {x + room, y + 1 + room, z + 1 + room}
    {min, {x + width - 1, y + height - 1, z + depth - 1}}
  end

  @doc "`structure_box/3` with the room the test asks for around it (`getTestBoundingBox`)."
  def test_box(position, record, test) do
    {{x0, y0, z0}, {x1, y1, z1}} = structure_box(position, record, test)
    room = room(test)
    {{x0 - room, y0 - room, z0 - room}, {x1 + room, y1 + room, z1 + room}}
  end

  @doc "Where the structure is placed from, so that its turned box is `structure_box/3` (`getStartCorner`)."
  def corner(position, record, test) do
    {{x0, y, z0}, {x1, _, z1}} = structure_box(position, record, test)

    case turned(record, test) do
      0 -> {x0, y, z0}
      1 -> {x1, y, z0}
      2 -> {x1, y, z1}
      3 -> {x0, y, z1}
    end
  end

  @doc "The cells around the structure where barriers stand while it is tested (`processStructureBoundary`)."
  def shell(position, record, test) do
    {{x0, y0, z0}, {x1, y1, z1}} = structure_box(position, record, test)
    {x0, y0, z0, x1, y1, z1} = {x0 - 1, y0 - 1, z0 - 1, x1 + 1, y1 + 1, z1 + 1}
    ceiling = not (test != nil and test.sky_access)

    for x <- x0..x1,
        y <- y0..y1,
        z <- z0..z1,
        x in [x0, x1] or z in [z0, z1] or y == y0 or (ceiling and y == y1),
        do: {x, y, z}
  end

  defp room(nil), do: 0
  defp room(test), do: test.padding
end
