defmodule SystemOneDSL.Prepared do
  @moduledoc """
  Compile-time prepared evaluation contract holding normalized `ReqLLM.Evaluation`
  question maps and a deterministic SHA-256 `fingerprint`.
  """

  alias SystemOneDSL.{Error, Question}

  @enforce_keys [:questions, :fingerprint]
  defstruct [:questions, :fingerprint]

  @type t :: %__MODULE__{
          questions: %{optional(atom() | String.t()) => map()},
          fingerprint: String.t()
        }

  @doc """
  Normalizes a list of `%SystemOneDSL.Question{}` structs (or keyword/map of question maps)
  into a `%SystemOneDSL.Prepared{}` struct with a deterministic SHA-256 `fingerprint`.
  """
  @spec prepare([Question.t()] | keyword() | map()) :: {:ok, t()} | {:error, Error.t()}
  def prepare(questions) when is_list(questions) do
    if questions == [] do
      {:error, Error.invalid_options("Contract must define at least one question")}
    else
      normalized = Map.new(questions, &normalize_entry!/1)
      {:ok, %__MODULE__{questions: normalized, fingerprint: compute_fingerprint(normalized)}}
    end
  rescue
    err in [Error] -> {:error, err}
  end

  def prepare(questions) when is_map(questions) and map_size(questions) > 0 do
    normalized = Map.new(questions, &normalize_entry!/1)
    {:ok, %__MODULE__{questions: normalized, fingerprint: compute_fingerprint(normalized)}}
  rescue
    err in [Error] -> {:error, err}
  end

  def prepare(_other) do
    {:error, Error.invalid_options("Contract must define at least one question")}
  end

  @doc """
  Same as `prepare/1`, but raises `SystemOneDSL.Error` on invalid questions.
  """
  @spec prepare!([Question.t()] | keyword() | map()) :: t()
  def prepare!(questions) do
    case prepare(questions) do
      {:ok, prepared} -> prepared
      {:error, err} -> raise err
    end
  end

  @doc """
  Computes a deterministic SHA-256 hex fingerprint for a normalized questions map.
  """
  @spec compute_fingerprint(map()) :: String.t()
  def compute_fingerprint(questions) when is_map(questions) do
    questions
    |> canonicalize()
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp normalize_entry!(%Question{name: name, type: type, instructions: inst, criteria: criteria}) do
    {name, build_question_map!(name, type, inst, criteria)}
  end

  defp normalize_entry!({name, %Question{} = q}) do
    {name, build_question_map!(name, q.type, q.instructions, q.criteria)}
  end

  defp normalize_entry!({name, %{} = q_map}) do
    type = Map.get(q_map, :type) || Map.get(q_map, "type")
    inst = Map.get(q_map, :instructions) || Map.get(q_map, "instructions")
    criteria = Map.get(q_map, :criteria) || Map.get(q_map, "criteria") || %{}
    {name, build_question_map!(name, type, inst, criteria)}
  end

  defp normalize_entry!(other) do
    raise Error.invalid_options("Unsupported question entry: #{inspect(other)}")
  end

  defp build_question_map!(name, type, inst, criteria)
       when type in [:noul, :boolean, "noul", "boolean"] do
    base = %{type: :boolean}
    base = maybe_put_instructions(base, inst)

    case normalize_boolean_criteria(criteria) do
      map when map_size(map) == 0 ->
        if Map.has_key?(base, :instructions) do
          base
        else
          raise Error.invalid_options(
                  "Boolean/noul question #{inspect(name)} requires instructions or criteria"
                )
        end

      map ->
        Map.put(base, :criteria, map)
    end
  end

  defp build_question_map!(name, type, inst, criteria) when type in [:choice, "choice"] do
    criteria_map = normalize_criteria_map(criteria)

    if map_size(criteria_map) < 2 do
      raise Error.invalid_options(
              "Choice question #{inspect(name)} requires at least 2 criteria options"
            )
    end

    %{type: :choice, criteria: criteria_map}
    |> maybe_put_instructions(inst)
  end

  defp build_question_map!(name, type, inst, criteria) when type in [:score, "score"] do
    levels = normalize_score_criteria(criteria)

    if length(levels) < 2 or length(levels) > 10 do
      raise Error.invalid_options(
              "Score question #{inspect(name)} requires between 2 and 10 rubric levels"
            )
    end

    %{type: :score, criteria: levels}
    |> maybe_put_instructions(inst)
  end

  defp build_question_map!(name, type, _inst, _criteria) do
    raise Error.invalid_options("Unsupported question type #{inspect(type)} for #{inspect(name)}")
  end

  defp maybe_put_instructions(map, nil), do: map
  defp maybe_put_instructions(map, ""), do: map

  defp maybe_put_instructions(map, inst) when is_binary(inst) do
    case String.trim(inst) do
      "" -> map
      trimmed -> Map.put(map, :instructions, trimmed)
    end
  end

  defp maybe_put_instructions(map, inst), do: Map.put(map, :instructions, inst)

  defp normalize_criteria_map(criteria) when criteria in [nil, [], %{}], do: %{}

  defp normalize_criteria_map(pairs) when is_list(pairs) do
    Map.new(pairs, fn {k, v} -> {to_string(k), v} end)
  end

  defp normalize_criteria_map(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end

  defp normalize_boolean_criteria(criteria) when criteria in [nil, [], %{}], do: %{}

  defp normalize_boolean_criteria(pairs) when is_list(pairs) do
    Map.new(pairs, fn {k, v} -> {normalize_boolean_key(k), v} end)
  end

  defp normalize_boolean_criteria(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {normalize_boolean_key(k), v} end)
  end

  defp normalize_boolean_key(key)
       when key in [true, "true", :true_description, "true_description"],
       do: "true_description"

  defp normalize_boolean_key(key)
       when key in [false, "false", :false_description, "false_description"],
       do: "false_description"

  defp normalize_boolean_key(key), do: to_string(key)

  defp normalize_score_criteria(levels) when is_list(levels) do
    Enum.map(levels, fn
      {k, v} -> "#{k}: #{v}"
      str when is_binary(str) -> String.trim(str)
      other -> to_string(other)
    end)
  end

  defp normalize_score_criteria(map) when is_map(map) do
    map
    |> Enum.sort_by(fn {k, _} -> to_string(k) end)
    |> Enum.map(fn {k, v} -> "#{k}: #{v}" end)
  end

  defp normalize_score_criteria(_), do: []

  defp canonicalize(%{__struct__: _} = struct), do: struct |> Map.from_struct() |> canonicalize()
  defp canonicalize(%{} = map), do: Map.new(map, fn {k, v} -> {to_string(k), canonicalize(v)} end)
  defp canonicalize(list) when is_list(list), do: Enum.map(list, &canonicalize/1)

  defp canonicalize(tuple) when is_tuple(tuple),
    do: {:__tuple__, tuple |> Tuple.to_list() |> canonicalize()}

  defp canonicalize(val), do: val
end
