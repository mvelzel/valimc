defmodule Valimc.Blocks.Sign do
  @moduledoc """
  Signs and hanging signs (`SignBlock`, `SignBlockEntity`, `SignText`, VMC-051a),
  as pure rules over the compound vanilla saves for one.

  A sign has two sides (`:front`, `:back`) of four lines, a dye colour and a glow;
  it may be waxed, and only an operator's sign (`allow_op_features`) runs the
  commands its lines hold. A player reads, writes and clicks the side it faces.
  """
  alias Valimc.Data.{Blocks, Float32, Mth, NBT}
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Protocol.{Data, ItemData, ItemStack}
  alias Valimc.Text.{Codec, Render}

  @classes Blocks.classes()
  @kinds for {class, kind} <- [
               {"StandingSignBlock", :standing},
               {"WallSignBlock", :wall},
               {"CeilingHangingSignBlock", :ceiling},
               {"WallHangingSignBlock", :wall_hanging}
             ],
             block <- Map.fetch!(@classes, class),
             into: %{},
             do: {block, kind}
  # `HangingSignItem`.
  @hanging_items MapSet.new(
                   @classes["CeilingHangingSignBlock"],
                   &Data.item("minecraft:" <> Blocks.name(&1))
                 )

  @glow_ink Data.item("glow_ink_sac")
  @ink Data.item("ink_sac")
  @honeycomb Data.item("honeycomb")
  @dyes MapSet.new(
          ~w(white orange magenta light_blue yellow lime pink gray light_gray cyan purple blue
             brown green red black),
          &Data.item(&1 <> "_dye")
        )

  @yaw %{"south" => 0.0, "west" => 90.0, "north" => 180.0, "east" => 270.0}
  # A wall sign's text is on a board against the wall it hangs on.
  @wall_centre %{
    "north" => {0.5, 0.9375},
    "south" => {0.5, 0.0625},
    "west" => {0.9375, 0.5},
    "east" => {0.0625, 0.5}
  }
  # `180.0F / (float)Math.PI`, folded as a float.
  @degrees Float32.round(180.0 / Float32.round(:math.pi()))

  @style ~w(color shadow_color bold italic underlined strikethrough obfuscated click_event
            hover_event insertion font)

  @blank_line {:string, ""}
  @blank_side %{
    messages: List.duplicate(@blank_line, 4),
    filtered: List.duplicate(@blank_line, 4),
    color: "black",
    glowing: false
  }
  @blank %{
    front: @blank_side,
    back: @blank_side,
    waxed: false,
    op: false,
    components: {:compound, %{}}
  }

  @doc "A state's sign form (`:standing`, `:wall`, `:ceiling`, `:wall_hanging`), or nil."
  def kind(state) when is_integer(state), do: Map.get(@kinds, Blocks.block_id(state))
  def kind(_), do: nil

  def sign?(state), do: kind(state) != nil

  # ---- The saved compound ----

  @doc "The sign without text."
  def blank, do: @blank

  @doc "The sign a compound describes (`loadWithComponents`); nil is a blank one."
  def read(nil), do: @blank

  def read({:compound, fields}) do
    op = flag(fields["allow_op_features"])

    %{
      front: fields["front_text"] |> side() |> resolved(op),
      back: fields["back_text"] |> side() |> resolved(op),
      waxed: flag(fields["is_waxed"]),
      op: op,
      components:
        case fields["components"] do
          {:compound, _} = components -> components
          _ -> {:compound, %{}}
        end
    }
  end

  @doc "The compound vanilla saves for `sign` at `position` (`saveWithFullMetadata`)."
  def write(sign, {x, y, z}, block) do
    fields = %{
      "id" => {:string, Types.type_name(Types.type_id(block))},
      "x" => {:int, x},
      "y" => {:int, y},
      "z" => {:int, z},
      "front_text" => side_tag(sign.front),
      "back_text" => side_tag(sign.back),
      "is_waxed" => bool(sign.waxed),
      "components" => sign.components
    }

    {:compound, if(sign.op, do: Map.put(fields, "allow_op_features", {:byte, 1}), else: fields)}
  end

  # An operator's sign forgets its filtered lines when it loads: `resolveLines`
  # starts them from the raw ones.
  defp resolved(side, true), do: %{side | filtered: side.messages}
  defp resolved(side, false), do: side

  # `SignText.CODEC`; a side whose lines do not decode is blank.
  defp side({:compound, fields}) do
    case lines(fields["messages"], &Codec.loaded/1) do
      {:ok, messages} ->
        filtered =
          case lines(fields["filtered_messages"], &Codec.canonical/1) do
            {:ok, filtered} -> filtered
            :error -> messages
          end

        %{
          messages: messages,
          filtered: filtered,
          color: color(fields["color"]),
          glowing: flag(fields["has_glowing_text"])
        }

      :error ->
        @blank_side
    end
  end

  defp side(_), do: @blank_side

  defp lines({:list, {_, values}} = list, decode) when length(values) == 4 do
    lines = for tag <- NBT.items(list), {:ok, line} <- [decode.(tag)], do: line
    if length(lines) == 4, do: {:ok, lines}, else: :error
  end

  defp lines(_, _), do: :error

  @colors ~w(white orange magenta light_blue yellow lime pink gray light_gray cyan purple blue
             brown green red black)
  defp color({:string, color}) when color in @colors, do: color
  defp color(_), do: "black"

  @numbers [:byte, :short, :int, :long]
  defp flag({type, value}) when type in @numbers, do: value != 0
  defp flag(_), do: false

  defp side_tag(side) do
    fields = %{
      "messages" => NBT.list(side.messages),
      "color" => {:string, side.color},
      "has_glowing_text" => bool(side.glowing)
    }

    {:compound,
     if(side.filtered == side.messages,
       do: fields,
       else: Map.put(fields, "filtered_messages", NBT.list(side.filtered))
     )}
  end

  defp bool(true), do: {:byte, 1}
  defp bool(false), do: {:byte, 0}

  # ---- Text ----

  # A server without a text filter reads the raw lines for everyone; filtered
  # lines of an import are kept and sent until the side is written on.
  defp message?(side), do: Enum.any?(side.messages, &(Render.string(&1) != ""))

  @doc "Whether the editor opens for a side: plain text only (`hasEditableText`)."
  def editable?(side) do
    Enum.all?(side.messages, fn
      {:string, _} -> true
      {:compound, fields} -> Map.has_key?(fields, "text")
    end)
  end

  @doc """
  What a use of a side does by its lines' click events, in order:
  `{:command, text}`, `{:dialog, dialog}` and `:custom`, which does nothing.
  """
  def clicks(side) do
    for {:compound, %{"click_event" => {:compound, event}}} <- side.messages,
        click <- click(event),
        do: click
  end

  defp click(%{"action" => {:string, "run_command"}, "command" => {:string, command}}),
    do: [{:command, command}]

  defp click(%{"action" => {:string, "show_dialog"}, "dialog" => dialog}), do: [{:dialog, dialog}]
  defp click(%{"action" => {:string, "custom"}}), do: [:custom]
  defp click(_), do: []

  @doc """
  A side with the editor's `texts` (`updateMessages`): each line keeps the style
  of the one it replaces.
  """
  def edited(side, texts) do
    messages =
      Enum.zip_with(side.messages, texts, fn line, text ->
        case line do
          {:compound, fields} ->
            style = Map.take(fields, @style)

            if style == %{},
              do: {:string, text},
              else: {:compound, Map.put(style, "text", {:string, text})}

          _ ->
            {:string, text}
        end
      end)

    %{side | messages: messages, filtered: messages}
  end

  # ---- The side a player faces ----

  @doc "The side of the sign `block` at `position` facing a player at `{x, z}`."
  def facing(block, {px, _, pz}, {x, z}) do
    {cx, cz} = centre(block)
    xd = x - (px + cx)
    zd = z - (pz + cz)
    angle = Mth.atan2(zd, xd) * @degrees
    player = Float32.round(Float32.round(angle) - 90.0)
    if abs(Mth.wrap(Float32.round(player - yaw(block)))) <= 90.0, do: :front, else: :back
  end

  defp yaw(block) do
    case property(block, "rotation") do
      nil -> @yaw[property(block, "facing")]
      rotation -> Mth.wrap(String.to_integer(rotation) * 22.5)
    end
  end

  defp centre(block) do
    if kind(block) == :wall,
      do: @wall_centre[property(block, "facing")],
      else: {0.5, 0.5}
  end

  defp property(block, name) do
    with {_, value} <- List.keyfind(Blocks.properties(block), name, 0), do: value
  end

  # ---- Uses ----

  @doc """
  A use of the sign `block` (`useItemOn`, then `useWithoutItem` for the main
  hand). `use` holds `held`, `hand`, `side`, `face`, `builds` (`mayBuild`)
  and `editing` (whether another player is writing on it):

  - `{:applied, sign, effect}`: one of the held stack went into the sign
    (`effect`: `:dye`, `:glow`, `:ink` or `:wax`), and the side was clicked
  - `:waxed`: clicked, with the sound of a waxed sign
  - `:clicked`: a line's click event took the use
  - `:edit`: the editor opens for the side
  - `:pass`: the held item's own use follows
  """
  def use(block, sign, use) do
    side = Map.fetch!(sign, use.side)

    cond do
      chains?(block, sign, side, use) -> :pass
      applied = applied(sign, side, use) -> applied
      use.hand != :main -> :pass
      sign.waxed -> :waxed
      clicks(side) != [] -> :clicked
      not use.editing and use.builds and editable?(side) -> :edit
      true -> :pass
    end
  end

  # A hanging sign item goes under a ceiling sign, or beside a wall one, unless
  # the sign has a command to run (`shouldTryToChainAnotherHangingSign`).
  defp chains?(block, sign, side, %{held: %ItemStack{item_id: item}} = use) do
    MapSet.member?(@hanging_items, item) and
      not (sign.waxed and
             Enum.any?(clicks(side), &match?({:command, _}, &1))) and
      case kind(block) do
        :ceiling ->
          use.face == 0

        :wall_hanging ->
          axis(use.face) != facing_axis(property(block, "facing"))

        _ ->
          false
      end
  end

  defp chains?(_, _, _, _), do: false

  defp axis(face) when face in 0..1, do: :y
  defp axis(face) when face in 2..3, do: :z
  defp axis(_), do: :x
  defp facing_axis(facing) when facing in ["north", "south"], do: :z
  defp facing_axis(_), do: :x

  defp applied(_sign, _side, %{builds: false}), do: nil
  defp applied(%{waxed: true}, _side, _use), do: nil
  defp applied(_sign, _side, %{editing: true}), do: nil

  defp applied(sign, _side, %{held: %ItemStack{item_id: @honeycomb}}),
    do: {:applied, %{sign | waxed: true}, :wax}

  defp applied(sign, side, use) do
    with {field, value, effect} <- change(use.held),
         true <- message?(side) and Map.fetch!(side, field) != value do
      {:applied, Map.put(sign, use.side, Map.put(side, field, value)), effect}
    else
      _ -> nil
    end
  end

  defp change(%ItemStack{item_id: @glow_ink}), do: {:glowing, true, :glow}
  defp change(%ItemStack{item_id: @ink}), do: {:glowing, false, :ink}

  defp change(%ItemStack{item_id: item} = stack) do
    with true <- MapSet.member?(@dyes, item),
         color when is_binary(color) <- ItemStack.component(stack, "minecraft:dye"),
         do: {:color, color, :dye}
  end

  defp change(_), do: nil

  @doc "The sound of a use's effect, or of a use of the waxed sign `block`."
  def sound(:dye, _), do: "minecraft:item.dye.use"
  def sound(:glow, _), do: "minecraft:item.glow_ink_sac.use"
  def sound(:ink, _), do: "minecraft:item.ink_sac.use"
  def sound(:wax, _), do: "minecraft:item.honeycomb.wax_on"

  def sound(:waxed, block) do
    if kind(block) in [:ceiling, :wall_hanging],
      do: "minecraft:block.hanging_sign.waxed_interact_fail",
      else: "minecraft:block.sign.waxed_interact_fail"
  end

  # ---- Items ----

  @implicit ~w(minecraft:sign_text_front minecraft:sign_text_back minecraft:waxed
               minecraft:block_entity_data minecraft:block_state)

  @doc """
  The sign an item places (`applyComponents`): the text and wax of its
  components, its other components kept with it, and, for an operator in
  creative mode, whether its lines may run commands.
  """
  def from_item(%ItemStack{components: components}, _operator) when components == %{},
    do: @blank

  def from_item(%ItemStack{} = stack, operator) do
    {:compound, fields} = ItemData.tag(stack)

    components =
      case fields["components"] do
        {:compound, components} -> components
        _ -> %{}
      end

    %{
      front: side(components["minecraft:sign_text_front"]),
      back: side(components["minecraft:sign_text_back"]),
      waxed: Map.has_key?(components, "minecraft:waxed"),
      op: operator and op_data?(components["minecraft:block_entity_data"], stack.item_id),
      components:
        {:compound,
         Map.reject(components, fn {name, _} ->
           name in @implicit or String.starts_with?(name, "!")
         end)}
    }
  end

  # `updateCustomBlockEntityTag`; the item's own components replace the rest.
  defp op_data?({:compound, fields}, item) do
    type = item |> Data.item_block() |> Types.type_id() |> Types.type_name()
    fields["id"] == {:string, type} and flag(fields["allow_op_features"])
  end

  defp op_data?(_, _), do: false
end
