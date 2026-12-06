defmodule SystemOneDSL do
  @moduledoc """
  Compile-time Elixir macro DSL, two-tier caching layer, and execution runner for
  `ReqLLM.Evaluation` (TypeSafe Jev, Google Gemini Decisions, OpenAI Decisions, and more).

  `SystemOneDSL` compiles `%SystemOneDSL.Prepared{}` contracts at build time (`defnoul`, `defchoice`,
  `defscore`, `defcontract`, `defjev`, `defalias`), provides model-aware deterministic
  SHA-256 content-addressed L1/L2 caching (`SystemOneDSL.Cache`), and generates `evaluate/3`,
  `evaluate!/3`, `evaluate_many/3`, `available?/2`, `cache_key/3`, `contract/1`,
  `prepared/1`, and `__export_cue__/0` directly on your contract module.
  """

  alias SystemOneDSL.{Contract, CUE, Error, Prepared, Question, Runner}

  @use_schema NimbleOptions.new!(
                otp_app: [
                  type: :atom,
                  doc: "OTP application atom used for reading runtime configuration."
                ],
                cache: [
                  type: :atom,
                  default: SystemOneDSL.Cache.ETS,
                  doc: "L1 cache module implementing `SystemOneDSL.Cache`."
                ],
                tier2_cache: [
                  type: :atom,
                  doc: "Optional persistent L2 cache module implementing `SystemOneDSL.Cache`."
                ],
                use_tier2_cache: [
                  type: :boolean,
                  default: true,
                  doc: "Whether to read from `:tier2_cache` on L1 misses."
                ],
                persist_tier2: [
                  type: :boolean,
                  default: true,
                  doc: "Whether to write and backfill evaluations into `:tier2_cache`."
                ],
                min_confidence: [
                  type: :float,
                  default: 0.65,
                  doc: "Minimum confidence threshold (`0.0..1.0`) for full-TTL caching."
                ],
                cache_ttl: [
                  type: :pos_integer,
                  doc: "Default L1 cache TTL in seconds."
                ],
                ttl: [
                  type: :pos_integer,
                  doc: "Alias for `:cache_ttl` in seconds."
                ],
                eval_fn_key: [
                  type: :atom,
                  default: :eval_fn,
                  doc: "Option key inspected for 1-arity test mock functions."
                ],
                api_key: [
                  type: :any,
                  doc: "Optional default API key."
                ],
                typesafe_api_key: [
                  type: :any,
                  doc: "Optional default TypeSafe API key."
                ],
                base_url: [
                  type: :any,
                  doc: "Optional default base URL."
                ],
                evaluate_path: [
                  type: :string,
                  doc: "Optional custom evaluation endpoint path."
                ],
                model: [
                  type: :any,
                  doc:
                    "Optional default `ReqLLM.Evaluation` model spec (default `\"typesafe:jev-latest\"`)."
                ],
                provider_options: [
                  type: :any,
                  doc: "Optional default provider options forwarded to `ReqLLM.Evaluation`."
                ],
                max_concurrency: [
                  type: :pos_integer,
                  doc: "Default max concurrency for `evaluate_many/3`."
                ]
              )

  defmacro __using__(opts \\ []) do
    quote do
      import SystemOneDSL
      alias SystemOneDSL
      @system_one_dsl_opts SystemOneDSL.__validate_use_opts__!(unquote(opts))
      Module.register_attribute(__MODULE__, :jev_contracts, accumulate: true)
      Module.register_attribute(__MODULE__, :jev_aliases, accumulate: true)
      @before_compile SystemOneDSL
    end
  end

  @doc false
  def __validate_use_opts__!(opts) do
    NimbleOptions.validate!(opts, @use_schema)
  end

  @doc """
  Defines a single-question Noul (boolean probability) contract.
  """
  defmacro defnoul(name, opts_or_block \\ [], maybe_block \\ nil) do
    {opts, do_block} = normalize_macro_args(opts_or_block, maybe_block, __CALLER__)
    contract_atom = normalize_key_atom!(name, __CALLER__)
    q_name = normalize_key_atom!(Keyword.get(opts, :as, contract_atom), __CALLER__)
    {prompt, criteria} = parse_noul_definition(opts, do_block, __CALLER__)

    question_ast =
      quote do
        %Question{
          name: unquote(q_name),
          type: :noul,
          instructions: unquote(prompt),
          criteria: unquote(Macro.escape(criteria))
        }
      end

    quote do
      SystemOneDSL.__register_contract__(
        __MODULE__,
        unquote(contract_atom),
        [unquote(question_ast)],
        unquote(__CALLER__.file),
        unquote(__CALLER__.line)
      )
    end
  end

  @doc """
  Defines a single-question Choice contract using `key -> "description"` stab clauses.
  """
  defmacro defchoice(name, opts_or_block, maybe_block \\ nil) do
    {opts, do_block} = normalize_macro_args(opts_or_block, maybe_block, __CALLER__)
    contract_atom = normalize_key_atom!(name, __CALLER__)
    q_name = normalize_key_atom!(Keyword.get(opts, :as, contract_atom), __CALLER__)
    {parsed_inst, criteria_pairs} = parse_clause_block(do_block, opts[:ask], __CALLER__)

    question_ast =
      quote do
        %Question{
          name: unquote(q_name),
          type: :choice,
          instructions: unquote(parsed_inst),
          criteria: unquote(Macro.escape(criteria_pairs))
        }
      end

    quote do
      SystemOneDSL.__register_contract__(
        __MODULE__,
        unquote(contract_atom),
        [unquote(question_ast)],
        unquote(__CALLER__.file),
        unquote(__CALLER__.line)
      )
    end
  end

  @doc """
  Defines a single-question ordered Score contract (2..10 rubric levels) using `label -> "description"` stab clauses.
  """
  defmacro defscore(name, opts_or_block, maybe_block \\ nil) do
    {opts, do_block} = normalize_macro_args(opts_or_block, maybe_block, __CALLER__)
    contract_atom = normalize_key_atom!(name, __CALLER__)
    q_name = normalize_key_atom!(Keyword.get(opts, :as, contract_atom), __CALLER__)
    {parsed_inst, level_pairs} = parse_clause_block(do_block, opts[:ask], __CALLER__)

    question_ast =
      quote do
        %Question{
          name: unquote(q_name),
          type: :score,
          instructions: unquote(parsed_inst),
          criteria: unquote(Macro.escape(level_pairs))
        }
      end

    quote do
      SystemOneDSL.__register_contract__(
        __MODULE__,
        unquote(contract_atom),
        [unquote(question_ast)],
        unquote(__CALLER__.file),
        unquote(__CALLER__.line)
      )
    end
  end

  @doc """
  Defines a multi-question contract combining `choice`, `noul`, and/or `score` sub-questions.
  """
  defmacro defcontract(name, do: block) do
    compile_multi_question_contract(name, block, __CALLER__)
  end

  @doc """
  Alias for `defcontract/2`.
  """
  defmacro defjev(name, do: block) do
    compile_multi_question_contract(name, block, __CALLER__)
  end

  @doc """
  Aliases a secondary or legacy contract name (atom or string) to a canonical contract name.
  """
  defmacro defalias(alias_name, target_name) do
    alias_atom = normalize_key_atom!(alias_name, __CALLER__)
    target_atom = normalize_key_atom!(target_name, __CALLER__)

    quote do
      @jev_aliases {unquote(alias_atom), unquote(target_atom), unquote(__CALLER__.line)}
    end
  end

  @doc false
  def __register_contract__(mod, name, questions, file, line) do
    existing = Module.get_attribute(mod, :jev_contracts) || []

    if List.keymember?(existing, name, 0) do
      raise CompileError,
        file: file,
        line: line,
        description: "Duplicate SystemOneDSL contract #{inspect(name)} defined in #{inspect(mod)}"
    end

    prepared =
      case Prepared.prepare(questions) do
        {:ok, prep} ->
          prep

        {:error, %Error{message: msg}} ->
          raise CompileError, file: file, line: line, description: msg
      end

    contract = %Contract{
      name: name,
      questions: questions,
      prepared: prepared
    }

    Module.put_attribute(mod, :jev_contracts, {name, contract})
  end

  @doc """
  Fetches an answer from a `%ReqLLM.Response{object: answers}` (or plain map double with
  `:object` or `:answers`), matching `key` whether passed as an atom or a string.
  """
  @spec fetch_answer(ReqLLM.Response.t() | map(), atom() | String.t()) ::
          {:ok, term()} | :error
  def fetch_answer(%ReqLLM.Response{object: answers}, key)
      when is_map(answers) and ((is_atom(key) and not is_nil(key)) or is_binary(key)) do
    fetch_dual_key(answers, key)
  end

  def fetch_answer(%{object: answers}, key)
      when is_map(answers) and ((is_atom(key) and not is_nil(key)) or is_binary(key)) do
    fetch_dual_key(answers, key)
  end

  def fetch_answer(%{answers: answers}, key)
      when is_map(answers) and ((is_atom(key) and not is_nil(key)) or is_binary(key)) do
    fetch_dual_key(answers, key)
  end

  def fetch_answer(_, _), do: :error

  @doc """
  Fetches an answer by atom or string `key`, raising `KeyError` if not present.
  """
  @spec fetch_answer!(ReqLLM.Response.t() | map(), atom() | String.t()) :: term()
  def fetch_answer!(response, key) do
    case fetch_answer(response, key) do
      {:ok, answer} ->
        answer

      :error ->
        answers =
          case response do
            %ReqLLM.Response{object: map} when is_map(map) -> map
            %{object: map} when is_map(map) -> map
            %{answers: map} when is_map(map) -> map
            _ -> %{}
          end

        raise KeyError,
          key: key,
          term: answers,
          message:
            "no SystemOneDSL answer for #{inspect(key)}; available keys: #{inspect(Map.keys(answers))}"
    end
  end

  @doc """
  Returns `true` if a choice answer map (or choice value) selected `expected_option`,
  comparing atoms and strings equivalently.
  """
  @spec choice?(map() | atom() | String.t(), atom() | String.t()) :: boolean()
  def choice?(%{"choice" => choice}, expected)
      when ((is_atom(choice) and not is_nil(choice)) or is_binary(choice)) and
             ((is_atom(expected) and not is_nil(expected)) or is_binary(expected)) do
    to_string(choice) == to_string(expected)
  end

  def choice?(%{choice: choice}, expected)
      when ((is_atom(choice) and not is_nil(choice)) or is_binary(choice)) and
             ((is_atom(expected) and not is_nil(expected)) or is_binary(expected)) do
    to_string(choice) == to_string(expected)
  end

  def choice?(choice, expected)
      when ((is_atom(choice) and not is_nil(choice)) or is_binary(choice)) and
             ((is_atom(expected) and not is_nil(expected)) or is_binary(expected)) do
    to_string(choice) == to_string(expected)
  end

  def choice?(_, _), do: false

  @doc """
  Fetches the probability for `option_key` (atom or string) from a choice answer or probability map.
  """
  @spec probability(map(), atom() | String.t()) :: {:ok, number()} | :error
  def probability(%{"probabilities" => probs}, option_key)
      when is_map(probs) and
             ((is_atom(option_key) and not is_nil(option_key)) or is_binary(option_key)) do
    fetch_dual_key(probs, option_key)
  end

  def probability(%{probabilities: probs}, option_key)
      when is_map(probs) and
             ((is_atom(option_key) and not is_nil(option_key)) or is_binary(option_key)) do
    fetch_dual_key(probs, option_key)
  end

  def probability(%{} = probs, option_key)
      when (is_atom(option_key) and not is_nil(option_key)) or is_binary(option_key) do
    fetch_dual_key(probs, option_key)
  end

  def probability(_, _), do: :error

  @doc """
  Exports compiled contracts into a CUE schema document.
  """
  @spec export_cue(%{optional(atom() | String.t()) => Contract.t() | map()}) :: String.t()
  defdelegate export_cue(contracts_map), to: CUE, as: :export

  @doc false
  def fetch_contract(compiled_by_atom, _compiled_by_string, key) when is_atom(key),
    do: Map.fetch(compiled_by_atom, key)

  def fetch_contract(_compiled_by_atom, compiled_by_string, key) when is_binary(key),
    do: Map.fetch(compiled_by_string, key)

  def fetch_contract(_compiled_by_atom, _compiled_by_string, _key), do: :error

  @doc false
  def fetch_prepared(compiled_by_atom, _compiled_by_string, key) when is_atom(key) do
    compiled_by_atom |> Map.fetch!(key) |> Map.fetch!(:prepared)
  end

  def fetch_prepared(_compiled_by_atom, compiled_by_string, key) when is_binary(key) do
    compiled_by_string |> Map.fetch!(key) |> Map.fetch!(:prepared)
  end

  @doc false
  def contract_exists?(compiled_by_atom, _compiled_by_string, key) when is_atom(key),
    do: Map.has_key?(compiled_by_atom, key)

  def contract_exists?(_compiled_by_atom, compiled_by_string, key) when is_binary(key),
    do: Map.has_key?(compiled_by_string, key)

  def contract_exists?(_compiled_by_atom, _compiled_by_string, _key), do: false

  @doc false
  def lookup_contract_fingerprint(compiled_by_atom, _compiled_by_string, key) when is_atom(key) do
    extract_fingerprint(Map.get(compiled_by_atom, key))
  end

  def lookup_contract_fingerprint(_compiled_by_atom, compiled_by_string, key)
      when is_binary(key) do
    extract_fingerprint(Map.get(compiled_by_string, key))
  end

  def lookup_contract_fingerprint(_compiled_by_atom, _compiled_by_string, _key), do: :error

  defp extract_fingerprint(%{prepared: %Prepared{fingerprint: fp}}) when is_binary(fp),
    do: {:ok, fp}

  defp extract_fingerprint(_), do: :error

  defmacro __before_compile__(env) do
    merged = merge_compiled_contracts!(env)
    by_string = Map.new(merged, fn {k, v} -> {Atom.to_string(k), v} end)

    quote do
      unquote(quote_introspection_api(merged, by_string))
      unquote(quote_runner_api(env.module))
    end
  end

  defp quote_introspection_api(merged, by_string) do
    quote do
      @compiled_by_atom unquote(Macro.escape(merged))
      @compiled_by_string unquote(Macro.escape(by_string))

      @doc false
      @spec __system_one_dsl_opts__() :: keyword()
      def __system_one_dsl_opts__, do: @system_one_dsl_opts

      @doc "Returns a map of all compiled `%SystemOneDSL.Contract{}` definitions keyed by contract atom."
      @spec __contracts__() :: %{optional(atom()) => SystemOneDSL.Contract.t()}
      def __contracts__, do: @compiled_by_atom

      @doc "Fetches the compiled `%SystemOneDSL.Contract{}` for `key` (atom or string)."
      @spec contract(atom() | String.t()) :: {:ok, SystemOneDSL.Contract.t()} | :error
      def contract(key) do
        unquote(__MODULE__).fetch_contract(@compiled_by_atom, @compiled_by_string, key)
      end

      @doc "Exports all compiled contracts in this module to a deterministic CUE schema string."
      @spec __export_cue__() :: String.t()
      def __export_cue__, do: CUE.export(@compiled_by_atom)

      @doc "Returns the compiled `%SystemOneDSL.Prepared{}` struct for `key` (atom or string)."
      @spec prepared(atom() | String.t()) :: SystemOneDSL.Prepared.t()
      def prepared(key) do
        unquote(__MODULE__).fetch_prepared(@compiled_by_atom, @compiled_by_string, key)
      end

      @doc "Returns `true` if `key` (atom or string) is a defined or aliased contract."
      @spec has_contract?(term()) :: boolean()
      def has_contract?(key) do
        unquote(__MODULE__).contract_exists?(@compiled_by_atom, @compiled_by_string, key)
      end

      @doc "Returns `{:ok, fingerprint}` for `key` (atom or string), or `:error` if the contract does not exist."
      @spec contract_fingerprint(term()) :: {:ok, String.t()} | :error
      def contract_fingerprint(key) do
        unquote(__MODULE__).lookup_contract_fingerprint(
          @compiled_by_atom,
          @compiled_by_string,
          key
        )
      end
    end
  end

  defp quote_runner_api(mod) do
    [
      maybe_quote_cache_key(mod),
      maybe_quote_available(mod),
      maybe_quote_evaluate(mod),
      maybe_quote_evaluate_bang(mod),
      maybe_quote_evaluate_many(mod)
    ]
  end

  defp maybe_quote_cache_key(mod) do
    has_2? = Module.defines?(mod, {:cache_key, 2})
    has_3? = Module.defines?(mod, {:cache_key, 3})

    cond do
      not has_2? and not has_3? ->
        quote do
          @spec cache_key(atom() | String.t(), term(), keyword()) :: String.t()
          def cache_key(key, state, opts \\ []),
            do: Runner.cache_key(__MODULE__, key, state, opts)

          defoverridable cache_key: 2, cache_key: 3
        end

      not has_2? ->
        quote do
          @spec cache_key(atom() | String.t(), term()) :: String.t()
          def cache_key(key, state), do: cache_key(key, state, [])
          defoverridable cache_key: 2
        end

      not has_3? ->
        quote do
          @spec cache_key(atom() | String.t(), term(), keyword()) :: String.t()
          def cache_key(key, state, opts),
            do: Runner.cache_key(__MODULE__, key, state, opts)

          defoverridable cache_key: 3
        end

      true ->
        nil
    end
  end

  defp maybe_quote_available(mod) do
    has_0? = Module.defines?(mod, {:available?, 0})
    has_1? = Module.defines?(mod, {:available?, 1})
    has_2? = Module.defines?(mod, {:available?, 2})

    if not has_0? and not has_1? and not has_2? do
      quote do
        @spec available?(keyword(), atom()) :: boolean()
        def available?(opts \\ [], eval_fn_key \\ :eval_fn) do
          Runner.available?(__MODULE__, opts, eval_fn_key)
        end

        defoverridable available?: 0, available?: 1, available?: 2
      end
    else
      [
        quote_available_arity(0, has_0?),
        quote_available_arity(1, has_1?),
        quote_available_arity(2, has_2?)
      ]
      |> Enum.reject(&is_nil/1)
    end
  end

  defp quote_available_arity(_arity, true), do: nil

  defp quote_available_arity(0, false) do
    quote do
      def available?, do: available?([])
      defoverridable available?: 0
    end
  end

  defp quote_available_arity(1, false) do
    quote do
      def available?(opts), do: available?(opts, :eval_fn)
      defoverridable available?: 1
    end
  end

  defp quote_available_arity(2, false) do
    quote do
      def available?(opts, eval_fn_key), do: Runner.available?(__MODULE__, opts, eval_fn_key)
      defoverridable available?: 2
    end
  end

  defp maybe_quote_evaluate(mod) do
    has_2? = Module.defines?(mod, {:evaluate, 2})
    has_3? = Module.defines?(mod, {:evaluate, 3})

    cond do
      not has_2? and not has_3? ->
        quote do
          @spec evaluate(atom() | String.t(), map(), keyword()) ::
                  {:ok, ReqLLM.Response.t() | map()} | {:error, term()}
          def evaluate(key, state, opts \\ []), do: Runner.evaluate(__MODULE__, key, state, opts)
          defoverridable evaluate: 2, evaluate: 3
        end

      not has_2? ->
        quote do
          def evaluate(key, state), do: evaluate(key, state, [])
          defoverridable evaluate: 2
        end

      not has_3? ->
        quote do
          def evaluate(key, state, opts), do: Runner.evaluate(__MODULE__, key, state, opts)
          defoverridable evaluate: 3
        end

      true ->
        nil
    end
  end

  defp maybe_quote_evaluate_bang(mod) do
    has_2? = Module.defines?(mod, {:evaluate!, 2})
    has_3? = Module.defines?(mod, {:evaluate!, 3})

    cond do
      not has_2? and not has_3? ->
        quote do
          @spec evaluate!(atom() | String.t(), map(), keyword()) :: ReqLLM.Response.t() | map()
          def evaluate!(key, state, opts \\ []),
            do: Runner.evaluate!(__MODULE__, key, state, opts)

          defoverridable evaluate!: 2, evaluate!: 3
        end

      not has_2? ->
        quote do
          def evaluate!(key, state), do: evaluate!(key, state, [])
          defoverridable evaluate!: 2
        end

      not has_3? ->
        quote do
          def evaluate!(key, state, opts), do: Runner.evaluate!(__MODULE__, key, state, opts)
          defoverridable evaluate!: 3
        end

      true ->
        nil
    end
  end

  defp maybe_quote_evaluate_many(mod) do
    has_2? = Module.defines?(mod, {:evaluate_many, 2})
    has_3? = Module.defines?(mod, {:evaluate_many, 3})

    cond do
      not has_2? and not has_3? ->
        quote do
          @spec evaluate_many(atom() | String.t(), [map()], keyword()) ::
                  [{:ok, ReqLLM.Response.t() | map()} | {:error, term()}]
          def evaluate_many(key, states, opts \\ []),
            do: Runner.evaluate_many(__MODULE__, key, states, opts)

          defoverridable evaluate_many: 2, evaluate_many: 3
        end

      not has_2? ->
        quote do
          def evaluate_many(key, states), do: evaluate_many(key, states, [])
          defoverridable evaluate_many: 2
        end

      not has_3? ->
        quote do
          def evaluate_many(key, states, opts),
            do: Runner.evaluate_many(__MODULE__, key, states, opts)

          defoverridable evaluate_many: 3
        end

      true ->
        nil
    end
  end

  defp compile_multi_question_contract(name, block, caller) do
    contract_atom = normalize_key_atom!(name, caller)

    exprs =
      case block do
        {:__block__, _, list} -> list
        single -> [single]
      end

    questions_ast = Enum.map(exprs, &compile_subquestion_ast(&1, caller))

    quote do
      SystemOneDSL.__register_contract__(
        __MODULE__,
        unquote(contract_atom),
        unquote(questions_ast),
        unquote(caller.file),
        unquote(caller.line)
      )
    end
  end

  defp compile_subquestion_ast({:choice, _, [q_name, opts_or_block]}, caller),
    do: compile_choice_subquestion(q_name, opts_or_block, nil, caller)

  defp compile_subquestion_ast({:choice, _, [q_name, opts, maybe_block]}, caller),
    do: compile_choice_subquestion(q_name, opts, maybe_block, caller)

  defp compile_subquestion_ast({:score, _, [q_name, opts_or_block]}, caller),
    do: compile_score_subquestion(q_name, opts_or_block, nil, caller)

  defp compile_subquestion_ast({:score, _, [q_name, opts, maybe_block]}, caller),
    do: compile_score_subquestion(q_name, opts, maybe_block, caller)

  defp compile_subquestion_ast({:noul, _, [q_name, opts_or_block]}, caller),
    do: compile_noul_subquestion(q_name, opts_or_block, nil, caller)

  defp compile_subquestion_ast({:noul, _, [q_name, opts, maybe_block]}, caller),
    do: compile_noul_subquestion(q_name, opts, maybe_block, caller)

  defp compile_subquestion_ast(other_ast, caller) do
    raise CompileError,
      file: caller.file,
      line: caller.line,
      description:
        "Unsupported expression inside defcontract/defjev block. Expected `choice`, `noul`, or `score`, got: #{Macro.to_string(other_ast)}"
  end

  defp compile_choice_subquestion(q_name, opts_or_block, maybe_block, caller) do
    {opts, q_block} = normalize_macro_args(opts_or_block, maybe_block, caller)
    q_atom = normalize_key_atom!(Keyword.get(opts, :as, q_name), caller)
    {parsed_inst, criteria_pairs} = parse_clause_block(q_block, opts[:ask], caller)

    quote do
      %Question{
        name: unquote(q_atom),
        type: :choice,
        instructions: unquote(parsed_inst),
        criteria: unquote(Macro.escape(criteria_pairs))
      }
    end
  end

  defp compile_score_subquestion(q_name, opts_or_block, maybe_block, caller) do
    {opts, q_block} = normalize_macro_args(opts_or_block, maybe_block, caller)
    q_atom = normalize_key_atom!(Keyword.get(opts, :as, q_name), caller)
    {parsed_inst, level_pairs} = parse_clause_block(q_block, opts[:ask], caller)

    quote do
      %Question{
        name: unquote(q_atom),
        type: :score,
        instructions: unquote(parsed_inst),
        criteria: unquote(Macro.escape(level_pairs))
      }
    end
  end

  defp compile_noul_subquestion(q_name, opts_or_block, maybe_block, caller) do
    {opts, noul_block} = normalize_macro_args(opts_or_block, maybe_block, caller)
    q_atom = normalize_key_atom!(Keyword.get(opts, :as, q_name), caller)
    {prompt, criteria} = parse_noul_definition(opts, noul_block, caller)

    quote do
      %Question{
        name: unquote(q_atom),
        type: :noul,
        instructions: unquote(prompt),
        criteria: unquote(Macro.escape(criteria))
      }
    end
  end

  defp parse_noul_definition(opts, do_block, caller) do
    ask = Keyword.get(opts, :ask)

    cond do
      is_list(do_block) ->
        parse_clause_block(do_block, ask, caller)

      not is_nil(do_block) ->
        {extract_text(do_block, caller), %{}}

      is_binary(ask) ->
        {String.trim(ask), %{}}

      true ->
        raise CompileError,
          file: caller.file,
          line: caller.line,
          description: "defnoul/noul requires either a prompt `do` block or `ask: \"...\"` option"
    end
  end

  defp normalize_macro_args([do: block], nil, _caller), do: {[], block}
  defp normalize_macro_args(opts, [do: block], _caller) when is_list(opts), do: {opts, block}

  defp normalize_macro_args(opts, nil, _caller) when is_list(opts) do
    {Keyword.delete(opts, :do), Keyword.get(opts, :do)}
  end

  defp normalize_macro_args(other, maybe_block, caller) do
    raise CompileError,
      file: caller.file,
      line: caller.line,
      description: "Invalid contract definition arguments: #{inspect({other, maybe_block})}"
  end

  defp normalize_key_atom!(name, _caller) when is_atom(name) and not is_nil(name), do: name

  defp normalize_key_atom!(name, caller) when is_binary(name) do
    trimmed = String.trim(name)

    if trimmed == "" do
      raise CompileError,
        file: caller.file,
        line: caller.line,
        description: "Contract and question names cannot be blank strings"
    else
      String.to_atom(trimmed)
    end
  end

  defp normalize_key_atom!(other, caller) do
    raise CompileError,
      file: caller.file,
      line: caller.line,
      description:
        "Expected an atom or string for contract/question name, got: #{Macro.to_string(other)}"
  end

  defp extract_text(text, _caller) when is_binary(text), do: String.trim(text)
  defp extract_text({:__block__, _, [text]}, _caller) when is_binary(text), do: String.trim(text)

  defp extract_text(other, caller) do
    raise CompileError,
      file: caller.file,
      line: caller.line,
      description:
        "Expected a string literal prompt in noul block, got: #{Macro.to_string(other)}"
  end

  defp parse_clause_block(block, explicit_inst, caller) when is_list(block) do
    pairs =
      Enum.map(block, fn
        {:->, _, [[{:__aliases__, _, parts}], desc]}
        when is_list(parts) and is_binary(desc) ->
          key_str = Enum.map_join(parts, ".", &Atom.to_string/1)
          {normalize_key_atom!(key_str, caller), String.trim(desc)}

        {:->, _, [[{key_atom, _, ctx}], desc]}
        when is_atom(key_atom) and is_atom(ctx) and is_binary(desc) ->
          {key_atom, String.trim(desc)}

        {:->, _, [[key_atom], desc]}
        when is_atom(key_atom) and is_binary(desc) ->
          {key_atom, String.trim(desc)}

        {:->, _, [[key_str], desc]}
        when is_binary(key_str) and is_binary(desc) ->
          {normalize_key_atom!(key_str, caller), String.trim(desc)}

        other ->
          raise CompileError,
            file: caller.file,
            line: caller.line,
            description:
              "Expected `option_name -> \"description\"` clause, got: #{Macro.to_string(other)}"
      end)

    inst =
      case explicit_inst do
        nil -> nil
        str when is_binary(str) -> String.trim(str)
        other -> other
      end

    {inst, pairs}
  end

  defp parse_clause_block(other, _explicit_inst, caller) do
    raise CompileError,
      file: caller.file,
      line: caller.line,
      description:
        "Expected `option_name -> \"description\"` stab clauses in `do` block, got: #{Macro.to_string(other)}"
  end

  defp fetch_dual_key(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, val} -> {:ok, val}
      :error -> find_by_string_key(map, to_string(key))
    end
  end

  defp find_by_string_key(map, target_str) do
    case Enum.find(map, fn
           {k, _v} when (is_atom(k) and not is_nil(k)) or is_binary(k) ->
             to_string(k) == target_str

           _ ->
             false
         end) do
      {_k, v} -> {:ok, v}
      nil -> :error
    end
  end

  defp merge_compiled_contracts!(env) do
    contracts =
      env.module
      |> Module.get_attribute(:jev_contracts)
      |> Enum.reverse()
      |> Map.new()

    aliases =
      env.module
      |> Module.get_attribute(:jev_aliases)
      |> Enum.reverse()

    Enum.reduce(aliases, contracts, fn {alias_k, target_k, line}, acc ->
      cond do
        Map.has_key?(acc, alias_k) ->
          raise CompileError,
            file: env.file,
            line: line,
            description:
              "defalias #{inspect(alias_k)} conflicts with an existing contract or alias in #{inspect(env.module)}"

        not Map.has_key?(contracts, target_k) ->
          raise CompileError,
            file: env.file,
            line: line,
            description:
              "defalias #{inspect(alias_k)} references unknown contract #{inspect(target_k)}"

        true ->
          Map.put(acc, alias_k, Map.fetch!(contracts, target_k))
      end
    end)
  end
end
