# SystemOneDSL Usage Rules

- Use `use SystemOneDSL, otp_app: :my_app, cache: SystemOneDSL.Cache.ETS` to define compile-time verified `%SystemOneDSL.Prepared{}` decision contracts (`defnoul`, `defchoice`, `defscore`, `defcontract`, `defjev`, `defalias`).
- Evaluations execute through `ReqLLM.Evaluation.evaluate/4` (default model `"typesafe:jev-latest"`), returning `{:ok, %ReqLLM.Response{object: %{...}}}` with string-keyed answers.
- Use `SystemOneDSL.fetch_answer/2`, `SystemOneDSL.fetch_answer!/2`, `SystemOneDSL.choice?/2`, and `SystemOneDSL.probability/2` to inspect `%ReqLLM.Response{object: ...}` (or plain map test doubles) interchangeably with atom or string keys.
- Override models per module or per call via standard `ReqLLM` model specs (e.g. `"typesafe:jev-latest"`, `"google:gemini-decision-1"`, `"openai:gpt-6-luna"`). Cache keys (`SystemOneDSL.Cache.identity/3`) include the resolved model spec to prevent cross-model collisions.
- Never pass legacy `backend:`, `decisions_mode:`, or `auth_mode:` options; use `:model`, `:evaluate_path`, and `:provider_options` instead.
- For offline unit tests, pass `eval_fn: fn state -> {:ok, %{answers: ...}} end` or `req_http_options: [plug: {Req.Test, MyStub}]`.
