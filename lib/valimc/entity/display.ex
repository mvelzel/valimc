defmodule Valimc.Entity.Display do
  @moduledoc """
  What only commands and maps make (VMC-051c3): block, item and text displays
  (vanilla's `Display`), interactions and markers. Nothing of them ticks or is
  hurt, moved or met by anything but a player's click on an interaction
  (`touched/4`).

  A display's transformation is held taken apart (`transformation/1`), as
  clients are sent it. `start`, the ticks before a change is shown, belongs to
  one load of its data and is never saved: `loads` counts them, so that each
  sends it anew, which is what starts a client's interpolation.
  """
  alias Valimc.Data.{Float32, NBT}
  alias Valimc.Entity.Body
  alias Valimc.Native

  @block "minecraft:block_display"
  @item "minecraft:item_display"
  @text "minecraft:text_display"
  @displays [@block, @item, @text]
  @interaction "minecraft:interaction"
  @marker "minecraft:marker"
  @types [@interaction, @marker | @displays]

  @still {0.0, 0.0, 0.0, 1.0}
  @own %{
    translation: {0.0, 0.0, 0.0},
    left_rotation: @still,
    scale: {1.0, 1.0, 1.0},
    right_rotation: @still,
    start: 0,
    loads: 0,
    duration: 0,
    teleport: 0,
    billboard: 0,
    brightness: nil,
    view_range: 1.0,
    shadow_radius: 0.0,
    shadow_strength: 1.0,
    width: 0.0,
    height: 0.0,
    glow_color: -1
  }
  @background 0x40000000

  def types, do: @types

  @doc """
  Whether nothing in the world pushes, hurts or feels one of `type`: these, and
  what hangs in an ominous trial (VMC-034u).
  """
  def inert?(type), do: type in @types or type == "minecraft:ominous_item_spawner"

  def text?(type), do: type == @text
  def interaction, do: @interaction

  @doc "A fresh one's data."
  def data(@block), do: Map.put(@own, :block_state, 0)
  def data(@item), do: Map.merge(@own, %{item: nil, context: 0})

  def data(@text),
    do:
      Map.merge(@own, %{
        text: {:string, ""},
        line_width: 200,
        background: @background,
        opacity: -1,
        shadow: false,
        see_through: false,
        default_background: false,
        alignment: 0
      })

  def data(@interaction),
    do: %{width: 1.0, height: 1.0, response: false, attack: nil, interaction: nil}

  def data(@marker), do: %{}

  @doc "Its own entity data values, `[{field, value, default}]`."
  def values(%Body{type: @marker}), do: []

  def values(%Body{type: @interaction, data: data}),
    do: [
      {:interaction_width, data.width, 1.0},
      {:interaction_height, data.height, 1.0},
      {:interaction_response, data.response, false}
    ]

  def values(%Body{type: type, data: data}) do
    # A start of 0 is the default however often it was loaded.
    start = {data.start, data.loads}

    [
      {:display_start, start, if(data.start == 0, do: start, else: {0, 0})},
      {:display_duration, data.duration, 0},
      {:display_teleport, data.teleport, 0},
      {:display_translation, data.translation, {0.0, 0.0, 0.0}},
      {:display_scale, data.scale, {1.0, 1.0, 1.0}},
      {:display_left_rotation, data.left_rotation, @still},
      {:display_right_rotation, data.right_rotation, @still},
      {:display_billboard, data.billboard, 0},
      {:display_brightness, brightness(data.brightness), -1},
      {:display_view_range, data.view_range, 1.0},
      {:display_shadow_radius, data.shadow_radius, 0.0},
      {:display_shadow_strength, data.shadow_strength, 1.0},
      {:display_width, data.width, 0.0},
      {:display_height, data.height, 0.0},
      {:display_glow_color, data.glow_color, -1}
      | shown(type, data)
    ]
  end

  defp shown(@block, data), do: [{:display_block_state, data.block_state, 0}]

  defp shown(@item, data),
    do: [{:display_item, data.item, nil}, {:display_item_context, data.context, 0}]

  defp shown(@text, data),
    do: [
      {:display_text, data.text, {:string, ""}},
      {:display_line_width, data.line_width, 200},
      {:display_background, data.background, @background},
      {:display_text_opacity, data.opacity, -1},
      {:display_text_flags, flags(data), 0}
    ]

  # `LightCoordsUtil.pack`.
  defp brightness(nil), do: -1
  defp brightness({block, sky}), do: Bitwise.bor(Bitwise.bsl(block, 4), Bitwise.bsl(sky, 20))

  # Its alignment is centred, left or right.
  defp flags(data) do
    bits = [
      {data.shadow, 1},
      {data.see_through, 2},
      {data.default_background, 4},
      {data.alignment == 1, 8},
      {data.alignment == 2, 16}
    ]

    for {true, bit} <- bits, reduce: 0, do: (flags -> flags + bit)
  end

  @doc """
  `body` with the entity data `given` (a patch's `data`) loaded over it: its
  start is this load's, whether the data named it or not.
  """
  def loaded(%Body{data: %{loads: loads} = data} = body, given),
    do: %{body | data: %{data | start: given[:start] || 0, loads: loads + 1}}

  def loaded(body, _given), do: body

  @doc """
  An interaction's `{width, height, eye height}` (`EntityDimensions.scalable`).
  One of the size it is made with keeps its type's eyes, which are at its feet.
  """
  def dimensions(%{width: 1.0, height: 1.0}), do: {1.0, 1.0, 0.0}

  def dimensions(%{width: width, height: height}),
    do: {width, height, Float32.round(height * Float32.round(0.85))}

  @doc """
  An interaction whose `:attack` or `:interaction` is now `player`'s at game
  time `time` (`skipAttackInteraction`, `interact`).
  """
  def touched(%Body{type: @interaction, data: data} = body, how, player, time)
      when how in [:attack, :interaction],
      do: %{body | data: Map.put(data, how, {player, time})}

  @doc """
  What a `transformation` tag says (`Transformation.EXTENDED_CODEC`): `{:ok,
  [translation, left_rotation, scale, right_rotation]}`, from those four or
  from a matrix of 16 numbers row after row, or `:error`.
  """
  def transformation({:compound, fields}) do
    with {:ok, translation} <- numbers(fields["translation"], 3),
         {:ok, left} <- rotation(fields["left_rotation"]),
         {:ok, scale} <- numbers(fields["scale"], 3),
         {:ok, right} <- rotation(fields["right_rotation"]),
         do: {:ok, [List.to_tuple(translation), left, List.to_tuple(scale), right]}
  end

  def transformation(tag) do
    with {:ok, rows} <- numbers(tag, 16),
         {translation, left, scale, right} <- Native.transformation_parts(rows),
         do: {:ok, [translation, left, scale, right]},
         else: (_ -> :error)
  end

  # `ExtraCodecs.QUATERNIONF`: four numbers brought to length one, or an angle
  # about an axis.
  defp rotation({:compound, %{"angle" => angle, "axis" => axis}}) do
    with {:ok, [angle]} <- numbers(NBT.list([angle]), 1),
         {:ok, axis} <- numbers(axis, 3),
         {_, _, _, _} = rotation <- Native.transformation_about(angle, List.to_tuple(axis)),
         do: {:ok, rotation},
         else: (_ -> :error)
  end

  defp rotation(tag) do
    with {:ok, values} <- numbers(tag, 4),
         {_, _, _, _} = rotation <- Native.transformation_rotation(List.to_tuple(values)),
         do: {:ok, rotation},
         else: (_ -> :error)
  end

  defp numbers({:list, _} = list, count) do
    values =
      for tag <- NBT.items(list),
          n when is_float(n) <- [NBT.to_double(tag)],
          n when is_float(n) <- [Float32.round_or_infinity(n)],
          do: n

    if length(values) == count, do: {:ok, values}, else: :error
  end

  defp numbers(_tag, _count), do: :error

  @doc "`transformation/1`'s parts as vanilla saves them."
  def transformation_tag([translation, left, scale, right]) do
    {:compound,
     %{
       "translation" => floats(translation),
       "left_rotation" => floats(left),
       "scale" => floats(scale),
       "right_rotation" => floats(right)
     }}
  end

  # A zero is saved without its sign (`FloatTag.valueOf`).
  defp floats(values),
    do: NBT.list(for v <- Tuple.to_list(values), do: NBT.float(if(v == 0, do: 0.0, else: v)))
end
