"""Fake OpenAI-compatible backends and a fake Moira for the contract test.

Stdlib only (the LiteLLM image has python, no curl, no test deps). One server
plays every upstream so each leg is recognised by the `model` field LiteLLM
sends (litellm_params.model minus the provider prefix):

- POST /decide                Moira decision per request envelope: moira/flash
                              refuses (429 + retry_after_s), moira/strong
                              routes to a failing MiMo leg with the matching
                              Step leg as request fallback; moira/frontier,
                              moira/balanced and moira/cyber route to
                              content-filtered legs (see FILTER_ROUTES).
- POST /report                records Moira reports (GET /reports lists them).
- POST /v1/chat/completions   records the body; MiMo legs answer 429 so the
                              router falls back, filter legs end with
                              finish_reason content_filter (early: after
                              reasoning only; late: after answer text),
                              everything else answers a canned completion
                              (SSE when body["stream"]).
- POST /v1/responses          same, canned Responses object.
- GET  /requests              recorded backend bodies, in call order.
- POST /control               overrides /decide: {"fail": "500"|"timeout"} or
                              {"answer": {...}}; an answer's lease_id "$request"
                              is the request's request_id, as real Moira sets it.
- POST /release, /usage       recorded with /report (GET /callbacks).
- POST /reset                 clear records between scenarios.
"""

import json
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = 9000
REQUESTS = []
REPORTS = []
CALLBACKS = []  # every /report, /release and /usage, with its path
DECISIONS = []
CONTROL = {}

# Legs that answer 429 so the router falls back to the paired fallback leg.
FAILING = {
    "test-mimo-chat", "test-mimo-stream", "test-mimo-resp",
    "test-claude-fail", "test-opencode-go-fail",
}
# Legs whose answer ends with a content-filtered finish_reason before any
# answer text (reasoning only) or after some.
FILTER_EARLY = {"test-filter-early", "test-filter-early-b"}
FILTER_LATE = {"test-filter-late", "test-length-late"}
FILTER_FINISH_REASON = {
    "test-filter-early": "content_filter",
    "test-filter-early-b": "content_filter",
    "test-filter-late": "content_filter",
    "test-filter-sensitive": "sensitive",
    "test-filter-refusal": "refusal",
    "test-length-early": "length",
    "test-length-late": "length",
}
# Responses leg streaming parallel tool calls with arguments only on the
# function_call_arguments.done event (the ChatGPT/Codex backend's shape).
PARALLEL_ARGS = "test-parallel-args"

SCENARIOS = {
    "chat": ("test/mimo-chat", ["test/step-chat"]),
    "stream": ("test/mimo-stream", ["test/step-stream"]),
    "responses": ("test/mimo-resp", ["test/step-resp"]),
}

