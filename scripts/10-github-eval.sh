#!/bin/bash
# 10-github-eval.sh — Sentinel v3 investigation & fix evaluation on GitHub Actions.
#
# Runs inside a workflow job on an ubuntu-latest runner with a kind + Calico
# cluster already created by .github/workflows/eval.yml (which injects GHCR
# pull credentials into containerd and builds/loads sentinel-v3:eval from
# karimzakzouk/sentinel@v3).
#
# Phases:
#   1. Record pre-eval SHAs of the 9 service repos (for the reset step)
#   2. Boot in-cluster Postgres + Redis
#   3. Create every secret the 9 deployments reference
#   4. Install ingress-nginx
#   5. Install Argo CD, wire git credentials, sync all 9 services
#   6. Scale services to $REPLICAS
#   6.5. Environment tuning (cap user-api heap so the leak triggers in-window)
#   6.6. Deploy slow-inventory stand-in for checkout-api
#   7. Install Sentinel v3 from local chart (sentinel-src/charts/sentinel)
#   8. Start traffic + job injectors + soak for $WAIT_MINUTES, snapshotting v3 API
#   9. Score Sentinel v3 PRs vs ground truth, write step summary + artifacts
#  10. Reset service repos to pre-eval SHAs (default on)

set -euo pipefail
cd "$(dirname "$0")/.."

ORG=marketly-org
REPOS=(
  checkout-api payments-api inventory-api user-api search-api
  shipping-api analytics-worker notification-worker recommendation-engine
)
API=https://api.github.com
ART="$PWD/eval-artifacts"

WAIT_MINUTES="${WAIT_MINUTES:-30}"
REPLICAS="${REPLICAS:-1}"
RESET_REPOS="${RESET_REPOS:-true}"

# Guard rails
WAIT_MINUTES=$(( WAIT_MINUTES > 180 ? 180 : WAIT_MINUTES ))

: "${GITHUB_TOKEN:?Set GITHUB_TOKEN to a PAT with repo + read:packages on marketly-org}"

mkdir -p "$ART"

# Timestamp of run start — eval-score.py / 04-verify-prs.sh only count
# Sentinel PRs created after this moment. A stale PR from an earlier run
# must never inflate the score (the 2026-09-23 run scored 5/9 on year-old
# leftover PRs during a zero-incident soak).
export EVAL_RUN_START
EVAL_RUN_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "Eval run started at $EVAL_RUN_START (stale-PR cutoff)"

log() { echo; echo "=== $* ==="; }

api() {
  curl -sf -H "Authorization: token $GITHUB_TOKEN" \
       -H "Accept: application/vnd.github+json" "$@"
}

# ---------------------------------------------------------------- phase 1
log "Phase 1/10: recording pre-eval SHAs (for reset)"
for r in "${REPOS[@]}"; do
  SHA=$(api "$API/repos/$ORG/$r/git/ref/heads/main" \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["object"]["sha"])')
  echo "$SHA" > "$ART/$r.sha"
  echo "  $r @ ${SHA:0:7}"
done

# ---------------------------------------------------------------- phase 2
log "Phase 2/10: namespaces + in-cluster Postgres + Redis"
kubectl apply -f k8s/namespaces.yaml
kubectl apply -f k8s/eval/postgres.yaml
kubectl apply -f k8s/eval/redis.yaml
kubectl -n marketly wait --for=condition=ready pod -l app=postgres --timeout=240s
kubectl -n marketly wait --for=condition=ready pod -l app=redis --timeout=240s
echo "  postgres + redis ready"

# ---------------------------------------------------------------- phase 3
log "Phase 3/10: secrets"
PG_USER=marketly
PG_PASS=marketly-eval
PG_HOST=postgres.marketly.svc.cluster.local
REDIS_PASS=marketly-eval
REDIS_HOST=redis.marketly.svc.cluster.local

