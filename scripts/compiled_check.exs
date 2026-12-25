defmodule CompiledCheck do
  @moduledoc """
  A check script as a module, for `run_checks.exs` and `with_tag_pack.exs`: Elixir
  interprets evaluated code, and the checks that build scenes and compare ticks ran 40 to
  150 times slower so (VMC-087). Its directives, the modules it defines and the files it
  requires are evaluated first, as its other code names them when it compiles.
  """

  @doc "Compiles `script` into a module whose `main/0` runs it."
  def compile(script) do
    # A script is one large function: inferring its type takes minutes and tells nothing.
    Code.put_compiler_option(:infer_signatures, false)
    source = Path.expand(script)

    forms =
      case source |> File.read!() |> Code.string_to_quoted!(file: source) do
        {:__block__, _, forms} -> forms
        form -> [form]
      end

    Code.eval_quoted({:__block__, [], Enum.filter(forms, &loads?/1)}, [], file: source)

    body =
      Enum.reject(forms, fn form ->
        loads?(form) and elem(form, 0) not in [:alias, :import, :require]
      end)

    name = Module.concat(CompiledCheck, Path.basename(script, ".exs"))
    main = quote(do: def(main, do: unquote({:__block__, [], body})))

    # Its warnings (an unused variable) are no result; an error is.
    {made, diagnostics} =
      Code.with_diagnostics(fn ->
        try do
          Module.create(name, main, file: source, line: 1)
        rescue
          error in CompileError -> error
        end
      end)

    case made do
      {:module, ^name, _, _} ->
        name

      error ->
        for %{severity: :error} = d <- diagnostics, do: Code.print_diagnostic(d)
        raise error
    end
  end

  defp loads?({form, _, _}) when form in [:alias, :import, :require, :defmodule], do: true

  defp loads?({{:., _, [{:__aliases__, _, [:Code]}, :require_file]}, _, _}), do: true
  defp loads?(_form), do: false
end
