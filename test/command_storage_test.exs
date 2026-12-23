defmodule Valimc.CommandStorageTest do
  @moduledoc """
  Command storages through a world's files: ValiMC's own, and vanilla's when a
  world is taken in or handed back (VMC-053q1).
  """
  # The owner is one per node.
  use ExUnit.Case, async: false
  alias Valimc.Data.NBT
  alias Valimc.World.CommandStorage

  setup do
    base = Path.join(System.tmp_dir!(), "valimc-storages-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(base) end)
    %{base: base}
  end

  defp put(id, fields), do: CommandStorage.change(id, fn _ -> {:ok, {:compound, fields}} end)

  test "a failure in a change reaches its caller and changes nothing" do
    id = "test:failing#{System.unique_integer([:positive])}"
    put(id, %{"a" => {:int, 1}})
    on_exit(fn -> put(id, %{}) end)

    assert catch_throw(CommandStorage.change(id, fn _ -> throw({:command_syntax, :no}) end)) ==
             {:command_syntax, :no}

    assert CommandStorage.get(id) == {:compound, %{"a" => {:int, 1}}}
    assert id in CommandStorage.ids()
    put(id, %{})
    refute id in CommandStorage.ids()
    assert CommandStorage.get(id) == {:compound, %{}}
  end

  test "vanilla's files come in and go out as they were", %{base: base} do
    vanilla = Path.join(base, "vanilla/data/pack/command_storage.dat")
    File.mkdir_p!(Path.dirname(vanilla))
    contents = %{"dir/state" => {:compound, %{"n" => {:long, 5}, "l" => NBT.list([])}}}

    root =
      {:compound,
       %{
         "data" => {:compound, %{"contents" => {:compound, contents}}},
         "DataVersion" => {:int, Valimc.Data.Version.data_version()}
       }}

    File.write!(vanilla, NBT.write_compressed(root, :gzip))
    world = Path.join(base, "world")
    assert :ok = CommandStorage.import_files(Path.join(base, "vanilla"), world)
    assert :ok = CommandStorage.export_files(world, Path.join(base, "out"))
    written = File.read!(Path.join(base, "out/data/pack/command_storage.dat"))
    assert {:ok, ^root} = NBT.read_compressed(written, :gzip)

    File.write!(vanilla, "broken")
    assert {:error, _} = CommandStorage.import_files(Path.join(base, "vanilla"), world)
  end
end
