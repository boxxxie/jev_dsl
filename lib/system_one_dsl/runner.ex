defmodule SystemOneDSL.Runner do
  @moduledoc """
  Runtime evaluation, bounded concurrent batch execution, two-tier (L1 + L2) cache
  orchestration, and deterministic test stubbing for `SystemOneDSL` contract modules backed by
  `ReqLLM.Evaluation`.

  ## Telemetry Events

  `SystemOneDSL.Runner` emits `:telemetry.span/3` events:
  * `[:system_one_dsl, :evaluate, :start | :stop | :exception]`
  * `[:system_one_dsl, :evaluate_many, :start | :stop | :exception]`
  """

  alias SystemOneDSL.{Cache, Error, Prepared}

  @default_model "typesafe:jev-latest"
  @default_max_concurrency 10
  @default_task_timeout 35_000

  @req_llm_eval_opts [
    :api_key,
    :base_url,
    :evaluate_path,
    :receive_timeout,
    :total_timeout,
    :max_retries,
    :answer_validation,
    :provider_options,
    :req_http_options,
    :fixture,
    :telemetry
  ]

  @doc """
  Computes the deterministic SHA-256 cache key (`"jev_<sha256>"`) using the contract
  module's merged options (`use SystemOneDSL` + `otp_app` config + call overrides).
  """
  @spec cache_key(module(), atom() | String.t(), term(), keyword()) :: String.t()
  def cache_key(contract_mod, contract_key, state, opts \\ []) do
    merged = merge_module_opts(contract_mod, opts)
    Cache.key(state, contract_mod.prepared(contract_key), merged)
  end

  @doc """
  Returns `true` if the contract module can execute evaluations — either via an injected
  1-arity test function (`:eval_fn` or `:eval_fn_key`), a configured API key, a test plug
  in `:req_http_options`, or an enabled Tier-2 cache (`:tier2_cache`).
  """
  @spec available?(module(), keyword(), atom()) :: boolean()
  def available?(contract_mod, opts \\ [], eval_fn_key \\ :eval_fn) do
    merged = merge_module_opts(contract_mod, opts)

    has_eval_fn?(merged, eval_fn_key) or
      has_api_key?(merged) or
      has_http_plug?(merged) or
      (Keyword.get(merged, :use_tier2_cache, true) and has_tier2_cache?(merged))
  end

  @doc """
  Evaluates a single `state` map against `contract_key` defined in `contract_mod`.
  """
  @spec evaluate(module(), atom() | String.t(), map(), keyword()) ::
          {:ok, ReqLLM.Response.t() | map()} | {:error, term()}
  def evaluate(contract_mod, contract_key, state, opts \\ []) when is_map(state) do
    meta = %{module: contract_mod, contract: contract_key}

    :telemetry.span([:system_one_dsl, :evaluate], meta, fn ->
      result = do_evaluate(contract_mod, contract_key, state, opts)
      status = if match?({:ok, _}, result), do: :ok, else: :error
      {result, Map.put(meta, :status, status)}
    end)
  end

  @doc """
  Evaluates a single `state` map against `contract_key` or raises `SystemOneDSL.Error`.
  """
  @spec evaluate!(module(), atom() | String.t(), map(), keyword()) ::
          ReqLLM.Response.t() | map()
  def evaluate!(contract_mod, contract_key, state, opts \\ []) when is_map(state) do
    case evaluate(contract_mod, contract_key, state, opts) do
      {:ok, response} -> response
      {:error, reason} -> raise Error.from_reason(reason, contract_key)
    end
  end

  @doc """
  Evaluates a list of `states` concurrently against `contract_key` using bounded
  `Task.async_stream/3` (`:max_concurrency` default `10`, `ordered: true`).
  Resolves L1 and L2 cache hits first and only dispatches uncached misses over the network.
  """
  @spec evaluate_many(module(), atom() | String.t(), [map()], keyword()) ::
          [{:ok, ReqLLM.Response.t() | map()} | {:error, term()}]
  def evaluate_many(contract_mod, contract_key, states, opts \\ [])
  def evaluate_many(_contract_mod, _contract_key, [], _opts), do: []

  def evaluate_many(contract_mod, contract_key, states, opts) when is_list(states) do
    meta = %{module: contract_mod, contract: contract_key, count: length(states)}

    :telemetry.span([:system_one_dsl, :evaluate_many], meta, fn ->
      results = do_evaluate_many(contract_mod, contract_key, states, opts)
      {results, meta}
    end)
  end

  @doc """
  Builds the strict `ReqLLM.Evaluation` keyword option list from `SystemOneDSL` merged options.
  """
  @spec build_req_llm_options(keyword()) :: keyword()
  def build_req_llm_options(opts) when is_list(opts) do
    opts
    |> translate_timeout_opt()
    |> translate_retry_opt()
    |> translate_evaluate_path_opt()
    |> maybe_attach_cache_bypass_header()
    |> maybe_attach_resolved_api_key()
    |> Keyword.take(@req_llm_eval_opts)
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
  end

  @doc """
  Resolves the trimmed API key from `opts`, application config, or environment.
  """
  @spec api_key(keyword()) :: String.t()
  def api_key(opts \\ []) do
    otp_app = Keyword.get(opts, :otp_app)
    provider = provider_for_model(resolve_model(opts))

    {opt_keys, app_fallbacks, env_keys} = provider_key_sources(provider, otp_app)

    raw =
      resolve_key_candidates(
        opts,
        opt_keys,
        app_fallbacks ++ Enum.map(env_keys, fn env -> fn -> System.get_env(env) end end)
      )

    resolve_secret(raw) || ""
  end

  defp provider_for_model(model) do
    spec =
      case model do
        bin when is_binary(bin) -> bin
        {provider, _id} -> "#{provider}:"
        {provider, _id, _opts} -> "#{provider}:"
        _ -> @default_model
      end

    case String.split(spec, ":", parts: 2) do
      [provider, _] -> provider
      _ -> "typesafe"
    end
  end

  defp provider_key_sources("typesafe", otp_app) do
    {
      [:api_key, :typesafe_api_key],
      [
        fn -> otp_app && Application.get_env(otp_app, :typesafe_api_key) end,
        fn -> otp_app && Application.get_env(otp_app, :api_key) end,
        fn -> Application.get_env(:req_llm, :typesafe_api_key) end,
        fn -> Application.get_env(:system_one_dsl, :typesafe_api_key) end,
        fn -> Application.get_env(:system_one_dsl, :api_key) end
      ],
      ["TYPESAFE_API_KEY"]
    }
  end

  defp provider_key_sources("google", otp_app) do
    {
      [:api_key, :gemini_api_key],
      [
        fn -> otp_app && Application.get_env(otp_app, :gemini_api_key) end,
        fn -> Application.get_env(:req_llm, :google_api_key) end,
        fn -> Application.get_env(:system_one_dsl, :gemini_api_key) end
      ],
      ["GEMINI_API_KEY", "GOOGLE_API_KEY"]
    }
  end

  defp provider_key_sources("openai", _otp_app) do
    {
      [:api_key],
      [fn -> Application.get_env(:req_llm, :openai_api_key) end],
      ["OPENAI_API_KEY"]
    }
  end

  defp provider_key_sources("openrouter", _otp_app) do
    {
      [:api_key],
      [fn -> Application.get_env(:req_llm, :openrouter_api_key) end],
      ["OPENROUTER_API_KEY"]
    }
  end

  defp provider_key_sources(_other, _otp_app) do
    {[:api_key], [], []}
  end

  @doc """
  Returns `true` if a non-empty API key is available.
  """
  @spec has_api_key?(keyword()) :: boolean()
  def has_api_key?(opts \\ []), do: api_key(opts) != ""

  @doc false
  def resolve_secret(atom) when is_atom(atom), do: nil
  def resolve_secret(str) when is_binary(str), do: String.trim(str)

  def resolve_secret({:system, env_var}) when is_binary(env_var) do
    resolve_secret(System.get_env(env_var))
  end

  def resolve_secret({:system, env_var, default}) when is_binary(env_var) do
    non_blank_secret(System.get_env(env_var)) || resolve_secret(default)
  end

  def resolve_secret(fun) when is_function(fun, 0), do: resolve_secret(fun.())

  def resolve_secret({mod, fun, args}) when is_atom(mod) and is_atom(fun) and is_list(args) do
    apply(mod, fun, args) |> resolve_secret()
  end

  def resolve_secret(other) do
    if String.Chars.impl_for(other) do
      other |> to_string() |> String.trim()
    else
      ""
    end
  end

  defp do_evaluate(contract_mod, contract_key, state, opts) do
    if valid_contract?(contract_mod, contract_key) do
      merged = merge_module_opts(contract_mod, opts)
      run_single_evaluate(contract_mod, contract_key, state, merged)
    else
      {:error, {:unknown_contract, contract_key}}
    end
  rescue
    err in [Error] ->
      {:error, err}

    err ->
      {:error, Error.from_reason(err, contract_key)}
  end

  defp run_single_evaluate(contract_mod, contract_key, state, merged) do
    eval_fn = resolve_eval_fn(merged)

    cond do
      is_function(eval_fn, 1) ->
        eval_state = Keyword.get(merged, :eval_fn_state, state)
        eval_fn.(eval_state)

      can_run_or_tier2?(merged) ->
        dispatch_single(contract_mod, contract_key, state, merged)

      true ->
        {:error, :no_api_key}
    end
  end

  defp do_evaluate_many(contract_mod, contract_key, states, opts) do
    if valid_contract?(contract_mod, contract_key) do
      merged = merge_module_opts(contract_mod, opts)
      run_evaluate_many(contract_mod, contract_key, states, merged)
    else
      Enum.map(states, fn _ -> {:error, {:unknown_contract, contract_key}} end)
    end
  rescue
    err in [Error] ->
      Enum.map(states, fn _ -> {:error, err} end)

    err ->
      wrapped = Error.from_reason(err, contract_key)
      Enum.map(states, fn _ -> {:error, wrapped} end)
  end

  defp run_evaluate_many(contract_mod, contract_key, states, merged) do
    eval_fn = resolve_eval_fn(merged)

    cond do
      is_function(eval_fn, 1) ->
        Enum.map(states, eval_fn)

      can_run_or_tier2?(merged) ->
        dispatch_many(contract_mod, contract_key, states, merged)

      true ->
        Enum.map(states, fn _ -> {:error, :no_api_key} end)
    end
  end

  defp dispatch_single(contract_mod, contract_key, state, opts) do
    prep = contract_mod.prepared(contract_key)

    if Keyword.get(opts, :cache?, true) do
      evaluate_single_cached(contract_key, state, prep, opts)
    else
      evaluate_single_uncached(state, prep, opts)
    end
  end

  defp evaluate_single_uncached(state, %Prepared{questions: questions}, opts) do
    cond do
      Keyword.get(opts, :cache_only, false) ->
        {:error, :cache_miss}

      not can_call_network?(opts) ->
        {:error, :no_api_key}

      true ->
        model = resolve_model(opts)
        req_opts = build_req_llm_options(opts)
        ReqLLM.Evaluation.evaluate(model, state, questions, req_opts)
    end
  end

  defp evaluate_single_cached(contract_key, state, prep, opts) do
    hash_key = Cache.key(state, prep, opts)
    ctx = build_cache_ctx(contract_key, opts)

    case Cache.adapter_get(ctx.l1, hash_key, ctx.l1_opts) do
      {:ok, l1_result} ->
        maybe_backfill_l2(ctx, hash_key, state, l1_result)
        l1_result

      :miss ->
        resolve_l1_miss(ctx, hash_key, state, prep)
    end
  end

  defp resolve_l1_miss(ctx, hash_key, state, prep) do
    case ctx.use_l2? && Cache.adapter_get(ctx.l2, hash_key, ctx.l2_opts) do
      {:ok, l2_result} ->
        Cache.adapter_put(ctx.l1, hash_key, l2_result, ctx.l1_opts)
        l2_result

      _ ->
        evaluate_live_and_persist(ctx, hash_key, state, prep)
    end
  end

  defp evaluate_live_and_persist(ctx, hash_key, state, prep) do
    result = evaluate_single_uncached(state, prep, ctx.opts)

    if match?({:ok, _}, result) do
      Cache.adapter_put(ctx.l1, hash_key, result, ctx.l1_opts)

      if ctx.persist_l2? and Cache.persistable?(result, ctx.opts) do
        Cache.adapter_put_many(
          ctx.l2,
          [{hash_key, ctx.contract_key, state, result}],
          ctx.l2_opts
        )
      end
    end

    result
  end

  defp dispatch_many(contract_mod, contract_key, states, opts) do
    prep = contract_mod.prepared(contract_key)

    if Keyword.get(opts, :cache?, true) do
      evaluate_many_cached(contract_key, states, prep, opts)
    else
      evaluate_many_concurrent(states, prep, opts)
    end
  end

  defp evaluate_many_cached(contract_key, states, prep, opts) do
    ctx = build_cache_ctx(contract_key, opts)
    indexed = Enum.with_index(states)
    keys = Enum.map(indexed, fn {state, _idx} -> Cache.key(state, prep, opts) end)

    l1_hits = Cache.adapter_get_many(ctx.l1, keys, ctx.l1_opts)

    {l1_resolved, l1_misses} =
      indexed
      |> Enum.zip(keys)
      |> Enum.split_with(fn {_item, key} -> Map.has_key?(l1_hits, key) end)

    l1_results =
      Map.new(l1_resolved, fn {{_state, idx}, key} ->
        {idx, Map.fetch!(l1_hits, key)}
      end)

    l2_keys = Enum.map(l1_misses, fn {_item, key} -> key end)
    l2_hits = if ctx.use_l2?, do: Cache.adapter_get_many(ctx.l2, l2_keys, ctx.l2_opts), else: %{}

    {l2_resolved, net_misses} =
      Enum.split_with(l1_misses, fn {_item, key} -> Map.has_key?(l2_hits, key) end)

    l2_results =
      Map.new(l2_resolved, fn {{_state, idx}, key} ->
        res = Map.fetch!(l2_hits, key)
        Cache.adapter_put(ctx.l1, key, res, ctx.l1_opts)
        {idx, res}
      end)

    net_states = Enum.map(net_misses, fn {{state, _idx}, _key} -> state end)
    net_raw_results = evaluate_many_concurrent(net_states, prep, opts)

    {net_results, l2_to_persist} =
      net_misses
      |> Enum.zip(net_raw_results)
      |> Enum.reduce({%{}, []}, &record_net_result(&1, &2, ctx, contract_key))

    if l2_to_persist != [] do
      Cache.adapter_put_many(ctx.l2, Enum.reverse(l2_to_persist), ctx.l2_opts)
    end

    all_results = l1_results |> Map.merge(l2_results) |> Map.merge(net_results)

    0..(length(states) - 1)
    |> Enum.map(&Map.fetch!(all_results, &1))
  end

  defp record_net_result(
         {{{state, idx}, key}, {:ok, _} = res},
         {res_acc, l2_acc},
         ctx,
         contract_key
       ) do
    Cache.adapter_put(ctx.l1, key, res, ctx.l1_opts)

    new_l2 =
      if ctx.persist_l2? and Cache.persistable?(res, ctx.opts) do
        [{key, contract_key, state, res} | l2_acc]
      else
        l2_acc
      end

    {Map.put(res_acc, idx, res), new_l2}
  end

  defp record_net_result({{{_state, idx}, _key}, res}, {res_acc, l2_acc}, _ctx, _contract_key) do
    {Map.put(res_acc, idx, res), l2_acc}
  end

  defp evaluate_many_concurrent([], _prep, _opts), do: []

  defp evaluate_many_concurrent(states, prep, opts) do
    max_concurrency = Keyword.get(opts, :max_concurrency, @default_max_concurrency)

    task_timeout =
      Keyword.get(opts, :attempt_timeout_ms) ||
        Keyword.get(opts, :task_timeout_ms) ||
        Keyword.get(opts, :receive_timeout) ||
        Keyword.get(opts, :timeout_ms) ||
        Keyword.get(opts, :timeout) ||
        @default_task_timeout

    states
    |> Task.async_stream(
      fn state -> evaluate_single_uncached(state, prep, opts) end,
      max_concurrency: max_concurrency,
      timeout: task_timeout,
      ordered: true,
      on_timeout: :kill_task
    )
    |> Enum.map(fn
      {:ok, result} -> result
      {:exit, reason} -> {:error, {:task_exit, reason}}
    end)
  end

  defp build_cache_ctx(contract_key, opts) do
    l1 = normalize_cache_adapter(Keyword.get(opts, :cache, SystemOneDSL.Cache.ETS))
    l2 = normalize_cache_adapter(Keyword.get(opts, :tier2_cache))

    %{
      contract_key: contract_key,
      l1: l1,
      l2: l2,
      use_l2?: Keyword.get(opts, :use_tier2_cache, true) and not is_nil(l2),
      persist_l2?: Keyword.get(opts, :persist_tier2, true) and not is_nil(l2),
      opts: opts,
      l1_opts:
        opts
        |> Keyword.put(:telemetry_tier, :l1)
        |> Keyword.put(:telemetry_contract, contract_key),
      l2_opts:
        opts
        |> Keyword.put(:telemetry_tier, :l2)
        |> Keyword.put(:telemetry_contract, contract_key)
    }
  end

  defp maybe_backfill_l2(%{persist_l2?: false}, _hk, _st, _res), do: :ok

  defp maybe_backfill_l2(ctx, hash_key, state, result) do
    if Cache.persistable?(result, ctx.opts) and
         Cache.adapter_get(ctx.l2, hash_key, ctx.l2_opts) == :miss do
      Cache.adapter_put_many(ctx.l2, [{hash_key, ctx.contract_key, state, result}], ctx.l2_opts)
    end
  end

  defp translate_timeout_opt(opts) do
    case Keyword.get(opts, :receive_timeout) ||
           Keyword.get(opts, :timeout_ms) ||
           Keyword.get(opts, :timeout) do
      ms when is_integer(ms) and ms > 0 -> Keyword.put(opts, :receive_timeout, ms)
      _ -> opts
    end
  end

  defp translate_retry_opt(opts) do
    if Keyword.has_key?(opts, :max_retries) do
      opts
    else
      case Keyword.get(opts, :retry) do
        false -> Keyword.put(opts, :max_retries, 0)
        true -> Keyword.put(opts, :max_retries, 3)
        n when is_integer(n) and n >= 0 -> Keyword.put(opts, :max_retries, n)
        _ -> opts
      end
    end
  end

  defp translate_evaluate_path_opt(opts) do
    case Keyword.get(opts, :evaluate_path) || Keyword.get(opts, :decisions_path) do
      path when is_binary(path) and path != "" -> Keyword.put(opts, :evaluate_path, path)
      _ -> opts
    end
  end

  defp maybe_attach_cache_bypass_header(opts) do
    if Keyword.get(opts, :cached, true) == false do
      http_opts = Keyword.get(opts, :req_http_options, [])
      merged_headers = put_cache_bypass_header(Keyword.get(http_opts, :headers, []))
      Keyword.put(opts, :req_http_options, Keyword.put(http_opts, :headers, merged_headers))
    else
      opts
    end
  end

  defp put_cache_bypass_header(headers) when is_list(headers) do
    [{"x-ai-cache", "bypass"} | reject_header(headers, "x-ai-cache")]
  end

  defp put_cache_bypass_header(headers) when is_map(headers) do
    headers
    |> Enum.reject(fn {k, _v} -> String.downcase(to_string(k)) == "x-ai-cache" end)
    |> Map.new()
    |> Map.put("x-ai-cache", "bypass")
  end

  defp put_cache_bypass_header(_), do: [{"x-ai-cache", "bypass"}]

  defp reject_header(headers, target) do
    Enum.reject(headers, fn
      {k, _v} -> String.downcase(to_string(k)) == target
      _ -> false
    end)
  end

  defp maybe_attach_resolved_api_key(opts) do
    case api_key(opts) do
      "" -> Keyword.delete(opts, :api_key)
      key -> Keyword.put(opts, :api_key, key)
    end
  end

  defp resolve_model(opts) do
    case Keyword.get(opts, :model) do
      val when is_binary(val) ->
        case String.trim(val) do
          "" -> @default_model
          trimmed -> trimmed
        end

      {provider, id} when is_atom(provider) and is_binary(id) ->
        {provider, id}

      {provider, id, model_opts} when is_atom(provider) and is_binary(id) ->
        {provider, id, model_opts}

      _ ->
        @default_model
    end
  end

  defp can_run_or_tier2?(opts) do
    use_tier2? = Keyword.get(opts, :use_tier2_cache, true)
    cache_only? = Keyword.get(opts, :cache_only, false)

    can_call_network?(opts) or cache_only? or (use_tier2? and has_tier2_cache?(opts))
  end

  defp can_call_network?(opts) do
    has_api_key?(opts) or has_http_plug?(opts)
  end

  defp has_http_plug?(opts) do
    case Keyword.get(opts, :req_http_options) do
      http_opts when is_list(http_opts) -> Keyword.has_key?(http_opts, :plug)
      _ -> false
    end
  end

  defp has_eval_fn?(merged, eval_fn_key) do
    configured_key = Keyword.get(merged, :eval_fn_key, :eval_fn)

    Enum.any?([eval_fn_key, configured_key, :eval_fn, :jev_eval_fn], fn key ->
      is_atom(key) and not is_nil(key) and is_function(Keyword.get(merged, key), 1)
    end)
  end

  defp has_tier2_cache?(opts) do
    normalize_cache_adapter(Keyword.get(opts, :tier2_cache)) != nil
  end

  defp normalize_cache_adapter(mod) when is_atom(mod) and not is_boolean(mod), do: mod
  defp normalize_cache_adapter(_), do: nil

  defp valid_contract?(contract_mod, contract_key) do
    Code.ensure_loaded(contract_mod)

    if function_exported?(contract_mod, :has_contract?, 1) do
      contract_mod.has_contract?(contract_key)
    else
      true
    end
  end

  defp resolve_eval_fn(opts) do
    eval_fn_key = Keyword.get(opts, :eval_fn_key, :eval_fn)

    Keyword.get(opts, eval_fn_key) || Keyword.get(opts, :eval_fn) ||
      Keyword.get(opts, :jev_eval_fn)
  end

  defp merge_module_opts(contract_mod, opts) do
    Code.ensure_loaded(contract_mod)

    base_opts =
      if function_exported?(contract_mod, :__system_one_dsl_opts__, 0) do
        contract_mod.__system_one_dsl_opts__()
      else
        []
      end

    otp_app = Keyword.get(opts, :otp_app) || Keyword.get(base_opts, :otp_app)

    app_mod_opts =
      case otp_app && Application.get_env(otp_app, contract_mod) do
        kw when is_list(kw) -> kw
        _ -> []
      end

    base_opts
    |> merge_opts_layer(app_mod_opts)
    |> merge_opts_layer(opts)
  end

  defp merge_opts_layer(lower_opts, higher_opts) do
    lower_opts
    |> maybe_drop_shadowed_api_keys(higher_opts)
    |> Keyword.merge(higher_opts)
  end

  defp maybe_drop_shadowed_api_keys(lower_opts, higher_opts) do
    has_override? = fn key ->
      non_blank_secret(Keyword.get(higher_opts, key)) != nil or
        explicit_blank_opt?(higher_opts, [key])
    end

    lower_opts
    |> then(fn kw ->
      if has_override?.(:api_key) do
        Keyword.delete(kw, :typesafe_api_key)
      else
        kw
      end
    end)
    |> then(fn kw ->
      if has_override?.(:typesafe_api_key) do
        Keyword.delete(kw, :api_key)
      else
        kw
      end
    end)
  end

  defp resolve_key_candidates(opts, opt_keys, fallback_funs) do
    opt_val = Enum.find_value(opt_keys, &non_blank_secret(Keyword.get(opts, &1)))

    cond do
      is_binary(opt_val) ->
        opt_val

      explicit_blank_opt?(opts, opt_keys) ->
        ""

      true ->
        Enum.find_value(fallback_funs, fn fun -> non_blank_secret(fun.()) end)
    end
  end

  defp explicit_blank_opt?(opts, keys) do
    Enum.any?(keys, fn key ->
      case Keyword.fetch(opts, key) do
        {:ok, false} -> true
        {:ok, bin} when is_binary(bin) -> String.trim(bin) == ""
        _ -> false
      end
    end)
  end

  defp non_blank_secret(raw) do
    case resolve_secret(raw) do
      val when is_binary(val) and val != "" -> val
      _ -> nil
    end
  end
end
