defmodule SystemOneDSLTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Error.API.Response, as: APIResponseError
  alias ReqLLM.Error.Invalid.Parameter, as: InvalidParameterError
  alias SystemOneDSL.{Cache, Error, Prepared, Runner}
  alias SystemOneDSL.Cache.ETS

  defmodule SampleContracts do
    use SystemOneDSL,
      cache: SystemOneDSL.Cache.ETS,
      min_confidence: 0.65

    defnoul :is_spam do
      "Does this message contain unsolicited promotional spam?"
    end

    defchoice :sentiment, ask: "Classify the overall tone of the message." do
      positive -> "Constructive, appreciative, or favorable tone."
      neutral -> "Factual or informational without strong emotion."
      negative -> "Critical, frustrated, or dissatisfied tone."
    end

    defscore :completeness, ask: "Rate how complete the submission is." do
      incomplete -> "Missing required fields."
      partial -> "Core fields are present."
      complete -> "All fields are populated."
    end

    defcontract :ticket_triage do
      noul :requires_escalation do
        "Does this issue require immediate engineering escalation?"
      end

      choice :priority, ask: "Select priority." do
        urgent -> "Production outage."
        normal -> "Standard bug report."
      end
    end

    defalias :legacy_spam, :is_spam
  end

  defmodule MemoryL2Cache do
    @behaviour SystemOneDSL.Cache

    def start_link, do: Agent.start_link(fn -> %{} end, name: __MODULE__)

    def clear do
      if Process.whereis(__MODULE__), do: Agent.update(__MODULE__, fn _ -> %{} end)
    end

    @impl true
    def get(key, _opts) do
      case Agent.get(__MODULE__, &Map.fetch(&1, key)) do
        {:ok, val} -> {:ok, val}
        :error -> :miss
      end
    end

    @impl true
    def put(key, val, _opts) do
      Agent.update(__MODULE__, &Map.put(&1, key, val))
      :ok
    end
  end

  setup do
    ETS.clear()
    start_supervised!(%{id: MemoryL2Cache, start: {MemoryL2Cache, :start_link, []}})
    :ok
  end

  describe "compile-time Prepared contracts & DSL macros" do
    test "normalizes :noul to :boolean, :choice, :score and computes deterministic SHA-256 fingerprint" do
      prep_noul = SampleContracts.prepared(:is_spam)

      assert %Prepared{
               questions: %{is_spam: %{type: :boolean, instructions: inst}},
               fingerprint: fp
             } = prep_noul

      assert inst =~ "unsolicited promotional spam"
      assert byte_size(fp) == 64

      prep_choice = SampleContracts.prepared(:sentiment)

      assert %{
               sentiment: %{
                 type: :choice,
                 criteria: %{"positive" => _, "neutral" => _, "negative" => _}
               }
             } = prep_choice.questions

      prep_score = SampleContracts.prepared(:completeness)
      assert %{completeness: %{type: :score, criteria: score_levels}} = prep_score.questions
      assert is_list(score_levels)
      assert length(score_levels) == 3
      assert Enum.at(score_levels, 0) =~ "incomplete"
      assert Enum.at(score_levels, 2) =~ "complete"

      {:ok, bool_prep} =
        Prepared.prepare([
          %SystemOneDSL.Question{
            name: :flag,
            type: :noul,
            instructions: "Flag?",
            criteria: [{true, "Yes"}, {false, "No"}]
          }
        ])

      assert %{
               flag: %{
                 type: :boolean,
                 criteria: %{"true_description" => "Yes", "false_description" => "No"}
               }
             } =
               bool_prep.questions

      prep_multi = SampleContracts.prepared(:ticket_triage)
      assert Map.has_key?(prep_multi.questions, :requires_escalation)
      assert Map.has_key?(prep_multi.questions, :priority)

      assert SampleContracts.has_contract?(:legacy_spam)
      assert SampleContracts.prepared(:legacy_spam) == prep_noul
      assert {:ok, ^fp} = SampleContracts.contract_fingerprint("is_spam")
    end

    test "exports deterministic CUE schema" do
      cue = SampleContracts.__export_cue__()
      assert cue =~ "is_spam:"
      assert cue =~ "sentiment:"
      assert cue =~ "ticket_triage:"
    end
  end

  describe "SystemOneDSL.Cache model-aware identity and ReqLLM.Response cacheability" do
    test "prevents cross-model cache key collisions" do
      prep = SampleContracts.prepared(:is_spam)
      state = %{text: "Buy now!"}

      k_default = Cache.key(state, prep)
      k_typesafe = Cache.key(state, prep, model: "typesafe:jev-latest")
      k_google = Cache.key(state, prep, model: "google:gemini-decision-1")

      assert k_default == k_typesafe
      assert k_typesafe != k_google
      assert String.starts_with?(k_default, "jev_")
    end

    test "supports %ReqLLM.Response{object: ...} in persistable?/2, cacheable?/2, and resolve_ttl/2" do
      high_conf = %ReqLLM.Response{
        id: "eval-1",
        model: "jev-latest",
        context: ReqLLM.Context.new(),
        object: %{
          "sentiment" => %{
            "type" => "choice",
            "choice" => "positive",
            "probabilities" => %{"positive" => 0.92, "negative" => 0.08}
          }
        }
      }

      low_conf = %ReqLLM.Response{
        id: "eval-2",
        model: "jev-latest",
        context: ReqLLM.Context.new(),
        object: %{
          "sentiment" => %{
            "type" => "choice",
            "choice" => "positive",
            "probabilities" => %{"positive" => 0.51, "negative" => 0.49}
          }
        }
      }

      assert Cache.persistable?({:ok, high_conf}, [])
      assert Cache.cacheable?({:ok, high_conf}, [])
      assert {:ok, 604_800} = Cache.resolve_ttl({:ok, high_conf}, [])

      assert Cache.persistable?({:ok, low_conf}, [])
      refute Cache.cacheable?({:ok, low_conf}, [])
      assert {:ok, 300} = Cache.resolve_ttl({:ok, low_conf}, [])
      assert :skip = Cache.resolve_ttl({:error, :timeout}, [])

      refusal = %ReqLLM.Response{
        id: "eval-refusal",
        model: "gpt-6-luna",
        context: ReqLLM.Context.new(),
        object: %{"sentiment" => %{"type" => "refusal"}}
      }

      refute Cache.cacheable?({:ok, refusal}, [])
      refute Cache.persistable?({:ok, refusal}, [])
      assert :skip = Cache.resolve_ttl({:ok, refusal}, [])
    end

    test "api_key/1 isolates provider keys and never leaks typesafe_api_key to Google/OpenAI" do
      saved =
        Map.new(["GEMINI_API_KEY", "GOOGLE_API_KEY", "OPENAI_API_KEY"], fn k ->
          {k, System.get_env(k)}
        end)

      on_exit(fn ->
        Enum.each(saved, fn
          {k, nil} -> System.delete_env(k)
          {k, v} -> System.put_env(k, v)
        end)
      end)

      Enum.each(Map.keys(saved), &System.delete_env/1)

      assert Runner.api_key(typesafe_api_key: "ts-only", model: "typesafe:jev-latest") ==
               "ts-only"

      assert Runner.api_key(typesafe_api_key: "ts-only", model: "google:gemini-decision-1") == ""
      assert Runner.api_key(typesafe_api_key: "ts-only", model: "openai:gpt-6-luna") == ""

      assert Runner.api_key(api_key: "explicit-google", model: "google:gemini-decision-1") ==
               "explicit-google"
    end

    test "build_req_llm_options merges map headers case-insensitively for x-ai-cache" do
      built =
        Runner.build_req_llm_options(
          cached: false,
          req_http_options: [headers: %{"X-AI-Cache" => "use", "x-other" => "1"}]
        )

      assert built[:req_http_options][:headers] == %{"x-ai-cache" => "bypass", "x-other" => "1"}
    end
  end

  describe "SystemOneDSL.Runner with Req.Test and strict option whitelisting" do
    test "build_req_llm_options translates legacy keys, merges x-ai-cache bypass, and strips unknown keys" do
      opts = [
        api_key: "ts-test-key",
        timeout_ms: 12_000,
        retry: 2,
        decisions_path: "/v1/custom",
        cached: false,
        cache?: true,
        skip_ai: false,
        req_http_options: [headers: [{"x-custom", "1"}]]
      ]

      built = Runner.build_req_llm_options(opts)
      assert built[:api_key] == "ts-test-key"
      assert built[:receive_timeout] == 12_000
      assert built[:max_retries] == 2
      assert built[:evaluate_path] == "/v1/custom"
      refute Keyword.has_key?(built, :timeout_ms)
      refute Keyword.has_key?(built, :retry)
      refute Keyword.has_key?(built, :cached)
      refute Keyword.has_key?(built, :cache?)
      refute Keyword.has_key?(built, :skip_ai)

      headers = built[:req_http_options][:headers]
      assert {"x-ai-cache", "bypass"} in headers
      assert {"x-custom", "1"} in headers
    end

    test "evaluate/3 and evaluate!/3 execute against ReqLLM.Evaluation with Req.Test stub and L1/L2 caching" do
      parent = self()

      Req.Test.stub(SystemOneDSL.TypeSafeStub, fn conn ->
        send(parent, {:req_hit, conn.request_path, Plug.Conn.get_req_header(conn, "x-ai-cache")})

        Req.Test.json(conn, %{
          "id" => "eval-123",
          "model" => "jev-latest",
          "answers" => %{
            "sentiment" => %{
              "type" => "choice",
              "choice" => "positive",
              "confidence" => 0.95,
              "probabilities" => %{"positive" => 0.95, "neutral" => 0.03, "negative" => 0.02}
            }
          },
          "usage" => %{"input_tokens" => 10, "output_tokens" => 5, "total_tokens" => 15}
        })
      end)

      opts = [
        api_key: "ts-test-key",
        tier2_cache: MemoryL2Cache,
        cached: false,
        req_http_options: [plug: {Req.Test, SystemOneDSL.TypeSafeStub}]
      ]

      assert {:ok, %ReqLLM.Response{} = resp} =
               SampleContracts.evaluate(:sentiment, %{text: "Awesome!"}, opts)

      assert_receive {:req_hit, "/v1/systemone", ["bypass"]}
      assert {:ok, ans} = SystemOneDSL.fetch_answer(resp, :sentiment)
      assert SystemOneDSL.choice?(ans, :positive)
      assert {:ok, 0.95} = SystemOneDSL.probability(ans, :positive)

      # Second call hits L1 cache (no network request)
      assert {:ok, ^resp} = SampleContracts.evaluate(:sentiment, %{text: "Awesome!"}, opts)
      refute_receive {:req_hit, _, _}

      # Clear L1 -> hits L2 cache (no network request)
      ETS.clear()
      assert {:ok, ^resp} = SampleContracts.evaluate(:sentiment, %{text: "Awesome!"}, opts)
      refute_receive {:req_hit, _, _}
    end

    test "evaluate_many/3 preserves ordering and handles errors concurrently" do
      Req.Test.stub(SystemOneDSL.BatchStub, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        idx = body["state"]["idx"]

        if idx == 2 do
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(500, Jason.encode!(%{"error" => "boom"}))
        else
          Req.Test.json(conn, %{
            "id" => "eval-#{idx}",
            "model" => "jev-latest",
            "answers" => %{"is_spam" => %{"type" => "noul", "noul" => 0.9}},
            "usage" => %{"input_tokens" => 5, "output_tokens" => 2, "total_tokens" => 7}
          })
        end
      end)

      opts = [
        api_key: "ts-test-key",
        retry: 0,
        max_concurrency: 3,
        req_http_options: [plug: {Req.Test, SystemOneDSL.BatchStub}]
      ]

      results = SampleContracts.evaluate_many(:is_spam, [%{idx: 1}, %{idx: 2}, %{idx: 3}], opts)

      assert [
               {:ok, %ReqLLM.Response{id: "eval-1"}},
               {:error, _},
               {:ok, %ReqLLM.Response{id: "eval-3"}}
             ] = results
    end

    test "supports :eval_fn stubs and :telemetry spans" do
      parent = self()
      handler_id = "jev-dsl-test-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:system_one_dsl, :evaluate, :stop],
        fn event, _meas, meta, _cfg -> send(parent, {:telemetry, event, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      resp =
        SampleContracts.evaluate!(:is_spam, %{text: "hello"},
          eval_fn: fn _state -> {:ok, %{answers: %{is_spam: %{probability: 0.1}}}} end
        )

      assert {:ok, %{probability: 0.1}} = SystemOneDSL.fetch_answer(resp, :is_spam)

      assert_receive {:telemetry, [:system_one_dsl, :evaluate, :stop],
                      %{contract: :is_spam, status: :ok}}
    end
  end

  describe "SystemOneDSL.Error.from_reason/2" do
    test "maps ReqLLM errors and standard reasons cleanly" do
      param_err = InvalidParameterError.exception(parameter: "bad opt")

      assert %Error{type: :invalid_options, contract: :is_spam} =
               Error.from_reason(param_err, :is_spam)

      api_err =
        APIResponseError.exception(
          reason: "upstream 500",
          status: 500,
          response_body: %{}
        )

      assert %Error{type: :provider_error, contract: :is_spam} =
               Error.from_reason(api_err, :is_spam)

      assert %Error{type: :no_api_key} = Error.from_reason(:no_api_key, :is_spam)
      assert %Error{type: :cache_miss} = Error.from_reason(:cache_miss, :is_spam)
    end
  end
end
