# SystemOneDSL

Compile-time Elixir macro DSL, model-aware two-tier content-addressed cache, and execution runner for `ReqLLM.Evaluation` (TypeSafe Jev, Google Gemini Decisions, OpenAI Decisions, OpenRouter Decisions, and Azure Microsoft Decisions).

## Installation

```elixir
def deps do
  [
    {:system_one_dsl, "~> 0.2.0"}
  ]
end
```

## Quick Start

```elixir
defmodule MyApp.TriageContracts do
  use SystemOneDSL,
    otp_app: :my_app,
    cache: SystemOneDSL.Cache.ETS

  defnoul :is_spam do
    "Does this message contain unsolicited promotional spam?"
  end

  defchoice :sentiment, ask: "Classify the overall tone of the message." do
    positive -> "Constructive, appreciative, or favorable tone."
    neutral -> "Factual or informational without strong emotion."
    negative -> "Critical, frustrated, or dissatisfied tone."
  end

  defscore :completeness, ask: "Rate how complete the submission is." do
    incomplete -> "Missing required identity or contact fields."
    partial -> "Core fields are present but optional context is missing."
    complete -> "All identity, contact, and biographical fields are populated."
  end

  defcontract :ticket_triage do
    noul :requires_escalation do
      "Does this issue require immediate engineering escalation?"
    end

    choice :priority, ask: "Select the appropriate response priority." do
      urgent -> "Production outage or security incident."
      normal -> "Standard bug report or feature question."
    end
  end

  defalias :legacy_spam, :is_spam
end
```

## Evaluating Contracts

```elixir
{:ok, %ReqLLM.Response{} = resp} =
  MyApp.TriageContracts.evaluate(:sentiment, %{text: "Great work!"})

{:ok, ans} = SystemOneDSL.fetch_answer(resp, :sentiment)
SystemOneDSL.choice?(ans, :positive)
SystemOneDSL.probability(ans, :positive)

# Switch providers/models per call without cache collisions
{:ok, resp} =
  MyApp.TriageContracts.evaluate(:is_spam, %{text: "Buy now!"},
    model: "google:gemini-decision-1"
  )
```
