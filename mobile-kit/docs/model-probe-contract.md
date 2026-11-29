# Model probe contract

Every app on this platform calls hosted models, and every app has been bitten
by the same failure: a model id is retired, every gate stays green, and the
first symptom is a user's request failing. The probe exists to turn that into a
boot event.

This is a **contract, not a library**. Three implementations exist today
(Lodestar, PiMath, Poster It) and they differ legitimately: Lodestar and PiMath
probe one chat model through litellm, while Poster It calls two endpoint
families for three roles (title, vision, speech). A shared 300-line probe would
have to abstract over payload shape, endpoint family, and role count - which
moves the complexity into an interface instead of removing it.

So: same rules, own code. Anything that cannot follow all five rules does not
belong in the probe.

## The five rules

### 1. Only a dead model triggers failover

- A `404`, or an explicit model-not-found message, means the id is retired.
  Another model is the right answer.
- A `429`, a timeout, an auth error or a `5xx` says **nothing** about the model
  id. Keep the configured model and log it.

Failing over on noise is the bug this rule exists to prevent. A single rate
limit must not quietly move every request to a different provider and cache that
decision for the process lifetime, because then a real incident is invisible.
An implementer that cannot tell the two apart has not implemented the contract.

### 2. Cache the decision for the process lifetime

The probe is live I/O. Run it once at boot, remember the model that answered,
and have the request path read the cached value. The request path must never
probe: a slow probe inside a user's turn is worse than a dead model.

### 3. Probe the endpoint production actually calls

This is easy to get wrong and produces confidence that means nothing. Poster It
learned it the hard way: `qwen3.8-max` answered on the OpenAI-compatible route
while the vision review reached the same model through DashScope's
multimodal-generation API. Probing the first surface proved nothing about the
second.

If a role has its own endpoint or payload shape, it has its own probe.

### 4. Roles resolve independently

An app with more than one model role must not share one resolved model. Poster
It has three (title, vision, speech); healing one says nothing about the others.
Poster It also skips a role whose feature is switched off, because probing a
paid feature nobody enabled spends money for no signal.

### 5. The probe never blocks boot

A dead model is a loud configuration fact, not a reason to refuse to start. Log
the dead id, the fallback that answered, and the env var to change. Wrap the
whole probe so a crash inside it cannot stop the process. Tests and e2e set the
opt-out env var (`MODEL_PROBE=0` in Poster It, `LLM_PROBE=0` in Lodestar) so a
unit run never makes a network call.

## For background work only

A non-interactive role may apply a weaker rule: it may also step over a `429`,
because a generated session title is not worth waiting for a rate-limit window
to reopen. This must be opt-in per call, never the default, and never applied to
anything a user is waiting on.

## What a conforming failure looks like

```
WARNING model_probe title qwen-vl-plus is gone (HTTP 404 model_not_found)
WARNING model_probe title failing over to qwen-flash
        - update SESSION_TITLE_MODEL to silence
```

A rate limit instead:

```
WARNING model_probe title did not answer (HTTP 429 limit_requests); keeping it
```

No failover line, no cached switch.

## History

- DashScope retired `qwen3-max` in 2026-10; Lodestar stayed green until a chat
  died mid-turn with "Model not exist", which is what produced this contract.
- PiMath's first implementation treated every exception as a dead model. Fixed
  in `f868d26c` with two tests that failed against the old code.
- Poster It's first version hardcoded a fallback list inside its title generator
  and probed the wrong endpoint for vision. Both replaced by per-role resolution.