# Go services (payments, inventory) use lib/pq, which defaults to
# sslmode=require; the in-cluster Postgres has no TLS, so those two URLs
# must opt out explicitly. Python (psycopg2) and Ruby (pg) default to
# prefer and fall back to plaintext on their own.
kubectl -n marketly create secret generic marketly-db-credentials \
  --from-literal=checkout-url="postgresql://$PG_USER:$PG_PASS@$PG_HOST:5432/checkout" \
  --from-literal=payments-url="postgresql://$PG_USER:$PG_PASS@$PG_HOST:5432/payments?sslmode=disable" \
  --from-literal=inventory-url="postgresql://$PG_USER:$PG_PASS@$PG_HOST:5432/inventory?sslmode=disable" \
  --from-literal=users-url="postgresql://$PG_USER:$PG_PASS@$PG_HOST:5432/users" \
  --from-literal=shipping-url="postgresql://$PG_USER:$PG_PASS@$PG_HOST:5432/shipping" \
  --from-literal=search-url="postgresql://$PG_USER:$PG_PASS@$PG_HOST:5432/search" \
  --from-literal=recommendation-url="postgresql://$PG_USER:$PG_PASS@$PG_HOST:5432/recommendation" \
  --from-literal=notifications-url="postgresql://$PG_USER:$PG_PASS@$PG_HOST:5432/notifications" \
  --from-literal=workers-url="postgresql://$PG_USER:$PG_PASS@$PG_HOST:5432/workers" \
  --from-literal=analytics-user="$PG_USER" \
  --from-literal=analytics-password="$PG_PASS" \
  --dry-run=client -o yaml | kubectl apply -f -

kubectl -n marketly create secret generic marketly-redis-credentials \
  --from-literal=url="redis://:$REDIS_PASS@$REDIS_HOST:6379/0" \
  --dry-run=client -o yaml | kubectl apply -f -

# No SMTP server exists on purpose — undeliverable mail is what drives the
# notification-worker retry bug. Credentials just need to exist for the pod
# to start.
kubectl -n marketly create secret generic marketly-smtp-credentials \
  --from-literal=username=eval \
  --from-literal=password=eval \
  --dry-run=client -o yaml | kubectl apply -f -

# No carrier service exists on purpose — an empty carrier response is what
# triggers the shipping-api Optional.get NPE.
kubectl -n marketly create secret generic marketly-carrier-credentials \
  --from-literal=api-key=eval-carrier-key \
  --dry-run=client -o yaml | kubectl apply -f -

kubectl -n marketly create secret generic marketly-secrets \
  --from-literal=jwt-secret="marketly-eval-jwt-secret" \
  --from-literal=stripe-api-key="sk_test_eval_simulated" \
  --from-literal=redis-url="$REDIS_HOST:6379" \
  --from-literal=redis-password="$REDIS_PASS" \
  --dry-run=client -o yaml | kubectl apply -f -
echo "  secrets created"

# ---------------------------------------------------------------- phase 4
log "Phase 4/10: ingress-nginx (ClusterIP — traffic is in-cluster)"
helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx 2>/dev/null || true
helm repo update >/dev/null
helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
  --namespace marketly \
  --set controller.service.type=ClusterIP \
  --wait --timeout 300s
kubectl apply -f k8s/ingress.yaml
echo "  ingress ready"

# ---------------------------------------------------------------- phase 5
log "Phase 5/10: Argo CD + service sync"
helm repo add argo https://argoproj.github.io/argo-helm 2>/dev/null || true
helm repo update >/dev/null
helm upgrade --install argocd argo/argo-cd \
  --namespace argocd \
  --set server.service.type=ClusterIP \
  --wait --timeout 600s

# Git credentials for the (private) service repos.
for r in "${REPOS[@]}"; do
  kubectl apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: repo-$r
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: repository
stringData:
  type: git
  url: https://github.com/$ORG/$r
  username: x-access-token
  password: "$GITHUB_TOKEN"
EOF
done

kubectl apply -f helm/argocd-apps-eval.yaml

