"""Local startup bound, on a second proxy with the production router values.

`startup.py CONFIG` prints that proxy's config: the callbacks of CONFIG, the
router and global values of litellm_config.yaml.tftpl, the six local routes
with the template's startup policy, and `test/control`, which differs from them
only by having no policy. Without an argument it runs the cases.

Every time limit is divided by SCALE. Retry counts are not scaled. One route
keeps the unscaled 150 s so a case can show that value at the HTTP client.
"""
import json
import sys
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

import yaml

from test_contract import KEY, PROXY, backend_calls, check, control, failures, fake_post, reports

SCALE = 10
BOUND = 150 / SCALE  # the template value
LIMIT = 155 / SCALE  # the caller must hold the failure by then
LOADS = (209 / SCALE, 346 / SCALE)  # the observed load and queued request
COOLDOWN = 5  # production router value, not scaled
LOCAL = ["aether/" + name for name in (
    "mistral-5-nano", "mistral-5-nano:think", "qwen4-35b-a3b",
    "qwen4-35b-a3b:code", "qwen4-35b-a3b:think", "qwen4-35b-a3b:xhigh",
)]
HELLO = [{"role": "user", "content": "hello"}]
ENDPOINTS = {
    "/v1/chat/completions": {"messages": HELLO},
    "/v1/messages": {"messages": HELLO, "max_tokens": 16},
    "/v1/responses": {"input": "hello"},
}


def config(source):
    with open(source) as handle:
        cfg = yaml.safe_load(handle)
    cfg["litellm_settings"]["request_timeout"] = 120 // SCALE
    cfg["router_settings"] = {
        "num_retries": 3, "max_fallbacks": 3, "timeout": 120 // SCALE, "retry_after": 0,
        "allowed_fails": 1, "cooldown_time": COOLDOWN, "routing_strategy": "simple-shuffle",
    }

    def route(name, bound=None, model="startup"):
        params = {"model": "openai/" + model, "api_key": "test-key",
                  "api_base": "http://127.0.0.1:9000/v1", "use_chat_completions_api": True}
        info = {"mode": "chat"}
        if bound:
            params.update(timeout=bound, stream_timeout=bound, num_retries=0)
            info["startup_timeout"] = bound
        return {"model_name": name, "litellm_params": params, "model_info": info}

    cfg["model_list"] = [route(name, int(BOUND)) for name in LOCAL] + [
        route("test/control"),
        route("test/production-bound", 150),
        route("test/filter-early", model="test-filter-early"),
        route("moira/startup"),
    ]
    yaml.safe_dump(cfg, sys.stdout)


def send(path, model, stream, body=None, headers=None):
    """One caller request: status, whole body, seconds until the body ended."""
    payload = {**ENDPOINTS[path], "model": model, "stream": stream, **(body or {})}
    request = urllib.request.Request(
        PROXY + path, data=json.dumps(payload).encode(), method="POST",
        headers={"Content-Type": "application/json", "Authorization": f"Bearer {KEY}", **(headers or {})},
    )
    started = time.monotonic()
    try:
        with urllib.request.urlopen(request, timeout=120) as response:
            status, raw = response.status, response.read()
    except urllib.error.HTTPError as error:
        status, raw = error.code, error.read()
    return status, raw.decode(), time.monotonic() - started


def fresh(**settings):
    """Let the last case's cooldown end, then arm the backend."""
    time.sleep(COOLDOWN + 0.5)
    fake_post("/reset")
    control(**settings)


def local_calls():
    return [call for call in backend_calls() if call["body"].get("model") == "startup"]


def timed_out(label, path, model, stream, silence, limit=LIMIT, **kwargs):
    fresh(silence=silence)
    status, body, seconds = send(path, model, stream, **kwargs)
    calls = len(local_calls())
    seen = f"status {status}, {calls} backend request(s), {seconds:.1f}s: {body[:200]}"
    check(status == 504 and calls == 1 and seconds <= limit and "error" in json.loads(body),
          f"{label}: {path} {model} stream={stream} ({seen})")
    return seconds


def every_local_route():
    """All six routes at once: each has its own cooldown. The prompt names the caller."""
    fresh(silence=LOADS[0])

    def run(index, route):
        prompt = [{"role": "user", "content": route}]
        return send("/v1/chat/completions", route, index % 2 == 1, body={"messages": prompt})

    with ThreadPoolExecutor(len(LOCAL)) as pool:
        results = list(pool.map(run, range(len(LOCAL)), LOCAL))
    sent = [call["body"]["messages"][-1]["content"] for call in local_calls()]
    for route, (status, body, seconds) in zip(LOCAL, results):
        check(status == 504 and sent.count(route) == 1 and seconds <= LIMIT and "error" in json.loads(body),
              f"silent backend: {route} (status {status}, {sent.count(route)} backend request(s), {seconds:.1f}s)")


def stream_timeout(body):
    events = [json.loads(line[6:]) for line in body.splitlines()
              if line.startswith("data: ") and line != "data: [DONE]"]
    return events and str(events[-1].get("error", {}).get("code")) == "504"


