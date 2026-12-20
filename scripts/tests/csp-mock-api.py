"""Deterministic stand-in for the SitePulse API, for scripts/tests/check-client-csp.sh only.

Answers the read endpoints the client uses with the same JSON shapes as server/src (an up, a down
and a paused monitor), so every page renders real content in the browser test without a database.
It is never used by the application itself.
"""
import json
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

NOW = datetime.now(timezone.utc)
TARGETS = [
    {"id": 1, "url": "https://up.example.com", "active": True},
    {"id": 2, "url": "https://down.example.com", "active": True},
    {"id": 3, "url": "https://paused.example.com", "active": False},
]
for t in TARGETS:
    t["createdAt"] = t["updatedAt"] = (NOW - timedelta(days=2)).isoformat()


def scans(tid, n):
    out = []
    for i in range(n):
        ok = tid == 1 or i % 3 == 1
        out.append({"id": tid * 1000 + i, "targetId": tid, "statusCode": 200 if ok else 503,
                    "responseTimeMs": 120 + (i * 37) % 400, "available": ok,
                    "scannedAt": (NOW - timedelta(seconds=5 * i)).isoformat()})
    return out


def health(tid):
    if tid == 3:
        return {"status": "up", "uptimePercentage": 100, "averageResponseTimeMs": 150, "consecutiveFailures": 0}
    if tid == 2:
        return {"status": "down", "uptimePercentage": 33.3, "averageResponseTimeMs": 310, "consecutiveFailures": 1}
    return {"status": "up", "uptimePercentage": 100, "averageResponseTimeMs": 140, "consecutiveFailures": 0}


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        path, _, query = self.path.partition("?")
        parts = [p for p in path.split("/") if p]
        body, status = {"error": "Not found"}, 404
        if parts == ["ready"]:
            body, status = {"status": "ready"}, 200
        elif parts == ["health"]:
            body, status = {"status": "ok"}, 200
        elif parts == ["targets"]:
            body, status = TARGETS, 200
        elif len(parts) >= 2 and parts[0] == "targets" and parts[1].isdigit() and int(parts[1]) <= 3:
            tid = int(parts[1])
            if len(parts) == 2:
                body, status = TARGETS[tid - 1], 200
            elif parts[2] == "status":
                body, status = health(tid), 200
            elif parts[2] == "scans":
                limit = int(dict(q.split("=") for q in query.split("&") if "=" in q).get("limit", "50"))
                body, status = ([] if tid == 3 else scans(tid, limit)), 200
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("0.0.0.0", 3000), Handler).serve_forever()
