defmodule Valimc.Blocks.Cooking do
  @moduledoc "Bounded pure cooking transitions; the region must durably admit each entire result."
  alias Valimc.Data.Float32
  alias Valimc.Blocks.CookingRecipes
  alias Valimc.Protocol.ItemStack
  alias Valimc.Blocks.CookingFuel
  alias Valimc.Blocks.CookingItems

  @int_max 2_147_483_647
  defstruct slots: {nil, nil, nil}, burn_left: 0, burn_total: 0, progress: 0, total: 0, speed: 1.0

  @doc "Apply externally changed slots before joint admission; no ticking, recipe-use or award effects."
  def edit_slots(%__MODULE__{} = state, slots, block) do
    with true <- valid?(state),
         true <- valid?(%{state | slots: slots}),
         :none <- CookingRecipes.find(nil, block, state.speed),
         true <-
           Enum.all?(Tuple.to_list(slots), fn
             nil -> true
             stack -> stack.count in 1..ItemStack.max_stack_size(stack)
           end) do
      previous = elem(state.slots, 0)
      input = elem(slots, 0)

      same_input =
        input != nil and previous != nil and ItemStack.same_item?(input, previous)

      if not same_input and (input != nil or previous != nil) do
        total =
          case CookingRecipes.find(input, block, state.speed) do
            {:ok, recipe} -> recipe.cook_ticks
            :none -> 200
          end

        {:ok, %{state | slots: slots, progress: 0, total: total}}
      else
        {:ok, %{state | slots: slots}}
      end
    else
      _ -> {:error, :invalid_cooking_edit}
    end
  rescue
    _ -> {:error, :invalid_cooking_edit}
  catch
    _, _ -> {:error, :invalid_cooking_edit}
  end

  def edit_slots(_, _, _), do: {:error, :invalid_cooking_edit}

  def step(%__MODULE__{} = state, block) do
    true = valid?(state)

    case CookingRecipes.find(nil, block, state.speed) do
      :none -> :ok
      {:error, reason} -> throw({:cooking_error, reason})
    end

    {input, fuel, _} = state.slots
    next = %{state | burn_left: max(0, state.burn_left - 1)}

    cond do
      next.burn_left > 0 or (fuel != nil and input != nil) -> cook(next, block)
      # `Mth.clamp`: a total below zero counts only for what is not.
      next.progress == 1 -> result(%{next | progress: 0})
      next.progress > 1 -> result(%{next | progress: min(next.total, next.progress - 2)})
      true -> result(next)
    end
  rescue
    _ -> {:error, :invalid_cooking_state}
  catch
    {:cooking_error, reason} -> {:error, reason}
    {:item_error, _} -> {:error, :invalid_cooking_state}
  end

  def step(_, _), do: {:error, :invalid_cooking_state}

  defp cook(%{slots: {nil, _, _}} = state, _), do: result(%{state | progress: 0})

  defp cook(state, block) do
    case CookingRecipes.find(elem(state.slots, 0), block, state.speed) do
      :none ->
        result(state)

      # A pack's result can be one no stack can be.
      {:ok, %{result: nil}} ->
        result(%{state | progress: 0})

      {:ok, recipe} ->
        case CookingItems.finish(state.slots, recipe.result) do
          {:error, :output_full} -> result(%{state | progress: 0})
          {:ok, _} -> advance(state, block, recipe)
          {:error, reason} -> throw({:cooking_error, reason})
        end

      {:error, reason} ->
        throw({:cooking_error, reason})
    end
  end

  defp advance(state, block, recipe) do
    {state, drops} = if state.burn_left > 0, do: {state, []}, else: ignite(state, block)

    if state.burn_left > 0 do
      state = %{state | progress: state.progress + 1}

      if state.progress >= state.total do
        {:ok, current_recipe} = CookingRecipes.find(elem(state.slots, 0), block, state.speed)
        {:ok, slots} = CookingItems.finish(state.slots, recipe.result)

        result(
          %{state | slots: slots, progress: 0, total: current_recipe.cook_ticks},
          drops,
          recipe.key
        )
      else
        result(state, drops)
      end
    else
      result(%{state | progress: 0}, drops)
    end
  end

  defp ignite(state, block) do
    fuel = elem(state.slots, 1)

    case CookingFuel.resolve(fuel, block) do
      {:ok, resolved} ->
        next = %{
          state
          | burn_left: resolved.burn_ticks,
            burn_total: resolved.burn_ticks,
            speed: resolved.speed_multiplier
        }

        next =
          if state.total > 0 and state.progress < state.total do
            {:ok, recipe} = CookingRecipes.find(elem(state.slots, 0), block, next.speed)

            progress =
              ceil(Float32.round(Float32.round(state.progress / state.total) * recipe.cook_ticks))

            %{next | progress: progress, total: recipe.cook_ticks}
          else
            next
          end

        if next.burn_left > 0 do
          {:ok, consumed} = CookingItems.consume_fuel(fuel, block)
          {%{next | slots: put_elem(next.slots, 1, consumed.fuel)}, consumed.drops}
        else
          {next, []}
        end

      {:error, reason} ->
        throw({:cooking_error, reason})
    end
  end

  defp result(state, drops \\ [], completed \\ nil),
    do: {:ok, state, %{lit: state.burn_left > 0, drops: drops, completed: completed}}

  # A recipe of a data pack may take any time.
  defp integer?(value), do: is_integer(value) and value in -2_147_483_648..@int_max

  @doc false
  def valid?(%__MODULE__{} = state) do
    valid_state?(state)
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def valid?(_), do: false

  defp valid_state?(state) do
    is_tuple(state.slots) and tuple_size(state.slots) == 3 and
      Enum.all?(Tuple.to_list(state.slots), fn
        nil ->
          true

        %ItemStack{} = stack ->
          ItemStack.identity_key(stack)
          true

        _ ->
          false
      end) and is_integer(state.burn_left) and state.burn_left in 0..@int_max and
      is_integer(state.burn_total) and state.burn_total in 0..@int_max and
      integer?(state.progress) and integer?(state.total) and is_float(state.speed)
  end
end
