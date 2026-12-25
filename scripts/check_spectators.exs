# Vanilla's spectators (SpectatorOracle, VMC-016b2) against ours: what a use of every block
# opens (`Valimc.Menus.MenuAccess`, `Valimc.Player.Portals`), which clicks take an entity's
# eyes (`Valimc.Player.Spectating`), which entities open a menu, and who is shown to whom.
alias Valimc.Blocks.{CookingBlocks, Machine, Storage}
alias Valimc.Menus.MenuAccess
alias Valimc.Player.{Portals, Spectating}
alias Valimc.World.{Border, Containers}

defmodule CheckSpectators do
  @at {0, 0, 0}
  @book Valimc.Protocol.ItemStack.new("written_book")

  def use(block, covered) do
    menu = MenuAccess.menu(block)
    now = System.monotonic_time(:millisecond)

    grant = %{
      kind: :open,
      mode: :spectator,
      eye: {0.5, 1.62, 0.5},
      expires: now + 200,
      hand: :main,
      secondary: false,
      main: false,
      off: false
    }

    cond do
      Portals.kind(block) != nil ->
        "spectator.cannot_teleport"

      menu == nil ->
        nil

      true ->
        opened(
          MenuAccess.authorize(
            menu,
            block,
            entry(menu, block),
            above(menu, covered),
            @at,
            grant,
            now
          )
        )
    end
  end

  # The shulker box's owner reads from the blocks whether its lid has room.
  defp above(:storage, covered), do: if(covered, do: :blocked, else: :clear)
  defp above(_menu, true), do: Valimc.Data.Blocks.default_state("stone")
  defp above(_menu, false), do: 0

  defp entry(:ender_chest, _block), do: Valimc.Blocks.EnderChest.view()

  defp entry(menu, block) do
    if menu in MenuAccess.blockless() do
      nil
    else
      kind = Valimc.Blocks.block_entity(block)

      case Containers.create_owned(%Containers{}, {0, 0}, @at, kind) do
        {:ok, _, %{kind: :lectern} = entry} -> %{entry | slots: {@book}}
        {:ok, _, entry} -> entry
        _ -> nil
      end
    end
  end

  defp opened(:open), do: "minecraft:crafting"
  defp opened({:open, :enchanting}), do: "minecraft:enchantment"

  defp opened({:open, kind}),
    do: "minecraft:#{if kind == :cartography, do: :cartography_table, else: kind}"

  defp opened({kind, block, _entry}) when kind != :error do
    case kind do
      :chest ->
        "minecraft:generic_9x3"

      :storage ->
        if Storage.kind(block) == :barrel,
          do: "minecraft:generic_9x3",
          else: "minecraft:shulker_box"

      :cooking ->
        "minecraft:#{CookingBlocks.kind(block)}"

      :dispenser ->
        if Machine.kind(block), do: "minecraft:generic_3x3"

      :brewing ->
        "minecraft:brewing_stand"

      :crafter ->
        "minecraft:crafter_3x3"

      kind ->
        "minecraft:#{kind}"
    end
  end

  defp opened(_nothing), do: nil

  def click([type, mode, loaded, there, x, y, z, size, box, _seen]) do
    border = Border.physics(Border.set_size(Border.new(), size))

    player = %{
      x: 0.5,
      y: 0.0,
      z: 0.5,
      pose: :standing,
      game_mode: %{current: :spectator},
      living: %Valimc.Living{}
    }

    view = %{type: type, at: {x, y, z}, box: List.to_tuple(box), part_box: List.to_tuple(box)}
    mode == "spectator" and loaded and there and Spectating.sees_through?(player, view, border)
  end
end

facts = System.argv() |> hd() |> File.read!() |> JSON.decode!()

# The stonecutter's menu is VMC-034p's.
wrong =
  for [block, covered, menu] <- facts["uses"],
      ours = CheckSpectators.use(block, covered),
      ours != menu and not (menu == "minecraft:stonecutter" and ours == nil),
      do: {Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(block)), covered, menu, ours}

if wrong != [], do: raise("uses differ: #{inspect(Enum.take(wrong, 20))}")

wrong = for row <- facts["clicks"], CheckSpectators.click(row) != List.last(row), do: row
if wrong != [], do: raise("#{length(wrong)} clicks differ: #{inspect(Enum.take(wrong, 5))}")

alias Valimc.Entity.Publication
alias Valimc.Session.EntitySight

for [viewer, spectator, away, shown] <- facts["seen"],
    flags = Publication.flags(%{kind: :player, spectator: spectator, away: away}),
    EntitySight.shown?(%{id: 1, spectator: viewer}, 2, flags) != shown,
    do: raise("seen differs: #{inspect({viewer, spectator, away, shown})}")

ours =
  for type <- Valimc.Data.EntityTypes.names(), Valimc.Entity.Vehicle.slots(type) > 0, do: type

if Enum.sort(ours) != Enum.sort(facts["menus"]),
  do: raise("entities with a menu differ: #{inspect(Enum.sort(ours))}")

taken = Enum.count(facts["clicks"], &List.last/1)

IO.puts(
  "PASS: #{length(facts["uses"])} uses, #{length(facts["clicks"])} clicks (#{taken} taken) as vanilla's spectators"
)
