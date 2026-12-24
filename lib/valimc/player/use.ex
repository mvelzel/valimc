defmodule Valimc.Player.Use do
  @moduledoc "Transient player-owned use timer; only admitted owner ticks can advance it."
  alias Valimc.Protocol.ItemStack
  import Bitwise
  defstruct [:hand, :item_id, :remaining, blocking: false, kind: nil, sounds: 0]

  # A shield's use duration (`ShieldItem`/`blocks_attacks` items: 72000 ticks).
  @blocking_ticks 72_000

  @doc "A raised shield (an item with `blocks_attacks`, VMC-037n)."
  def blocking(%ItemStack{item_id: id}, hand) when hand in [:main, :off],
    do: %__MODULE__{hand: hand, item_id: id, remaining: @blocking_ticks, blocking: true}

  @doc """
  A drawn bow, charging crossbow, raised trident or raised spear (`kind`
  `:bow`, `:crossbow`, `:trident` or `:spear`, VMC-037o, VMC-037q): 72000
  ticks.
  """
  def drawing(%ItemStack{item_id: id}, hand, kind)
      when hand in [:main, :off] and kind in [:bow, :crossbow, :trident, :spear],
      do: %__MODULE__{hand: hand, item_id: id, remaining: @blocking_ticks, kind: kind}

  @doc "A bundle dropping its contents (`BundleItem.use`, VMC-004b9) for `ticks`."
  def bundle(%ItemStack{item_id: id}, hand, ticks) when hand in [:main, :off],
    do: %__MODULE__{hand: hand, item_id: id, remaining: ticks, kind: :bundle}

  @doc "A spyglass held to the eye (`SpyglassItem`, VMC-005e): 1200 ticks."
  def spyglass(%ItemStack{item_id: id}, hand) when hand in [:main, :off],
    do: %__MODULE__{hand: hand, item_id: id, remaining: 1200, kind: :spyglass}

  @doc "A brush at work (`BrushItem`, VMC-034t) for `ticks`."
  def brush(%ItemStack{item_id: id}, hand, ticks) when hand in [:main, :off],
    do: %__MODULE__{hand: hand, item_id: id, remaining: ticks, kind: :brush}

  @doc "A goat horn sounding (`InstrumentItem`, VMC-043k2) for `ticks`."
  def horn(%ItemStack{item_id: id}, hand, ticks) when hand in [:main, :off],
    do: %__MODULE__{hand: hand, item_id: id, remaining: ticks, kind: :horn}

  @doc "Ticks a blocking or drawing use has lasted (`getUseDuration - useItemRemaining`)."
  def elapsed(%__MODULE__{remaining: remaining} = use)
      when use.blocking or use.kind in [:bow, :crossbow, :trident, :spear],
      do: @blocking_ticks - remaining

  def new(%ItemStack{item_id: id}, hand, %{consumable: %{"ticks" => ticks}})
      when hand in [:main, :off] and is_integer(ticks) and ticks in 0..2_147_483_647,
      do: %__MODULE__{hand: hand, item_id: id, remaining: ticks}

  # Native tick refreshes the use stack by item type, including current components/count.
  def tick(%__MODULE__{item_id: id} = use, %ItemStack{item_id: id}) do
    if use.remaining <= 1,
      do: {:finish, %{use | remaining: 0}},
      else: {:using, %{use | remaining: use.remaining - 1}}
  end

  def tick(%__MODULE__{}, _), do: {:cancel, nil}
  def start_flags(flags, :main), do: (flags &&& bnot(3)) ||| 1
  def start_flags(flags, :off), do: flags ||| 3
  def stop_flags(flags), do: flags &&& bnot(1)
end
