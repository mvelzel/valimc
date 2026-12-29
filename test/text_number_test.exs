defmodule Valimc.TextNumberTest do
  @moduledoc "Java's number formatting in messages (VMC-077o; commands audit E13)."
  use ExUnit.Case, async: true
  alias Valimc.Text.Number

  test "%.Nf rounds the shortest digits half up, as Java does" do
    # Erlang's exact binary rounding printed 1.000000 here.
    assert Number.fixed(1.0000005, 6) == "1.000001"
    assert Number.fixed(0.125, 2) == "0.13"
    assert Number.fixed(-2.5, 0) == "-3"
    assert Number.fixed(20.0, 1) == "20.0"
  end

  test "Float.toString and Double.toString" do
    assert Number.java(1.0e7, 64) == "1.0E7"
    <<tenth::float-32>> = <<0.1::float-32>>
    assert Number.java(tenth, 32) == "0.1"
    assert Number.java(123.0, 64) == "123.0"
    assert Number.java(1.0e-4, 64) == "1.0E-4"
    assert Valimc.Text.Snbt.to_string({:float, <<1.0e7::float-32>>}) == "1.0E7f"
  end

  test "a file's numbers as tags: whole ones the smallest that hold them, no zero with a sign" do
    assert Valimc.Text.from_json(2.0) == {:byte, 2}
    assert Valimc.Text.from_json(185.0) == {:short, 185}
    assert Valimc.Text.from_json(0.5) == {:float, <<0.5::float-32>>}
    assert Valimc.Text.from_json(1.0e30) == Valimc.Data.NBT.double(1.0e30)
    assert Valimc.Data.NBT.double(-0.0) == {:double, <<0::64>>}
  end

  # `CustomName:"Bess"` is saved as a plain string; commands name the mob with it.
  test "a name saved as a string or a list takes part in messages" do
    alias Valimc.Data.NBT
    alias Valimc.Text
    list = NBT.list([{:string, "Be"}, Text.color(Text.literal("ss"), "red")])

    for name <- [{:string, "Bess"}, list] do
      component = Text.compound(name)
      assert Text.Render.string(component) == "Bess"

      assert {:compound, %{"with" => _}} =
               Text.translatable("commands.kill.success.single", [component])
    end
  end
end
