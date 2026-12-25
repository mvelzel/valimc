defmodule Valimc.Session.ChatThrottle do
  @moduledoc """
  Vanilla's spam throttle, one for chat messages and one for commands: each adds 20
  and one is forgiven per elapsed game tick; reaching the threshold (its seconds times
  20: `chat-spam-threshold-seconds` and `command-spam-threshold-seconds`) disconnects a
  player who is no operator with `disconnect.spam`. 0 seconds or fewer is no limit.
  """
  @increment 20
  @tick_ms 50

  defstruct count: 0, at_tick: 0

  def new(now_ms \\ System.monotonic_time(:millisecond)),
    do: %__MODULE__{at_tick: div(now_ms, @tick_ms)}

  @doc "Record one message; `:spam` means the sender reached the threshold of `seconds`."
  def record(%__MODULE__{} = throttle, seconds, now_ms \\ System.monotonic_time(:millisecond)) do
    tick = div(now_ms, @tick_ms)
    count = max(throttle.count - (tick - throttle.at_tick), 0) + @increment
    throttle = %__MODULE__{count: count, at_tick: tick}
    if seconds <= 0 or count < seconds * 20, do: {:ok, throttle}, else: {:spam, throttle}
  end
end
