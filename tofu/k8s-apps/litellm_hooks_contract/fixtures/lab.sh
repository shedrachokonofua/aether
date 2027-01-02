#!/bin/sh
# In-container orchestrator: copy the real litellm_hooks.py onto PYTHONPATH
# (mounted as aether_hooks.py in the pod), start the fake backends and the
# LiteLLM proxy from fixtures/config.yaml, then run the assertions.
set -eu

FIX="$(cd "$(dirname "$0")" && pwd)"
KDIR="$(dirname "$(dirname "$FIX")")"
PY="$(command -v python3 || command -v python)"

mkdir -p /tmp/hooks
cp "$KDIR/litellm_hooks.py" /tmp/hooks/aether_hooks.py

export PYTHONPATH=/tmp/hooks
export MOIRA_DECIDE_URL=http://127.0.0.1:9000/decide
export LITELLM_MASTER_KEY=sk-contract-test
export PYTHONUNBUFFERED=1
export MOIRA_GROUPS=moira/computer-use
export MOIRA_CAPPED_PREFIXES=claude/,chatgpt/
# A canned ChatGPT login pointed at the fake, so a chatgpt/ leg that should
# never run would show up as a recorded backend call.
export CHATGPT_API_BASE=http://127.0.0.1:9000/v1
export CHATGPT_TOKEN_DIR=/tmp/chatgpt-auth
mkdir -p "$CHATGPT_TOKEN_DIR"
echo '{"access_token":"contract","account_id":"contract","expires_at":9999999999}' >"$CHATGPT_TOKEN_DIR/auth.json"
# Build the fake unsigned JWT for test/chatgpt-astra at runtime so no
# JWT-shaped literal sits in fixtures/config.yaml to trip gitleaks.
CHATGPT_TEST_API_KEY="$("$PY" - <<'EOF'
import base64, json
def b64(obj):
    return base64.urlsafe_b64encode(json.dumps(obj, separators=(",", ":")).encode()).rstrip(b"=").decode()
print(f"{b64({'alg': 'none'})}.{b64({'https://api.openai.com/auth': {'chatgpt_account_id': 'acct_test'}})}.sig")
EOF
)"
export CHATGPT_TEST_API_KEY

"$PY" "$FIX/fake_backends.py" &
FAKE_PID=$!
LLM_PID=
trap 'kill $FAKE_PID $LLM_PID 2>/dev/null || true' EXIT

start_proxy() {
  litellm --config "$1" --port 4000 >/tmp/litellm.log 2>&1 &
  LLM_PID=$!
  if ! "$PY" - <<'EOF'
import time, urllib.request
# On a busy node the import alone took over 60 s (job 112273). Wait up to 180 s.
for _ in range(360):
    try:
        urllib.request.urlopen("http://127.0.0.1:4000/health/liveliness", timeout=1)
        break
    except Exception:
        time.sleep(0.5)
else:
    raise SystemExit(1)
EOF
  then
    echo "FAIL: LiteLLM proxy did not become ready; log:" >&2
    cat /tmp/litellm.log >&2
    exit 1
  fi
}

start_proxy "$FIX/config.yaml"
"$PY" "$FIX/test_contract.py"
kill "$LLM_PID"
wait "$LLM_PID" || true

# Second proxy with the production router values (startup.py). The proxies run
# one at a time because the CI job has 4Gi.
"$PY" "$FIX/startup.py" "$FIX/config.yaml" >/tmp/startup.yaml
start_proxy /tmp/startup.yaml
"$PY" "$FIX/startup.py" || { tail -n 200 /tmp/litellm.log >&2; exit 1; }
