#!/usr/bin/env python3
"""Assertions for the litellm_hooks deployment-adapter contract.

Run inside the pinned LiteLLM image by fixtures/lab.sh. Proves, against the
real litellm_hooks.py and fake backends:

1. per-attempt adaptation: the primary MiMo attempt gets a softened
   tool_choice and the primary clamp while the fallback Step attempt receives
   the client's original forced tool_choice and its own clamp -- for chat,
   streaming chat, and the Responses API;
2. a Moira refuse reaches the client as 429 with Retry-After;
3. a no-op (original request untouched) when model_info lacks the keys
   or is absent;
4. every adaptation is visible in the proxy log at INFO with the deployment
   name and what changed (no prompt content);
6. when /decide times out or errors, nothing reaches a capped provider
   (claude/, chatgpt/) by reused route, static alias or caller fallback, and no
   earlier request's lease is released;
5. parallel tool calls bridged from a Responses backend that sends arguments
   only on function_call_arguments.done reach the chat client with their
   arguments, exactly once each.

Exit 0 = all assertions passed; 1 = at least one failed.
"""

import hashlib
import json
import sys
import time
import urllib.error
import urllib.request

PROXY = "http://127.0.0.1:4000"
FAKE = "http://127.0.0.1:9000"
KEY = "sk-contract-test"
KEY_PIN = None

FORCED = {"type": "function", "function": {"name": "submit"}}
TOOLS = [{"type": "function",
          "function": {"name": "submit",
                       "parameters": {"type": "object", "properties": {}}}}]

failures = []


def check(condition, message):
    if condition:
        print(f"  ok: {message}")
    else:
        print(f"  FAIL: {message}")
        failures.append(message)


