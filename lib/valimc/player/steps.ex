defmodule Valimc.Player.Steps do
  @moduledoc """
  What a player's walking, swimming and splashing into water sounds like to
  those around it (VMC-042d, `Player.playStepSound`). The kernel says of each
  move whether it is heard and on what (`valimc_core::physics::stride`); the
  player's own client plays its own. Nothing is made of it with nobody in range.
  """
  alias Valimc.Data.{AiFacts, Blocks, Float32}
  alias Valimc.Player.{Dust, PlayerList}

  @reach 16.0
  @stroke "minecraft:entity.player.swim"
  @chime "minecraft:block.amethyst_block.chime"
  # A chime is no sooner than this many ticks after the last.
  @between 20

  tagged = fn tag ->
    MapSet.new(
      for id <- Valimc.Protocol.Data.tags()["minecraft:block"][tag],
          state <- Blocks.states(Blocks.name(id)),
          do: state
    )
  end

  # What sounds instead of the block under it, and what sounds with it.
  @inside tagged.("minecraft:inside_step_sound_blocks")
  @combined tagged.("minecraft:combination_step_sound_blocks")

  @doc """
  The sounds of a packet's `:move` or of the server's `:tick`: what the kernel
  `heard` of it, a step or a stroke, and the `splash` it entered water with,
  which comes after a move and before a tick's.
  """
  def play(state, %{heard: nil, splash: nil}, _part), do: state
  def play(state, move, :move), do: state |> stepped(move) |> splashed(move)
  def play(state, tick, :tick), do: state |> splashed(tick) |> stepped(tick)

  defp stepped(state, %{heard: nil}), do: state

  defp stepped(%{player: player} = state, %{heard: {step, stroke}}) do
    if PlayerList.near?(player, state.connection, @reach) do
      if stroke, do: Dust.play(state, @stroke, stroke, 1.0 + (draw() - draw()) * 0.4)

      for {sound, volume, pitch} <- sounds(step, stroke),
          do: Dust.play(state, sound, volume, pitch)

      %{state | player: chimed(state, step)}
    else
      state
    end
  end

  # `Entity.doWaterSplashEffect`.
  defp splashed(state, %{splash: nil}), do: state

  defp splashed(state, %{splash: volume}) do
    if PlayerList.near?(state.player, state.connection, @reach),
      do: Dust.play(state, splash(volume), volume, 1.0 + (draw() - draw()) * 0.4)

    state
  end

  @doc "The splash that is so loud: past a quarter, the high-speed one."
  def splash(volume) when volume < 0.25, do: "minecraft:entity.player.splash"
  def splash(_volume), do: "minecraft:entity.player.splash.high_speed"

  @doc """
  A step's sounds, `{sound event id, volume, pitch}`, on `{block, over}`:
  muffled in water, else the block's own, or that of a plant or snow over it,
  or a carpet's over the muffled block's.
  """
  def sounds(nil, _stroke), do: []
  def sounds({block, _over}, stroke) when stroke != nil, do: muffled(block)

  def sounds({block, over}, nil) do
    cond do
      MapSet.member?(@combined, over) -> plain(over) ++ muffled(block)
      MapSet.member?(@inside, over) -> plain(over)
      true -> plain(block)
    end
  end

  defp plain(block), do: scaled(block, 0.15, 1.0)
  defp muffled(block), do: scaled(block, 0.05, 0.8)

  defp scaled(block, loud, high) do
    case AiFacts.step_sound(block) do
      nil -> []
      step -> [{step.sound, product(step.volume, loud), product(step.pitch, high)}]
    end
  end

  defp product(a, b), do: Float32.round(a * Float32.round(b))

  @doc """
  How loud (0 to 1) a step on `block` at tick `now` chimes after a chime
  `{tick, loud}`, louder while it goes on, or nil when it does not
  (`Entity.playAmethystStepSound`).
  """
  def chime({last, loud}, block, now) do
    if now - last >= @between and match?(%{crystal: true}, AiFacts.step_sound(block)),
      do: min(loud * :math.pow(0.997, now - last) + 0.07, 1.0)
  end

  defp chimed(%{player: player} = state, {block, _over}) do
    now = div(System.monotonic_time(:millisecond), 50)
    {last, loud} = Map.get(player, :chime, {now - @between, 0.0})

    case chime({last, loud}, block, now) do
      nil ->
        player

      loud ->
        Dust.play(state, @chime, 0.1 + loud * 1.2, 0.5 + loud * draw() * 1.2)
        Map.put(player, :chime, {now, loud})
    end
  end

  defp chimed(%{player: player}, nil), do: player

  defp draw, do: :rand.uniform()
end
