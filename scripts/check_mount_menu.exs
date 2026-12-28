# Clicks in the menu of a horse or a llama (MountMenuOracle, VMC-046c3):
# where the stacks end, by `Click.plan/6` over the menu's slots and the
# player's, and how often the animal sounds of what is put on it, by the
# section that takes the slots (`mob_section_load`).
alias Valimc.Entity.{Body, NativeMobs, Store}
alias Valimc.Menus.{Click, Inventory, Menu}
alias Valimc.Native

Code.require_file("tame_records.exs", __DIR__)
Code.require_file("equine_records.exs", __DIR__)

[path] = System.argv()
Valimc.Entity.MobFacts.install!()
%{"cases" => cases, "version" => version} = path |> File.read!() |> JSON.decode!()
^version = Valimc.Data.Version.minecraft()
unless length(cases) > 10_000, do: raise("Incomplete menu clicks")

stack = fn
  nil ->
    nil

  [name, count, damage, bound] ->
    stack = EquineRecords.stack([name, count, damage])

    if bound,
      do: put_in(stack.components["minecraft:enchantments"], %{"minecraft:binding_curse" => 1}),
      else: stack
end

actions = %{0 => :pickup, 1 => :quick_move, 2 => :swap}

sounded =
  for row <- cases, reduce: 0 do
    sounded ->
      menu = Menu.mount(%{type: row["type"], saddled: row["saddled"], columns: row["columns"]})
      storage = row["before"] |> Enum.map(stack) |> List.to_tuple()

      slots =
        for {value, n} <- Enum.with_index(Enum.map(row["player"], stack)),
            value,
            into: %{},
            do: {n, value}

      inventory = %Inventory{
        slots: slots,
        carried: stack.(row["cursor"]),
        infinite_materials: row["creative"]
      }

      {:ok, after_storage, after_inventory, []} =
        Click.plan(menu, storage, inventory, actions[row["action"]], row["slot"], row["button"])

      ours =
        {Tuple.to_list(after_storage), Inventory.contents(after_inventory),
         after_inventory.carried}

      theirs =
        {Enum.map(row["after"], stack), Enum.map(row["player_after"], stack),
         stack.(row["cursor_after"])}

      unless ours == theirs,
        do:
          raise("a click in #{row["type"]}'s menu: vanilla #{inspect(row)} ours #{inspect(ours)}")

      changes =
        for {{old, new}, n} when old != new <-
              Enum.with_index(Enum.zip(Tuple.to_list(storage), Tuple.to_list(after_storage))),
            do: {n, new}

      # The animal's own part, on one that carries what the row says.
      if Enum.any?(changes, fn {n, _} -> n < 2 end) or row["sounds"] != [] do
        [saddle, body | chest] = row["before"]
        {:ok, mob} = Body.new(row["type"])
        native = %NativeMobs{ref: Native.mob_section_oracle_new()}

        data =
          if chest == [] and row["columns"] == 0,
            do: mob.data,
            else: %{
              mob.data
              | chest: true,
                items: for({s, n} <- Enum.with_index(chest), s, into: %{}, do: {n, stack.(s)})
            }

        data =
          if row["type"] =~ "llama" and row["columns"] > 0,
            do: %{data | strength: row["columns"]},
            else: data

        equipment = for {k, s} <- [saddle: saddle, body: body], s, into: %{}, do: {k, stack.(s)}
        mob = %{mob | data: Map.put(data, :tame, true), mob: %{mob.mob | equipment: equipment}}
        record = Store.body_record(mob, <<1::128>>, {0.5, 64.0, 0.5})
        {:ok, [_]} = Native.mob_section_insert(native.ref, [{1, record}], false)

        {:ok, {true, _, _, before}} = Native.mob_section_mount(native.ref, 1)
        true = List.to_tuple(before) == storage
        {:ok, {true, events, _}} = Native.mob_section_load(native.ref, 1, changes)
        {:ok, {true, _, _, stacks}} = Native.mob_section_mount(native.ref, 1)
        true = List.to_tuple(stacks) == after_storage
        sounds = for {:sound, name, _, 1.0, 1.0, _} <- events, do: name

        unless sounds == row["sounds"],
          do: raise("a click heard: vanilla #{inspect(row)} ours #{inspect(events)}")

        sounded + 1
      else
        sounded
      end
  end

IO.puts(
  "PASS: #{length(cases)} clicks in the menus of horses and llamas, #{sounded} of them on the animal's gear."
)
