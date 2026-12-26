defmodule Valimc.StructureFilesTest do
  @moduledoc """
  The structures a world keeps (VMC-054c): where their files may be, that one
  saved is there after a restart, and that a bad file is only a structure that
  is not there. What is in a file is stage `structure_files`'.
  """
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog, only: [capture_log: 1]
  alias Valimc.Data.{Blocks, NBT}
  alias Valimc.Worldgen.{OwnTemplates, StructureFile}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    %{own: start_supervised!({OwnTemplates, name: nil, dir: dir}), dir: dir}
  end

  defp template do
    chest = {:compound, %{"id" => {:string, "minecraft:chest"}}}

    StructureFile.new(
      {2, 1, 1},
      [
        {{1, 0, 0}, Blocks.default_state("chest"), chest},
        {{0, 0, 0}, Blocks.default_state("stone"), nil}
      ],
      []
    )
  end

  test "a structure is in its file, one kept in memory is not", %{own: own, dir: dir} do
    assert OwnTemplates.put(own, "minecraft:a/b", template(), "Ann", true)
    assert OwnTemplates.put(own, "minecraft:memory", template(), "Ann", false)
    assert %{size: {2, 1, 1}, author: "Ann"} = OwnTemplates.get(own, "minecraft:a/b")
    assert File.regular?(Path.join(dir, "generated/minecraft/structure/a/b.nbt"))
    assert OwnTemplates.list(own) == ["minecraft:a/b"]

    # Read again, nobody signed it.
    OwnTemplates.packs(own, %{})
    assert %{size: {2, 1, 1}, author: "?"} = OwnTemplates.get(own, "minecraft:a/b")
    assert OwnTemplates.get(own, "minecraft:memory") == nil
  end

  test "a pack's structures are there behind the world's own", %{own: own, dir: dir} do
    assert OwnTemplates.put(own, "t:both", template(), "Ann", true)
    bytes = File.read!(Path.join(dir, "generated/t/structure/both.nbt"))
    OwnTemplates.forget(own, "t:both")
    OwnTemplates.packs(own, %{"t:both" => "not read", "t:pack" => bytes, "t:bad" => "bad"})
    assert %{size: {2, 1, 1}} = OwnTemplates.get(own, "t:both")
    assert %{size: {2, 1, 1}} = OwnTemplates.get(own, "t:pack")
    assert OwnTemplates.list(own) == ["t:bad", "t:both", "t:pack"]
    assert capture_log(fn -> assert OwnTemplates.get(own, "t:bad") == nil end) =~ "t:bad"
  end

  test "no name leaves the folder", %{own: own, dir: dir} do
    for id <- ["minecraft:../../x", "..:x", "minecraft:a/./b", "minecraft:a//b", "minecraft:con"] do
      assert OwnTemplates.path(id) == nil
      refute OwnTemplates.put(own, id, template(), "", true)
    end

    assert File.ls!(dir) == []
  end

  test "a bad file is no structure", %{own: own, dir: dir} do
    folder = Path.join(dir, "generated/minecraft/structure")
    File.mkdir_p!(folder)
    huge = %{"size" => {:list, {:int, [30_000, 30_000, 30_000]}}}
    odd = %{"size" => {:string, "x"}, "blocks" => {:list, {:int, [1]}}, "palette" => {:int, 1}}
    version = Valimc.Data.Version.data_version()

    for {name, fields, version} <- [
          {"huge", huge, version},
          {"old", %{}, 100},
          {"odd", odd, version}
        ] do
      tag = {:compound, Map.put(fields, "DataVersion", {:int, version})}
      File.write!(Path.join(folder, name <> ".nbt"), NBT.write_compressed(tag, :gzip))
    end

    File.write!(Path.join(folder, "noise.nbt"), "noise")

    ExUnit.CaptureLog.capture_log(fn ->
      for name <- ~w(huge old noise), do: assert(OwnTemplates.get(own, name) == nil)
      # Fields of another kind read as nothing, as vanilla's do.
      assert %{size: {0, 0, 0}} = OwnTemplates.get(own, "minecraft:odd")
      assert length(OwnTemplates.all(own)) == 1
    end)
  end
end
