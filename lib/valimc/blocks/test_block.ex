defmodule Valimc.Blocks.TestBlock do
  @moduledoc """
  Test blocks (`TestBlock`, `TestBlockEntity`, VMC-053r7), as pure rules over the
  compound vanilla saves for one. Its mode is the block's own state too: `:start`
  gives power when its test begins, `:log`, `:fail` and `:accept` are triggered by it.
  """
  alias Valimc.Data.{Blocks, NBT}

  @modes ~w(start log fail accept)a
  @names Map.new(@modes, &{Atom.to_string(&1), &1})
  @states Map.new(Blocks.states("test_block"), fn state ->
            {"mode", mode} = List.keyfind(Blocks.properties(state), "mode", 0)
            {state, Map.fetch!(@names, mode)}
          end)
  @of_mode Map.new(@states, fn {state, mode} -> {mode, state} end)

  defstruct mode: :start, message: "", powered: false, components: {:compound, %{}}

  def test_block?(state), do: is_map_key(@states, state)

  @doc "The mode of a test block's state."
  def mode(state), do: Map.fetch!(@states, state)

  @doc "The state of `mode`."
  def state(mode), do: Map.fetch!(@of_mode, mode)

  @doc """
  The record a compound describes. One that says nothing of it, or none, is a new block's, whose
  mode is its state's.
  """
  def read({:compound, fields}, _state)
      when is_map_key(fields, "mode") or is_map_key(fields, "message") or
             is_map_key(fields, "powered") do
    %__MODULE__{
      mode: with({:string, name} <- fields["mode"], do: @names[name], else: (_ -> nil)) || :fail,
      message: with({:string, text} <- fields["message"], do: text, else: (_ -> "")),
      powered:
        with(
          {_, value} = tag when is_number(value) <- fields["powered"],
          do: NBT.to_integer(tag, 8) not in [0, nil],
          else: (_ -> false)
        ),
      components:
        with(
          {:compound, _} = kept <- fields["components"],
          do: kept,
          else: (_ -> {:compound, %{}})
        )
    }
  end

  def read(_tag, state), do: %__MODULE__{mode: mode(state)}

  @doc "The compound vanilla saves for the block at `position` (`saveWithFullMetadata`)."
  def write(record, {x, y, z}) do
    {:compound,
     %{
       "id" => {:string, "minecraft:test_block"},
       "x" => {:int, x},
       "y" => {:int, y},
       "z" => {:int, z},
       "components" => record.components,
       "mode" => {:string, Atom.to_string(record.mode)},
       "message" => {:string, record.message},
       "powered" => {:byte, if(record.powered, do: 1, else: 0)}
     }}
  end
end