# Boot with ONE replica per service: the repo manifests say 3, and 27 service
# pods + Argo CD + Postgres + Redis + ingress on a single 7GB kind node is
# how run #1 starved. selfHeal is off, so this scale-down sticks; phase 6
# raises services to $REPLICAS once everything is healthy.
cap_replicas() {
  for d in $(kubectl -n marketly get deploy -o name 2>/dev/null); do
    case "$d" in
      */ingress-nginx-controller|*/postgres|*/redis) continue ;;
    esac
    cur=$(kubectl -n marketly get "$d" -o jsonpath='{.spec.replicas}' 2>/dev/null || echo 1)
    if [ "${cur:-1}" -gt 1 ] 2>/dev/null; then
      kubectl -n marketly scale "$d" --replicas=1 >/dev/null 2>&1 || true
    fi
  done
}
cap_replicas

dump_app_deep() {  # $1 = app name — pod states + waiting reasons + log tails
  echo "  ---- $1: pods ----"
  kubectl -n marketly get pods -l app="$1" -o \
    custom-columns=NAME:.metadata.name,PHASE:.status.phase,READY:.status.containerStatuses[0].ready,RESTARTS:.status.containerStatuses[0].restartCount,REASON:.status.containerStatuses[0].state.waiting.reason \
    2>/dev/null || echo "    (no pods)"
  for p in $(kubectl -n marketly get pods -l app="$1" -o name 2>/dev/null); do
    echo "  ---- $1: last log lines of ${p##*/} ----"
    kubectl -n marketly logs "$p" --tail=40 2>&1 | sed 's/^/    /' || true
  done
}

