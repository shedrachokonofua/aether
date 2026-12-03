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
5. parallel tool calls bridged from a Responses backend that sends arguments
   only on function_call_arguments.done reach the chat client with their
   arguments, exactly once each.

Exit 0 = all assertions passed; 1 = at least one failed.
"""

import hashlib
import json
import sys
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


def post(path, payload):
    request = urllib.request.Request(
        PROXY + path,
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json",
                 "Authorization": f"Bearer {KEY}"},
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
         "model_info": {"team_id": "seven30"} if name == "test/owned" else {}}
        for name in ("moira/frontier", "router/pool", "test/claude-opus", "test/gpt", "test/kimi", "test/owned")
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

    outcome, payloads, data = call(route)
    check(payloads and payloads[0]["allowed_models"] == ["test/claude-opus", "test/gpt", "test/kimi"],
          f"team bound: a key without a team reaches every model but another team's own, got {payloads}")
    check(data.get("fallbacks") == ["test/claude-opus", "test/kimi"],
          f"team bound: a key without a team keeps Moira's fallbacks, got {data}")

    outcome, payloads, _ = call(route, team_id="personal", team_models=[])
    check(payloads and payloads[0]["allowed_models"] == ["test/claude-opus", "test/gpt", "test/kimi"],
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


def main():
    scenario_cache_key_wire()
    scenario_prompt_cache_key()
    scenario_chat()
    scenario_stream()
    scenario_responses()
    scenario_refuse()
    scenario_noop()
    scenario_pinned_effort()
    scenario_logs()
    scenario_filter_early()
    scenario_filter_late()
    scenario_filter_nonstream()
    scenario_filter_unrouted()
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
