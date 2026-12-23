defmodule Valimc.FunctionsTest do
  @moduledoc """
  Function files, macros, data packs and their tags (VMC-053r1). What they do in
  a world, next to vanilla's, is stage `command_scripts`.
  """
  use ExUnit.Case, async: true
  alias Valimc.Commands.Datapacks
  alias Valimc.Commands.Functions.Reader
  alias Valimc.Data.NBT
  alias Valimc.Storage.DataPack
  alias Valimc.Text.{Number, Render}
  alias Valimc.World.ScheduledEvents

  import ExUnit.CaptureLog

  defp inputs({:ok, function}), do: Enum.map(function.lines, & &1.input)

  test "lines are trimmed, joined and left out as vanilla reads them" do
    file = "\uFEFF" |> String.replace("\uFEFF", "")
    file = file <> "  say a \t\r\n# no\n\n  # nor \\\nthis\nsay b\\\n   c \\\r\n d\nsay e"
    assert inputs(Reader.read("t:a", file, 2)) == ["say a", "say bc d", "say e"]
    assert {:ok, %{lines: [], parameters: nil}} = Reader.read("t:a", "", 2)
  end

  test "one bad line refuses the file, with vanilla's reason" do
    for {file, reason} <- [
          {"say a\nnothing", "Whilst parsing command on line 2: Unknown or incomplete command"},
          {"/say a", "(did you mean 'say'? Do not use a preceding forwards slash.)"},
          {"// a", "(if you intended to make a comment, use '#' not '//')"},
          {"say a\\", "Line continuation at end of file"},
          {"say a\\\n", "Line continuation at end of file"},
          {"$say a", "No variables in macro"},
          {"$say $(a", "Unterminated macro variable"},
          {"$say $(a b)", "Invalid macro variable name 'a b'"},
          {"op Alice", "Whilst parsing command on line 1"}
        ] do
      assert {:error, text} = Reader.read("t:a", file, 2)
      assert text =~ reason
    end

    long = "say " <> String.duplicate("a", 2_000_000)
    assert {:error, "Command too long: 2000004 characters" <> _} = Reader.read("t:a", long, 2)
  end

  test "macros take their variables' values" do
    {:ok, function} = Reader.read("t:m", "say a\n$say $(x) and $(y_1)$(x)$\n$say $(z)", 2)
    assert function.parameters == ["x", "y_1", "z"]

    fill = fn fields -> Reader.instantiate(function, {:compound, fields}, 2) end

    {:ok, lines} =
      fill.(%{"x" => {:int, 5}, "y_1" => NBT.double(0.5), "z" => {:string, "\"q\""}})

    assert Enum.map(lines, & &1.input) == ["say a", "say 5 and .55$", "say \"q\""]

    assert {:error, missing} = fill.(%{"x" => {:int, 5}})
    assert Render.string(missing) == "Missing argument y_1 to function t:m"
    assert {:error, none} = Reader.instantiate(function, nil, 2)
    assert Render.string(none) == "Missing arguments to function t:m"

    {:ok, function} = Reader.read("t:m", "$$(c)", 2)
    assert {:error, bad} = Reader.instantiate(function, {:compound, %{"c" => {:string, "x"}}}, 2)

    assert Render.string(bad) =~
             "While instantiating macro t:m: Command 'x' caused error: Unknown or incomplete command"
  end

  # `new DecimalFormat("#")` with 15 fraction digits, from Java.
  test "decimals are written as Java's shortest format" do
    for {number, text} <- [
          {0.0, "0"},
          {-0.0, "-0"},
          {-0.5, "-.5"},
          {100.0, "100"},
          {1.0e20, "100000000000000000000"},
          {0.10000000149011612, ".100000001490116"},
          {1.0e-15, ".000000000000001"},
          {1.5e-15, ".000000000000001"},
          {2.5e-15, ".000000000000002"},
          {-1.0e-16, "-0"},
          {123_456_789.123456789, "123456789.12345679"},
          {0.6666666666666666, ".666666666666667"},
          {0.9999999999999999, "1"},
          {1.2345678901234565, "1.234567890123456"},
          {0.12345678901234565, ".123456789012346"},
          {0.0123456789012345, ".012345678901235"}
        ],
        do: assert(Number.short(number, 15) == text)
  end

  describe "packs" do
    setup do
      base = Path.join(System.tmp_dir!(), "valimc-pack-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(base) end)
      %{base: base}
    end

    defp write!(base, files) do
      for {path, text} <- files do
        file = Path.join([base, "datapacks", path])
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, text)
      end
    end

    @meta ~s({"pack": {"description": "A pack", "min_format": 121, "max_format": 121}})

    test "folders and zips give the same files", %{base: base} do
      files = %{
        "pack.mcmeta" =>
          ~s({"pack": {"description": {"text": "A"}, "min_format": 121, "max_format": 121},
              "overlays": {"entries": [{"directory": "o", "formats": [100, 130]},
                                       {"directory": "p", "formats": 130}]}}),
        "data/a/function/x.mcfunction" => "base",
        "data/a/function/deep/y.mcfunction" => "deep",
        "data/a/function/Bad.mcfunction" => "bad",
        "data/a/function/z.txt" => "text",
        "o/data/a/function/x.mcfunction" => "over",
        "p/data/a/function/x.mcfunction" => "not for us"
      }

      write!(base, Map.new(files, fn {path, text} -> {"one/" <> path, text} end))
      zip = String.to_charlist(Path.join([base, "datapacks", "two.zip"]))

      {:ok, _} =
        :zip.create(zip, for({path, text} <- files, do: {String.to_charlist(path), text}))

      assert [%{id: "file/one"} = one, %{id: "file/two.zip"} = two] = DataPack.discover(base)
      assert one.overlays == ["o"]
      found = DataPack.highest([one], "function", ".mcfunction")
      assert found == %{"a:x" => "over", "a:deep/y" => "deep"}
      assert DataPack.highest([two], "function", ".mcfunction") == found
      assert DataPack.stacks([one, two], "function", ".mcfunction")["a:x"] == ["over", "over"]
    end

    test "what is no pack, or no safe one, is left out", %{base: base} do
      write!(base, %{
        "good/pack.mcmeta" => @meta,
        "empty/readme" => "",
        "broken/pack.mcmeta" => "{",
        "outside/pack.mcmeta" =>
          ~s({"pack": {"description": ""}, "overlays": {"entries": [{"directory": "..", "formats": 121}]}}),
        "linked/pack.mcmeta" => @meta,
        "text.zip" => "not a zip"
      })

      File.ln_s!("/etc", Path.join([base, "datapacks", "linked", "data"]))
      File.ln_s!(Path.join([base, "datapacks", "good"]), Path.join([base, "datapacks", "link"]))

      log =
        capture_log(fn ->
          assert Enum.map(DataPack.discover(base), & &1.id) == ["file/good"]
        end)

      for name <- ~w(broken outside linked link text.zip),
          do: assert(log =~ "Ignoring the data pack #{name}:")
    end

    test "tags hold the functions there are, over all packs", %{base: base} do
      tag = fn values -> JSON.encode!(%{values: values}) end

      write!(base, %{
        "a/pack.mcmeta" => @meta,
        "a/data/t/tags/function/x.json" => tag.(["t:1", "#t:y", "t:1"]),
        "a/data/t/tags/function/y.json" => tag.(["t:2", %{id: "t:9", required: false}]),
        "a/data/t/tags/function/missing.json" => tag.(["t:1", "t:9"]),
        "a/data/t/tags/function/circle.json" => tag.(["#t:circle"]),
        "a/data/t/tags/function/bad.json" => "[]",
        "a/data/t/tags/function/replaced.json" => tag.(["t:1"]),
        "b/pack.mcmeta" => @meta,
        "b/data/t/tags/function/y.json" => tag.(["t:3"]),
        "b/data/t/tags/function/replaced.json" => ~s({"values": ["t:3"], "replace": true})
      })

      functions = Map.new(1..3, &{"t:#{&1}", %{}})

      log =
        capture_log(fn ->
          assert Datapacks.tags(DataPack.discover(base), functions) == %{
                   "t:x" => ["t:1", "t:2", "t:3"],
                   "t:y" => ["t:2", "t:3"],
                   "t:replaced" => ["t:3"],
                   "t:bad" => []
                 }
        end)

      assert log =~ "Couldn't load tag t:missing as it is missing following references: t:9"
    end

    test "the choice and the schedule are kept, imported and exported", %{base: base} do
      vanilla = Path.join(base, "vanilla")
      write!(vanilla, %{"a/pack.mcmeta" => @meta})
      names = &{:list, {:string, &1}}

      level = %{
        "DataPacks" =>
          {:compound,
           %{"Enabled" => names.(["vanilla", "file/a"]), "Disabled" => names.(["file/b"])}}
      }

      ours = Path.join(base, "ours")
      :ok = DataPack.import(vanilla, ours, level)
      assert DataPack.choice!(ours) == {["vanilla", "file/a"], ["file/b"]}
      assert [%{id: "file/a"}] = DataPack.discover(ours)

      back = Path.join(base, "back")
      assert DataPack.export(ours, back) == level["DataPacks"]
      assert [%{id: "file/a"}] = DataPack.discover(back)

      events = [{105, "t:a"}, {105, "#t:b"}, {200, "t:a"}]
      file = Path.join(vanilla, ScheduledEvents.vanilla_path())
      File.mkdir_p!(Path.dirname(file))
      :ok = ScheduledEvents.write(file, events)
      :ok = ScheduledEvents.import_file(vanilla, ours, 100)

      assert ScheduledEvents.read(ScheduledEvents.path(ours)) ==
               {:ok, [{5, "t:a"}, {5, "#t:b"}, {100, "t:a"}]}

      :ok = ScheduledEvents.export_file(ours, back, 100)

      assert ScheduledEvents.read(Path.join(back, ScheduledEvents.vanilla_path())) ==
               {:ok, events}
    end
  end
end
