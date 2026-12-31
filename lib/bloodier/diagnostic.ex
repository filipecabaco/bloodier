defmodule Bloodier.Diagnostic do
  @moduledoc false
  # Turns what `blood` prints into entries for `Bloodier.CompileError`: positions in
  # the user's file, no internal names, and a fix where Blood gives none.

  alias Bloodier.Toolchain

  @head ~r/^\[\w+\] rejected (\w+): (.*?)(?: \(([^()\s]+)\))? (?:at |\(in )(\S+?):(\d+):(\d+)\)?(?: \(expr \d+\))?$/s
  @methods ~w(len is_empty clone trim split contains starts_with ends_with push pop sort to_vec
              get insert remove keys values view_of lookup byte)
  @numbers ~w(i8 i16 i32 i64 u8 u16 u32 u64 f32 f64)
  @bits ~w(8 16 32 64)

  # What other languages call it.
  @upper "call `std.text.ascii_upper_str(s)`"
  @lower "call `std.text.ascii_lower_str(s)`"
  @habits %{
    "iter" => "loop over it: `for x in xs { .. }`, or `for i in 0..xs.len() { .. }`",
    "sum" => "add in a loop: `for x in xs { total += x }`",
    "to_upper" => @upper,
    "to_uppercase" => @upper,
    "upcase" => @upper,
    "to_lower" => @lower,
    "to_lowercase" => @lower,
    "downcase" => @lower,
    "to_string" => "write `\"${x}\"`",
    "unwrap" => "handle both cases: `x ?? other`, or `if x is .Some(v) { .. }`"
  }

  @doc "Every problem in the output of a failed `blood` command."
  def parse(config, out) do
    # Each problem starts with "[phase] rejected"; what Blood prints around them is a summary.
    found =
      out
      |> String.split(~r/^(?=\[\w+\] rejected )/m)
      |> Enum.filter(&String.starts_with?(&1, "["))
      |> Enum.map(&entry(config, &1))

    if found == [],
      do: [new(config, :blood, out |> String.trim() |> clean(config), [])],
      else: Enum.sort_by(found, &{&1.file, &1.line, &1.column})
  end

  @doc "An entry for a problem Bloodier found itself. `at:` names the function it is in."
  def new(config, code, message, opts) do
    {file, line, column, source} = locate(config, opts[:at])

    %{
      file: file,
      line: line,
      column: column,
      code: code,
      message: message,
      source: source,
      fix: opts[:fix]
    }
  end

  @doc "Raises a compile error for one problem that Bloodier found."
  def error!(config, code, message, opts), do: raise!([new(config, code, message, opts)])

  @doc "Raises a compile error for a list of problems."
  def raise!([first | _] = list) do
    error = %Bloodier.CompileError{
      file: first.file,
      line: first.line,
      column: first.column,
      diagnostics: list
    }

    # Frames of Bloodier's own compiler say nothing about the user's code.
    reraise error, []
  end

  @doc "The one of `known` that `name` is probably a misspelling of, or `nil`."
  def similar(name, known) do
    close = &String.jaro_distance(to_string(&1), to_string(name))
    best = Enum.max_by(known, close, fn -> nil end)
    if best && close.(best) > 0.8, do: best
  end

  defp entry(config, text) do
    # The last one may be followed by the count of refused definitions.
    text = String.replace(text, ~r/\nerror: \d+ definition.*$/s, "")
    [head | rest] = String.split(text, ~r{\n\s*--> }, parts: 2)
    {head, hint} = split_hint(head)
    {rest, late} = rest |> List.first("") |> split_hint()

    case Regex.run(@head, String.trim(head)) do
      [_, code, message, symbol, path, line, column] ->
        {line, column} = {String.to_integer(line), String.to_integer(column)}
        {file, shift} = place(config, path, line)
        message = clean(message, config)

        source =
          with [_, s] <- Regex.run(~r/^\s*#{line} \| ?(.*)$/m, rest), do: s, else: (_ -> nil)

        %{
          file: file,
          line: line,
          column: column + shift,
          code: String.to_atom(code),
          message: message <> inside(symbol),
          source: source && String.duplicate(" ", shift) <> source,
          fix: fix(config, code, message, source || "") || clean(hint || late, config)
        }

      nil ->
        new(config, :blood, text |> String.trim() |> clean(config), [])
    end
  end

  defp split_hint(text) do
    case String.split(text, ~r/\n\s*hint: /, parts: 2) do
      [text, hint] ->
        {text, hint |> String.split(~r/\n(?=error: |root cause: )/) |> hd() |> String.trim()}

      [text] ->
        {text, nil}
    end
  end

  # The symbol is a function, or a path when Blood could not read that far.
  defp inside(symbol) do
    if symbol == "" or symbol =~ "/",
      do: "",
      else: " (in `#{symbol |> String.split([":", "."]) |> List.last()}`)"
  end

  # Inline code loses its heredoc indentation, so columns need it back.
  defp place(%{source: {:inline, chunks}} = config, _, line) do
    indent = Enum.find_value(Enum.reverse(chunks), 0, fn {at, _, n} -> if at <= line, do: n end)
    {config.file, indent}
  end

  defp place(%{source: {:crate, path}}, file, _),
    do: {String.replace_prefix(file, "user/", Path.relative_to_cwd(path) <> "/"), 0}

  # Users write `size`, not `native.size`, and never see the staged copy.
  def clean(nil, _), do: nil

  def clean(text, %{source: {:inline, _}} = config) do
    text
    |> String.replace("user/src/#{config.package}.blood", config.file)
    |> String.replace(~r/\b#{config.package}[:.](?=\w)/, "")
  end

  def clean(text, %{source: {:crate, path}}),
    do: String.replace(text, "user/", Path.relative_to_cwd(path) <> "/")

  defp locate(config, nil), do: {config.file, config.line, nil, nil}

  defp locate(config, name) do
    pattern =
      case name do
        {:type, name} -> ~r/^(\s*)(?:pub )?(?:\w+ )?(?:struct|enum) #{Regex.escape(name)}\b.*$/
        name -> ~r/^(\s*)pub fn (?:[\w.]+\.)?#{Regex.escape(to_string(name))}\b.*$/
      end

    texts =
      case config.source do
        {:inline, chunks} ->
          for {line, code, indent} <- chunks, do: {config.file, code, line, indent}

        {:crate, path} ->
          for f <- Bloodier.Stage.crate_files(path),
              do: {Path.relative_to_cwd(f), File.read!(f), 1, 0}
      end

    Enum.find_value(texts, {config.file, config.line, nil, nil}, fn {file, text, first, indent} ->
      text
      |> String.split("\n")
      |> Enum.with_index(first)
      |> Enum.find_value(fn {source, line} ->
        with [_, space] <-
               Regex.run(pattern, source, capture: :all) |> then(&(&1 && Enum.take(&1, 2))) do
          {file, line, indent + String.length(space) + 1, String.duplicate(" ", indent) <> source}
        end
      end)
    end)
  end

  # -- fixes ----------------------------------------------------------------

  # Blood's own suggestion knows more than a guess made from the text.
  defp fix(config, code, message, source) do
    case Regex.run(~r/did you mean `?([\w.]+)`?/, message) do
      [_, name] -> "did you mean `#{name}`?"
      nil -> syntax(code, message, source) || suggest(config, code, message)
    end
  end

  # What Blood can only call unexpected.
  defp syntax("syntax_error", message, source) do
    cond do
      message =~ "expected a newline or ';'" ->
        "put each statement on its own line, or separate them with `;`"

      message =~ "expected braced item body" and source =~ ~r/\b(needs|fails)\b/ ->
        "the return type comes first: `fn f() -> T needs { .. } fails { .. } { .. }`"

      source =~ "**" ->
        "Blood has no `**`: write `x * x`, or `std.f64.pow(x, y)`"

      true ->
        nil
    end
  end

  defp syntax(_, _, _), do: nil

  defp suggest(config, "dot_call", message) do
    with [_, method, type] <- Regex.run(~r/no method `\.(\w+)` on `([^`]+)`/, message) do
      @habits[method] || owner(config, method, type) ||
        guess(method, @methods, &"did you mean `.#{&1}`?") ||
        "list what `#{type}` offers with `blood guide std`"
    end
  end

  defp suggest(_, "unbound_name", "None" <> _),
    do: "write `.None`, or `Option<u64>.None` where the type is not known"

  defp suggest(_, "unbound_name", <<name::binary-size(2), _::binary>>) when name == "Ok",
    do: "write `.Ok(x)`"

  defp suggest(_, "unbound_name", "Some" <> _), do: "write `.Some(x)`"
  defp suggest(_, "unbound_name", "Err" <> _), do: "write `.Err(e)`"

  defp suggest(config, "unbound_name", name) do
    first = name |> String.split(".") |> hd()

    guess(first, names(config) -- [first], &"did you mean `#{&1}`?") ||
      "declare it, or write its full path: Blood has no imports. A package also has to be in `deps:`, as in `use Bloodier, deps: [\"regex\"]`"
  end

  defp suggest(_, "type_mismatch", message) do
    case Regex.run(~r/expected `([^`]+)`, found `([^`]+)`/, message) do
      [_, "str", from] when from in @numbers ->
        "write `\"${value}\"` to turn it into text"

      [_, "str", "std.Vec<u8>"] ->
        "convert it with `std.text.from_utf8(bytes)`, which can fail"

      [_, "std.Vec<str>", "[view str]"] ->
        "copy each string: `[x.to_owned() for x in xs]`"

      [_, "std.Vec<" <> _, "[" <> _] ->
        "copy the slice with `.to_vec()`"

      [_, "std.Ordering", "bool"] ->
        "compare with `a.cmp(b)`, or `b.cmp(a)` for the largest first"

      [_, "f32", "f64"] ->
        "`.to_f32()` loses digits. Use the `f64` version of the function, such as `std.f64.sqrt`"

      [_, <<k, a::binary>>, <<k, b::binary>>] when k in ~c"iu" and a in @bits and b in @bits ->
        if String.to_integer(b) > String.to_integer(a),
          do:
            "`.to_#{<<k>>}#{a}()` traps if the value is too large. If you can, convert the other side with `.to_#{<<k>>}#{b}()`"

      _ ->
        nil
    end
  end

  defp suggest(_, "invalid_index_type", _), do: "index with a `u64`: convert it with `.to_u64()`"

  defp suggest(_, "cannot_mutate_immutable_borrow", _),
    do:
      "work on a copy: `let ys = xs.clone()`, or `.to_vec()` for a slice. To return the edited data to Elixir with one copy, take `mut xs: [T]` and return nothing"

  defp suggest(_, "service_wiring", "the program root needs `std.tasks.Tasks`" <> _),
    do:
      "drop it from `needs` of `main`, and put the calls in `provide { std.tasks.PoolTasks } { .. }`"

  defp suggest(config, "service_wiring", message) do
    with [_, service] <- Regex.run(~r/needs `(std\.sys\.\w+)`/, message),
         cap when cap != nil <- Bloodier.Signatures.capability(service) do
      allow =
        if cap in config.allow,
          do: "",
          else: ", and allow it with `allow: [#{inspect(cap)}]` in `use Bloodier`"

      "add `needs { #{service} }` after the return type#{allow}"
    else
      _ -> nil
    end
  end

  defp suggest(_, _, _), do: nil

  # A function with this name that takes the type, since Blood keeps many outside methods.
  defp owner(config, method, type) do
    %{"sigs" => sigs} =
      Toolchain.blood_json!(config.stage, ["map", "--sig", "*.#{method}", "--limit", "200"])

    sigs
    |> Enum.filter(fn s ->
      case Regex.run(~r/^pub fn std\.[\w.]+(<[^(]*>)?\((?:move )?\w+: ([^,)]+)/, s["sig"] || "") do
        [_, _, ^type] -> true
        [_, "<T" <> _, "T"] -> type in @numbers
        _ -> false
      end
    end)
    |> Enum.min_by(&String.length(&1["name"]), fn -> nil end)
    |> then(&(&1 && "call the function: `#{String.replace_prefix(&1["sig"], "pub fn ", "")}`"))
  rescue
    # A suggestion is a bonus. It must never hide the error it is for.
    _ -> nil
  end

  defp names(%{source: {:inline, chunks}}) do
    for {_, code, _} <- chunks,
        [name] <- Regex.scan(~r/\b[A-Za-z_]\w{1,}\b/, code),
        uniq: true,
        do: name
  end

  defp names(_), do: []

  defp guess(name, known, text),
    do: with(best when best != nil <- similar(name, known), do: text.(best))
end
