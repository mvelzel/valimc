defmodule Valimc.SignRegionTest do
  @moduledoc """
  Signs in region owners (VMC-051a): one player's editor at a time, text that
  lasts through a restart and a move of its section (the open editor only
  through the move), and a sign put in another's place, which starts blank.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.Sign
  alias Valimc.Data.Blocks, as: Registry
  alias Valimc.Protocol.ItemStack
  alias Valimc.{TestRegion, TestScope, TestWorld}
  alias Valimc.World.{BlockEntities, Region}

  @ann <<1::128>>
  @ben <<2::128>>
  @oak Registry.state("oak_sign", %{"rotation" => "0"})

  setup do
    nonce = System.unique_integer([:positive])
    a = {62_000 + rem(nonce, 3_333) * 3, 3410}
    base = Path.join(System.tmp_dir!(), "valimc-sign-#{nonce}")

    TestScope.isolate([a],
      world_path: base,
      region_ticks: :manual,
      region_commit_ms: 600_000,
      regionizer: false
    )

    on_exit(fn ->
      for {pid, _} <- TestWorld.registered(a), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, owner} = TestWorld.item_owner(a)
    {rx, rz} = a
    at = {rx * 128 + 20, 64, rz * 128 + 20}
    set(owner, at, @oak)
    %{a: a, owner: owner, at: at}
  end

  defp set(owner, at, block) do
    {:ok, observed} = Region.observe_blocks(owner, [at])
    {:ok, _} = Region.set_blocks(owner, observed.fence, %{at => block})
  end

  # A use from the sign's front (south of a sign of rotation 0).
  defp use(owner, {x, y, z} = at, player, held \\ nil) do
    Region.menu(owner, self(), at, %{
      kind: :open,
      mode: :survival,
      player: player,
      eye: {x + 0.5, y + 1.6, z + 2.5},
      feet: {x + 0.5, y * 1.0, z + 2.5},
      expires: TestRegion.grant_expires(),
      hand: :main,
      secondary: false,
      main: held != nil,
      off: false,
      held: held,
      face: 3,
      cursor: {0.5, 0.5, 0.5}
    })
  end

  defp sign(owner, at) do
    section = TestRegion.section(owner)
    section.block_entities |> BlockEntities.tag(at, Valimc.TestBlocks.get(at)) |> Sign.read()
  end

  defp editors(owner), do: TestRegion.section(owner).block_entities.editors
  defp strings(lines), do: Enum.map(lines, &{:string, &1})

  test "only the player whose editor is open writes, once", %{owner: owner, at: at} do
    lines = ["a", "b", "", "d"]
    assert {:sign, %{edit: :front, swing: true}} = use(owner, at, @ann)

    # Another player's use passes and its text is not taken.
    assert :pass = use(owner, at, @ben)
    assert {:ok, false} = Region.edit_sign(owner, at, :front, lines, @ben)
    assert sign(owner, at) == Sign.blank()

    assert {:ok, true} = Region.edit_sign(owner, at, :front, lines, @ann)
    assert sign(owner, at).front.messages == strings(lines)
    assert {:ok, false} = Region.edit_sign(owner, at, :front, ["again" | lines], @ann)

    # Then the other player's turn: a dye, and the editor.
    assert {:sign, %{consume: true}} = use(owner, at, @ben, ItemStack.new("red_dye"))
    assert sign(owner, at).front.color == "red"
    assert {:sign, %{edit: :front}} = use(owner, at, @ben)

    # Nobody stands at the sign: the tick lets the editor go.
    {:ok, _} = Region.step(owner, 1)
    assert editors(owner) == %{}
    assert {:ok, false} = Region.edit_sign(owner, at, :front, lines, @ben)
  end

  test "another sign in its place starts blank; a turned one keeps its text", ctx do
    %{owner: owner, at: at} = ctx
    assert {:sign, _} = use(owner, at, @ann)
    assert {:ok, true} = Region.edit_sign(owner, at, :front, ["kept", "", "", ""], @ann)

    set(owner, at, Registry.state("oak_sign", %{"rotation" => "4"}))
    assert hd(sign(owner, at).front.messages) == {:string, "kept"}
    set(owner, at, @oak)

    assert {:sign, %{edit: :front}} = use(owner, at, @ann)
    set(owner, at, Registry.state("birch_sign", %{"rotation" => "0"}))
    assert sign(owner, at) == Sign.blank() and editors(owner) == %{}
    assert {:ok, false} = Region.edit_sign(owner, at, :front, ["late", "", "", ""], @ann)
  end

  test "text and an open editor move with the section; a restart keeps the text", ctx do
    %{at: at} = ctx
    assert {:sign, _} = use(ctx.owner, at, @ann)
    assert {:ok, true} = Region.edit_sign(ctx.owner, at, :front, ["one", "", "", ""], @ann)
    assert {:sign, _} = use(ctx.owner, at, @ann, ItemStack.new("glow_ink_sac"))
    assert {:sign, %{edit: :front}} = use(ctx.owner, at, @ann)

    {:ok, _, [_]} = Region.split(elem(ctx.owner, 0), :overworld, [ctx.a])
    {:ok, moved} = TestWorld.existing_owner(ctx.a)
    assert elem(moved, 0) != elem(ctx.owner, 0)

    assert {:ok, true} = Region.edit_sign(moved, at, :front, ["two", "", "", ""], @ann)
    assert {:sign, %{edit: :front}} = use(moved, at, @ann)

    :ok = Region.flush(elem(moved, 0))
    TestScope.kill(elem(moved, 0))
    {:ok, reopened} = TestWorld.item_owner(ctx.a)
    assert %{front: %{glowing: true, messages: messages}} = sign(reopened, at)
    assert messages == strings(["two", "", "", ""])
    assert editors(reopened) == %{}
    assert {:ok, false} = Region.edit_sign(reopened, at, :front, ["x", "", "", ""], @ann)
  end
end