# Requested tier -> (model, fallbacks) for custom Moira scenarios.
FILTER_ROUTES = {
    "moira/startup": ("test/filter-early", ["aether/qwen4-35b-a3b"]),
    "moira/frontier": ("test/filter-early", ["test/filter-early-b", "test/step-stream"]),
    "moira/balanced": ("test/filter-late", ["test/step-stream"]),
    "moira/cyber": ("test/filter-early", ["test/step-chat"]),
    "moira/dialect-filter": ("test/filter-sensitive", ["test/filter-refusal", "test/step-stream"]),
    "moira/cache-fallback": ("test/claude-fail", ["test/plain"]),
    "moira/session-fallback": ("test/opencode-go-fail", ["test/plain"]),
    "moira/length-early": ("test/length-early", ["test/step-stream"]),
    "moira/length-late": ("test/length-late", ["test/step-stream"]),
}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass  # keep the test output readable

    def _json(self, code, obj):
        payload = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        try:
            self.wfile.write(payload)
        except BrokenPipeError:
            pass  # the hook gave up on a timed-out /decide

    def do_GET(self):
        if self.path == "/requests":
            return self._json(200, REQUESTS)
        if self.path == "/reports":
            return self._json(200, REPORTS)
        if self.path == "/callbacks":
            return self._json(200, CALLBACKS)
        if self.path == "/decisions":
            return self._json(200, DECISIONS)
        self._json(404, {"error": {"message": "not found"}})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b"{}"
        body = json.loads(raw or b"{}")
        if self.path == "/decide":
            DECISIONS.append(body)
            return self._decide(body)
        if self.path == "/control":
            CONTROL.clear()
            CONTROL.update(body)
            return self._json(200, {"ok": True})
        if self.path in ("/report", "/release", "/usage"):
            CALLBACKS.append({**body, "path": self.path})
            if self.path == "/report":
                REPORTS.append(body)
            self.send_response(204)
            self.end_headers()
            return None
        if self.path == "/reset":
            REQUESTS.clear()
            REPORTS.clear()
            CALLBACKS.clear()
            DECISIONS.clear()
            return self._json(200, {"ok": True})
        if self.path in ("/v1/chat/completions", "/chat/completions",
                         "/v1/responses", "/responses",
                         "/v1/messages", "/messages"):
            return self._completion(self.path, body)
        if self.path in ("/v1/embeddings", "/embeddings"):
            return self._embeddings_v1(self.path, body)
        if self.path.startswith("/upstream/") and self.path.endswith("/embedding"):
            return self._embeddings_llama_native(self.path, body)
        if self.path in ("/v1/rerank", "/rerank"):
            return self._rerank(self.path, body)
        self._json(404, {"error": {"message": "not found"}})

    def _embeddings_v1(self, path, body):
        req_headers = {k.lower(): v for k, v in self.headers.items()}
        REQUESTS.append({"path": path, "headers": req_headers, "body": body})
        raw_input = body.get("input") or []
        items = raw_input if isinstance(raw_input, list) else [raw_input]
        data = []
        for idx, _ in enumerate(items):
            # Deterministic 4096-d non-unit vector so MRL truncation + L2 renorm is observable.
            vec = [float(idx + 1) if j == idx else 0.01 for j in range(4096)]
            data.append({"object": "embedding", "index": idx, "embedding": vec})
        return self._json(200, {
            "object": "list",
            "model": body.get("model") or "wemm-embedding-omni-9b",
            "data": data,
            "usage": {"prompt_tokens": len(items) * 4, "total_tokens": len(items) * 4},
        })

    def _embeddings_llama_native(self, path, body):
        req_headers = {k.lower(): v for k, v in self.headers.items()}
        REQUESTS.append({"path": path, "headers": req_headers, "body": body})
        content = body.get("content") or []
        out = []
        # Return in reverse order to verify the custom provider sorts by index.
        for idx in reversed(range(len(content))):
            vec = [float(idx + 2) if j == idx else 0.02 for j in range(4096)]
            out.append({"index": idx, "embedding": [vec]})
        return self._json(200, out)

    def _rerank(self, path, body):
        req_headers = {k.lower(): v for k, v in self.headers.items()}
        REQUESTS.append({"path": path, "headers": req_headers, "body": body})
        docs = body.get("documents") or []
        results = [
            {"index": i, "relevance_score": round(0.9 - i * 0.3, 4)}
            for i in range(len(docs))
        ]
        return self._json(200, {
            "model": body.get("model") or "qwen3-vl-reranker-8b",
            "object": "list",
            "results": results,
            "usage": {"prompt_tokens": 50, "total_tokens": 50},
        })

    def _decide(self, body):
        if CONTROL.get("fail") == "500":
            return self._json(500, {"error": {"message": "moira down"}})
        if CONTROL.get("fail") == "timeout":
            time.sleep(2)  # past the hook's 1.5 s client timeout
        if "answer" in CONTROL:
            answer = dict(CONTROL["answer"])
            if answer.get("lease_id") == "$request":
                answer["lease_id"] = body["request_id"]
            return self._json(200, answer)
        if body.get("model") == "moira/flash":
            return self._json(200, {
                "action": "refuse",
                "status": 429,
                "body": {"error": {"type": "tier_exhausted",
                                   "message": "quota exhausted"}},
                "retry_after_s": 42,
            })
        if body.get("model") in FILTER_ROUTES:
            model, fallbacks = FILTER_ROUTES[body["model"]]
            # Real Moira always sends efforts; MoiraRouter keeps them as
            # metadata.moira_efforts, which marks the request Moira-routed.
            efforts = {m: None for m in [model, *fallbacks]}
            return self._json(200, {"action": "route", "model": model,
                                    "fallbacks": fallbacks, "efforts": efforts})
        scenario = "responses" if body.get("api") == "responses" else (
            "stream" if body.get("stream") else "chat"
        )
        model, fallbacks = SCENARIOS[scenario]
        return self._json(200, {"action": "route", "model": model,
                                "fallbacks": fallbacks})

    def _startup(self, path, body):
        """A local model behind llama-swap (startup.py).

        Nothing is sent, not even headers, for `silence` seconds, as during a
        swap or a load. `stall_after_first` then sends one chunk and goes
        silent. `ticks` sends that many chunks, one a second.
        """
        headers = {k.lower(): v for k, v in self.headers.items()}
        REQUESTS.append({"path": path, "headers": headers, "body": body, "start": time.monotonic()})
        time.sleep(CONTROL.get("silence", 0))

        def chunk(delta, finish=None):
            return b"data: " + json.dumps({
                "id": "c", "object": "chat.completion.chunk", "created": 0, "model": "startup",
                "choices": [{"index": 0, "delta": delta, "finish_reason": finish}],
            }).encode() + b"\n\n"

        try:
            if not body.get("stream"):
                return self._json(200, {
                    "id": "c", "object": "chat.completion", "created": 0, "model": "startup",
                    "choices": [{"index": 0, "finish_reason": "stop",
                                 "message": {"role": "assistant", "content": "ready"}}],
                })
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            self.wfile.write(chunk({"role": "assistant", "content": "ready"}))
            self.wfile.flush()
            if CONTROL.get("stall_after_first"):
                time.sleep(CONTROL["stall_after_first"])
            for _ in range(CONTROL.get("ticks", 0)):
                time.sleep(1)
                self.wfile.write(chunk({"content": "."}))
                self.wfile.flush()
            self.wfile.write(chunk({}, "stop") + b"data: [DONE]\n\n")
        except (BrokenPipeError, ConnectionResetError):
            pass  # the gateway gave up, which the silent cases expect
        return None

    def _completion(self, path, body):
        if body.get("model") == "startup":
            return self._startup(path, body)
        model = body.get("model") or ""
        req_headers = {k.lower(): v for k, v in self.headers.items()}
        REQUESTS.append({"path": path, "headers": req_headers, "body": body})
        if path.endswith("/messages"):
            if model in FAILING:
                return self._json(429, {"type": "error", "error": {
                    "type": "rate_limit_error",
                    "message": f"{model} quota exhausted",
                }})
            return self._json(200, {
                "id": "msg_test",
                "type": "message",
                "role": "assistant",
                "model": model,
                "content": [{"type": "text", "text": "ok"}],
                "stop_reason": "end_turn",
                "stop_sequence": None,
                "usage": {"input_tokens": 1, "output_tokens": 1},
            })
        if model in FAILING:
            return self._json(429, {"error": {
                "message": f"{model} quota exhausted",
                "type": "rate_limit_error", "code": 429,
            }})
        if path.endswith("/responses") and model == PARALLEL_ARGS and body.get("stream"):
            return self._parallel_args_stream(model)
        if path.endswith("/responses") and body.get("stream"):
            return self._responses_text_stream(model)
        if path.endswith("/responses"):
            return self._json(200, {
                "id": "resp_test", "object": "response", "created_at": 1,
                "model": model, "status": "completed",
                "output": [{
                    "id": "msg_test", "type": "message", "status": "completed",
                    "role": "assistant",
                    "content": [{"type": "output_text", "text": "ok",
                                 "annotations": []}],
                }],
                "usage": {"input_tokens": 1, "output_tokens": 1,
                          "total_tokens": 2},
            })
        filter_reason = FILTER_FINISH_REASON.get(model)
        if body.get("stream"):
            if model in FILTER_LATE:
                first = {"role": "assistant", "content": "partial"}
            elif filter_reason is not None:
                first = {"role": "assistant", "reasoning_content": "thinking"}
            else:
                first = {"role": "assistant", "content": "ok"}
            finish = filter_reason or "stop"
            chunks = [
                {"id": "chatcmpl_test", "object": "chat.completion.chunk",
                 "created": 1, "model": model, "choices": [{"index": 0,
                  "delta": first, "finish_reason": None}]},
                {"id": "chatcmpl_test", "object": "chat.completion.chunk",
                 "created": 1, "model": model, "choices": [{"index": 0,
                  "delta": {}, "finish_reason": finish}]},
            ]
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for chunk in chunks:
                self.wfile.write(b"data: " + json.dumps(chunk).encode() + b"\n\n")
            self.wfile.write(b"data: [DONE]\n\n")
            return None
        return self._json(200, {
            "id": "chatcmpl_test", "object": "chat.completion", "created": 1,
            "model": model,
            "choices": [{"index": 0,
                         "finish_reason": filter_reason or "stop",
                         "message": {"role": "assistant", "content": "" if filter_reason else "ok"}}],
            "usage": {"prompt_tokens": 1, "completion_tokens": 1,
                      "total_tokens": 2},
        })

    def _parallel_args_stream(self, model):
        """Three parallel calls the way the ChatGPT backend streams them: each
        added -> arguments.done -> item.done, arguments only on the done event,
        except call 1, which also streams deltas (must not arrive twice)."""
        calls = [(0, "/a", None), (1, "/b", ['{"path"', ': "/b"}']), (2, "/c", None)]
        items = []
        events = [{"type": "response.created", "response": {
            "id": "resp_parallel", "object": "response", "created_at": 1,
            "model": model, "status": "in_progress", "output": []}}]
        for index, path, deltas in calls:
            arguments = json.dumps({"path": path})
            item = {"id": f"fc_{index}", "type": "function_call", "status": "in_progress",
                    "call_id": f"call_{index}", "name": "read", "arguments": ""}
            events.append({"type": "response.output_item.added", "output_index": index, "item": item})
            for delta in deltas or []:
                events.append({"type": "response.function_call_arguments.delta",
                               "output_index": index, "item_id": item["id"], "delta": delta})
            events.append({"type": "response.function_call_arguments.done",
                           "output_index": index, "item_id": item["id"], "arguments": arguments})
            done = {**item, "status": "completed", "arguments": arguments}
            events.append({"type": "response.output_item.done", "output_index": index, "item": done})
            items.append(done)
        events.append({"type": "response.completed", "response": {
            "id": "resp_parallel", "object": "response", "created_at": 1,
            "model": model, "status": "completed", "output": items,
            "usage": {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2}}})
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for event in events:
            self.wfile.write(b"data: " + json.dumps(event).encode() + b"\n\n")
        return None

    def _responses_text_stream(self, model):
        """Minimal Responses API SSE text stream (ChatGPT always forces stream=True)."""
        item = {
            "id": "msg_test", "type": "message", "status": "completed",
            "role": "assistant",
            "content": [{"type": "output_text", "text": "ok", "annotations": []}],
        }
        events = [
            {"type": "response.created", "response": {
                "id": "resp_stream", "object": "response", "created_at": 1,
                "model": model, "status": "in_progress", "output": [],
            }},
            {"type": "response.output_item.added", "output_index": 0, "item": {
                **item, "status": "in_progress", "content": [],
            }},
            {"type": "response.output_text.delta", "output_index": 0,
             "item_id": "msg_test", "content_index": 0, "delta": "ok"},
            {"type": "response.output_text.done", "output_index": 0,
             "item_id": "msg_test", "content_index": 0, "text": "ok"},
            {"type": "response.output_item.done", "output_index": 0, "item": item},
            {"type": "response.completed", "response": {
                "id": "resp_stream", "object": "response", "created_at": 1,
                "model": model, "status": "completed", "output": [item],
                "usage": {"input_tokens": 10, "output_tokens": 1, "total_tokens": 11},
            }},
        ]
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for event in events:
            self.wfile.write(b"data: " + json.dumps(event).encode() + b"\n\n")
        return None


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
