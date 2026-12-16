#!/usr/bin/env bash
# Run the known-value metric tests against a temporary PostgreSQL database.
set -euo pipefail
cd "$(dirname "$0")/.."
name="csim-metric-tests-$$"
trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT
docker run -d --name "$name" -e POSTGRES_HOST_AUTH_METHOD=trust postgres:14.24 >/dev/null
docker run --rm --network "container:$name" -v "$PWD:/repo:ro" -w /repo \
  -e PYTHONDONTWRITEBYTECODE=1 -e CSIM_METRICS_DSN=postgresql://postgres@127.0.0.1/postgres \
  python:3.12-slim sh -c 'pip install -q --root-user-action=ignore --disable-pip-version-check -r scripts/requirements-metrics.txt
    python - <<PY
import os, time, psycopg2
for attempt in range(60):
    try:
        psycopg2.connect(os.environ["CSIM_METRICS_DSN"]).close(); break
    except psycopg2.OperationalError:
        time.sleep(1)
else:
    raise SystemExit("PostgreSQL did not start")
PY
    python scripts/test_metric_values.py'