def policy():
    every_local_route()
    # a: the observed load and the observed queued request.
    for silence in LOADS:
        for stream in (False, True):
            timed_out(f"silent {silence}s", "/v1/chat/completions", "aether/qwen4-35b-a3b", stream, silence)
    # b: the other two entry points.
    for path in ("/v1/messages", "/v1/responses"):
        for stream in (False, True):
            timed_out("silent backend", path, "aether/qwen4-35b-a3b", stream, LOADS[0])
    # c: a caller cannot extend the bound or add attempts.
    longer = 600 / SCALE
    body = {"timeout": longer, "stream_timeout": longer, "request_timeout": longer,
            "num_retries": 3, "max_retries": 3}
    headers = {"x-litellm-timeout": str(longer), "x-litellm-stream-timeout": str(longer),
               "x-litellm-num-retries": "3"}
    for stream in (False, True):
        timed_out("body override", "/v1/chat/completions", "aether/qwen4-35b-a3b", stream, LOADS[0], body=body)
        timed_out("header override", "/v1/chat/completions", "aether/qwen4-35b-a3b", stream, LOADS[0], headers=headers)
    for path in ("/v1/messages", "/v1/responses"):
        timed_out("body and header override", path, "aether/qwen4-35b-a3b", False, LOADS[0],
                  body=body, headers=headers)
    for stream in (False, True):
        timed_out("fallback to itself", "/v1/chat/completions", "aether/qwen4-35b-a3b", stream, LOADS[0],
                  body={"fallbacks": ["aether/qwen4-35b-a3b"], "num_retries": 3})
    for stream in (False, True):
        timed_out("shorter caller timeout", "/v1/chat/completions", "aether/qwen4-35b-a3b", stream,
                  LOADS[0], limit=BOUND - 5, body={"timeout": 5, "stream_timeout": 5})

    # d: Moira's own failover calls the router directly, with the caller's fields.
    override = {"timeout": 600 / SCALE, "stream_timeout": 600 / SCALE, "num_retries": 3}
    fresh(silence=LOADS[1])
    status, body, _ = send("/v1/chat/completions", "moira/startup", True, body=override)
    ended = time.monotonic()
    calls = local_calls()
    taken = ended - calls[0]["start"] if calls else -1
    # The first leg sent reasoning, so the error must be in the stream.
    check(status == 200 and "reasoning_content" in body and stream_timeout(body)
          and len(calls) == 1 and taken <= LIMIT,
          f"Moira failover to a silent local leg (status {status}, {len(calls)} local request(s), "
          f"{taken:.1f}s from the local attempt: {body[:300]})")
    check([r["model"] for r in reports()][:1] == ["test/filter-early"], f"first leg reported ({reports()})")

    # Bytes already sent: the status stays 200 and the stream says 504.
    fresh(stall_after_first=LOADS[0])
    status, body, seconds = send("/v1/chat/completions", "aether/qwen4-35b-a3b", True, body=override)
    check(status == 200 and "ready" in body and stream_timeout(body)
          and len(local_calls()) == 1 and seconds <= LIMIT,
          f"stall after the first chunk (status {status}, {seconds:.1f}s: {body[-400:]})")

    # e and f: a late answer inside the bound, and a long stream that keeps going.
    for stream in (False, True):
        fresh(silence=100 / SCALE)
        status, body, seconds = send("/v1/chat/completions", "aether/qwen4-35b-a3b", stream)
        check(status == 200 and "ready" in body, f"answer before the bound, stream={stream} ({status}, {seconds:.1f}s)")
    fresh(ticks=int(BOUND) + 5)
    status, body, seconds = send("/v1/chat/completions", "aether/qwen4-35b-a3b", True)
    check(status == 200 and "[DONE]" in body and '"error"' not in body and seconds > BOUND,
          f"active stream longer than the bound ({status}, {seconds:.1f}s)")

    # The router can reject this request or admit a new bounded attempt.
    timed_out("before cooldown", "/v1/chat/completions", "aether/qwen4-35b-a3b", False, LOADS[0])
    status, body, seconds = send("/v1/chat/completions", "aether/qwen4-35b-a3b", False)
    calls = len(local_calls())
    check((status == 429 and calls == 1 and seconds < COOLDOWN)
          or (status == 504 and calls == 2 and seconds <= LIMIT and "error" in json.loads(body)),
          f"request immediately after timeout ({status}, {calls} total calls, {seconds:.1f}s)")

    # The unscaled template value reaches the HTTP client.
    for stream in (False, True):
        fresh()
        status, _, _ = send("/v1/chat/completions", "test/production-bound", stream,
                            body={"timeout": 600, "stream_timeout": 600})
        sent = [call["headers"].get("x-stainless-read-timeout") for call in local_calls()]
        check(status == 200 and [float(v) for v in sent] == [150.0],
              f"150s reaches the HTTP client, stream={stream} ({status}, {sent})")


def controls():
    """Same router, same silent backend, no route policy: the router retries."""
    for stream in (False, True):
        fresh(silence=LOADS[1])
        status, body, seconds = send("/v1/chat/completions", "test/control", stream)
        calls = len(local_calls())
        check(calls > 1 and status == 408,
              f"control stream={stream} ({status}, {calls} backend requests, {seconds:.1f}s)")


if __name__ == "__main__":
    if len(sys.argv) > 1:
        config(sys.argv[1])
    else:
        controls()
        policy()
        if failures:
            sys.exit(f"{len(failures)} startup contract checks failed")
        print("all startup contract checks passed")