def post(path, payload, extra_headers=None):
    headers = {"Content-Type": "application/json", "Authorization": f"Bearer {KEY}"}
    if extra_headers:
        headers.update(extra_headers)
    request = urllib.request.Request(
        PROXY + path,
        data=json.dumps(payload).encode(),
        headers=headers,
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return response.status, headers_of(response), response.read().decode()
    except urllib.error.HTTPError as error:
        return error.code, headers_of(error), error.read().decode()


def headers_of(message):
    return {k.lower(): v for k, v in dict(message.headers).items()}


def fake_post(path):
    request = urllib.request.Request(FAKE + path, data=b"", method="POST")
    urllib.request.urlopen(request, timeout=10).read()


def control(**settings):
    request = urllib.request.Request(FAKE + "/control", data=json.dumps(settings).encode(), method="POST")
    urllib.request.urlopen(request, timeout=10).read()


def backend_calls():
    with urllib.request.urlopen(FAKE + "/requests", timeout=10) as response:
        return json.load(response)


def sent_cap(body):
    for key in ("max_output_tokens", "max_completion_tokens", "max_tokens"):
        if key in body:
            return body[key]
    return None


def forced_name(tool_choice):
    try:
        return tool_choice["function"]["name"]
    except (KeyError, TypeError):
        return None


def legs(mimo_model, step_model, path_suffix):
    calls = [c for c in backend_calls() if c["path"].endswith(path_suffix)]
    mimo = [c["body"] for c in calls if c["body"].get("model") == mimo_model]
    step = [c["body"] for c in calls if c["body"].get("model") == step_model]
    check(bool(mimo), f"{mimo_model}: backend saw at least one attempt")
    check(bool(step), f"{step_model}: fallback saw at least one attempt")
    return mimo, step


def assert_per_attempt(tag, mimo_model, step_model, path_suffix, original_tool_choice):
    mimo, step = legs(mimo_model, step_model, path_suffix)
    for body in mimo:
        check(body.get("tool_choice") == "auto",
              f"{tag} primary ({mimo_model}): tool_choice softened to 'auto'")
        check(sent_cap(body) == 8192,
              f"{tag} primary ({mimo_model}): token cap clamped to 8192, got {sent_cap(body)}")
    for body in step:
        check(body.get("tool_choice") == original_tool_choice,
              f"{tag} fallback ({step_model}): original tool_choice preserved, got {body.get('tool_choice')!r}")
        check(sent_cap(body) == 32768,
              f"{tag} fallback ({step_model}): clamped to its own cap 32768, got {sent_cap(body)}")


def scenario_chat():
    print("chat: forced tool_choice dict + max_tokens over cap, MiMo primary -> Step fallback")
    fake_post("/reset")
    status, _, text = post("/v1/chat/completions", {
        "model": "moira/strong",
        "messages": [{"role": "user", "content": "hi"}],
        "tools": TOOLS,
        "tool_choice": FORCED,
        "max_tokens": 200000,
    })
    check(status == 200, f"chat: request succeeded via fallback, got {status}: {text[:300]}")
    assert_per_attempt("chat", "test-mimo-chat", "test-step-chat",
                       "chat/completions", FORCED)


def scenario_stream():
    print("streaming chat: tool_choice 'required' + max_completion_tokens over cap")
    fake_post("/reset")
    status, headers, body_text = post("/v1/chat/completions", {
        "model": "moira/strong",
        "messages": [{"role": "user", "content": "hi"}],
        "tools": TOOLS,
        "tool_choice": "required",
        "max_completion_tokens": 200000,
        "stream": True,
    })
    check(status == 200, f"stream: request succeeded via fallback, got {status}: {body_text[:300]}")
    check("text/event-stream" in headers.get("content-type", ""),
          f"stream: response is SSE, got {headers.get('content-type')!r}")
    check("[DONE]" in body_text, "stream: response stream completed")
    assert_per_attempt("stream", "test-mimo-stream", "test-step-stream",
                       "chat/completions", "required")


def scenario_responses():
    print("Responses API: forced tool_choice dict + max_output_tokens over cap")
    fake_post("/reset")
    status, _, text = post("/v1/responses", {
        "model": "moira/strong",
        "input": "hi",
        "tools": TOOLS,
        "tool_choice": FORCED,
        "max_output_tokens": 200000,
        # OMP sends client metadata; the deployment's model_info lives in
        # litellm_metadata for Responses calls and must still be found.
        "metadata": {"session_id": "contract-test"},
    })
    check(status == 200, f"responses: request succeeded via fallback, got {status}: {text[:300]}")
    assert_per_attempt("responses", "test-mimo-resp", "test-step-resp",
                       "/responses", FORCED)


def scenario_refuse():
    print("Moira refuse: client sees the 429 with Retry-After")
    fake_post("/reset")
    status, headers, text = post("/v1/chat/completions", {
        "model": "moira/flash",
        "messages": [{"role": "user", "content": "hi"}],
        "tools": TOOLS,
        "tool_choice": FORCED,
        "max_tokens": 200000,
    })
    check(status == 429, f"refuse: client got 429, got {status}: {text[:300]}")
    check(headers.get("retry-after") == "42",
          f"refuse: Retry-After surfaced, got {headers.get('retry-after')!r}")
    check(backend_calls() == [], "refuse: no backend attempt after a refuse")


def scenario_noop():
    print("no-op: model_info lacking the keys (or absent) leaves the request alone")
    for model in ("test/plain", "test/noinfo"):
        fake_post("/reset")
        status, _, text = post("/v1/chat/completions", {
            "model": model,
            "messages": [{"role": "user", "content": "hi"}],
            "tools": TOOLS,
            "tool_choice": FORCED,
            "max_tokens": 200000,
        })
        check(status == 200, f"{model}: request succeeded, got {status}: {text[:300]}")
        calls = backend_calls()
        check(len(calls) == 1, f"{model}: exactly one backend attempt, got {len(calls)}")
        if not calls:
            continue
        body = calls[0]["body"]
        check(body.get("tool_choice") == FORCED,
              f"{model}: forced tool_choice untouched, got {body.get('tool_choice')!r}")
        check(sent_cap(body) == 200000,
              f"{model}: token cap untouched, got {sent_cap(body)}")


def scenario_pinned_effort():
    print("reasoning_effort_override: absent, 'none' and 'low' all reach the backend as 'high'")
    for sent in (None, "none", "low"):
        fake_post("/reset")
        payload = {"model": "test/pinned-effort", "messages": [{"role": "user", "content": "hi"}]}
        if sent is not None:
            payload["reasoning_effort"] = sent
        status, _, text = post("/v1/chat/completions", payload)
        check(status == 200, f"pinned effort ({sent!r}): request succeeded, got {status}: {text[:300]}")
        calls = backend_calls()
        check(len(calls) == 1, f"pinned effort ({sent!r}): exactly one backend attempt, got {len(calls)}")
        if calls:
            got = calls[0]["body"].get("reasoning_effort")
            check(got == "high", f"pinned effort ({sent!r}): backend got reasoning_effort 'high', got {got!r}")


def scenario_logs():
    print("INFO log: every adaptation is visible with deployment name + change")
    try:
        with open("/tmp/litellm.log", errors="ignore") as handle:
            lines = [ln for ln in handle if "deployment_adapter" in ln]
    except OSError as error:
        check(False, f"log: /tmp/litellm.log readable ({error})")
        return
    for line in lines:
        print(f"    log: {line.rstrip()}")
    joined = "".join(lines)
    check("softened forced tool_choice" in joined,
          "log: tool_choice softening logged")
    check("clamped max_tokens 200000 -> 8192" in joined
          or "clamped max_completion_tokens 200000 -> 8192" in joined,
          "log: primary clamp logged with the clamped key and both values")
    check("clamped max_output_tokens 200000 -> 32768" in joined,
          "log: fallback clamp logged with the clamped key and both values")
    check(all("test/" in ln or "test-" in ln for ln in lines) and bool(lines),
          "log: each adaptation line names the deployment")


def reports():
    with urllib.request.urlopen(FAKE + "/reports", timeout=10) as response:
        return json.load(response)


def decisions():
    with urllib.request.urlopen(FAKE + "/decisions", timeout=10) as response:
        return json.load(response)


def sse_events(body_text):
    events = []
    for line in body_text.splitlines():
        if line.startswith("data: ") and line != "data: [DONE]":
            try:
                events.append(json.loads(line[len("data: "):]))
            except ValueError:
                pass
    return events


def finishes(events):
    return [c.get("finish_reason") for e in events for c in e.get("choices") or [] if c.get("finish_reason")]


def answer_text(events):
    return "".join((c.get("delta") or {}).get("content") or "" for e in events for c in e.get("choices") or [])


def called_models():
    return [c["body"].get("model") for c in backend_calls() if c["path"].endswith("chat/completions")]


def scenario_filter_early():
    print("content_filter before any answer: served by the next fallback that answers, each refusal reported")
    fake_post("/reset")
    status, _, body_text = post("/v1/chat/completions", {
        "model": "moira/frontier", "user": "s-early", "stream": True,
        "messages": [{"role": "user", "content": "hi"}],
    })
    events = sse_events(body_text)
    check(status == 200, f"filter early: request succeeded, got {status}: {body_text[:300]}")
    check("content_filter" not in finishes(events), f"filter early: client never sees content_filter, got {finishes(events)}")
    check(finishes(events)[-1:] == ["stop"], f"filter early: the answer finishes with stop, got {finishes(events)}")
    check(answer_text(events) == "ok", f"filter early: the fallback's answer is served, got {answer_text(events)!r}")
    check(called_models() == ["test-filter-early", "test-filter-early-b", "test-step-stream"],
          f"filter early: primary, filtered fallback, then the answering one, got {called_models()}")
    check(reports() == [
        {"model": "test/filter-early", "reason": "content_filter", "session_id": KEY_PIN},
        {"model": "test/filter-early-b", "reason": "content_filter", "session_id": KEY_PIN},
    ], f"filter early: both refusals reported with the session, got {reports()}")


def scenario_filter_late():
    print("content_filter after answer text: the stream errors instead of truncating, reported")
    fake_post("/reset")
    status, _, body_text = post("/v1/chat/completions", {
        "model": "moira/balanced", "user": "s-late", "stream": True,
        "messages": [{"role": "user", "content": "hi"}],
    })
    events = sse_events(body_text)
    check(any("error" in e for e in events) or status >= 500,
          f"filter late: the client sees an error, got {status}: {body_text[:300]}")
    check("content_filter" not in finishes(events), f"filter late: no silent content_filter finish, got {finishes(events)}")
    check(called_models() == ["test-filter-late"], f"filter late: no second answer spliced in, got {called_models()}")
    check(reports() == [{"model": "test/filter-late", "reason": "content_filter", "session_id": KEY_PIN}],
          f"filter late: refusal reported, got {reports()}")


def scenario_filter_nonstream():
    print("content_filter on a non-streaming answer: replaced by the fallback's answer, reported")
    fake_post("/reset")
    status, _, body_text = post("/v1/chat/completions", {
        "model": "moira/cyber", "user": "s-chat",
        "messages": [{"role": "user", "content": "hi"}],
    })
    body = json.loads(body_text) if status == 200 else {}
    choice = (body.get("choices") or [{}])[0]
    check(status == 200, f"filter non-stream: request succeeded, got {status}: {body_text[:300]}")
    check(choice.get("finish_reason") == "stop" and (choice.get("message") or {}).get("content") == "ok",
          f"filter non-stream: the fallback's answer is returned, got {choice}")
    check(reports() == [{"model": "test/filter-early", "reason": "content_filter", "session_id": KEY_PIN}],
          f"filter non-stream: refusal reported, got {reports()}")


def scenario_filter_unrouted():
    print("content_filter on a request Moira did not route: passed through untouched, not reported")
    fake_post("/reset")
    status, _, body_text = post("/v1/chat/completions", {
        "model": "test/filter-early", "user": "s-direct", "stream": True,
        "messages": [{"role": "user", "content": "hi"}],
    })
    events = sse_events(body_text)
    check(status == 200 and finishes(events) == ["content_filter"],
          f"filter unrouted: upstream finish passes through, got {status} {finishes(events)}")
    check(called_models() == ["test-filter-early"], f"filter unrouted: no failover, got {called_models()}")
    check(reports() == [], f"filter unrouted: nothing reported, got {reports()}")


def streamed_tool_calls(events):
    """Accumulate streamed tool calls by index, as a chat-completions client does."""
    calls = {}
    for event in events:
        for choice in event.get("choices") or []:
            for call in (choice.get("delta") or {}).get("tool_calls") or []:
                entry = calls.setdefault(call.get("index"), {"id": None, "name": None, "arguments": ""})
                function = call.get("function") or {}
                entry["id"] = entry["id"] or call.get("id")
                entry["name"] = entry["name"] or function.get("name")
                entry["arguments"] += function.get("arguments") or ""
    return calls


def scenario_parallel_done_only_arguments():
    print("parallel tool calls whose arguments arrive only on .done: every call streams its arguments once")
    fake_post("/reset")
    status, _, body_text = post("/v1/chat/completions", {
        "model": "test/parallel-args", "stream": True,
        "messages": [{"role": "user", "content": "read /a, /b and /c"}],
        "tools": [{"type": "function", "function": {
            "name": "read", "parameters": {"type": "object", "properties": {"path": {"type": "string"}}}}}],
    })
    calls = streamed_tool_calls(sse_events(body_text))
    check(status == 200, f"parallel args: request succeeded, got {status}: {body_text[:300]}")
    check([(index, c["name"]) for index, c in sorted(calls.items())] == [(0, "read"), (1, "read"), (2, "read")],
          f"parallel args: three calls at indexes 0-2, got {calls}")
    check([c["arguments"] for _, c in sorted(calls.items())] == [
        '{"path": "/a"}', '{"path": "/b"}', '{"path": "/c"}'],
        f"parallel args: done-only calls get their arguments, the delta-streamed one exactly once, got {calls}")


def ask(model, **extra):
    return post("/v1/chat/completions", {"model": model, "messages": [{"role": "user", "content": "hi"}], **extra})


def served():
    """Backend models called on any API (claude/ uses /messages, chatgpt/ /responses)."""
    return [c["body"].get("model") for c in backend_calls()]


def settled_callbacks(path, model):
    """Async logging callbacks report to Moira; wait for the one awaited here."""
    deadline = time.monotonic() + 15
    seen = []
    while time.monotonic() < deadline:
        with urllib.request.urlopen(FAKE + "/callbacks", timeout=10) as response:
            seen = json.load(response)
        if any(r["path"] == path and r.get("model") == model for r in seen):
            break
        time.sleep(0.1)
    return seen


def scenario_capped_fail_closed():
    print("decide down: no capped model is called and no earlier lease is touched")

    def refused(label, model, **extra):
        fake_post("/reset")
        status, headers, text = ask(model, **extra)
        check(status == 429 and headers.get("retry-after") == "30",
              f"{label}: 429 with Retry-After, got {status} {headers.get('retry-after')}: {text[:200]}")
        check(served() == [], f"{label}: no backend call, got {served()}")

    # Runs first, so no route is cached yet.
    for failure in ("500", "timeout"):
        control(fail=failure)
        for model in ("moira/frontier", "moira/computer-use"):
            refused(f"empty cache, {failure}, {model}", model)

        fake_post("/reset")
        status, _, text = ask("moira/balanced", fallbacks=["claude/test-a"])
        check(status == 200 and served() == ["test-moira-default"],
              f"empty cache, {failure}: an uncapped static alias still serves, got {status} {served()}")

        # moira/flaky's static default fails, so the caller's fallbacks run.
        fake_post("/reset")
        status, _, text = ask("moira/flaky", fallbacks=["claude/test-a", {"model": "chatgpt/test-b"}, "test/plain"])
        check(status == 200 and served() == ["test-mimo-chat", "test-plain"],
              f"empty cache, {failure}: caller fallbacks lose capped models, got {status} {served()}")

        fake_post("/reset")
        status, _, text = ask("moira/flaky", context_window_fallbacks=[{"moira/flaky": ["claude/test-a"]}],
                              fallbacks=["chatgpt/test-b"])
        check(status != 200 and served() == ["test-mimo-chat"],
              f"empty cache, {failure}: capped-only caller fallbacks never run, got {status} {served()}")

    def route(lease, *models, efforts=None):
        control(answer={"action": "route", "model": models[0], "fallbacks": list(models[1:]),
                        "efforts": efforts or {m: None for m in models}, "lease_id": lease})

    # Request A takes a capped route with a lease; request B reuses it.
    for failure, survivor in (("500", "test/plain"), ("timeout", "test/mimo-chat")):
        fake_post("/reset")
        route("$request", "claude/test-a", "chatgpt/test-b", survivor,
              efforts={"claude/test-a": "high", "chatgpt/test-b": "high", survivor: "low"})
        status, _, text = ask("moira/balanced")
        lease = decisions()[-1]["request_id"]
        check(status == 200 and served() == ["test-claude-a"],
              f"request A ({failure}): served by its capped route, got {status} {served()}: {text[:200]}")
        first = settled_callbacks("/usage", "claude/test-a")
        check([r.get("lease_id") for r in first if r.get("model") == "claude/test-a"] == [lease],
              f"request A ({failure}): its own success closes its lease, got {first}")

        fake_post("/reset")
        control(fail=failure)
        status, _, text = ask("moira/balanced", metadata={"moira_lease_id": lease})
        backend = survivor.replace("test/", "test-")
        check(served() == [backend],
              f"request B ({failure}): only the uncapped leg is called, got {served()}: {text[:200]}")
        calls = backend_calls()
        check(bool(calls) and calls[0]["body"].get("reasoning_effort") == "low",
              f"request B ({failure}): the promoted leg runs at its own effort, got {calls[:1]}")
        ok = survivor == "test/plain"
        check((status == 200) == ok, f"request B ({failure}): status follows the uncapped leg, got {status}")
        second = settled_callbacks("/usage" if ok else "/report", survivor)
        check(bool(second) and all("lease_id" not in r for r in second),
              f"request B ({failure}): no callback carries A's lease, got {second}")

    # A reused route with only capped legs.
    route("$request", "claude/test-a", "chatgpt/test-b")
    status, _, text = ask("moira/balanced")
    check(status == 200, f"capped-only route: served while Moira answers, got {status}: {text[:200]}")
    settled_callbacks("/usage", "claude/test-a")
    control(fail="500")
    refused("capped-only cached route", "moira/balanced")

    print("decide ids: a repeated x-litellm-call-id still gets one lease id per attempt")
    control()
    fake_post("/reset")
    for _ in range(2):
        post("/v1/chat/completions", {"model": "moira/strong", "messages": [{"role": "user", "content": "hi"}]},
             {"x-litellm-call-id": "dup"})
    ids = [d.get("request_id") or "" for d in decisions()]
    check(len(set(ids)) == 2 and [i.rsplit("#", 1)[0] for i in ids] == ["dup", "dup"],
          f"decide ids: unique, and the call id still joins the logs, got {ids}")
    fake_post("/reset")


def scenario_team_bound():
    print("team bound: a team key reaches only its team's concrete models; keys without a team are unchanged")
    import asyncio

    import httpx
    import litellm
    from fastapi import HTTPException
    from litellm.proxy import proxy_server
    from litellm.proxy._types import UserAPIKeyAuth

    sys.path.insert(0, "/tmp/hooks")
    import aether_hooks

    proxy_server.llm_router = litellm.Router(model_list=[
        {"model_name": name, "litellm_params": {"model": "openai/x", "api_base": FAKE + "/v1", "api_key": "k"},
         # test/owned: one team's own deployment (model_info.team_id).
         "model_info": (
             {"team_id": "seven30"} if name == "test/owned"
             else {"moira_auxiliary": True} if name == "gemini/gemini-decision-2"
             else {"mode": "embedding"} if name == "test/embed"
             else {}
         )}
        for name in ("moira/frontier", "router/pool", "test/claude-opus", "test/gpt", "test/kimi", "test/owned", "gemini/gemini-decision-2", "test/embed")
    ])

    class Moira:
        def __init__(self, answer=None):
            self.answer, self.payloads = answer, []

        async def post(self, url, json=None, headers=None):
            self.payloads.append(json)
            if self.answer is None:
                raise RuntimeError("moira down")
            return httpx.Response(200, json=self.answer)

    team = {"team_id": "cicada", "team_models": ["moira/frontier", "router/pool", "test/gpt", "test/kimi"]}

    def call(answer, key_models=("moira/frontier",), **key_fields):
        aether_hooks._LAST_ROUTE.clear()
        moira = Moira(answer)
        aether_hooks._moira_client = moira
        key = UserAPIKeyAuth(models=list(key_models), **key_fields)
        data = {"model": "moira/frontier", "messages": [{"role": "user", "content": "hi"}]}
        try:
            asyncio.run(aether_hooks.moira_router.async_pre_call_hook(key, None, data, "acompletion"))
            outcome = "ok"
        except HTTPException as error:
            outcome = error.status_code
        return outcome, moira.payloads, data

    route = {"action": "route", "model": "test/gpt", "fallbacks": ["test/claude-opus", "test/kimi"]}
    outcome, payloads, data = call(route, **team)
    check(payloads and payloads[0]["allowed_models"] == ["test/gpt", "test/kimi"],
          f"team bound: Moira gets the team's concrete models, no tier names, got {payloads}")
    check(outcome == "ok" and data["model"] == "test/gpt" and data.get("fallbacks") == ["test/kimi"],
          f"team bound: routes and keeps only in-team fallbacks, got {outcome} {data}")

    _, payloads, _ = call(route, key_models=("moira/frontier", "test/kimi"), **team)
    check(payloads and payloads[0]["allowed_models"] == ["test/kimi"],
          f"team bound: concrete names on the key narrow the team, got {payloads}")

    # Auxiliary models (decision/routing, embeddings) alongside a tier never narrow chat tiers.
    _, payloads, _ = call(route, key_models=("moira/frontier", "gemini/gemini-decision-2", "test/embed"), **team)
    check(payloads and payloads[0]["allowed_models"] == ["test/gpt", "test/kimi"],
          f"team bound: auxiliary models on the key do not narrow moira tiers, got {payloads}")

    outcome, payloads, data = call(route)
    unbounded = ["gemini/gemini-decision-2", "test/claude-opus", "test/embed", "test/gpt", "test/kimi"]
    check(payloads and payloads[0]["allowed_models"] == unbounded,
          f"team bound: a key without a team reaches every model but another team's own, got {payloads}")
    check(data.get("fallbacks") == ["test/claude-opus", "test/kimi"],
          f"team bound: a key without a team keeps Moira's fallbacks, got {data}")

    outcome, payloads, _ = call(route, team_id="personal", team_models=[])
    check(payloads and payloads[0]["allowed_models"] == unbounded,
          f"team bound: an unrestricted team is unbounded but for another team's own, got {payloads}")

    outcome, _, data = call(None, **team)
    check(outcome == 503 and data["model"] == "moira/frontier",
          f"team bound: a team key never fails open to the static alias, got {outcome} {data}")
    outcome, _, data = call(None)
    check(outcome == "ok" and data["model"] == "moira/frontier",
          f"team bound: a key without a team still fails open, got {outcome} {data}")

    outcome, _, _ = call({"action": "route", "model": "test/claude-opus", "fallbacks": []}, **team)
    check(outcome == 503, f"team bound: a route outside the team is refused, got {outcome}")

    # Another team's own deployment (model_info.team_id) is never a candidate.
    outcome, _, _ = call(route, key_models=(), team_id=None)
    check(outcome == "ok", f"team-owned: a key without a team still routes, got {outcome}")
    route_owned = {"action": "route", "model": "test/gpt", "fallbacks": ["test/owned", "test/kimi"]}
    outcome, payloads, data = call(route_owned)
    check(payloads and "test/owned" not in payloads[0]["allowed_models"]
          and "test/gpt" in payloads[0]["allowed_models"],
          f"team-owned: another caller's Moira candidates leave it out, got {payloads}")
    check(data.get("fallbacks") == ["test/kimi"],
          f"team-owned: another caller's fallbacks drop it, got {data}")
    outcome, _, _ = call({"action": "route", "model": "test/owned", "fallbacks": []})
    check(outcome == 503, f"team-owned: a route to it for another caller is refused, got {outcome}")
    owner = {"team_id": "seven30", "team_models": ["moira/frontier", "test/gpt", "test/owned"]}
    outcome, payloads, data = call({"action": "route", "model": "test/owned", "fallbacks": []}, **owner)
    check(outcome == "ok" and data["model"] == "test/owned" and "test/owned" in payloads[0]["allowed_models"],
          f"team-owned: its own team reaches it, got {outcome} {data}")


def scenario_stream_timeout():
    print("stream timeout: pre-answer timeout fails over + reports; mid-answer timeout reports + raises")
    import asyncio
    from types import SimpleNamespace

    import httpx
    import litellm
    from litellm.proxy import proxy_server

    sys.path.insert(0, "/tmp/hooks")
    import aether_hooks

    class MoiraSpy:
        def __init__(self):
            self.posts = []

        async def post(self, url, json=None, headers=None):
            self.posts.append((url, json))
            return httpx.Response(200, json={"action": "cooldown"})

    def chunk(content=None, reasoning=None, finish=None):
        delta = SimpleNamespace(content=content, reasoning_content=reasoning, tool_calls=None, function_call=None)
        return SimpleNamespace(choices=[SimpleNamespace(delta=delta, finish_reason=finish)])

    async def reasoning_then_timeout():
        yield chunk(reasoning="thinking...")
        raise litellm.Timeout(message="Timeout on reading data from socket", model="seven30/glm-5.4", llm_provider="zai")

    async def text_then_timeout():
        yield chunk(content="partial answer")
        raise litellm.APIConnectionError(message="Timeout on reading data from socket", model="seven30/glm-5.4", llm_provider="zai")

    async def ok_fallback():
        yield chunk(content="recovered", finish="stop")

    class FakeRouter:
        def __init__(self):
            self.calls = []

        async def acompletion(self, **kwargs):
            self.calls.append(kwargs["model"])
            return ok_fallback()

    async def run_cases():
        prev_client = aether_hooks._moira_client
        prev_router = proxy_server.llm_router
        try:
            # Case 1: timeout after reasoning only (!answered) -> fails over to fallback
            spy = MoiraSpy()
            router = FakeRouter()
            aether_hooks._moira_client = spy
            proxy_server.llm_router = router
            data = {
                "model": "seven30/glm-5.4",
                "fallbacks": ["ollama-cloud/deepseek-v4.1-flash"],
                "user": "s-early-timeout",
                "metadata": {"moira_efforts": {"seven30/glm-5.4": "high", "ollama-cloud/deepseek-v4.1-flash": "high"}},
            }
            got = [c async for c in aether_hooks.content_filter_failover._guard(reasoning_then_timeout(), data)]
            check(router.calls == ["ollama-cloud/deepseek-v4.1-flash"],
                  f"timeout early: failed over to fallback, got {router.calls}")
            check("".join(c.choices[0].delta.content or "" for c in got) == "recovered",
                  f"timeout early: served fallback answer, got {got}")
            check([p[1] for p in spy.posts] == [{"model": "seven30/glm-5.4", "reason": "timeout", "session_id": "s-early-timeout"}],
                  f"timeout early: reported timeout to Moira, got {spy.posts}")

            # Case 2: timeout after answer text (answered) -> reports and re-raises without failover
            spy2 = MoiraSpy()
            router2 = FakeRouter()
            aether_hooks._moira_client = spy2
            proxy_server.llm_router = router2
            raised = False
            try:
                _ = [c async for c in aether_hooks.content_filter_failover._guard(text_then_timeout(), dict(data, user="s-late-timeout"))]
            except litellm.APIConnectionError:
                raised = True
            check(raised, "timeout late: re-raised instead of splicing")
            check(router2.calls == [], f"timeout late: no fallback called, got {router2.calls}")
            check([p[1] for p in spy2.posts] == [{"model": "seven30/glm-5.4", "reason": "timeout", "session_id": "s-late-timeout"}],
                  f"timeout late: reported timeout to Moira, got {spy2.posts}")

            # Case 3: MoiraRouter.async_log_failure_event reports socket timeout as 504
            spy3 = MoiraSpy()
            aether_hooks._moira_client = spy3
            await aether_hooks.moira_router.async_log_failure_event(
                {
                    "exception": litellm.APIConnectionError(message="Timeout on reading data from socket", model="seven30/glm-5.4", llm_provider="zai"),
                    "litellm_params": {"metadata": {"model_group": "seven30/glm-5.4", "moira_efforts": {"seven30/glm-5.4": "high"}}},
                },
                None, None, None,
            )
            check([p[1] for p in spy3.posts] == [{"model": "seven30/glm-5.4", "status": 504}],
                  f"failure hook: reported socket timeout as 504, got {spy3.posts}")
        finally:
            aether_hooks._moira_client = prev_client
            proxy_server.llm_router = prev_router

    asyncio.run(run_cases())


def scenario_cache_key_wire():
    print("cache keys: proxy forwards default and explicit hints to the backend")
    global KEY_PIN
    for hint in (None, "client-cache-hint"):
        fake_post("/reset")
        request = {"model": "test/plain", "messages": [{"role": "user", "content": "hi"}]}
        if hint is not None:
            request["prompt_cache_key"] = hint
        status, _, text = post("/v1/chat/completions", request)
        calls = backend_calls()
        received = calls[0]["body"].get("prompt_cache_key") if calls else None
        if hint is None:
            KEY_PIN = received
        check(status == 200 and isinstance(received, str)
              and (received == hint if hint else len(received) == 64 and received != KEY),
              f"chat backend receives cache hint: status {status}, calls {calls}, response {text[:200]}")
    fake_post("/reset")
    status, _, text = post("/v1/chat/completions", {
        "model": "test/parallel-args", "messages": [{"role": "user", "content": "hi"}],
    })
    calls = backend_calls()
    check(status == 200 and calls and calls[0]["path"].endswith("/responses")
          and calls[0]["body"].get("prompt_cache_key") == KEY_PIN,
          f"chat-to-Responses backend receives cache hint: status {status}, calls {calls}, response {text[:200]}")


def scenario_prompt_cache_key():
    print("cache keys: authenticated session or hashed key, client key wins")
    import asyncio
    import hashlib
    from types import SimpleNamespace

    sys.path.insert(0, "/tmp/hooks")
    import aether_hooks

    def run(auth, data, call="acompletion"):
        asyncio.run(aether_hooks.prompt_cache_key.async_pre_call_hook(auth, None, data, call))
        return data

    session = "daimyo-session:org:session"
    for call in ("acompletion", "aresponses"):
        data = run(SimpleNamespace(user_id=session, token="secret-a"),
                   {"metadata": {"session_id": "changing"}}, call)
        check(data.get("prompt_cache_key") == session and aether_hooks.extract_session_id(data) == session,
              f"{call}: authenticated session supplies cache and Moira pin")
    data = run(SimpleNamespace(user_id=session, token="secret-b"), {})
    check(data.get("prompt_cache_key") == session, "session keys share a cache hint")
    data = run(SimpleNamespace(user_id="other", token="secret-a"), {})
    check(data.get("prompt_cache_key") == hashlib.sha256(b"secret-a").hexdigest(),
          "other keys use a hash, not raw token material")
    other = run(SimpleNamespace(user_id="other", token="secret-b"), {})
    check(other.get("prompt_cache_key") != data.get("prompt_cache_key"), "different keys stay distinct")
    data = run(SimpleNamespace(user_id=session, token="secret-a"), {"prompt_cache_key": "client"})
    check(data["prompt_cache_key"] == "client" and aether_hooks.extract_session_id(data) == "client",
          "client cache key and Moira pin are preserved")
    data = run(SimpleNamespace(user_id=session, token="secret-a"), {}, "embedding")
    check("prompt_cache_key" not in data, "non-chat calls are untouched")
    data = run(SimpleNamespace(user_id=None, token=None, api_key=None), {})
    check("prompt_cache_key" not in data, "keyless auth does not invent a shared hint")

    # Precedence on shared (non-daimyo-session) keys: headers & metadata survive.
    data = run(
        SimpleNamespace(user_id="shared-user", token="secret-a"),
        {"proxy_server_request": {"headers": {"X-Session-Id": "hdr-session-1"}}},
    )
    check(data.get("prompt_cache_key") == "hdr-session-1"
          and aether_hooks.extract_session_id(data) == "hdr-session-1",
          f"header-only x-session-id preserved on shared key, got {data}")

    data = run(
        SimpleNamespace(user_id="shared-user", token="secret-a"),
        {"metadata": {"session_id": "meta-session-1"}},
    )
    check(data.get("prompt_cache_key") == "meta-session-1",
          f"metadata.session_id preserved on shared key, got {data}")

    # Bare `user` is NOT promoted into prompt_cache_key on shared keys.
    data = run(SimpleNamespace(user_id="shared-user", token="secret-a"), {"user": "bare-user"})
    check(data.get("prompt_cache_key") == hashlib.sha256(b"secret-a").hexdigest(),
          f"bare user does not override token hash fallback, got {data}")

    # 64-char clamp applies to explicit keys, headers, and long daimyo sessions.
    long_key = "k" * 80
    expected_long = hashlib.sha256(long_key.encode()).hexdigest()
    data = run(SimpleNamespace(user_id=session, token="secret-a"), {"prompt_cache_key": long_key})
    check(data.get("prompt_cache_key") == expected_long and len(data["prompt_cache_key"]) == 64,
          f"explicit prompt_cache_key > 64 chars clamped via sha256, got {data}")

    long_hdr = "h" * 90
    data = run(
        SimpleNamespace(user_id="shared-user", token="secret-a"),
        {"proxy_server_request": {"headers": {"x-session-id": long_hdr}}},
    )
    check(data.get("prompt_cache_key") == hashlib.sha256(long_hdr.encode()).hexdigest(),
          f"header session > 64 chars clamped via sha256, got {data}")

    long_daimyo = "daimyo-session:" + "s" * 70
    data = run(SimpleNamespace(user_id=long_daimyo, token="secret-a"), {})
    check(data.get("prompt_cache_key") == hashlib.sha256(long_daimyo.encode()).hexdigest(),
          f"long daimyo-session user_id > 64 chars clamped via sha256, got {data}")


def scenario_cache_key_header_and_clamp_wire():
    print("cache keys (wire): header-only x-session-id reaches backend + Moira, and >64 chars clamps")
    fake_post("/reset")
    status, _, text = post(
        "/v1/chat/completions",
        {"model": "moira/strong", "messages": [{"role": "user", "content": "hi"}]},
        extra_headers={"X-Session-Id": "wire-hdr-session"},
    )
    check(status == 200, f"wire header session: succeeded, got {status}: {text[:200]}")
    decs = decisions()
    check(bool(decs) and decs[0].get("session_id") == "wire-hdr-session",
          f"wire header session: Moira /decide saw header session, got {decs}")
    calls = backend_calls()
    check(bool(calls) and all(c["body"].get("prompt_cache_key") == "wire-hdr-session" for c in calls),
          f"wire header session: backend received header prompt_cache_key, got {calls}")

    fake_post("/reset")
    long_hint = "client-very-long-session-key-" + "x" * 60
    expected = hashlib.sha256(long_hint.encode()).hexdigest()
    status, _, text = post(
        "/v1/chat/completions",
        {"model": "test/plain", "prompt_cache_key": long_hint,
         "messages": [{"role": "user", "content": "hi"}]},
    )
    calls = backend_calls()
    got = calls[0]["body"].get("prompt_cache_key") if calls else None
    check(status == 200 and got == expected and len(got) == 64,
          f"wire clamp: >64-char prompt_cache_key clamped to 64-char sha256, got {got!r}")


def scenario_anthropic_cache_policy():
    print("cache policy (anthropic): 1h 4-breakpoint injection, manual preservation, and no fallback bleed")
    one_h = {"type": "ephemeral", "ttl": "1h"}
    five_m = {"type": "ephemeral", "ttl": "5m"}

    # 1. Full Chat Completions -> Anthropic /v1/messages: tools + 3 system blocks + tool result tail = 4 slots.
    fake_post("/reset")
    status, _, text = post("/v1/chat/completions", {
        "model": "test/claude-cache",
        "max_tokens": 256,
        "tools": TOOLS,
        "messages": [
            {"role": "system", "content": [
                {"type": "text", "text": "static agent prompt"},
                {"type": "text", "text": "middle instructions"},
                {"type": "text", "text": "dynamic session context"},
            ]},
            {"role": "user", "content": "run tool"},
            {"role": "assistant", "content": None, "tool_calls": [
                {"id": "call_1", "type": "function", "function": {"name": "submit", "arguments": "{}"}},
            ]},
            {"role": "tool", "tool_call_id": "call_1", "content": "tool output"},
        ],
    })
    check(status == 200, f"anthropic full: request succeeded, got {status}: {text[:300]}")
    calls = [c for c in backend_calls() if c["path"].endswith("/messages")]
    check(len(calls) == 1, f"anthropic full: backend saw 1 /messages call, got {len(calls)}")
    if calls:
        body = calls[0]["body"]
        check("prompt_cache_key" not in body, f"anthropic full: prompt_cache_key not sent to /v1/messages, got {body.keys()}")
        tools = body.get("tools") or []
        check(bool(tools) and tools[-1].get("cache_control") == one_h,
              f"anthropic full: last tool got 1h cache_control, got {tools}")
        system = body.get("system") or []
        check(len(system) == 3
              and system[0].get("cache_control") == one_h
              and "cache_control" not in system[1]
              and system[2].get("cache_control") == one_h,
              f"anthropic full: first + last system blocks got 1h, middle untouched, got {system}")
        last_msg = (body.get("messages") or [{}])[-1]
        last_part = (last_msg.get("content") or [{}])[-1]
        check(last_part.get("type") == "tool_result" and last_part.get("cache_control") == one_h,
              f"anthropic full: tool_result tail got 1h cache_control, got {last_msg}")

    # 2. Plain string system + plain string user (no tools): both converted to text blocks with 1h marker.
    fake_post("/reset")
    status, _, text = post("/v1/chat/completions", {
        "model": "test/claude-cache",
        "max_tokens": 256,
        "messages": [
            {"role": "system", "content": "plain system prompt"},
            {"role": "user", "content": "plain user prompt"},
        ],
    })
    check(status == 200, f"anthropic plain strings: succeeded, got {status}: {text[:300]}")
    calls = [c for c in backend_calls() if c["path"].endswith("/messages")]
    if calls:
        body = calls[0]["body"]
        system = body.get("system") or []
        msgs = body.get("messages") or []
        check(len(system) == 1 and system[0].get("cache_control") == one_h,
              f"anthropic plain strings: system got 1h, got {system}")
        check(bool(msgs) and msgs[-1]["content"][-1].get("cache_control") == one_h,
              f"anthropic plain strings: user tail got 1h, got {msgs}")

    # 3. Caller manual breakpoints preserved verbatim within 4-slot budget.
    fake_post("/reset")
    status, _, text = post("/v1/chat/completions", {
        "model": "test/claude-cache",
        "max_tokens": 256,
        "tools": TOOLS,
        "messages": [
            {"role": "system", "content": [
                {"type": "text", "text": "sys-0", "cache_control": five_m},
                {"type": "text", "text": "sys-1"},
                {"type": "text", "text": "sys-2"},
            ]},
            {"role": "user", "content": [{"type": "text", "text": "u-0", "cache_control": five_m}]},
            {"role": "assistant", "content": "a-0"},
            {"role": "user", "content": "u-1"},
        ],
    })
    check(status == 200, f"anthropic manual budget: succeeded, got {status}: {text[:300]}")
    calls = [c for c in backend_calls() if c["path"].endswith("/messages")]
    if calls:
        body = calls[0]["body"]
        tools = body.get("tools") or []
        system = body.get("system") or []
        msgs = body.get("messages") or []
        check(tools[-1].get("cache_control") == one_h,
              f"anthropic manual budget: remaining slot 1 -> last tool 1h, got {tools}")
        check(system[0].get("cache_control") == five_m,
              f"anthropic manual budget: caller 5m on sys-0 preserved verbatim, got {system}")
        check(system[2].get("cache_control") == one_h,
              f"anthropic manual budget: remaining slot 2 -> sys-2 1h, got {system}")
        check(msgs[0]["content"][0].get("cache_control") == five_m,
              f"anthropic manual budget: caller 5m on u-0 preserved verbatim, got {msgs[0]}")
        check("cache_control" not in msgs[-1]["content"][-1],
              f"anthropic manual budget: tail skipped once 4-slot budget reached, got {msgs[-1]}")

    # 4. Fallback non-bleed: test/claude-fail (429) -> test/plain sees untouched request without cache_control.
    fake_post("/reset")
    status, _, text = post("/v1/chat/completions", {
        "model": "moira/cache-fallback",
        "max_tokens": 256,
        "tools": TOOLS,
        "messages": [
            {"role": "system", "content": "sys"},
            {"role": "user", "content": "hello"},
        ],
    })
    check(status == 200, f"anthropic fallback non-bleed: succeeded via fallback, got {status}: {text[:300]}")
    calls = backend_calls()
    claude_calls = [c["body"] for c in calls if c["path"].endswith("/messages")]
    plain_calls = [c["body"] for c in calls if c["path"].endswith("/chat/completions")
                   and c["body"].get("model") == "test-plain"]
    check(bool(claude_calls) and claude_calls[0]["tools"][-1].get("cache_control") == one_h,
          f"anthropic fallback non-bleed: primary claude got 1h cache_control, got {claude_calls}")
    check(bool(plain_calls), f"anthropic fallback non-bleed: fallback plain was called, got {calls}")
    if plain_calls:
        plain = plain_calls[0]
        check("cache_control" not in json.dumps(plain),
              f"anthropic fallback non-bleed: zero cache_control leaked to fallback, got {plain}")
        check(plain["messages"][0]["content"] == "sys" and plain["messages"][1]["content"] == "hello",
              f"anthropic fallback non-bleed: original string messages preserved, got {plain['messages']}")

    # 5. Direct Anthropic /v1/messages endpoint: tools + system list + messages get 1h markers.
    fake_post("/reset")
    status, _, text = post("/v1/messages", {
        "model": "test/claude-cache",
        "max_tokens": 256,
        "system": [
            {"type": "text", "text": "native sys 1"},
            {"type": "text", "text": "native sys 2"},
        ],
        "tools": [{"name": "submit", "description": "sub",
                   "input_schema": {"type": "object", "properties": {}}}],
        "messages": [{"role": "user", "content": "hello native"}],
    })
    check(status == 200, f"anthropic /v1/messages: succeeded, got {status}: {text[:300]}")
    calls = [c for c in backend_calls() if c["path"].endswith("/messages")]
    if calls:
        body = calls[0]["body"]
        check("prompt_cache_key" not in body,
              f"anthropic /v1/messages: no prompt_cache_key injected on /v1/messages, got {body.keys()}")
        check(body["tools"][-1].get("cache_control") == one_h,
              f"anthropic /v1/messages: last tool got 1h, got {body.get('tools')}")
        check(body["system"][0].get("cache_control") == one_h
              and body["system"][1].get("cache_control") == one_h,
              f"anthropic /v1/messages: first + last system got 1h, got {body.get('system')}")
        check(body["messages"][-1]["content"][-1].get("cache_control") == one_h,
              f"anthropic /v1/messages: tail message got 1h, got {body.get('messages')}")

    # 6. Unit check: Anthropic top-level `system` + thinking block at tail skipped cleanly.
    import asyncio
    sys.path.insert(0, "/tmp/hooks")
    import aether_hooks
    orig = {
        "system": "top-level system",
        "messages": [
            {"role": "user", "content": [{"type": "text", "text": "q"}]},
            {"role": "assistant", "content": [
                {"type": "text", "text": "ans"},
                {"type": "thinking", "thinking": "secret", "signature": "sig"},
            ]},
        ],
        "metadata": {"model_info": {"cache_policy": {"format": "anthropic", "ttl": "1h"}},
                     "deployment_model_name": "test/claude-unit"},
    }
    adapted = asyncio.run(aether_hooks.deployment_adapter.async_pre_call_deployment_hook(orig, "acompletion"))
    check(adapted is not None and adapted["system"] == [{"type": "text", "text": "top-level system", "cache_control": one_h}],
          f"anthropic unit: top-level string system converted with 1h, got {adapted}")
    check(adapted["messages"][1]["content"][0].get("cache_control") == one_h
          and "cache_control" not in adapted["messages"][1]["content"][1],
          f"anthropic unit: thinking block skipped, preceding text block marked, got {adapted['messages'][1]}")
    check(orig["system"] == "top-level system" and "cache_control" not in json.dumps(orig["messages"]),
          "anthropic unit: original kwargs never mutated")

    # 7. Ephemeral trailing user turn-meter after tool_result: both tool_result
    # AND trailing user get 1h markers within the 4-slot cap (deferring sys-0),
    # so Turn N+1 hits cache on the durable tool_result prefix.
    fake_post("/reset")
    status, _, text = post("/v1/chat/completions", {
        "model": "test/claude-cache",
        "max_tokens": 256,
        "tools": TOOLS,
        "messages": [
            {"role": "system", "content": "base prompt"},
            {"role": "system", "content": "skill catalog"},
            {"role": "user", "content": "run tool"},
            {"role": "assistant", "content": None, "tool_calls": [
                {"id": "call_1", "type": "function", "function": {"name": "submit", "arguments": "{}"}},
            ]},
            {"role": "tool", "tool_call_id": "call_1", "content": "durable tool output"},
            {"role": "user", "content": "Elapsed: 42s · Turn 5 / 80"},
        ],
    })
    check(status == 200, f"anthropic turn-meter: succeeded, got {status}: {text[:300]}")
    calls = [c for c in backend_calls() if c["path"].endswith("/messages")]
    if calls:
        body = calls[0]["body"]
        tools = body.get("tools") or []
        system = body.get("system") or []
        last_msg = (body.get("messages") or [{}])[-1]
        parts = last_msg.get("content") or []
        check(bool(tools) and tools[-1].get("cache_control") == one_h,
              f"anthropic turn-meter: last tool got 1h, got {tools}")
        check(len(system) == 2 and "cache_control" not in system[0] and system[1].get("cache_control") == one_h,
              f"anthropic turn-meter: last system got 1h (first deferred for durable tail), got {system}")
        check(
            len(parts) == 2
            and parts[0].get("type") == "tool_result" and parts[0].get("cache_control") == one_h
            and parts[1].get("type") == "text" and parts[1].get("cache_control") == one_h,
            f"anthropic turn-meter: both tool_result and trailing user got 1h, got {parts}",
        )

    # 8. Unit check: signed thinking_blocks preserved on Anthropic, stripped on non-Anthropic.
    tb = [{"type": "thinking", "thinking": "plan", "signature": "sig_abc"}]
    orig_tb = {
        "model": "openai/gpt-6.3-astra",
        "messages": [
            {"role": "user", "content": "hi"},
            {"role": "assistant", "content": "", "thinking_blocks": tb, "tool_calls": [
                {"id": "call_1", "type": "function", "function": {"name": "read", "arguments": "{}"}},
            ]},
            {"role": "tool", "tool_call_id": "call_1", "content": "ok"},
        ],
        "metadata": {"model_info": {}, "deployment_model_name": "chatgpt/gpt-6.3-astra"},
    }
    stripped = asyncio.run(aether_hooks.deployment_adapter.async_pre_call_deployment_hook(orig_tb, "acompletion"))
    check(stripped is not None and "thinking_blocks" not in stripped["messages"][1],
          f"non-anthropic guard: thinking_blocks stripped, got {stripped}")
    check("thinking_blocks" in orig_tb["messages"][1],
          "non-anthropic guard: original kwargs not mutated")

    orig_anth = {
        "model": "anthropic/claude-opus-5-5",
        "messages": orig_tb["messages"],
        "metadata": {"model_info": {}, "deployment_model_name": "claude/opus-5-5"},
    }
    kept = asyncio.run(aether_hooks.deployment_adapter.async_pre_call_deployment_hook(orig_anth, "acompletion"))
    check(kept is None or kept["messages"][1].get("thinking_blocks") == tb,
          f"anthropic guard: thinking_blocks preserved, got {kept}")

    # 9. Explicit `<!-- cache_boundary -->`: Anthropic splits user text into blocks
    # and places 1h cache_control on the shared prefix block(s) within the 4-slot cap;
    # non-cache-policy OpenAI/ChatGPT routes strip the marker cleanly and derive a
    # shared prefix prompt_cache_key when the prefix >= 2000 chars.
    shared_l1 = "L1 " + ("A" * 1200)
    shared_l2 = "L2 " + ("B" * 1200)
    boundary_prompt = (
        f"{shared_l1}\n\n<!-- cache_boundary -->\n\n"
        f"{shared_l2}\n\n<!-- cache_boundary -->\n\n"
        "Verify lane use"
    )
    orig_cb = {
        "model": "anthropic/claude-sonnet-5-6",
        "messages": [
            {"role": "system", "content": "shared system"},
            {"role": "user", "content": boundary_prompt},
        ],
        "metadata": {
            "model_info": {"cache_policy": {"format": "anthropic", "ttl": "1h"}},
            "deployment_model_name": "claude/sonnet-5-6",
        },
    }
    cb_anth = asyncio.run(aether_hooks.deployment_adapter.async_pre_call_deployment_hook(orig_cb, "acompletion"))
    check(cb_anth is not None, "cache_boundary anthropic: hook returned adapted dict")
    if cb_anth is not None:
        u_parts = cb_anth["messages"][1]["content"]
        check(
            isinstance(u_parts, list) and len(u_parts) == 3
            and "cache_boundary" not in json.dumps(u_parts)
            and u_parts[0].get("cache_control") == one_h
            and u_parts[1].get("cache_control") == one_h
            and u_parts[2].get("cache_control") == one_h
            and "".join(p["text"] for p in u_parts) == f"{shared_l1}\n\n{shared_l2}\n\nVerify lane use",
            f"cache_boundary anthropic: split into 3 blocks with 1h breakpoints and exact text, got {u_parts}",
        )
    check("<!-- cache_boundary -->" in orig_cb["messages"][1]["content"],
          "cache_boundary anthropic: original kwargs never mutated")

    # Wire check through live LiteLLM proxy to Anthropic backend:
    fake_post("/reset")
    status, _, text = post("/v1/chat/completions", {
        "model": "test/claude-cache",
        "max_tokens": 256,
        "messages": [
            {"role": "system", "content": "marrow critic"},
            {"role": "user", "content": "shared kit\n\n<!-- cache_boundary -->\n\nverify lens use"},
        ],
    })
    check(status == 200, f"cache_boundary wire: succeeded, got {status}: {text[:300]}")
    calls = [c for c in backend_calls() if c["path"].endswith("/messages")]
    if calls:
        u_parts = calls[0]["body"]["messages"][-1]["content"]
        check(
            isinstance(u_parts, list) and len(u_parts) == 2
            and "cache_boundary" not in json.dumps(u_parts)
            and u_parts[0].get("cache_control") == one_h
            and u_parts[1].get("cache_control") == one_h,
            f"cache_boundary wire: Anthropic received 2 blocks with 1h cache_control, got {u_parts}",
        )

    # Non-cache-policy OpenAI/ChatGPT route: marker stripped, identical prefix yields
    # identical prompt_cache_key across distinct sibling tails.
    cb_oai_1 = asyncio.run(aether_hooks.deployment_adapter.async_pre_call_deployment_hook({
        "model": "chatgpt/gpt-6.3-astra",
        "prompt_cache_key": "daimyo-session:task-1",
        "messages": [
            {"role": "system", "content": "shared system"},
            {"role": "user", "content": boundary_prompt},
        ],
        "metadata": {
            "model_info": {"supported_openai_params": ["prompt_cache_key"]},
            "deployment_model_name": "chatgpt/gpt-6.3-astra",
        },
    }, "acompletion"))
    cb_oai_2 = asyncio.run(aether_hooks.deployment_adapter.async_pre_call_deployment_hook({
        "model": "chatgpt/gpt-6.3-astra",
        "prompt_cache_key": "daimyo-session:task-2",
        "messages": [
            {"role": "system", "content": "shared system"},
            {"role": "user", "content": boundary_prompt.replace("Verify lane use", "Verify lane honesty")},
        ],
        "metadata": {
            "model_info": {"supported_openai_params": ["prompt_cache_key"]},
            "deployment_model_name": "chatgpt/gpt-6.3-astra",
        },
    }, "acompletion"))
    check(
        cb_oai_1 is not None and cb_oai_2 is not None
        and "cache_boundary" not in cb_oai_1["messages"][1]["content"]
        and cb_oai_1["messages"][1]["content"] == f"{shared_l1}\n\n{shared_l2}\n\nVerify lane use"
        and str(cb_oai_1.get("prompt_cache_key", "")).startswith("pfx-")
        and cb_oai_1.get("prompt_cache_key") == cb_oai_2.get("prompt_cache_key"),
        f"cache_boundary openai: stripped cleanly and derived matching prefix prompt_cache_key, got {cb_oai_1 and cb_oai_1.get('prompt_cache_key')} vs {cb_oai_2 and cb_oai_2.get('prompt_cache_key')}",
    )

    # 10. Split TTL (`ttl: "1h", tail_ttl: "5m"`): static prefixes (tools, system,
    # explicit `<!-- cache_boundary -->`) keep 1h while the moving conversation tail
    # (including durable preceding tool_result) gets 5m.
    orig_split = {
        "model": "anthropic/claude-sonnet-5-6",
        "tools": TOOLS,
        "messages": [
            {"role": "system", "content": "shared system"},
            {"role": "user", "content": "shared kit\n\n<!-- cache_boundary -->\n\nverify lens"},
            {"role": "assistant", "content": None, "tool_calls": [
                {"id": "call_1", "type": "function", "function": {"name": "submit", "arguments": "{}"}},
            ]},
            {"role": "tool", "tool_call_id": "call_1", "content": "tool output"},
            {"role": "user", "content": "Elapsed: 12s · Turn 2 / 80"},
        ],
        "metadata": {
            "model_info": {"cache_policy": {"format": "anthropic", "ttl": "1h", "tail_ttl": "5m"}},
            "deployment_model_name": "claude/sonnet-5-6",
        },
    }
    split_res = asyncio.run(aether_hooks.deployment_adapter.async_pre_call_deployment_hook(orig_split, "acompletion"))
    check(split_res is not None, "anthropic split ttl: hook returned adapted dict")
    if split_res is not None:
        check(split_res["tools"][-1].get("cache_control") == one_h,
              f"anthropic split ttl: tool got 1h, got {split_res['tools']}")
        check(split_res["messages"][0]["content"][0].get("cache_control") == one_h,
              f"anthropic split ttl: system got 1h, got {split_res['messages'][0]}")
        check(split_res["messages"][1]["content"][0].get("cache_control") == one_h,
              f"anthropic split ttl: explicit cache_boundary prefix got 1h, got {split_res['messages'][1]}")
        # 4-slot cap used by tool (1), system (1), cache_boundary (1), tail user (1) -> 5m on tail
        check(split_res["messages"][4]["content"][0].get("cache_control") == five_m,
              f"anthropic split ttl: trailing user tail got 5m, got {split_res['messages'][4]}")

    orig_split_dual = {
        "model": "anthropic/claude-sonnet-5-6",
        "tools": TOOLS,
        "messages": [
            {"role": "system", "content": "shared system"},
            {"role": "user", "content": "run tool"},
            {"role": "assistant", "content": None, "tool_calls": [
                {"id": "call_1", "type": "function", "function": {"name": "submit", "arguments": "{}"}},
            ]},
            {"role": "tool", "tool_call_id": "call_1", "content": "durable tool output"},
            {"role": "user", "content": "Elapsed: 12s · Turn 2 / 80"},
        ],
        "metadata": {
            "model_info": {"cache_policy": {"format": "anthropic", "ttl": "1h", "tail_ttl": "5m"}},
            "deployment_model_name": "claude/sonnet-5-6",
        },
    }
    split_dual = asyncio.run(aether_hooks.deployment_adapter.async_pre_call_deployment_hook(orig_split_dual, "acompletion"))
    check(split_dual is not None, "anthropic split ttl dual tail: hook returned adapted dict")
    if split_dual is not None:
        check(split_dual["tools"][-1].get("cache_control") == one_h,
              f"anthropic split ttl dual tail: tool got 1h, got {split_dual['tools']}")
        check(split_dual["messages"][0]["content"][0].get("cache_control") == one_h,
              f"anthropic split ttl dual tail: system got 1h, got {split_dual['messages'][0]}")
        check(split_dual["messages"][3].get("cache_control") == five_m,
              f"anthropic split ttl dual tail: durable tool_result got 5m, got {split_dual['messages'][3]}")
        check(split_dual["messages"][4]["content"][0].get("cache_control") == five_m,
              f"anthropic split ttl dual tail: trailing user got 5m, got {split_dual['messages'][4]}")


def scenario_alibaba_cache_policy():
    print("cache policy (alibaba): system + tail ephemeral (no ttl), tools untouched")
    ephemeral = {"type": "ephemeral"}

    fake_post("/reset")
    status, _, text = post("/v1/chat/completions", {
        "model": "test/qwen-cache",
        "tools": TOOLS,
        "messages": [
            {"role": "system", "content": "qwen system"},
            {"role": "user", "content": "qwen user"},
        ],
    })
    check(status == 200, f"alibaba chat: succeeded, got {status}: {text[:300]}")
    calls = backend_calls()
    check(len(calls) == 1, f"alibaba chat: 1 backend call, got {len(calls)}")
    if calls:
        body = calls[0]["body"]
        check(all("cache_control" not in t for t in body.get("tools") or []),
              f"alibaba chat: tools untouched (no cache_control), got {body.get('tools')}")
        msgs = body.get("messages") or []
        check(msgs[0]["content"] == [{"type": "text", "text": "qwen system", "cache_control": ephemeral}],
              f"alibaba chat: system got ephemeral (no ttl), got {msgs[0]}")
        check(msgs[1]["content"] == [{"type": "text", "text": "qwen user", "cache_control": ephemeral}],
              f"alibaba chat: tail got ephemeral (no ttl), got {msgs[1]}")

    # Tool-result tail on alibaba marks tool message content part (not top-level tool msg).
    fake_post("/reset")
    status, _, text = post("/v1/chat/completions", {
        "model": "test/qwen-cache",
        "tools": TOOLS,
        "messages": [
            {"role": "system", "content": "qwen system"},
            {"role": "user", "content": "run"},
            {"role": "assistant", "content": None, "tool_calls": [
                {"id": "call_1", "type": "function", "function": {"name": "submit", "arguments": "{}"}},
            ]},
            {"role": "tool", "tool_call_id": "call_1", "content": "tool out"},
        ],
    })
    check(status == 200, f"alibaba tool tail: succeeded, got {status}: {text[:300]}")
    calls = backend_calls()
    if calls:
        msgs = calls[0]["body"].get("messages") or []
        check(msgs[-1]["content"] == [{"type": "text", "text": "tool out", "cache_control": ephemeral}]
              and "cache_control" not in msgs[-1],
              f"alibaba tool tail: tool content block marked ephemeral, got {msgs[-1]}")


def scenario_session_headers_and_zai_tool_stream():
    print("session headers + zai tool_stream: dynamic x-opencode-session, x-grok-conv-id, fallback non-bleed, tool_stream")
    # 1. OpenCode Go projects explicit header session & preserves User-Agent.
    fake_post("/reset")
    status, _, text = post(
        "/v1/chat/completions",
        {"model": "test/opencode-go", "messages": [{"role": "user", "content": "hi"}]},
        extra_headers={"X-Session-Id": "go-session-42"},
    )
    calls = backend_calls()
    hdrs = calls[0]["headers"] if calls else {}
    check(status == 200 and hdrs.get("x-opencode-session") == "go-session-42"
          and hdrs.get("user-agent") == "aether-litellm/1.0",
          f"opencode-go explicit session: headers={hdrs}, status={status}, text={text[:200]}")

    # 2. OpenCode Go without explicit header projects default KEY_PIN & preserves User-Agent.
    fake_post("/reset")
    status, _, text = post(
        "/v1/chat/completions",
        {"model": "test/opencode-go", "messages": [{"role": "user", "content": "hi"}]},
    )
    calls = backend_calls()
    hdrs = calls[0]["headers"] if calls else {}
    check(status == 200 and hdrs.get("x-opencode-session") == KEY_PIN
          and hdrs.get("user-agent") == "aether-litellm/1.0",
          f"opencode-go default session: headers={hdrs}, status={status}")

    # 3. OpenCode Go static fallback when no prompt_cache_key / session exists at all.
    import asyncio
    sys.path.insert(0, "/tmp/hooks")
    import aether_hooks
    no_sess = {
        "extra_headers": {"x-opencode-session": "aether-litellm", "User-Agent": "aether-litellm/1.0"},
        "metadata": {"model_info": {"session_header": "x-opencode-session"},
                     "deployment_model_name": "test/opencode-go-unit"},
    }
    adapted = asyncio.run(aether_hooks.deployment_adapter.async_pre_call_deployment_hook(no_sess, "acompletion"))
    check(adapted is None and no_sess["extra_headers"]["x-opencode-session"] == "aether-litellm",
          f"opencode-go static fallback preserved when no session key exists, got {adapted}")

    # 4. SuperGrok projects x-grok-conv-id.
    fake_post("/reset")
    status, _, text = post(
        "/v1/chat/completions",
        {"model": "test/supergrok", "messages": [{"role": "user", "content": "hi"}]},
        extra_headers={"X-Session-Id": "grok-conv-99"},
    )
    calls = backend_calls()
    hdrs = calls[0]["headers"] if calls else {}
    check(status == 200 and hdrs.get("x-grok-conv-id") == "grok-conv-99",
          f"supergrok x-grok-conv-id projected: headers={hdrs}, status={status}, text={text[:200]}")

    # 5. Session header does NOT bleed onto fallback leg.
    fake_post("/reset")
    status, _, text = post(
        "/v1/chat/completions",
        {"model": "moira/session-fallback", "messages": [{"role": "user", "content": "hi"}]},
        extra_headers={"X-Session-Id": "leak-check-session"},
    )
    calls = backend_calls()
    go_calls = [c for c in calls if c["body"].get("model") == "test-opencode-go-fail"]
    plain_calls = [c for c in calls if c["body"].get("model") == "test-plain"]
    check(status == 200 and bool(go_calls) and bool(plain_calls),
          f"session header fallback: primary + fallback ran, status={status}, calls={len(calls)}")
    if go_calls and plain_calls:
        check(go_calls[0]["headers"].get("x-opencode-session") == "leak-check-session",
              f"session header fallback: primary got x-opencode-session, got {go_calls[0]['headers']}")
        check("x-opencode-session" not in plain_calls[0]["headers"],
              f"session header fallback: fallback did NOT inherit x-opencode-session, got {plain_calls[0]['headers']}")

    # 6. Z.AI tool_stream: true reaches the upstream JSON body.
    fake_post("/reset")
    status, _, text = post("/v1/chat/completions", {
        "model": "test/zai-stream",
        "stream": True,
        "tools": TOOLS,
        "messages": [{"role": "user", "content": "hi"}],
    })
    calls = backend_calls()
    check(status == 200 and bool(calls) and calls[0]["body"].get("tool_stream") is True,
          f"zai tool_stream: backend saw top-level tool_stream=True, status={status}, calls={calls}, text={text[:200]}")


def scenario_filter_dialects():
    print("content_filter dialects: sensitive and refusal fail over and report as content_filter")
    # 1. End-to-end streaming failover across sensitive -> refusal -> stop.
    fake_post("/reset")
    status, _, body_text = post("/v1/chat/completions", {
        "model": "moira/dialect-filter", "stream": True,
        "messages": [{"role": "user", "content": "hi"}],
    })
    events = sse_events(body_text)
    check(status == 200 and finishes(events)[-1:] == ["stop"] and answer_text(events) == "ok",
          f"dialect filter stream: failed over to answering fallback, status={status}, finishes={finishes(events)}, text={answer_text(events)!r}")
    check(called_models() == ["test-filter-sensitive", "test-filter-refusal", "test-step-stream"],
          f"dialect filter stream: called sensitive -> refusal -> step, got {called_models()}")
    check(reports() == [
        {"model": "test/filter-sensitive", "reason": "content_filter", "session_id": KEY_PIN},
        {"model": "test/filter-refusal", "reason": "content_filter", "session_id": KEY_PIN},
    ], f"dialect filter stream: both reported as content_filter, got {reports()}")

    # 2. End-to-end non-streaming failover across sensitive -> refusal -> stop.
    fake_post("/reset")
    status, _, body_text = post("/v1/chat/completions", {
        "model": "moira/dialect-filter",
        "messages": [{"role": "user", "content": "hi"}],
    })
    body = json.loads(body_text) if status == 200 else {}
    choice = (body.get("choices") or [{}])[0]
    check(status == 200 and choice.get("finish_reason") == "stop"
          and (choice.get("message") or {}).get("content") == "ok",
          f"dialect filter non-stream: failed over to answering fallback, got {status} {choice}")
    check(reports() == [
        {"model": "test/filter-sensitive", "reason": "content_filter", "session_id": KEY_PIN},
        {"model": "test/filter-refusal", "reason": "content_filter", "session_id": KEY_PIN},
    ], f"dialect filter non-stream: both reported as content_filter, got {reports()}")

    # 3. Direct unit check with unmapped raw 'sensitive' and 'refusal' finish_reason objects.
    import asyncio
    from types import SimpleNamespace
    import httpx
    from litellm.proxy import proxy_server

    sys.path.insert(0, "/tmp/hooks")
    import aether_hooks

    class MoiraSpy:
        def __init__(self):
            self.posts = []

        async def post(self, url, json=None, headers=None):
            self.posts.append(json)
            return httpx.Response(204)

    def raw_chunk(content=None, finish=None):
        delta = SimpleNamespace(content=content, reasoning_content=None, tool_calls=None, function_call=None)
        return SimpleNamespace(choices=[SimpleNamespace(delta=delta, finish_reason=finish)])

    def raw_resp(content, finish):
        return SimpleNamespace(choices=[SimpleNamespace(message=SimpleNamespace(content=content), finish_reason=finish)])

    async def stream_of(reason):
        yield raw_chunk(finish=reason)

    async def ok_stream():
        yield raw_chunk(content="recovered", finish="stop")

    class FakeRouter:
        def __init__(self, streaming):
            self.streaming = streaming
            self.calls = []

        async def acompletion(self, **kwargs):
            self.calls.append(kwargs["model"])
            return ok_stream() if self.streaming else raw_resp("recovered", "stop")

    async def run_raw():
        prev_client = aether_hooks._moira_client
        prev_router = proxy_server.llm_router
        try:
            for raw_reason in ("sensitive", "refusal"):
                spy = MoiraSpy()
                router = FakeRouter(streaming=True)
                aether_hooks._moira_client = spy
                proxy_server.llm_router = router
                data = {
                    "model": "zai/glm-5.4",
                    "fallbacks": ["test/step-stream"],
                    "prompt_cache_key": "sess-raw",
                    "metadata": {"moira_efforts": {"zai/glm-5.4": "high", "test/step-stream": "high"}},
                }
                got = [c async for c in aether_hooks.content_filter_failover._guard(stream_of(raw_reason), data)]
                check(router.calls == ["test/step-stream"]
                      and "".join(c.choices[0].delta.content or "" for c in got) == "recovered",
                      f"raw stream {raw_reason}: failed over to fallback")
                check(spy.posts == [{"model": "zai/glm-5.4", "reason": "content_filter", "session_id": "sess-raw"}],
                      f"raw stream {raw_reason}: reported as content_filter, got {spy.posts}")

                spy2 = MoiraSpy()
                router2 = FakeRouter(streaming=False)
                aether_hooks._moira_client = spy2
                proxy_server.llm_router = router2
                resp = await aether_hooks.content_filter_failover.async_post_call_success_hook(
                    dict(data), None, raw_resp("", raw_reason),
                )
                check(router2.calls == ["test/step-stream"] and resp.choices[0].finish_reason == "stop",
                      f"raw non-stream {raw_reason}: failed over to fallback")
                check(spy2.posts == [{"model": "zai/glm-5.4", "reason": "content_filter", "session_id": "sess-raw"}],
                      f"raw non-stream {raw_reason}: reported as content_filter, got {spy2.posts}")
        finally:
            aether_hooks._moira_client = prev_client
            proxy_server.llm_router = prev_router

    asyncio.run(run_raw())


def scenario_dcr_register_disabled():
    print("== scenario: unauthenticated RFC 7591 /register disabled ==")
    payload = json.dumps({"redirect_uris": ["https://attacker.example/cb"]}).encode()
    for path in ("/register", "/pop/register"):
        req = urllib.request.Request(
            f"{PROXY}{path}",
            data=payload,
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=10) as resp:
                status, body = resp.status, resp.read().decode()
        except urllib.error.HTTPError as err:
            status, body = err.code, err.read().decode()
        check(status == 403, f"POST {path}: expected 403, got {status} ({body!r})")
        check("llm_dcrc_" not in body, f"POST {path}: must not mint llm_dcrc_ client, got {body!r}")


def scenario_multimodal_embeddings_and_rerank():
    import math

    print("== scenario: llama_mm multimodal embeddings + MRL + multimodal rerank ==")

    def proxy_post(path, payload):
        status, _, raw = post(path, payload)
        try:
            return status, json.loads(raw)
        except Exception:
            return status, raw

    # 1. Text-only fast path stays on /v1/embeddings and slices 4096 -> 1024 unit norm.
    fake_post("/reset")
    status, body = proxy_post("/v1/embeddings", {
        "model": "test/wemm-1024",
        "input": ["alpha", "beta"],
    })
    check(status == 200, f"text fast path status: expected 200, got {status} ({body!r})")
    reqs = backend_calls()
    check(len(reqs) == 1 and reqs[0]["path"] == "/v1/embeddings",
          f"text fast path routed to /v1/embeddings, got {[r['path'] for r in reqs]}")
    check(reqs[0]["body"].get("input") == ["alpha", "beta"],
          f"text fast path forwarded plain inputs, got {reqs[0]['body']}")
    check(len(body["data"]) == 2 and len(body["data"][0]["embedding"]) == 1024,
          f"text fast path MRL sliced to 1024-d, got {len(body['data'][0]['embedding'])}")
    norm0 = math.sqrt(sum(x * x for x in body["data"][0]["embedding"]))
    check(abs(norm0 - 1.0) < 1e-5, f"text fast path L2 unit norm ~1.0, got {norm0}")

    # 2. Mixed multimodal batch translates to /upstream/wemm-embedding-omni-9b/embedding,
    #    preserves item order even when backend replies reversed, and applies MRL 1024-d.
    fake_post("/reset")
    status, body = proxy_post("/v1/embeddings", {
        "model": "test/wemm-1024",
        "input": [
            "plain text",
            "data:image/png;base64,QUJD",
            {"text": "diagram caption", "image": "data:image/png;base64,REVG"},
            [
                {"type": "text", "text": "slide title"},
                {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,R0hJ"}},
            ],
        ],
    })
    check(status == 200, f"multimodal batch status: expected 200, got {status} ({body!r})")
    reqs = backend_calls()
    check(len(reqs) == 1 and reqs[0]["path"] == "/upstream/wemm-embedding-omni-9b/embedding",
          f"multimodal batch routed to /upstream/.../embedding, got {[r['path'] for r in reqs]}")
    expected_content = [
        "plain text",
        {"prompt_string": "<__media__>", "multimodal_data": ["QUJD"]},
        {"prompt_string": "<__media__>\ndiagram caption", "multimodal_data": ["REVG"]},
        {"prompt_string": "slide title\n<__media__>", "multimodal_data": ["R0hJ"]},
    ]
    check(reqs[0]["body"].get("content") == expected_content,
          f"multimodal content translation mismatch:\n got: {reqs[0]['body'].get('content')}\n exp: {expected_content}")
    check(len(body["data"]) == 4, f"multimodal batch returned 4 vectors, got {len(body['data'])}")
    for idx, item in enumerate(body["data"]):
        vec = item["embedding"]
        check(item["index"] == idx, f"multimodal index[{idx}] sorted in order, got {item['index']}")
        check(len(vec) == 1024, f"multimodal vec[{idx}] MRL sliced to 1024-d, got {len(vec)}")
        # Peak coordinate must sit at `idx` (proves reverse-ordered backend response was sorted cleanly).
        peak = max(range(len(vec)), key=lambda j: vec[j])
        check(peak == idx, f"multimodal vec[{idx}] peak at {idx}, got {peak}")
        norm = math.sqrt(sum(x * x for x in vec))
        check(abs(norm - 1.0) < 1e-5, f"multimodal vec[{idx}] L2 unit norm ~1.0, got {norm}")

    # 3. Explicit MRL dimensions (256) and :4096 passthrough.
    fake_post("/reset")
    status, body = proxy_post("/v1/embeddings", {
        "model": "test/wemm-1024",
        "dimensions": 256,
        "input": ["data:image/png;base64,QUJD"],
    })
    check(status == 200 and len(body["data"][0]["embedding"]) == 256,
          f"explicit MRL dimensions=256 failed: status={status} len={len(body['data'][0]['embedding']) if status == 200 else None}")

    fake_post("/reset")
    status, body = proxy_post("/v1/embeddings", {
        "model": "test/wemm-4096",
        "input": ["data:image/png;base64,QUJD"],
    })
    check(status == 200 and len(body["data"][0]["embedding"]) == 4096,
          f":4096 passthrough failed: status={status} len={len(body['data'][0]['embedding']) if status == 200 else None}")

    # 4. SSRF guard: remote http(s) URLs in multimodal inputs are rejected with 400 before backend.
    fake_post("/reset")
    status, _ = proxy_post("/v1/embeddings", {
        "model": "test/wemm-1024",
        "input": [{"image": "https://evil.example/secret.png"}],
    })
    check(status == 400, f"remote image URL must return 400, got {status}")
    check(len(backend_calls()) == 0, f"remote image URL must not hit backend, got {len(backend_calls())} req(s)")

    # 5. Multimodal /v1/rerank: both dict query and dict documents reach backend intact.
    fake_post("/reset")
    mm_query = {"text": "match red square", "image": "data:image/png;base64,QUJD"}
    mm_docs = [
        {"text": "red", "image": "data:image/png;base64,QUJD"},
        {"text": "blue", "image": "data:image/png;base64,REVG"},
    ]
    status, body = proxy_post("/v1/rerank", {
        "model": "test/vl-reranker",
        "query": mm_query,
        "documents": mm_docs,
    })
    check(status == 200, f"multimodal rerank status: expected 200, got {status} ({body!r})")
    reqs = backend_calls()
    check(len(reqs) == 1 and reqs[0]["path"].endswith("/rerank"),
          f"multimodal rerank routed to /rerank, got {[r['path'] for r in reqs]}")
    check(reqs[0]["body"].get("query") == mm_query,
          f"multimodal rerank query preserved, got {reqs[0]['body'].get('query')}")
    check(reqs[0]["body"].get("documents") == mm_docs,
          f"multimodal rerank documents preserved, got {reqs[0]['body'].get('documents')}")
    check(len(body.get("results", [])) == 2,
          f"multimodal rerank returned 2 scores, got {body}")


def scenario_chatgpt_cacheable_system_prompt():
    print("== scenario: ChatGPT/Codex moves system instructions into cacheable developer input ==")
    minimal = "You are a helpful assistant."

    def first_input_text(item):
        content = item.get("content") if isinstance(item, dict) else None
        if isinstance(content, str):
            return content
        if isinstance(content, list) and content and isinstance(content[0], dict):
            return content[0].get("text")
        return None

    # 1. /v1/chat/completions with string system message -> developer item at input[0],
    #    minimal instructions (no 7.5 KB Codex preamble), prompt_cache_key -> session_id.
    fake_post("/reset")
    status, _, raw = post("/v1/chat/completions", {
        "model": "test/chatgpt-astra",
        "prompt_cache_key": "sess-astra-1",
        "messages": [
            {"role": "system", "content": "You are Daimyo agent alpha."},
            {"role": "user", "content": "hi"},
        ],
    })
    check(status == 200, f"chatgpt chat system status: expected 200, got {status} ({raw[:200]!r})")
    reqs = backend_calls()
    check(len(reqs) == 1, f"chatgpt chat system backend calls: expected 1, got {len(reqs)}")
    if reqs:
        body, hdrs = reqs[0]["body"], reqs[0]["headers"]
        check(body.get("instructions") == minimal,
              f"chatgpt chat system instructions: expected {minimal!r}, got {body.get('instructions')!r}")
        inp = body.get("input") or []
        check(len(inp) == 2 and inp[0].get("role") == "developer"
              and first_input_text(inp[0]) == "You are Daimyo agent alpha."
              and inp[1].get("role") == "user",
              f"chatgpt chat system input order/role mismatch: {inp!r}")
        check(hdrs.get("session_id") == "sess-astra-1",
              f"chatgpt chat session_id header: expected 'sess-astra-1', got {hdrs.get('session_id')!r}")

    # 2. /v1/chat/completions with block-list system + explicit developer + user:
    #    system_as_string joins the text blocks, LiteLLM's chat-to-responses bridge
    #    merges leading system + developer into instructions, and our hook moves the
    #    combined prompt into a single cacheable developer item before the user turn.
    fake_post("/reset")
    status, _, raw = post("/v1/chat/completions", {
        "model": "test/chatgpt-astra",
        "messages": [
            {"role": "system", "content": [{"type": "text", "text": "Part A"}, {"type": "text", "text": "Part B"}]},
            {"role": "developer", "content": "Extra dev rule"},
            {"role": "user", "content": "go"},
        ],
    })
    check(status == 200, f"chatgpt chat block+dev status: expected 200, got {status} ({raw[:200]!r})")
    reqs = backend_calls()
    if reqs:
        body = reqs[0]["body"]
        inp = body.get("input") or []
        check(body.get("instructions") == minimal,
              f"chatgpt chat block+dev instructions: got {body.get('instructions')!r}")
        dev_text = first_input_text(inp[0]) if inp else None
        check(len(inp) == 2
              and inp[0].get("role") == "developer"
              and dev_text is not None
              and "Part A\n\nPart B" in dev_text and "Extra dev rule" in dev_text
              and inp[1].get("role") == "user",
              f"chatgpt chat block+dev input mismatch: {inp!r}")

    # 3. /v1/chat/completions with no system message sends minimal instructions and no empty developer item.
    fake_post("/reset")
    status, _, raw = post("/v1/chat/completions", {
        "model": "test/chatgpt-astra",
        "messages": [{"role": "user", "content": "bare user"}],
    })
    check(status == 200, f"chatgpt chat no-system status: expected 200, got {status} ({raw[:200]!r})")
    reqs = backend_calls()
    if reqs:
        body = reqs[0]["body"]
        inp = body.get("input") or []
        check(body.get("instructions") == minimal,
              f"chatgpt chat no-system instructions: got {body.get('instructions')!r}")
        check(len(inp) == 1 and inp[0].get("role") == "user",
              f"chatgpt chat no-system input must stay user-only: {inp!r}")

    # 4. /v1/responses with caller instructions and string input moves instructions to developer input[0].
    fake_post("/reset")
    status, _, raw = post("/v1/responses", {
        "model": "test/chatgpt-astra",
        "instructions": "Strict responses policy.",
        "input": "hello responses",
    })
    check(status == 200, f"chatgpt responses status: expected 200, got {status} ({raw[:200]!r})")
    reqs = backend_calls()
    if reqs:
        body = reqs[0]["body"]
        inp = body.get("input") or []
        check(body.get("instructions") == minimal,
              f"chatgpt responses instructions: got {body.get('instructions')!r}")
        check(len(inp) == 2
              and inp[0].get("role") == "developer" and first_input_text(inp[0]) == "Strict responses policy."
              and inp[1].get("role") == "user",
              f"chatgpt responses input mismatch: {inp!r}")

    # 5. /v1/responses with previous_response_id leaves instructions out of input.
    fake_post("/reset")
    status, _, raw = post("/v1/responses", {
        "model": "test/chatgpt-astra",
        "previous_response_id": "resp_prev",
        "instructions": "Continue carefully.",
        "input": [{"role": "user", "content": "next"}],
    })
    check(status == 200, f"chatgpt responses prev_id status: expected 200, got {status} ({raw[:200]!r})")
    reqs = backend_calls()
    if reqs:
        body = reqs[0]["body"]
        inp = body.get("input") or []
        check(len(inp) == 1 and inp[0].get("role") == "user",
              f"chatgpt prev_id must not inject developer item: {inp!r}")
        check("Continue carefully." in (body.get("instructions") or ""),
              f"chatgpt prev_id must keep instructions: {body.get('instructions')!r}")

    # 6. Responses-Lite header passes caller instructions through untouched (no developer injection).
    import aether_hooks  # noqa: F401 - ensures hook is installed in test process
    from litellm.llms.chatgpt.responses.transformation import ChatGPTResponsesAPIConfig
    from litellm.types.router import GenericLiteLLMParams

    lite_payload = ChatGPTResponsesAPIConfig().transform_responses_api_request(
        "gpt-6.3-astra",
        [{"role": "user", "content": "lite"}],
        {"instructions": "Codex lite instructions."},
        GenericLiteLLMParams(),
        {"x-openai-internal-codex-responses-lite": "1"},
    )
    lite_inp = lite_payload.get("input") or []
    check(len(lite_inp) == 1 and lite_inp[0].get("role") == "user",
          f"chatgpt responses-lite must not inject developer item: {lite_inp!r}")
    check("Codex lite instructions." in (lite_payload.get("instructions") or ""),
          f"chatgpt responses-lite must keep instructions: {lite_payload.get('instructions')!r}")

    # 7. Non-chatgpt Responses deployment (openai/) is untouched.
    fake_post("/reset")
    status, _, raw = post("/v1/responses", {
        "model": "test/parallel-args",
        "instructions": "OpenAI native instructions.",
        "input": [{"role": "user", "content": "plain"}],
    })
    check(status == 200, f"non-chatgpt responses status: expected 200, got {status} ({raw[:200]!r})")
    reqs = backend_calls()
    if reqs:
        body = reqs[0]["body"]
        inp = body.get("input") or []
        check(body.get("instructions") == "OpenAI native instructions.",
              f"non-chatgpt responses instructions must stay untouched: {body.get('instructions')!r}")
        check(len(inp) == 1 and inp[0].get("role") == "user",
              f"non-chatgpt responses input must stay untouched: {inp!r}")


def scenario_default_max_output_tokens_and_length_failover():
    print("default_max_output_tokens injects a single cap when omitted and respects caller keys")
    fake_post("/reset")
    status, _, body_text = post("/v1/chat/completions", {
        "model": "test/supergrok",
        "messages": [{"role": "user", "content": "hi"}],
    })
    check(status == 200, f"default cap omitted: expected 200, got {status}: {body_text[:300]}")
    calls = [c["body"] for c in backend_calls() if c["path"].endswith("chat/completions")]
    check(bool(calls) and calls[0].get("max_tokens") == 32768 and "max_completion_tokens" not in calls[0],
          f"default cap omitted: expected single max_tokens=32768, got {calls and calls[0]}")

    fake_post("/reset")
    status, _, body_text = post("/v1/chat/completions", {
        "model": "test/supergrok",
        "max_completion_tokens": 512,
        "messages": [{"role": "user", "content": "hi"}],
    })
    check(status == 200, f"default cap caller max_completion_tokens: expected 200, got {status}: {body_text[:300]}")
    calls = [c["body"] for c in backend_calls() if c["path"].endswith("chat/completions")]
    check(bool(calls) and calls[0].get("max_completion_tokens") == 512 and "max_tokens" not in calls[0],
          f"default cap caller max_completion_tokens: must not inject conflicting max_tokens, got {calls and calls[0]}")

    fake_post("/reset")
    status, _, body_text = post("/v1/chat/completions", {
        "model": "test/supergrok",
        "max_tokens": 200000,
        "messages": [{"role": "user", "content": "hi"}],
    })
    check(status == 200, f"default cap clamp: expected 200, got {status}: {body_text[:300]}")
    calls = [c["body"] for c in backend_calls() if c["path"].endswith("chat/completions")]
    check(bool(calls) and calls[0].get("max_tokens") == 32768,
          f"default cap clamp: expected max_tokens=32768, got {calls and calls[0]}")

    print("finish_reason=length before any answer fails over without reporting an unknown Moira reason")
    fake_post("/reset")
    status, _, body_text = post("/v1/chat/completions", {
        "model": "moira/length-early", "user": "s-len-early", "stream": True,
        "messages": [{"role": "user", "content": "hi"}],
    })
    events = sse_events(body_text)
    check(status == 200, f"length early: expected 200, got {status}: {body_text[:300]}")
    check(finishes(events)[-1:] == ["stop"] and answer_text(events) == "ok",
          f"length early: expected fallback stop/'ok', got {finishes(events)} {answer_text(events)!r}")
    check(called_models() == ["test-length-early", "test-step-stream"],
          f"length early: expected failover to step-stream, got {called_models()}")
    check(reports() == [], f"length early: must not POST unknown reason to Moira /report, got {reports()}")

    fake_post("/reset")
    status, _, body_text = post("/v1/chat/completions", {
        "model": "moira/length-late", "user": "s-len-late", "stream": True,
        "messages": [{"role": "user", "content": "hi"}],
    })
    events = sse_events(body_text)
    check(status == 200 and finishes(events) == ["length"] and answer_text(events) == "partial",
          f"length late: must pass through partial answer untouched, got {status} {finishes(events)} {answer_text(events)!r}")
    check(called_models() == ["test-length-late"], f"length late: no second answer spliced in, got {called_models()}")
    check(reports() == [], f"length late: no /report, got {reports()}")

    fake_post("/reset")
    status, _, body_text = post("/v1/chat/completions", {
        "model": "moira/length-early", "user": "s-len-nonstream",
        "messages": [{"role": "user", "content": "hi"}],
    })
    body = json.loads(body_text) if status == 200 else {}
    choice = (body.get("choices") or [{}])[0]
    check(status == 200 and choice.get("finish_reason") == "stop" and (choice.get("message") or {}).get("content") == "ok",
          f"length non-stream: expected fallback answer, got {status} {choice}")
    check(reports() == [], f"length non-stream: no /report, got {reports()}")


def main():
    scenario_capped_fail_closed()
    scenario_dcr_register_disabled()
    scenario_multimodal_embeddings_and_rerank()
    scenario_chatgpt_cacheable_system_prompt()
    scenario_cache_key_wire()
    scenario_prompt_cache_key()
    scenario_cache_key_header_and_clamp_wire()
    scenario_chat()
    scenario_stream()
    scenario_responses()
    scenario_refuse()
    scenario_noop()
    scenario_pinned_effort()
    scenario_anthropic_cache_policy()
    scenario_alibaba_cache_policy()
    scenario_session_headers_and_zai_tool_stream()
    scenario_logs()
    scenario_filter_early()
    scenario_filter_late()
    scenario_filter_nonstream()
    scenario_filter_unrouted()
    scenario_filter_dialects()
    scenario_default_max_output_tokens_and_length_failover()
    scenario_team_bound()
    scenario_stream_timeout()
    scenario_parallel_done_only_arguments()
    if failures:
        print(f"\n{len(failures)} assertion(s) FAILED", file=sys.stderr)
        return 1
    print("\nall contract assertions passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
