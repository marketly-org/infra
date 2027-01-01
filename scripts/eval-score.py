#!/usr/bin/env python3
"""Score Sentinel v3's marketly eval PRs against ground-truth fix patterns.

Reads eval-artifacts/incidents.json (v3 {"incidents": [...]} or legacy list)
and queries the GitHub API for Sentinel PRs opened DURING this eval run on
each of the 9 service repos, then checks whether the PR diff contains the
expected fix pattern (exact same EXPECTED table as the v2 eval).

Only PRs created after $EVAL_RUN_START are counted.

Writes:
  <art_dir>/score.json  — structured results
  <art_dir>/score.md    — markdown table for the job summary
"""
import datetime
import json
import os
import re
import sys
import urllib.request

ORG = "marketly-org"
REPOS = [
    "checkout-api", "payments-api", "inventory-api", "user-api",
    "search-api", "shipping-api", "analytics-worker", "notification-worker",
    "recommendation-engine",
]
EXPECTED = {
    "checkout-api": r"timeout\s*=",
    "payments-api": "IdempotencyKey",
    "inventory-api": "UPDATE.*reserved",
    "user-api": "LRU|TTL|setTimeout|eviction",
    "search-api": "ok_or|is_none|return Err",
    "shipping-api": "isPresent|orElse",
    "analytics-worker": "lock.*order|OrderLock.*InventoryLock|reorder|\\.call\\(\\s*[\"']SET",
    "notification-worker": "max_retries.*5|max_retries=5",
    "recommendation-engine": "shared_mutex|shared_lock|std::mutex",
}

TOKEN = os.environ.get("GITHUB_TOKEN", "")
RUN_START = os.environ.get("EVAL_RUN_START", "")


def _parse_ts(ts):
    try:
        return datetime.datetime.fromisoformat(ts.replace("Z", "+00:00")).timestamp()
    except Exception:
        return 0.0


def api(url, accept="application/vnd.github+json"):
    req = urllib.request.Request(
        url,
        headers={
            "Authorization": f"token {TOKEN}",
            "Accept": accept,
            "User-Agent": "marketly-eval-v3",
        },
    )
    with urllib.request.urlopen(req, timeout=30) as r:
        return r.read().decode()


def _service_from_incident(inc):
    # v3 schema: entity_id = "k8s://marketly/deployment/checkout-api"
    eid = inc.get("entity_id") or ""
    if eid:
        return eid.rstrip("/").split("/")[-1]
    # v2 fallback
    return (inc.get("cluster") or {}).get("service", "?")


def load_incidents(art_dir):
    out = {}
    try:
        with open(os.path.join(art_dir, "incidents.json")) as f:
            raw = json.load(f)
        items = raw.get("incidents", []) if isinstance(raw, dict) else (raw or [])
        for inc in items or []:
            svc = _service_from_incident(inc)
            # Prefer incident that opened a PR or has an investigation over bare ones
            prev = out.get(svc)
            if prev is None or (inc.get("pr_url") and not prev.get("pr_url")):
                out[svc] = inc
    except Exception:
        pass
    return out


def summarize_ledger(art_dir):
    stats = {"attempts": 0, "tokens": 0, "est_usd": 0.0, "endpoints": {}, "tiers": {}}
    try:
        with open(os.path.join(art_dir, "ledger.json")) as f:
            raw = json.load(f)
        entries = raw.get("entries", []) if isinstance(raw, dict) else (raw or [])
        for e in entries or []:
            if e.get("kind") == "attempt_result":
                payload = json.loads(e.get("payload_json") or "{}")
                stats["attempts"] += 1
                stats["tokens"] += int(payload.get("tokens") or 0)
                stats["est_usd"] += float(payload.get("est_usd") or 0.0)
                ep = payload.get("endpoint") or "unknown"
                stats["endpoints"][ep] = stats["endpoints"].get(ep, 0) + 1
                tier = payload.get("tier") or "unknown"
                stats["tiers"][tier] = stats["tiers"].get(tier, 0) + 1
    except Exception:
        pass
    return stats


