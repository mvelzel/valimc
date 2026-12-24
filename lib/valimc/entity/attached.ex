defmodule Valimc.Entity.Attached do
  @moduledoc """
  What stays where it was put on a block (vanilla's `BlockAttachedEntity`):
  paintings and item frames (`Valimc.Entity.Hanging`, VMC-051c1) and cushions
  (`Valimc.Entity.Cushion`, VMC-034r). Nothing moves one: a push takes it off.
  This only asks the kind's own rules.
  """
  alias Valimc.Entity.{Body, Cushion, Hanging}

  @cushion Cushion.type()
  @types [@cushion | Hanging.types()]

  def types, do: @types
  def attached?(type), do: type in @types

  @doc "The box of `body` at `at`."
  def box(%Body{type: @cushion}, at), do: Cushion.box(at)
  def box(%Body{} = body, _at), do: Hanging.box(body)

  @doc "What the pick button gives of it."
  def pick(%Body{type: @cushion} = body), do: Cushion.pick(body)
  def pick(%Body{} = body), do: Hanging.pick(body)

  @doc "What a hit does to it (`Hanging.hit/4`)."
  def hit(%Body{type: @cushion} = body, at, hit, rules), do: Cushion.hit(body, at, hit, rules)
  def hit(%Body{} = body, at, hit, rules), do: Hanging.hit(body, at, hit, rules)

  @doc "It comes off, by nobody's hand: `{change, effects}`."
  def break(%Body{type: @cushion} = body, at, _rules), do: Cushion.break(body, at, false)
  def break(%Body{} = body, at, rules), do: Hanging.break(body, at, false, rules)
end
