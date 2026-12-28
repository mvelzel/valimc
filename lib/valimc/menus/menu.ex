defmodule Valimc.Menus.Menu do
  @moduledoc """
  The menus a player clicks in (vanilla's `AbstractContainerMenu` and its
  subclasses) as slot descriptions for the one click engine
  (`Valimc.Menus.Click`, VMC-077i2): which storage a window slot addresses,
  what a slot accepts and how many, where a shift-click routes a stack, and
  the window's contents and type for packets.

  Addresses: an integer is a player inventory slot (0 the crafting result of
  the open grid, 1..4 the 2×2 inputs, 5..8 armour, 9..44 storage and hotbar,
  45 the offhand; -1 and -999 outside the slots), `{:table, i}` a crafting
  table input, `{:container, i}` a chest's, a hopper's or a dispenser's slot
  (a crafter's grid too, VMC-032c6e) and `{:cooking, i}` a furnace
  slot (0 input, 1 fuel, 2 result), `{:brewing, i}` a brewing stand's (0..2
  bottles, 3 the ingredient, 4 the fuel, VMC-034o), `{:payment, i}` a merchant's payment
  slot (VMC-044b2), whose result is address 0 as a grid's is (only drags
  and collects reach the engine there; `Valimc.Player.Merchant` takes it). The 2×2 grid and a table's grid share
  the result address 0: `Inventory.crafting_result/1` reads the open one.
  """
  use Valimc.Data.Tags
  alias Valimc.Blocks.{Brewing, Cooking, CookingBlocks, CookingRecipes}
  alias Valimc.Data.{BuiltinRegistries, HostileFacts}
  alias Valimc.Menus.Inventory
  alias Valimc.Protocol.{Data, ItemStack, ItemTypes}

  # A loom's `choice` is the pattern chosen (`Valimc.Menus.Loom`), a
  # stonecutter's the recipe (`Valimc.Menus.Stonecutter`).
  defstruct kind: :inventory, rows: nil, block: nil, disabled: 0, choice: nil, mount: nil

  # Menus over a container's plain slots: chests, hoppers (`HopperMenu`),
  # dispensers and droppers (`DispenserMenu`, VMC-049a) and shulker boxes
  # (`ShulkerBoxMenu`, VMC-032c2) and crafters (`CrafterMenu`, VMC-032c6e). A
  # horse's (`HorseInventoryMenu`, VMC-046c3) has its saddle's and its
  # armour's before its chest's.
  @plain [:chest, :hopper, :dispenser, :shulker_box, :crafter, :mount]
  @gear [{:container, 0}, {:container, 1}]

  @bucket Data.item("bucket")
  @lapis Data.item("lapis_lazuli")
  tagged(beacon_payments(tags), do: MapSet.new(ids(tags, "item", "beacon_payment_items")))
  @equipment %{"head" => 5, "chest" => 6, "legs" => 7, "feet" => 8, "offhand" => 45}

  def inventory, do: %__MODULE__{}
  def table, do: %__MODULE__{kind: :table}

  @doc "The menu of the crafting grid `inventory` has open: a table's, or the 2×2."
  def crafting(%Inventory{table_inputs: nil}), do: inventory()
  def crafting(%Inventory{}), do: table()
  def chest(rows) when rows in 1..6, do: %__MODULE__{kind: :chest, rows: rows}
  def cooking(block), do: %__MODULE__{kind: :cooking, block: block}
  def hopper, do: %__MODULE__{kind: :hopper}
  def shulker_box, do: %__MODULE__{kind: :shulker_box}
  def merchant, do: %__MODULE__{kind: :merchant}
  def brewing, do: %__MODULE__{kind: :brewing}
  def enchanting, do: %__MODULE__{kind: :enchanting}
  def anvil, do: %__MODULE__{kind: :anvil}
  def grindstone, do: %__MODULE__{kind: :grindstone}
  def smithing, do: %__MODULE__{kind: :smithing}
  def cartography, do: %__MODULE__{kind: :cartography}
  def loom(choice), do: %__MODULE__{kind: :loom, choice: choice}
  def stonecutter(choice), do: %__MODULE__{kind: :stonecutter, choice: choice}
  def beacon, do: %__MODULE__{kind: :beacon}

  @doc "A chest's on a jukebox (`JukeboxMenu`, VMC-110): its type; it is a three-row chest's else."
  def jukebox, do: %__MODULE__{kind: :jukebox}

  def dispenser(kind) when kind in [:dropper, :dispenser],
    do: %__MODULE__{kind: :dispenser, block: kind}

  @doc """
  A crafter's menu (`CrafterMenu`, VMC-032c6e) with its disabled slots
  (`Valimc.Blocks.Crafter`'s mask): its grid, the inventory, and window slot
  45, the result it would craft, which takes no clicks.
  """
  def crafter(disabled), do: %__MODULE__{kind: :crafter, disabled: disabled}

  @doc "The menu of a machine kind (`:hopper`, `:dropper`, `:dispenser`)."
  def machine(:hopper), do: hopper()
  def machine(kind), do: dispenser(kind)

  @doc """
  The menu of a storage kind (VMC-032c1): a barrel's is a three-row chest's
  (`ChestMenu.threeRows`), a shulker box's its own (VMC-032c2); an ender
  chest's (VMC-032c3) is a three-row chest's over the player's ender slots.
  """
  def storage(:barrel), do: chest(3)
  def storage(:ender_chest), do: chest(3)
  def storage(:shulker_box), do: shulker_box()

  @doc """
  A horse's or llama's menu: `mount` its `type`, whether it takes a saddle now
  (`saddled`) and its chest's `columns` of three slots.
  """
  def mount(%{type: _, saddled: _, columns: _} = mount),
    do: %__MODULE__{kind: :mount, mount: mount}

  @doc "The container slots of a plain menu."
  def size(%__MODULE__{kind: :chest, rows: rows}), do: rows * 9
  def size(%__MODULE__{kind: :hopper}), do: 5
  def size(%__MODULE__{kind: :dispenser}), do: 9
  def size(%__MODULE__{kind: :crafter}), do: 9
  def size(%__MODULE__{kind: :shulker_box}), do: 27
  def size(%__MODULE__{kind: :mount, mount: %{columns: columns}}), do: 2 + columns * 3

  # The types by name; a menu's type by its kind.
  @types Map.new(
           ~w(generic_9x1 generic_9x2 generic_9x3 generic_9x4 generic_9x5 generic_9x6 generic_3x3
              crafter_3x3 jukebox anvil beacon blast_furnace brewing_stand crafting enchantment
              furnace grindstone hopper lectern loom merchant shulker_box smithing smoker
              cartography_table stonecutter),
           &{&1, BuiltinRegistries.id("minecraft:menu", "minecraft:" <> &1)}
         )
  @kinds %{
    dispenser: "generic_3x3",
    crafter: "crafter_3x3",
    jukebox: "jukebox",
    merchant: "merchant",
    enchanting: "enchantment",
    anvil: "anvil",
    grindstone: "grindstone",
    smithing: "smithing",
    beacon: "beacon",
    cartography: "cartography_table",
    loom: "loom",
    stonecutter: "stonecutter",
    shulker_box: "shulker_box",
    brewing: "brewing_stand",
    hopper: "hopper"
  }

  @doc "The window type `name` by its registry id."
  def type_id(name), do: Map.fetch!(@types, name)

  @doc "The window type a menu opens with (`open_screen`)."
  def type(%__MODULE__{kind: :chest, rows: rows}), do: {:ok, type_id("generic_9x#{rows}")}
  def type(%__MODULE__{kind: :cooking, block: block}), do: cooking_type(CookingBlocks.kind(block))

  def type(%__MODULE__{kind: kind}) when is_map_key(@kinds, kind),
    do: {:ok, type_id(@kinds[kind])}

  def type(_), do: {:error, :invalid_menu}

  @doc "The window type of a furnace-family block's kind."
  def cooking_type(kind) when kind in [:furnace, :smoker, :blast_furnace],
    do: {:ok, type_id(Atom.to_string(kind))}

  def cooking_type(_), do: {:error, :invalid_cooking_kind}

  @doc "The address of window slot `slot`."
  def address(%__MODULE__{kind: :inventory}, slot) when slot in 0..45 or slot in [-1, -999],
    do: {:ok, slot}

  def address(%__MODULE__{kind: :table}, slot) when slot in 1..9, do: {:ok, {:table, slot - 1}}
  def address(%__MODULE__{kind: :table}, slot) when slot in 10..45, do: {:ok, slot - 1}

  def address(%__MODULE__{kind: :table}, slot) when slot in [0, -1, -999], do: {:ok, slot}

  def address(%__MODULE__{kind: kind} = menu, slot)
      when kind in @plain and is_integer(slot) and slot >= 0 do
    size = size(menu)

    cond do
      slot < size -> {:ok, {:container, slot}}
      slot < size + 36 -> {:ok, slot - size + 9}
      true -> {:error, :invalid_menu_slot}
    end
  end

  def address(%__MODULE__{kind: kind}, slot)
      when kind in [:cooking, :brewing | @plain] and slot in [-1, -999],
      do: {:ok, slot}

  def address(%__MODULE__{kind: :brewing}, slot) when slot in 0..4, do: {:ok, {:brewing, slot}}
  def address(%__MODULE__{kind: :brewing}, slot) when slot in 5..40, do: {:ok, slot + 4}

  def address(%__MODULE__{kind: :merchant}, slot) when slot in 0..1, do: {:ok, {:payment, slot}}
  def address(%__MODULE__{kind: :merchant}, 2), do: {:ok, 0}
  def address(%__MODULE__{kind: :merchant}, slot) when slot in 3..38, do: {:ok, slot + 6}
  def address(%__MODULE__{kind: :merchant}, slot) when slot in [-1, -999], do: {:ok, slot}
  # `EnchantmentMenu` (VMC-038a): the item and the lapis are the player's
  # two menu inputs.
  def address(%__MODULE__{kind: :enchanting}, slot) when slot in 0..1, do: {:ok, {:payment, slot}}
  def address(%__MODULE__{kind: :enchanting}, slot) when slot in 2..37, do: {:ok, slot + 7}
  def address(%__MODULE__{kind: :enchanting}, slot) when slot in [-1, -999], do: {:ok, slot}
  # An anvil's and a grindstone's two inputs (VMC-038b); their result
  # (window slot 2) is the menu's own (`Player.Anvil`).
  def address(%__MODULE__{kind: kind}, slot) when kind in [:anvil, :grindstone] and slot in 0..1,
    do: {:ok, {:payment, slot}}

  def address(%__MODULE__{kind: kind}, slot) when kind in [:anvil, :grindstone] and slot in 3..38,
    do: {:ok, slot + 6}

  def address(%__MODULE__{kind: kind}, slot)
      when kind in [:anvil, :grindstone] and slot in [-1, -999],
      do: {:ok, slot}

  # A smithing table's template, base and addition (VMC-038c); its result
  # (window slot 3) is the menu's own.
  def address(%__MODULE__{kind: :smithing}, slot) when slot in 0..2, do: {:ok, {:payment, slot}}
  def address(%__MODULE__{kind: :smithing}, slot) when slot in 4..39, do: {:ok, slot + 5}
  def address(%__MODULE__{kind: :smithing}, slot) when slot in [-1, -999], do: {:ok, slot}
  # `CartographyTableMenu` (VMC-051d2): the map, what is added, the result.
  def address(%__MODULE__{kind: :cartography}, slot) when slot in 0..1,
    do: {:ok, {:payment, slot}}

  def address(%__MODULE__{kind: :cartography}, 2), do: {:ok, 0}
  def address(%__MODULE__{kind: :cartography}, slot) when slot in 3..38, do: {:ok, slot + 6}
  def address(%__MODULE__{kind: :cartography}, slot) when slot in [-1, -999], do: {:ok, slot}
  # `LoomMenu` (VMC-051f1): the banner, the dye, a pattern item, the result.
  def address(%__MODULE__{kind: :loom}, slot) when slot in 0..2, do: {:ok, {:payment, slot}}
  def address(%__MODULE__{kind: :loom}, 3), do: {:ok, 0}
  def address(%__MODULE__{kind: :loom}, slot) when slot in 4..39, do: {:ok, slot + 5}
  def address(%__MODULE__{kind: :loom}, slot) when slot in [-1, -999], do: {:ok, slot}
  # `StonecutterMenu` (VMC-034p): the stone, the result.
  def address(%__MODULE__{kind: :stonecutter}, 0), do: {:ok, {:payment, 0}}
  def address(%__MODULE__{kind: :stonecutter}, 1), do: {:ok, 0}
  def address(%__MODULE__{kind: :stonecutter}, slot) when slot in 2..37, do: {:ok, slot + 7}
  def address(%__MODULE__{kind: :stonecutter}, slot) when slot in [-1, -999], do: {:ok, slot}
  # `BeaconMenu` (VMC-045b1): its payment, then the inventory.
  def address(%__MODULE__{kind: :beacon}, 0), do: {:ok, {:payment, 0}}
  def address(%__MODULE__{kind: :beacon}, slot) when slot in 1..36, do: {:ok, slot + 8}
  def address(%__MODULE__{kind: :beacon}, slot) when slot in [-1, -999], do: {:ok, slot}
  def address(%__MODULE__{kind: :cooking}, slot) when slot in 0..2, do: {:ok, {:cooking, slot}}
  def address(%__MODULE__{kind: :cooking}, slot) when slot in 3..38, do: {:ok, slot + 6}
  def address(_, _), do: {:error, :invalid_menu_slot}

  @doc "The window's slots in order, as packets send them."
  def contents(%__MODULE__{kind: :inventory}, nil, inventory),
    do: {:ok, Inventory.display_contents(inventory)}

  def contents(%__MODULE__{kind: :table}, nil, %Inventory{table_inputs: cells} = inventory)
      when is_tuple(cells) and tuple_size(cells) == 9,
      do:
        {:ok,
         [Inventory.crafting_result(inventory) | Tuple.to_list(cells)] ++
           Enum.map(9..44, &Inventory.get(inventory, &1))}

  def contents(%__MODULE__{kind: :crafter}, storage, %Inventory{} = inventory)
      when is_tuple(storage) and tuple_size(storage) == 9 do
    result = Valimc.Blocks.Crafter.result(%{slots: storage})
    {:ok, Tuple.to_list(storage) ++ Enum.map(9..44, &Inventory.get(inventory, &1)) ++ [result]}
  end

  def contents(%__MODULE__{kind: kind} = menu, storage, %Inventory{} = inventory)
      when kind in @plain and is_tuple(storage) do
    if tuple_size(storage) == size(menu),
      do: {:ok, Tuple.to_list(storage) ++ Enum.map(9..44, &Inventory.get(inventory, &1))},
      else: {:error, :invalid_menu_contents}
  end

  def contents(%__MODULE__{kind: :cooking}, storage, %Inventory{} = inventory)
      when is_tuple(storage) do
    if Cooking.valid?(%Cooking{slots: storage}),
      do: {:ok, Tuple.to_list(storage) ++ Enum.map(9..44, &Inventory.get(inventory, &1))},
      else: {:error, :invalid_menu_contents}
  end

  def contents(%__MODULE__{kind: :brewing}, storage, %Inventory{} = inventory)
      when is_tuple(storage) do
    if Brewing.valid?(%Brewing{slots: storage}),
      do: {:ok, Tuple.to_list(storage) ++ Enum.map(9..44, &Inventory.get(inventory, &1))},
      else: {:error, :invalid_menu_contents}
  end

  def contents(%__MODULE__{kind: :merchant}, nil, %Inventory{payments: {a, b}} = inventory),
    do: {:ok, [a, b, nil | Enum.map(9..44, &Inventory.get(inventory, &1))]}

  def contents(%__MODULE__{kind: kind}, nil, %Inventory{payments: {a, b}} = inventory)
      when kind in [:anvil, :grindstone, :cartography],
      do: {:ok, [a, b, nil | Enum.map(9..44, &Inventory.get(inventory, &1))]}

  def contents(%__MODULE__{kind: kind}, nil, %Inventory{payments: {a, b, c}} = inventory)
      when kind in [:smithing, :loom],
      do: {:ok, [a, b, c, nil | Enum.map(9..44, &Inventory.get(inventory, &1))]}

  def contents(%__MODULE__{kind: :enchanting}, nil, %Inventory{payments: {a, b}} = inventory),
    do: {:ok, [a, b | Enum.map(9..44, &Inventory.get(inventory, &1))]}

  def contents(%__MODULE__{kind: :beacon}, nil, %Inventory{payments: {payment}} = inventory),
    do: {:ok, [payment | Enum.map(9..44, &Inventory.get(inventory, &1))]}

  def contents(%__MODULE__{kind: :stonecutter}, nil, %Inventory{payments: {input}} = inventory),
    do: {:ok, [input, nil | Enum.map(9..44, &Inventory.get(inventory, &1))]}

  def contents(_, _, _), do: {:error, :invalid_menu_contents}

  @doc "A furnace's window contents from its cooking state."
  def cooking_contents(%Cooking{slots: slots} = cooking, %Inventory{} = inventory) do
    if Cooking.valid?(cooking),
      do: {:ok, Tuple.to_list(slots) ++ Enum.map(9..44, &Inventory.get(inventory, &1))},
      else: {:error, :invalid_menu_contents}
  end

  def cooking_contents(_, _), do: {:error, :invalid_menu_contents}

  @doc "A furnace's progress properties: burn left, burn total, progress and total."
  def properties(%Cooking{} = cooking) do
    if Cooking.valid?(cooking),
      do: {:ok, [cooking.burn_left, cooking.burn_total, cooking.progress, cooking.total]},
      else: {:error, :invalid_cooking_properties}
  end

  # A brewing stand's (`BrewingStandBlockEntity.dataAccess`): brew time, fuel,
  # their totals.
  def properties(%Brewing{} = brewing) do
    if Brewing.valid?(brewing),
      do: {:ok, [brewing.brew_time, brewing.fuel, brewing.total_brew_time, brewing.total_fuel]},
      else: {:error, :invalid_brewing_properties}
  end

  def properties(_), do: {:error, :invalid_cooking_properties}

  @doc "The slots a pick-all (double click) collects from, in window order."
  def visible(%__MODULE__{kind: :inventory}), do: Enum.to_list(1..45)
  def visible(%__MODULE__{kind: :table}), do: Enum.map(0..8, &{:table, &1}) ++ Enum.to_list(9..44)

  def visible(%__MODULE__{kind: kind} = menu) when kind in @plain,
    do: Enum.map(0..(size(menu) - 1), &{:container, &1}) ++ Enum.to_list(9..44)

  def visible(%__MODULE__{kind: :cooking}),
    do: Enum.map(0..2, &{:cooking, &1}) ++ Enum.to_list(9..44)

  def visible(%__MODULE__{kind: :brewing}),
    do: Enum.map(0..4, &{:brewing, &1}) ++ Enum.to_list(9..44)

  # `MerchantMenu.canTakeItemForPickAll` refuses every slot.
  def visible(%__MODULE__{kind: :merchant}), do: []

  def visible(%__MODULE__{kind: kind}) when kind in [:anvil, :grindstone, :cartography],
    do: [{:payment, 0}, {:payment, 1} | Enum.to_list(9..44)]

  def visible(%__MODULE__{kind: kind}) when kind in [:smithing, :loom],
    do: [{:payment, 0}, {:payment, 1}, {:payment, 2} | Enum.to_list(9..44)]

  def visible(%__MODULE__{kind: :enchanting}),
    do: [{:payment, 0}, {:payment, 1} | Enum.to_list(9..44)]

  def visible(%__MODULE__{kind: :stonecutter}), do: [{:payment, 0} | Enum.to_list(9..44)]
  def visible(%__MODULE__{kind: :beacon}), do: [{:payment, 0} | Enum.to_list(9..44)]

  @doc "Whether `address` accepts `stack` (vanilla's `Slot.mayPlace`)."
  def may_place?(_menu, _address, nil), do: true
  def may_place?(_menu, 0, _stack), do: false
  def may_place?(_menu, {:cooking, 2}, _stack), do: false
  def may_place?(_menu, {:cooking, 1}, stack), do: stack.item_id == @bucket or fuel?(stack)

  # `BrewingStandMenu`'s `PotionSlot`, `IngredientsSlot` and `FuelSlot`.
  def may_place?(_menu, {:brewing, slot}, stack) when slot in 0..2,
    do: Brewing.potion_input?(stack)

  def may_place?(_menu, {:brewing, 3}, stack), do: Brewing.reagent?(stack)
  def may_place?(_menu, {:brewing, 4}, stack), do: Brewing.fuel?(stack)

  def may_place?(%__MODULE__{kind: :inventory}, slot, stack) when slot in 5..8,
    do: equipment_slot(stack) == slot

  # A grindstone takes what can wear or is enchanted (`GrindstoneMenu`'s slots).
  def may_place?(%__MODULE__{kind: :grindstone}, {:payment, _}, stack) do
    (is_integer(ItemStack.component(stack, "minecraft:max_damage")) and
       is_integer(ItemStack.component(stack, "minecraft:damage")) and
       ItemStack.component(stack, "minecraft:unbreakable") == nil) or
      map_size(ItemStack.component(stack, "minecraft:enchantments") || %{}) > 0 or
      map_size(ItemStack.component(stack, "minecraft:stored_enchantments") || %{}) > 0
  end

  # A smithing table's inputs take what some recipe takes there.
  def may_place?(%__MODULE__{kind: :smithing}, {:payment, slot}, stack),
    do: Valimc.Menus.Smithing.may_place?(slot, stack)

  def may_place?(%__MODULE__{kind: :cartography}, {:payment, slot}, stack),
    do: Valimc.Menus.Cartography.may_place?(slot, stack)

  def may_place?(%__MODULE__{kind: :loom}, {:payment, slot}, stack),
    do: Valimc.Menus.Loom.may_place?(slot, stack)

  # The enchanting table's lapis slot takes lapis only.
  def may_place?(%__MODULE__{kind: :enchanting}, {:payment, 1}, stack),
    do: stack.item_id == @lapis

  def may_place?(%__MODULE__{kind: :beacon}, {:payment, _}, stack),
    do: MapSet.member?(beacon_payments(), stack.item_id)

  # `CrafterSlot.mayPlace`: a disabled slot takes nothing.
  def may_place?(%__MODULE__{kind: :crafter, disabled: disabled}, {:container, slot}, _stack),
    do: not Valimc.Blocks.Crafter.disabled?(disabled, slot)

  # `ShulkerBoxSlot.mayPlace`: only what fits inside a container item.
  def may_place?(%__MODULE__{kind: :shulker_box}, {:container, _}, stack),
    do: not Valimc.Blocks.ShulkerBox.item?(stack)

  # `ArmorSlot` of a mount: `isEquippableInSlot`.
  def may_place?(%__MODULE__{kind: :mount, mount: mount}, {:container, 0}, stack),
    do: mount.saddled and made_for?(stack, :saddle, mount.type)

  def may_place?(%__MODULE__{kind: :mount, mount: mount}, {:container, 1}, stack),
    do: made_for?(stack, :body, mount.type)

  def may_place?(_menu, _address, _stack), do: true

  defp made_for?(stack, slot, type) do
    case HostileFacts.equippable(ItemTypes.item(stack.item_id)["name"]) do
      {^slot, types} ->
        (types == nil or type in types) and
          not MapSet.member?(stack.removed, "minecraft:equippable")

      _ ->
        false
    end
  end

  @doc """
  Whether the player may take `stack` from `address` (vanilla's
  `Slot.mayPickup`): an armour slot, a mount's too, keeps a piece whose enchantments
  prevent armour changes (Curse of Binding, VMC-037q) unless the player is
  creative (`infinite`).
  """
  def may_pickup?(_menu, _address, nil, _infinite), do: true

  def may_pickup?(%__MODULE__{kind: kind}, slot, stack, false)
      when (kind == :inventory and slot in 5..8) or (kind == :mount and slot in @gear),
      do: not Valimc.Living.Enchant.prevents_armor_change?(Valimc.Living.Enchant.levels(stack))

  def may_pickup?(_menu, _address, _stack, _infinite), do: true

  @doc "The most of `stack` `address` holds (vanilla's `Slot.getMaxStackSize(stack)`)."
  def limit(%__MODULE__{kind: :inventory}, slot, _stack) when slot in 5..8, do: 1

  def limit(%__MODULE__{kind: :mount}, slot, _stack) when slot in @gear, do: 1

  def limit(%__MODULE__{kind: kind}, {:payment, 0}, _stack) when kind in [:enchanting, :beacon],
    do: 1

  def limit(_menu, {:cooking, 1}, %{item_id: @bucket}), do: 1
  def limit(_menu, {:brewing, slot}, _stack) when slot in 0..2, do: 1
  def limit(_menu, _address, stack), do: ItemStack.max_stack_size(stack)

  @doc """
  Where a shift-click (vanilla's `quickMoveStack`) routes `stack` from
  `address`: groups of slots, each filled by merging, then into empty slots.
  """
  def routes(%__MODULE__{kind: :inventory}, inventory, slot, stack) do
    equipment = equipment_slot(stack)

    cond do
      slot in 9..45 and equipment != nil and equipment != slot and
          Inventory.get(inventory, equipment) == nil ->
        [[equipment]]

      slot in 9..35 ->
        [Enum.to_list(36..44)]

      slot in 36..44 ->
        [Enum.to_list(9..35)]

      true ->
        [Enum.to_list(9..44)]
    end
  end

  # Vanilla retries a partly moved source: it fills the grid, then the other
  # storage section.
  def routes(%__MODULE__{kind: :table}, _inventory, slot, _stack) when slot in 9..44,
    do: [
      Enum.map(0..8, &{:table, &1}),
      if(slot in 9..35, do: Enum.to_list(36..44), else: Enum.to_list(9..35))
    ]

  def routes(%__MODULE__{kind: :table}, _inventory, _address, _stack), do: [Enum.to_list(9..44)]

  def routes(%__MODULE__{kind: kind}, _inventory, {:container, _}, _stack) when kind in @plain,
    do: [Enum.to_list(44..9//-1)]

  # `AbstractMountInventoryMenu.quickMoveStack`: what a mount wears on it, the
  # rest into its chest, then between the inventory and the hotbar.
  def routes(%__MODULE__{kind: :mount} = menu, _inventory, slot, _stack) do
    chest = for i <- 2..(size(menu) - 1)//1, do: {:container, i}
    rest = if slot in 9..35, do: Enum.to_list(36..44), else: Enum.to_list(9..35)
    [[{:container, 1}], [{:container, 0}], chest, rest]
  end

  def routes(%__MODULE__{kind: kind} = menu, _inventory, _slot, _stack) when kind in @plain,
    do: [Enum.map(0..(size(menu) - 1), &{:container, &1})]

  # `MerchantMenu.quickMoveStack`: payments to the inventory; the inventory
  # and hotbar to each other, never to the payments.
  # `EnchantmentMenu.quickMoveStack`: its inputs to the inventory from the
  # hotbar's end; lapis to its slot; anything else one at a time to the
  # item slot (whose limit is one).
  def routes(%__MODULE__{kind: :enchanting}, _inventory, {:payment, _}, _stack),
    do: [Enum.to_list(44..9//-1)]

  def routes(%__MODULE__{kind: :enchanting}, _inventory, _slot, %{item_id: @lapis}),
    do: [[{:payment, 1}]]

  def routes(%__MODULE__{kind: :enchanting}, _inventory, _slot, _stack),
    do: [[{:payment, 0}]]

  # `BeaconMenu.quickMoveStack`: a single payment item to an empty payment
  # slot, anything else between the inventory and the hotbar.
  def routes(%__MODULE__{kind: :beacon}, _inventory, {:payment, _}, _stack),
    do: [Enum.to_list(44..9//-1)]

  def routes(%__MODULE__{kind: :beacon} = menu, inventory, slot, stack) do
    cond do
      Inventory.get(inventory, {:payment, 0}) == nil and stack.count == 1 and
          may_place?(menu, {:payment, 0}, stack) ->
        [[{:payment, 0}]]

      slot in 9..35 ->
        [Enum.to_list(36..44)]

      true ->
        [Enum.to_list(9..35)]
    end
  end

  # `ItemCombinerMenu.quickMoveStack` and the grindstone's: inputs to the
  # inventory; the inventory to the inputs, else between it and the hotbar.
  def routes(%__MODULE__{kind: kind}, _inventory, {:payment, _}, _stack)
      when kind in [:anvil, :grindstone, :smithing, :cartography, :loom, :stonecutter],
      do: [Enum.to_list(9..44)]

  def routes(%__MODULE__{kind: kind} = menu, _inventory, slot, stack)
      when kind in [:anvil, :grindstone, :smithing, :cartography, :loom] do
    count = if kind in [:smithing, :loom], do: 2, else: 1
    inputs = for i <- 0..count, may_place?(menu, {:payment, i}, stack), do: {:payment, i}
    rest = if slot in 9..35, do: Enum.to_list(36..44), else: Enum.to_list(9..35)
    if inputs == [], do: [rest], else: [inputs]
  end

  # A stonecutter takes anything by hand, by a shift click only what it cuts.
  def routes(%__MODULE__{kind: :stonecutter}, _inventory, slot, stack) do
    cond do
      Valimc.Menus.Stonecutter.accepts?(stack) -> [[{:payment, 0}]]
      slot in 9..35 -> [Enum.to_list(36..44)]
      true -> [Enum.to_list(9..35)]
    end
  end

  def routes(%__MODULE__{kind: :merchant}, _inventory, {:payment, _}, _stack),
    do: [Enum.to_list(9..44)]

  def routes(%__MODULE__{kind: :merchant}, _inventory, slot, _stack) when slot in 9..35,
    do: [Enum.to_list(36..44)]

  def routes(%__MODULE__{kind: :merchant}, _inventory, _slot, _stack),
    do: [Enum.to_list(9..35)]

  # `BrewingStandMenu.quickMoveStack`: its slots to the inventory from the
  # end; fuel to the fuel slot then the ingredient's (blaze powder is both),
  # reagents to the ingredient's, bottles to the bottles'.
  def routes(%__MODULE__{kind: :brewing}, _inventory, {:brewing, _}, _stack),
    do: [Enum.to_list(44..9//-1)]

  def routes(%__MODULE__{kind: :brewing}, _inventory, slot, stack) do
    cond do
      Brewing.fuel?(stack) and Brewing.reagent?(stack) -> [[{:brewing, 4}], [{:brewing, 3}]]
      Brewing.fuel?(stack) -> [[{:brewing, 4}]]
      Brewing.reagent?(stack) -> [[{:brewing, 3}]]
      Brewing.potion_input?(stack) -> [Enum.map(0..2, &{:brewing, &1})]
      slot in 9..35 -> [Enum.to_list(36..44)]
      true -> [Enum.to_list(9..35)]
    end
  end

  def routes(%__MODULE__{kind: :cooking}, _inventory, {:cooking, 2}, _stack),
    do: [Enum.to_list(44..9//-1)]

  def routes(%__MODULE__{kind: :cooking}, _inventory, {:cooking, _}, _stack),
    do: [Enum.to_list(9..44)]

  def routes(%__MODULE__{kind: :cooking, block: block}, _inventory, slot, stack) do
    cond do
      match?({:ok, _}, CookingRecipes.find(stack, block)) -> [[{:cooking, 0}]]
      fuel?(stack) -> [[{:cooking, 1}]]
      slot in 9..35 -> [Enum.to_list(36..44)]
      true -> [Enum.to_list(9..35)]
    end
  end

  @doc "The armour slot a stack equips to, or nil."
  def equipment_slot(stack) do
    if MapSet.member?(stack.removed, "minecraft:equippable"),
      do: nil,
      else: @equipment[ItemTypes.item(stack.item_id)["equipment_slot"]]
  end

  defp fuel?(stack), do: ItemStack.has_component?(stack, "minecraft:cooking_fuel")
end
