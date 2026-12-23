defmodule Valimc.Blocks.CommandBlock do
  @moduledoc """
  Command blocks (`CommandBlock`, `CommandBlockEntity`, `BaseCommandBlock`,
  VMC-053r2), as pure rules over the compound vanilla saves for one.

  A record holds what runs a command, which a command block minecart has too
  (`command` to `last`), and what only the block has: whether it is `powered`
  or `auto` (always active), and `met`, whether its condition held when it was
  last asked.
  """
  use Valimc.Blocks.Behaviour
  alias Valimc.Data.{Blocks, NBT}
  alias Valimc.Text
  alias Valimc.Text.{Codec, Render}

  defstruct command: "",
            successes: 0,
            name: nil,
            track: true,
            output: nil,
            # Whether it runs at most once in a tick (`UpdateLastExecution`).
            update: true,
            last: nil,
            powered: false,
            met: false,
            auto: false,
            components: {:compound, %{}}

  @modes %{
    "command_block" => :redstone,
    "repeating_command_block" => :auto,
    "chain_command_block" => :sequence
  }
  @blocks Map.new(@modes, fn {block, mode} -> {mode, block} end)
  # Each direction's step and its yaw (`Direction.toYRot`).
  @directions %{
    "down" => {{0, -1, 0}, 270.0},
    "up" => {{0, 1, 0}, 270.0},
    "north" => {{0, 0, -1}, 180.0},
    "south" => {{0, 0, 1}, 0.0},
    "west" => {{-1, 0, 0}, 90.0},
    "east" => {{1, 0, 0}, 270.0}
  }
  @facts for {block, mode} <- @modes,
             state <- Blocks.states(block),
             into: %{},
             do:
               (
                 properties = Map.new(Blocks.properties(state))
                 {facing, yaw} = Map.fetch!(@directions, properties["facing"])

                 {state,
                  %{
                    mode: mode,
                    facing: facing,
                    yaw: yaw,
                    conditional: properties["conditional"] == "true"
                  }}
               )

  @doc "`%{mode, facing, yaw, conditional}` of a command block's state, nil of any other."
  def facts(state), do: Map.get(@facts, state)

  def command_block?(state), do: is_map_key(@facts, state)

  @doc "`state` as a command block of `mode`, facing as it does."
  def turned(state, mode, conditional) do
    %{"facing" => facing} = Map.new(Blocks.properties(state))
    Blocks.state(@blocks[mode], %{"facing" => facing, "conditional" => to_string(conditional)})
  end

  # Its section runs it (`Valimc.World.Section.CommandBlocks.tick/2`).
  @impl true
  def scheduled_tick(position, _state, _read, _random), do: [{:command, position}]

  # ---- The saved compound ----

  @doc "A new block's record: a chain block is always active."
  def blank(state), do: %__MODULE__{auto: facts(state).mode == :sequence}

  @doc "The record a compound describes; no compound is a new block's."
  def read(nil, state), do: blank(state)

  def read({:compound, fields}, _state) do
    %{
      base(fields)
      | powered: flag(fields["powered"], false),
        met: flag(fields["conditionMet"], false),
        auto: flag(fields["auto"], false),
        components:
          case fields["components"] do
            {:compound, _} = components -> components
            _ -> {:compound, %{}}
          end
    }
  end

  @doc "The part of a record that runs commands, from a compound's `fields` (`BaseCommandBlock.load`)."
  def base(fields) do
    track = flag(fields["TrackOutput"], true)
    update = flag(fields["UpdateLastExecution"], true)

    %__MODULE__{
      command:
        case fields["Command"] do
          {:string, command} -> command
          _ -> ""
        end,
      successes: number(fields["SuccessCount"], 32) || 0,
      name: text(fields["CustomName"]),
      track: track,
      output: if(track, do: text(fields["LastOutput"])),
      update: update,
      last: if(update, do: execution(number(fields["LastExecution"], 64)))
    }
  end

  @doc "The compound vanilla saves for the block at `position` (`saveWithFullMetadata`)."
  def write(record, {x, y, z}) do
    {:compound,
     record
     |> base_fields()
     |> Map.merge(%{
       "id" => {:string, "minecraft:command_block"},
       "x" => {:int, x},
       "y" => {:int, y},
       "z" => {:int, z},
       "powered" => bool(record.powered),
       "conditionMet" => bool(record.met),
       "auto" => bool(record.auto),
       "components" => record.components
     })}
  end

  @doc "The fields of the part that runs commands (`BaseCommandBlock.save`)."
  def base_fields(record) do
    fields = %{
      "Command" => {:string, record.command},
      "SuccessCount" => {:int, record.successes},
      "TrackOutput" => bool(record.track),
      "UpdateLastExecution" => bool(record.update)
    }

    for {name, value} <- [
          {"CustomName", record.name},
          {"LastOutput", record.track && record.output},
          {"LastExecution", record.update && record.last && {:long, record.last}}
        ],
        value,
        into: fields,
        do: {name, value}
  end

  @doc "The compound its editor gets (`saveCustomOnly`)."
  def shown(record, position) do
    {:compound, fields} = write(record, position)
    {:compound, Map.drop(fields, ["id", "x", "y", "z", "components"])}
  end

  defp flag({_, value} = tag, default) when is_number(value) do
    case NBT.to_integer(tag, 8) do
      nil -> default
      value -> value != 0
    end
  end

  defp flag(_, default), do: default

  defp number(nil, _bits), do: nil
  defp number(tag, bits), do: NBT.to_integer(tag, bits)

  defp execution(-1), do: nil
  defp execution(time), do: time

  defp text(nil), do: nil

  defp text(tag) do
    case Codec.loaded(tag) do
      {:ok, component} -> component
      _ -> nil
    end
  end

  defp bool(value), do: {:byte, if(value, do: 1, else: 0)}

  # ---- Running ----

  @doc "Its name as a component (`getName`)."
  def name(%{name: nil}), do: Text.literal("@")
  def name(%{name: name}), do: name

  @doc "The plain text of its name."
  def plain_name(record), do: record |> name() |> Render.string()

  @doc """
  Starts its command at game tick `time` (`performCommand`), where command
  blocks work or not (`works?`):

  - `:again`: it ran in this tick already;
  - `{:done, record}`: there is nothing to run;
  - `{:run, record}`: its command runs, and `ran/4` gives what came of it.
  """
  def start(%{last: time, update: true}, time, _works?), do: :again

  def start(record, time, works?) do
    cond do
      String.downcase(record.command) == "searge" ->
        {:done, %{record | successes: 1, output: {:string, "#itzlipofutzli"}}}

      works? and record.command != "" ->
        {:run, record}

      true ->
        {:done, executed(%{record | successes: 0}, time)}
    end
  end

  @doc "The record after its command, started at `time`, succeeded `successes` times and last said `output`."
  def ran(record, time, successes, output) do
    output = if record.track and output != nil, do: text(output)
    executed(%{record | successes: successes, output: output}, time)
  end

  defp executed(record, time), do: %{record | last: if(record.update, do: time)}
end
