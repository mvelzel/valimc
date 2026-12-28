defmodule Valimc.Menus.Packets do
  @moduledoc "The packets of a player's menus (VMC-077r): screens, their contents and properties."
  alias Valimc.Menus.Menu
  alias Valimc.Protocol.{ItemStack, Packets, Wire}

  def inventory(inventory),
    do: inventory_content(0, inventory, Valimc.Menus.Inventory.display_contents(inventory))

  def open_table(container) when container in 1..127 do
    open_screen(container, Menu.type_id("crafting"), default("container.crafting"))
  end

  @doc """
  A chest's screen. `name` (VMC-032c5), a text component, is a named
  container's title (`getDisplayName`) in place of its default name; the
  other container screens take one too.
  """
  def open_chest(container, rows, name \\ nil) when container in 1..127 and rows in 1..6 do
    {:ok, type} = Menu.type(Menu.chest(rows))

    open_screen(
      container,
      type,
      name || default(if(rows == 6, do: "container.chestDouble", else: "container.chest"))
    )
  end

  @doc "The screen of a chest on a jukebox (`JukeboxMenu`, VMC-110)."
  def open_jukebox(container, name \\ nil) when container in 1..127 do
    {:ok, type} = Menu.type(Menu.jukebox())
    open_screen(container, type, name || default("container.chest"))
  end

  @doc "Its data slot: the playlist's slot, -1 for none."
  def playlist_property(_container, nil), do: []
  def playlist_property(container, slot), do: [property(container, 0, slot)]

  @doc "A hopper's, dropper's or dispenser's screen (VMC-049a)."
  def open_machine(container, kind, name \\ nil) when container in 1..127 do
    {:ok, type} = Menu.type(Menu.machine(kind))
    open_screen(container, type, name || default("container." <> Atom.to_string(kind)))
  end

  # A storage block's default name (`getDefaultName`).
  @storage_titles %{
    barrel: "container.barrel",
    shulker_box: "container.shulkerBox",
    ender_chest: "container.enderchest"
  }

  @doc """
  A storage block's screen (VMC-032c1): its menu's type and its title; an
  ender chest's (VMC-032c3) as `EnderChestBlock`'s `CONTAINER_TITLE`.
  """
  def open_storage(container, kind, name \\ nil)
      when container in 1..127 and is_map_key(@storage_titles, kind) do
    {:ok, type} = Menu.type(Menu.storage(kind))
    open_screen(container, type, name || default(Map.fetch!(@storage_titles, kind)))
  end

  def storage_inventory(container, kind, storage, inventory) when container in 1..127 do
    {:ok, contents} =
      Menu.contents(Menu.storage(kind), storage, inventory)

    inventory_content(container, inventory, contents)
  end

  @doc """
  A horse's or llama's screen (`ClientboundMountScreenOpenPacket`, VMC-046c3):
  its chest's columns and its entity id; it has no title.
  """
  def open_mount(container, %{columns: columns}, id) when container in 1..127,
    do:
      Packets.packet("mount_screen_open", [
        Wire.varint(container),
        Wire.varint(columns),
        <<id::signed-32>>
      ])

  def mount_inventory(container, mount, storage, inventory) when container in 1..127 do
    {:ok, contents} =
      Menu.contents(Menu.mount(mount), storage, inventory)

    inventory_content(container, inventory, contents)
  end

  def machine_inventory(container, kind, storage, inventory) when container in 1..127 do
    {:ok, contents} =
      Menu.contents(Menu.machine(kind), storage, inventory)

    inventory_content(container, inventory, contents)
  end

  @doc "A brewing stand's screen (VMC-034o)."
  def open_brewing(container, name \\ nil) when container in 1..127 do
    {:ok, type} = Menu.type(Menu.brewing())
    open_screen(container, type, name || default("container.brewing"))
  end

  def brewing_inventory(container, brewing, inventory) when container in 1..127 do
    {:ok, contents} =
      Menu.contents(Menu.brewing(), brewing.slots, inventory)

    inventory_content(container, inventory, contents)
  end

  @doc "A brewing stand's four data slots: brew time, fuel and their totals."
  def brewing_properties(container, brewing), do: cooking_properties(container, brewing)

  @doc "A crafter's screen (`CrafterMenu`, VMC-032c6e)."
  def open_crafter(container, name \\ nil) when container in 1..127 do
    {:ok, type} = Menu.type(Menu.crafter(0))
    open_screen(container, type, name || default("container.crafter"))
  end

  @doc "A crafter's grid, the inventory and the grid's result."
  def crafter_inventory(container, crafter, inventory) when container in 1..127 do
    {:ok, contents} =
      Menu.contents(
        Menu.crafter(crafter.disabled),
        crafter.slots,
        inventory
      )

    inventory_content(container, inventory, contents)
  end

  @doc "A crafter's ten data slots: each slot's state, then `triggered` (`block`'s)."
  def crafter_properties(container, crafter, block) when container in 1..127 do
    for {value, index} <- Enum.with_index(Valimc.Blocks.Crafter.data(crafter, block)),
        do:
          Packets.packet("container_set_data", [Wire.varint(container), <<index::16, value::16>>])
  end

  def open_cooking(container, kind, name \\ nil) when container in 1..127 do
    {:ok, type} = Menu.cooking_type(kind)
    open_screen(container, type, name || default("container." <> Atom.to_string(kind)))
  end

  @doc "A merchant's screen (VMC-044b2), its title a text component (its name)."
  def open_merchant(container, title) when container in 1..127 do
    {:ok, type} = Menu.type(Menu.merchant())

    Packets.packet("open_screen", [
      Wire.varint(container),
      Wire.varint(type),
      Valimc.Text.Codec.encode(title)
    ])
  end

  @doc """
  `ClientboundMerchantOffersPacket`: each offer's costs, result, stock,
  uses, experience, special price, price multiplier and demand, with the
  merchant's level and experience and whether it shows progress and
  restocks.
  """
  def merchant_offers(container, offers, level, xp, progress, restock) when container in 1..127 do
    Packets.packet("merchant_offers", [
      Wire.varint(container),
      Wire.varint(length(offers)),
      Enum.map(offers, fn offer ->
        [
          ItemStack.encode_cost(offer.buy),
          ItemStack.encode(offer.sell),
          if(offer.buy_b, do: [<<1>>, ItemStack.encode_cost(offer.buy_b)], else: <<0>>),
          Wire.bool(offer.uses >= offer.max_uses),
          <<offer.uses::signed-32, offer.max_uses::signed-32, offer.xp::signed-32,
            offer.special_price::signed-32, offer.price_multiplier::float-32,
            offer.demand::signed-32>>
        ]
      end),
      Wire.varint(level),
      Wire.varint(xp),
      Wire.bool(progress),
      Wire.bool(restock)
    ])
  end

  @doc "A merchant menu's slots: the payments, the result and the inventory."
  def merchant_inventory(container, inventory, result) when container in 1..127 do
    {a, b} = inventory.payments

    inventory_content(
      container,
      inventory,
      [a, b, result | Enum.map(9..44, &Valimc.Menus.Inventory.get(inventory, &1))]
    )
  end

  @doc "The name of an unnamed container (`getDefaultName`) of a menu's `kind`."
  def default_name(:chest, %{rows: 6}), do: default("container.chestDouble")
  def default_name(:storage, %{kind: kind}), do: default(Map.fetch!(@storage_titles, kind))
  def default_name(kind, %{kind: own}) when kind != :storage, do: default(default_key(own))
  def default_name(kind, _entry), do: default(default_key(kind))

  defp default_key(:brewing_stand), do: "container.brewing"
  defp default_key(kind), do: "container." <> Atom.to_string(kind)

  # A default title: its translation key alone.
  defp default(key), do: {:compound, %{"translate" => {:string, key}}}

  defp open_screen(container, type, title) do
    Packets.packet("open_screen", [
      Wire.varint(container),
      Wire.varint(type),
      Valimc.Text.Codec.encode(title)
    ])
  end

  @doc """
  A lectern's screen (VMC-032c6c): its one slot, the book, without the
  player's inventory (`LecternMenu`), and its data slot, the page.
  """
  def open_lectern(container) when container in 1..127,
    do: open_screen(container, Menu.type_id("lectern"), default("container.lectern"))

  def lectern_inventory(container, %{slots: {book}}, inventory) when container in 1..127,
    do: inventory_content(container, inventory, [book])

  def lectern_properties(container, %{page: page}) when container in 1..127,
    do: [property(container, 0, page)]

  @doc "An enchanting table's screen (VMC-038a)."
  def open_enchanting(container, name \\ nil) when container in 1..127,
    do: open_screen(container, Menu.type_id("enchantment"), name || default("container.enchant"))

  @doc "An enchanting table's slots: the item, the lapis and the inventory."
  def enchanting_inventory(container, inventory) when container in 1..127,
    do:
      inventory_content(
        container,
        inventory,
        elem(Menu.contents(Menu.enchanting(), nil, inventory), 1)
      )

  @doc "A beacon's screen (VMC-045b1), its name or the default."
  def open_beacon(container, name) when container in 1..127,
    do: open_screen(container, Menu.type_id("beacon"), name || default("container.beacon"))

  @doc "A beacon's slots: the payment and the inventory."
  def beacon_inventory(container, inventory) when container in 1..127,
    do:
      inventory_content(
        container,
        inventory,
        elem(Menu.contents(Menu.beacon(), nil, inventory), 1)
      )

  @doc "A beacon's data slots: its levels and effects (`encodeEffect`: an id and one, or 0)."
  def beacon_properties(container, %{levels: levels, primary: primary, secondary: secondary}) do
    effect = fn id -> if id, do: id + 1, else: 0 end

    for {value, index} <- Enum.with_index([levels, effect.(primary), effect.(secondary)]),
        do: property(container, index, value)
  end

  @doc "An anvil's or a grindstone's screen (VMC-038b)."
  def open_workstation(container, :anvil) when container in 1..127,
    do: open_screen(container, Menu.type_id("anvil"), default("container.repair"))

  def open_workstation(container, :grindstone) when container in 1..127,
    do: open_screen(container, Menu.type_id("grindstone"), default("container.grindstone_title"))

  def open_workstation(container, :smithing) when container in 1..127,
    do: open_screen(container, Menu.type_id("smithing"), default("container.upgrade"))

  def open_workstation(container, :cartography) when container in 1..127,
    do:
      open_screen(
        container,
        Menu.type_id("cartography_table"),
        default("container.cartography_table")
      )

  def open_workstation(container, :loom) when container in 1..127,
    do: open_screen(container, Menu.type_id("loom"), default("container.loom"))

  def open_workstation(container, :stonecutter) when container in 1..127,
    do: open_screen(container, Menu.type_id("stonecutter"), default("container.stonecutter"))

  @doc "An anvil's or a grindstone's slots: the inputs, the result and the inventory."
  def workstation_inventory(container, inventory, result) when container in 1..127 do
    inputs = Tuple.to_list(inventory.payments)

    inventory_content(
      container,
      inventory,
      inputs ++ [result | Enum.map(9..44, &Valimc.Menus.Inventory.get(inventory, &1))]
    )
  end

  @doc "One of a menu's data slots (`ClientboundContainerSetDataPacket`)."
  def property(container, index, value) when container in 1..127,
    do: Packets.packet("container_set_data", [Wire.varint(container), <<index::16, value::16>>])

  def table_inventory(container, inventory) when container in 1..127,
    do:
      inventory_content(
        container,
        inventory,
        elem(Menu.contents(Menu.table(), nil, inventory), 1)
      )

  def chest_inventory(container, rows, storage, inventory) when container in 1..127 do
    {:ok, contents} =
      Menu.contents(Menu.chest(rows), storage, inventory)

    inventory_content(container, inventory, contents)
  end

  def cooking_inventory(container, cooking, inventory) when container in 1..127 do
    {:ok, contents} = Menu.cooking_contents(cooking, inventory)
    inventory_content(container, inventory, contents)
  end

  def cooking_properties(container, cooking) when container in 1..127 do
    {:ok, properties} = Menu.properties(cooking)

    for {value, index} <- Enum.with_index(properties),
        do:
          Packets.packet("container_set_data", [Wire.varint(container), <<index::16, value::16>>])
  end

  defp inventory_content(container, inventory, contents) do
    Packets.packet("container_set_content", [
      Wire.varint(container),
      Wire.varint(inventory.state_id),
      Wire.varint(length(contents)),
      Enum.map(contents, &ItemStack.encode/1),
      ItemStack.encode(inventory.carried)
    ])
  end
end
