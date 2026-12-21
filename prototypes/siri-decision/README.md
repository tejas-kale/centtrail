# Siri decision-model prototype

Local prototype for turning spoken spending questions into a JSON query spec through `decision-bridge` (`POST /v1/systemone`), running fixed parameterized SQL read-only against a copy of the Centtrail ledger, and formatting a one-sentence spoken answer.

Nothing leaves the machine. The HTTP client refuses non-loopback URLs and redirects, sends `X-Decision-Bridge: 1` to `decision-bridge`, and never falls back to a cloud service.

## Architecture

1. `client.py`: Loopback-only HTTP client for `decision-bridge` (`GET /health` and `POST /v1/systemone` on `127.0.0.1:47616`) and for a local `knowledgator/gliclass-v4-edge` sample server.
2. `shortlist.py` and `dates.py`: Fuzzy payee (including aliases) and account shortlisting over the full ledger metadata, plus deterministic period, sort, and limit resolution.
3. `pipeline.py`: Calls `/v1/systemone` with fixed `choice` (`criteria` dicts) and `noul` questions (sending only the question and candidate criteria, never ledger rows), checks top-2 probability margins, validates budget scope, and runs a final fail-closed `spec_matches` check with the resolved dates, matched payee aliases, and proposed JSON spec before executing SQL.
4. `ledger_query.py`: Supports running SQL directly through `centtrail-mcp` (`--mcp-binary`) or via a local read-only SQLite runner that enforces the same limits as `Sources/Ledger/Analysis.swift` (read-only open, `PRAGMA query_only = ON`, authorizer, 2-second timeout, 100 KB SQL cap, 100 columns, 500 rows, 1 MiB response cap). EUR and INR are always grouped separately and never summed, and `both` always returns separate EUR and INR totals.
5. `standin_server.py`: Loopback-only stand-in server implementing `/health` and `/v1/systemone` until `decision-bridge` (`tejas-kale/cli-tools#79`) is installed, with an `mlx` backend that runs `pratikgx/NVIDIA-Nemotron-3.5-Decision-8B-mlx-4bit` through its `decide_example.py` and `decision_utils.py` bidirectional pass, plus an offline `rule` stand-in for testing.
6. `eval_questions.json` and `eval_runner.py`: 35-question evaluation set reporting per-decision accuracy, overall spec accuracy, and median latency.

## Usage

Run all unit tests (no network or model download needed):

```sh
cd prototypes/siri-decision
PYTHONPATH=src python3 -m unittest discover -s tests
```

Run the 35-question evaluation against a live `decision-bridge` on `127.0.0.1:47616`:

```sh
PYTHONPATH=src python3 -m siri_decision.cli eval
```

Run the evaluation offline with the built-in stand-in:

```sh
PYTHONPATH=src python3 -m siri_decision.cli eval --standin
```

Ask a question against a copy of your ledger (optionally routing SQL through a built `centtrail-mcp` binary):

```sh
PYTHONPATH=src python3 -m siri_decision.cli ask \
  --ledger /path/to/ledger-copy.sqlite \
  --mcp-binary /path/to/centtrail-mcp \
  "How much did I spend on groceries last month?"
```

Start the local MLX stand-in server (requires `uv pip install -e '.[mlx]'` and downloads `pratikgx/NVIDIA-Nemotron-3.5-Decision-8B-mlx-4bit` on first request):

```sh
PYTHONPATH=src python3 -m siri_decision.cli serve-standin --backend mlx --port 47616
```

## Comparing with `knowledgator/gliclass-v4-edge`

Start the `knowledgator/gliclass-v4-edge` (0.4B) sample server locally on loopback (for example `http://127.0.0.1:8080`), then run either a standalone evaluation or a side-by-side comparison against `decision-bridge`:

```sh
PYTHONPATH=src python3 -m siri_decision.cli eval \
  --provider gliclass \
  --bridge-url http://127.0.0.1:8080

PYTHONPATH=src python3 -m siri_decision.cli compare \
  --primary-url http://127.0.0.1:47616 \
  --fallback-url http://127.0.0.1:8080
```
