# Engine contract — `Citri::OpenAI`

Single source of truth for what an engine backend implements and what the
core guarantees. Evolves with `lib/citri/open_ai.rb`; bump when the Timings
API changes. Backends: grep this file when porting or adding an engine.

## What the engine provides

An engine `include`s `Citri::OpenAI` and implements:

| Member | Purpose |
|--------|---------|
| `model_id`, `context_size`, `default_seed`, `max_output_tokens` | advertised model fields |
| `properties` | extra fields for `GET /props` (e.g. `{modalities: {vision: false}}`) |
| `prepare(request)` | validate + tokenize the prompt; return a prepared value (`prompt_tokens`, `request`) |
| `complete(prepared, request, limit, timings)` | run generation; return `[finish_reason, cached_tokens]` |
| `close` | release resources |

Everything else — routing, JSON/SSE framing, error sanitization, `/metrics`,
`/metrics/prometheus`, `/monitor`, `/health`, `/props` — is provided by the
core. Engines never implement or touch those routes.

## Timings lifecycle (the part backends must honor)

Inside `complete`, call the `Timings` methods in this order:

1. `start_prompt(prompt_tokens, cached_tokens)` — prompt size and cache hit.
2. `advance_prompt(n)` — repeatedly during prefill; the sum must equal `prompt_tokens`.
3. `finish_prompt()` — end of prefill, start of decode.
4. `record_token` (or `record_token(:phase)`) — once per generated token. The optional
   phase argument is a back-compat extension; plain engines keep calling it with no argument.
5. `record_drafts(proposed, accepted)` — **only if a speculative drafter is active**, exactly
   once per decode call, after the decode result is known. Do not call it when drafts are
   disabled — the counters stay 0. Semantics (from `MuseDFlash.decode`):
   - `proposed`: drafts surviving the confidence cutoff.
   - `accepted`: accepted drafts, excluding correction/bonus tokens and the initial anchor.
6. Write output through `Output#write` / `Output#finish` (`catch(:stop)` for stop sequences).

Engines that raise from `complete` need no cleanup: the core records
`finish: "error"`, sanitizes the message (generated output stripped, truncated to
200 chars) and re-raises nothing. Never build error text that contains model output
outside the `response_text` variable the core knows about.

## `/metrics` JSON shape (consumed by the monitor page)

```json
{
  "engine": {"model": "...", "max_context": 0, "images": false},
  "live": {"state": "idle|prefill|decode|...", "busy": false, "tok_s": 0.0, "...": 0},
  "requests": [...], "requests_kept": 0,
  "totals": {"created": 0, "...": 0},
  "time": 0.0,
  "stats": {...}, "finish_counts": {"stop": 0, "error": 0, "disconnect": 0, "rejected": 0}
}
```

The `engine` envelope is mandatory — the monitor page reads
`engine.model` and `engine.max_context`.

Each entry in `requests` carries `cache_session` (integer or null): the PromptCache
slot the request used, so keyless requests (no key, no conversation id) stay
traceable in /monitor. Engines do not set it — the core records it from the
`Timings#cache_session` that `PromptCache#generate` fills; null when the engine
never reports one.

## Checklist for a new or ported backend

1. `include Citri::OpenAI`; implement the members above.
2. In the decode path that uses a drafter: capture the draft counts from the
   drafter's decode return and call `timings&.record_drafts(proposed, accepted)`
   once (see `citri-museglimmer15-rx7900xtx` `muse_prompt_cache.rb` for the reference).
3. Verify with the core suite (`rake test`) plus the engine's own tests; the
   metrics tests are engine-agnostic and must stay green unchanged.