echo "Waiting for Argo CD apps to sync + go healthy (up to 20 min)..."
DEADLINE=$((SECONDS + 1200))
NOT_READY="pending"
ITER=0
while [ $SECONDS -lt $DEADLINE ]; do
  cap_replicas
  NOT_READY=$(kubectl get applications -n argocd -o json | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    print("parse-error"); raise SystemExit
bad = []
for it in data.get("items", []):
    st = it.get("status", {})
    # Readiness gates on HEALTH only. cap_replicas scales every service
    # down to 1 during boot, which leaves apps permanently OutOfSync
    # (selfHeal is off so it sticks) — sync status must not gate the loop.
    if st.get("health", {}).get("status") != "Healthy":
        bad.append(it["metadata"]["name"])
print(" ".join(bad))
' || echo "error")
  if [ -z "$NOT_READY" ]; then
    echo "  all apps Synced + Healthy"
    break
  fi
  echo "  not ready yet (${NOT_READY})"
  ITER=$((ITER + 1))
  # Every ~60s: overall pod table + runner memory (OOM evidence)
  if [ $((ITER % 3)) -eq 0 ]; then
    echo "  [diag] runner memory: $(free -m | awk 'NR==2{printf "%s/%s MB used", $3, $2}')  disk: $(df -h / | awk 'NR==2{print $3 " used"}')"
    kubectl -n marketly get pods 2>/dev/null | awk 'NR>1{printf "    %-52s %-10s restarts=%s\n", $1, $3, $4}' | head -30
  fi
  # Every ~90s: deep dive each still-unhealthy app (pod reasons + logs)
  if [ $((ITER % 4)) -eq 0 ]; then
    for a in $NOT_READY; do
      [ "$a" = "parse-error" ] && continue
      dump_app_deep "$a"
    done
  fi
  sleep 20
done

if [ -n "$NOT_READY" ]; then
  HEALTHY=$(kubectl get applications -n argocd -o json | python3 -c '
import json, sys
data = json.load(sys.stdin)
print(sum(1 for it in data.get("items", []) if it.get("status", {}).get("health", {}).get("status") == "Healthy"))')
  echo "  WARNING: $HEALTHY/9 apps healthy after 20 min"
  # Full self-diagnosis: everything needed to explain a stuck app, both to
  # the console and to the artifacts bundle.
  {
    echo "===== pods -o wide (marketly) ====="
    kubectl -n marketly get pods -o wide 2>&1
    echo; echo "===== unhealthy events (last 5m, marketly) ====="
    kubectl -n marketly get events --sort-by=.lastTimestamp 2>&1 | tail -40
    echo; echo "===== node ====="
    kubectl describe node 2>&1 | sed -n '1,45p'
    echo; echo "===== argocd app health ====="
    kubectl get applications -n argocd -o \
      custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status 2>&1
    echo; echo "===== per-app deep ====="
    for a in $NOT_READY; do dump_app_deep "$a"; done
    echo; echo "===== runner resources ====="
    free -m; df -h / /var/lib/docker 2>&1 | head -6
  } | tee "$ART/phase5-stuck-diagnostics.txt"
  if [ "$HEALTHY" -lt 6 ]; then
    echo "FAIL: fewer than 6 apps healthy — harness issue (see diagnostics above)"
    exit 1
  fi
fi

# ---------------------------------------------------------------- phase 6
log "Phase 6/10: scaling services to $REPLICAS replica(s)"
for d in $(kubectl -n marketly get deploy -o name); do
  case "$d" in
    */postgres|*/redis|*ingress-nginx*) continue ;;
  esac
  kubectl -n marketly scale "$d" --replicas="$REPLICAS"
done
echo "  scaled (Argo selfHeal is off in the eval apps so this sticks)"

# ---------------------------------------------------------------- phase 6.5
log "Phase 6.5/10: environment tuning (accelerate the memory-leak bug)"
# Run #7 post-mortem: user-api's token Map grows ~400B per login. At the
# hammer's ~160 logins/s that is ~64MB in 7 minutes — invisible against
# Node's cgroup-defaulted ~128MB heap (container limit 256Mi). Cap the
# heap so the planted leak reaches the heap limit inside the soak window
# and produces the ground-truth `FATAL ERROR: Ineffective mark-compacts`
# (plus a restart, which the pod-status detector sees).
# This patches ENVIRONMENT (a standard ops knob), not the bug: the leak,
# the code, and the fix Sentinel must produce are unchanged.
kubectl -n marketly set env deploy/user-api NODE_OPTIONS="--max-old-space-size=64"
kubectl -n marketly rollout status deploy/user-api --timeout=240s
echo "  user-api heap capped at 64MB (NODE_OPTIONS)"
# Run #11 post-mortem: with the cap, user-api died of pg connection
# timeouts (event-loop lag starved pg's 2s connect timeout) before the
# FATAL heap line, and the investigation misdiagnosed a DB-config bug.
# The cap STAYS at 64MB: filling the heap faster than the soak window
# matters more than which signature wins the race, and v1.7.4's runtime
# context now shows the LLM both NODE_OPTIONS=--max-old-space-size=64
# and USER_DATABASE_URL — so even a pg-timeout crash can be diagnosed
# correctly (heap pressure -> connection timeouts) instead of guessed at
# (canonical-var hallucination).

# ---------------------------------------------------------------- phase 6.6
log "Phase 6.6/10: checkout slow-sink (trigger the pool/event-loop bug)"
# Run #7/#10/#11 post-mortem: checkout's planted bug (httpx.Client() with
# no timeout= in app/clients.py) needs a SLOW downstream to fire. With
# everything fast-409ing, the bug never exercised and Sentinel instead
# misdiagnosed the 409 noise. This deploys an 8-second slow inventory
# stand-in and points checkout's CHECKOUT_INVENTORY_API_URL at it:
# the sync httpx call inside the async handler blocks the event loop,
# /health stops responding, the liveness probe (period 10s) fails 3x,
# and the container restarts — a signal the pod-status detector sees.
# The ground-truth fix (explicit httpx timeout) is now behaviorally
# verifiable: with the fix, checkout fails fast and /health stays live.
kubectl -n marketly apply -f - <<'SLOWSINK'
apiVersion: v1
kind: ConfigMap
metadata:
  name: slow-inventory-script
  namespace: marketly
data:
  slow.py: |
    import json, time
    from http.server import BaseHTTPRequestHandler, HTTPServer
    class H(BaseHTTPRequestHandler):
        def _slow(self):
            time.sleep(8)
            body = json.dumps({"sku": "WIDGET-001", "price_cents": 999,
                               "stock": 100, "reserved": 0}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        def do_GET(self): self._slow()
        def do_POST(self): self._slow()
        def log_message(self, *a): pass
    HTTPServer(("0.0.0.0", 8080), H).serve_forever()
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: slow-inventory
  namespace: marketly
  labels:
    app.kubernetes.io/name: slow-inventory
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: slow-inventory
  template:
    metadata:
      labels:
        app.kubernetes.io/name: slow-inventory
    spec:
      containers:
        - name: slow
          image: python:3.12-slim
          command: ["python", "/scripts/slow.py"]
          ports:
            - containerPort: 8080
          resources:
            requests: {cpu: 50m, memory: 32Mi}
            limits: {cpu: 500m, memory: 64Mi}
          volumeMounts:
            - name: script
              mountPath: /scripts
      volumes:
        - name: script
          configMap:
            name: slow-inventory-script
---
apiVersion: v1
kind: Service
metadata:
  name: slow-inventory
  namespace: marketly
spec:
  selector:
    app.kubernetes.io/name: slow-inventory
  ports:
    - port: 8080
      targetPort: 8080
SLOWSINK
kubectl -n marketly rollout status deploy/slow-inventory --timeout=240s
kubectl -n marketly set env deploy/checkout-api \
  CHECKOUT_INVENTORY_API_URL="http://slow-inventory.marketly.svc.cluster.local:8080"
kubectl -n marketly rollout status deploy/checkout-api --timeout=240s
echo "  checkout-api now routed through the 8s slow sink (bug will fire:"
echo "  event-loop freeze -> liveness failures -> restarts)"

# ---------------------------------------------------------------- phase 7
log "Phase 7/10: Sentinel v3 (chart from sentinel-src/charts/sentinel)"

kubectl create namespace sentinel --dry-run=client -o yaml | kubectl apply -f -

kubectl -n sentinel create secret generic sentinel-llm-keys \
  --from-literal=GITHUB_TOKEN="$GITHUB_TOKEN" \
  --from-literal=AZURE_AIS_API_KEY="${AZURE_AIS_API_KEY:-}" \
  --from-literal=AZURE_OPENAI_API_KEY="${AZURE_OPENAI_API_KEY:-}" \
  --from-literal=GROQ_API_KEY="${GROQ_API_KEY:-}" \
  --from-literal=OPENROUTER_API_KEY="${OPENROUTER_API_KEY:-}" \
  --dry-run=client -o yaml | kubectl apply -f -

helm lint sentinel-src/charts/sentinel
helm upgrade --install sentinel sentinel-src/charts/sentinel \
  --namespace sentinel \
  --values helm/sentinel-v3-values.yaml \
  --wait --timeout 300s

kubectl -n sentinel rollout status deploy/sentinel-sentinel --timeout=180s
echo "  sentinel v3 deployed (image sentinel-v3:eval)"

# ---------------------------------------------------------------- phase 8
log "Phase 8/10: traffic + ${WAIT_MINUTES}m soak"
bash scripts/02-start-traffic.sh
kubectl apply -f k8s/eval/login-hammer.yaml
bash scripts/06-start-job-traffic.sh

PF_PID=""
pf_start() {
  kubectl -n sentinel port-forward svc/sentinel-sentinel 18080:8080 >/dev/null 2>&1 &
  PF_PID=$!
}
sentinel_get() {
  local body="" attempt
  for attempt in 1 2 3; do
    if body=$(curl -sf "http://127.0.0.1:18080$1" 2>/dev/null); then
      printf '%s' "$body"
      return 0
    fi
    [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null || true
    pf_start
    sleep 3
  done
  return 1
}
trap '[ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null || true' EXIT
pf_start
sleep 3

echo "  healthz: $(sentinel_get /healthz || echo 'unreachable')"
sentinel_get /api/v1/ledger/verify > "$ART/ledger-verify.json" || true
echo "  ledger verify: $(cat "$ART/ledger-verify.json" 2>/dev/null || echo 'n/a')"

print_incidents() {
  python3 -c '
import json, sys
try:
    raw = json.load(sys.stdin)
    inc = raw.get("incidents", []) if isinstance(raw, dict) else (raw or [])
except Exception:
    print("  (unparseable incident JSON)"); raise SystemExit
for i in inc or []:
    eid = i.get("entity_id") or "?"
    svc = eid.rstrip("/").split("/")[-1]
    st = i.get("state") or "?"
    fs = i.get("fix_status") or "-"
    tier = i.get("verification_tier") or "-"
    pr = i.get("pr_url") or "-"
    inv = i.get("investigation") or {}
    conf = inv.get("confidence") or 0
    conf = conf if isinstance(conf, (int, float)) else 0
    print(f"  {svc:<22} state={st:<12} fix={fs:<14} tier={tier:<26} conf={conf:>4.0%}  pr={pr}")
print(f"  total incidents: {len(inc or [])}")'
}

SOAK_END=$((SECONDS + WAIT_MINUTES * 60))
NEXT_INC=$((SECONDS + 30))
NEXT_RESTOCK=$((SECONDS + 45))
while [ $SECONDS -lt $SOAK_END ]; do
  sleep 10
  if [ $SECONDS -ge $NEXT_RESTOCK ]; then
    NEXT_RESTOCK=$((SECONDS + 45))
    kubectl -n marketly exec deploy/postgres -- env PGPASSWORD=marketly-eval \
      psql -U marketly -d inventory -c "UPDATE products SET reserved = 0" >/dev/null 2>&1 || true
  fi
  if [ $SECONDS -ge $NEXT_INC ]; then
    NEXT_INC=$((SECONDS + 180))
    LEFT=$(( (SOAK_END - SECONDS + 59) / 60 ))
    echo "--- soak: ${LEFT}m remaining ---"
    if sentinel_get "/api/v1/incidents" > "$ART/incidents.json"; then
      print_incidents < "$ART/incidents.json"
    else
      echo "  (sentinel API unreachable)"
    fi
    sentinel_get "/api/v1/ledger" > "$ART/ledger.json" || true
    sentinel_get "/api/v1/deferred-fixes" > "$ART/deferred-fixes.json" || true
    kubectl -n marketly get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,RESTARTS:.status.containerStatuses[0].restartCount --no-headers 2>/dev/null | sed 's/^/    /' || true
  fi
done

# ---------------------------------------------------------------- phase 9
log "Phase 9/10: final snapshots & scoring"
sentinel_get "/api/v1/incidents" > "$ART/incidents.json" || true
sentinel_get "/api/v1/ledger" > "$ART/ledger.json" || true
sentinel_get "/api/v1/deferred-fixes" > "$ART/deferred-fixes.json" || true
sentinel_get "/api/v1/ledger/verify" > "$ART/ledger-verify.json" || true
kubectl -n sentinel logs deploy/sentinel-sentinel --tail=2000 > "$ART/sentinel.log" 2>&1 || true
kubectl -n marketly get pods -o wide > "$ART/marketly-pods.txt" 2>&1 || true

print_incidents < "$ART/incidents.json" || true

# Structured score + step summary
GITHUB_TOKEN="$GITHUB_TOKEN" python3 scripts/eval-score.py "$ART" \
  && cat "$ART/score.md" >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}" || true

# ---------------------------------------------------------------- phase 10
if [ "$RESET_REPOS" = "true" ]; then
  log "Phase 10/10: resetting service repos to pre-eval SHAs"
  GITHUB_TOKEN="$GITHUB_TOKEN" python3 scripts/eval-reset.py "$ART" || true
else
  log "Phase 10/10: reset skipped (RESET_REPOS != true)"
fi

# ---------------------------------------------------------------- verdict
TOTAL=$(python3 -c '
import json
try:
    raw = json.load(open("'"$ART"'/incidents.json"))
    items = raw.get("incidents", []) if isinstance(raw, dict) else (raw or [])
    print(len(items or []))
except Exception:
    print(0)')
if [ "$TOTAL" -eq 0 ]; then
  echo
  echo "FAIL: zero incidents detected — the harness is broken, this is not a score."
  exit 1
fi
echo
echo "Eval complete. Score is in the job summary; raw data in artifacts."
