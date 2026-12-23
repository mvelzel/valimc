defmodule Valimc.Commands.EntityData do
  @moduledoc false
  alias Valimc.Text.Error
  def read!(_), do: Error.refuse!("not yet")
  def write!(_, _, _), do: Error.refuse!("not yet")
end