def main(art_dir):
    incidents = load_incidents(art_dir)
    ledger_stats = summarize_ledger(art_dir)
    rows = []
    matched = 0

    for repo in REPOS:
        inc = incidents.get(repo)
        inc_state = (inc or {}).get("state") or (inc or {}).get("status") or "-"
        fix_status = (inc or {}).get("fix_status") or "-"
        tier = (inc or {}).get("verification_tier") or "-"
        inv = (inc or {}).get("investigation") or {}
        conf = inv.get("confidence")

        pr_num, pr_title, pr_url, pr_state, pr_draft = "-", "", "", "-", False
        fix_match, note = "no PR", ""

        try:
            prs = json.loads(api(
                f"https://api.github.com/repos/{ORG}/{repo}/pulls"
                "?state=all&per_page=20&sort=created&direction=desc"))
            cutoff = _parse_ts(RUN_START)
            pr = next(
                (p for p in prs
                 if (p.get("head") or {}).get("ref", "").startswith("sentinel/")
                 and (not cutoff or _parse_ts(p.get("created_at") or "") >= cutoff - 60)),
                None)
            if pr:
                pr_num = pr["number"]
                pr_title = pr["title"]
                pr_url = pr["html_url"]
                pr_state = pr.get("state", "-")
                pr_draft = bool(pr.get("draft"))
                diff = api(
                    f"https://api.github.com/repos/{ORG}/{repo}/pulls/{pr_num}",
                    accept="application/vnd.github.v3.diff")
                # Match only added lines: a pattern word appearing in a test name,
                # docstring or comment (e.g. "test_checkout_timeout") is not a fix.
                added = "\n".join(
                    l[1:] for l in diff.splitlines()
                    if l.startswith("+") and not l.startswith("+++"))
                if re.search(EXPECTED[repo], added):
                    fix_match = "YES"
                    matched += 1
                else:
                    fix_match = "NO"
            else:
                note = "no Sentinel PR"
        except Exception as e:
            fix_match = "error"
            note = str(e)[:80]

        rows.append({
            "repo": repo,
            "incident": "yes" if inc else "no",
            "state": inc_state,
            "fix_status": fix_status,
            "tier": tier,
            "confidence": conf,
            "pr": pr_num,
            "pr_state": pr_state,
            "pr_draft": pr_draft,
            "pr_url": pr_url,
            "pr_title": pr_title,
            "fix_matches": fix_match,
            "note": note,
        })

    result = {
        "matched": matched,
        "total": len(REPOS),
        "detected": sum(1 for r in rows if r["incident"] == "yes"),
        "prs_opened": sum(1 for r in rows if r["pr"] != "-"),
        "ledger_stats": ledger_stats,
        "rows": rows,
    }
    with open(os.path.join(art_dir, "score.json"), "w") as f:
        json.dump(result, f, indent=2)

    lines = [
        "## Sentinel v3 eval — results",
        "",
        "| Service | Incident | State | Fix Status | Tier | Conf | PR | Draft | Fix matches ground truth |",
        "|---|---|---|---|---|---|---|---|---|",
    ]
    for r in rows:
        conf_s = f"{r['confidence']:.0%}" if isinstance(r["confidence"], (int, float)) else "-"
        pr_s = f"[#{r['pr']}]({r['pr_url']})" if r["pr_url"] else "-"
        draft_s = "draft" if r["pr_draft"] else ("ready" if r["pr_url"] else "-")
        lines.append(
            f"| {r['repo']} | {r['incident']} | {r['state']} | {r['fix_status']} "
            f"| {r['tier']} | {conf_s} | {pr_s} | {draft_s} | **{r['fix_matches']}** |"
        )
    lines += [
        "",
        f"**Score: {matched}/{len(REPOS)} ground-truth matches "
        f"({result['detected']}/{len(REPOS)} detected, {result['prs_opened']}/{len(REPOS)} PRs opened)**",
        "",
        f"LLM fix attempts: {ledger_stats['attempts']} | "
        f"Total tokens: {ledger_stats['tokens']:,} | "
        f"Est. cost: ${ledger_stats['est_usd']:.4f} | "
        f"Endpoints: {ledger_stats['endpoints']} | Tiers: {ledger_stats['tiers']}",
        "",
    ]
    md = "\n".join(lines)
    with open(os.path.join(art_dir, "score.md"), "w") as f:
        f.write(md)
    print(md)


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "eval-artifacts")
