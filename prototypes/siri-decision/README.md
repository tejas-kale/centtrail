# Siri decision-model prototype

Local prototype for turning spoken spending questions into a JSON query spec through `decision-bridge` (`POST /v1/systemone`), running fixed parameterized SQL read-only against a copy of the Centtrail ledger, and formatting a one-sentence spoken answer.

Nothing leaves the machine. The HTTP client refuses non-loopback URLs and redirects, sends `X-Decision-Bridge: 1`, and never falls back to a cloud service.

## Architecture

1. `client.py`: Loopback-only client for `decision-bridge` (`GET /health` and `POST /v1/systemone` on `127.0.0.1:47616`).
2. `shortlist.py` and `dates.py`: Fuzzy payee/alias and account shortlisting, plus deterministic date and limit/sort resolution.
3. `pipeline.py`: Calls `/v1/systemone` with fixed `choice` and `noul` questions (sending only the question and option lists, never ledger rows), checks top-2 probability margins, runs a final `spec_matches` check, and returns either a one-sentence answer or a follow-up question.
4. `ledger_query.py`: Opens the SQLite ledger strictly read-only (`mode=ro`, `PRAGMA query_only = ON`, authorizer, 2-second timeout) and runs fixed SQL over Centtrail's `spending` and `budgets` views. EUR and INR are always grouped separately and never summed.
5. `standin_server.py`: Loopback-only stand-in server implementing the same `/health` and `/v1/systemone` API until `decision-bridge` (`tejas-kale/cli-tools#79`) is installed, with both an `mlx` backend (`pratikgx/NVIDIA-Nemotron-3.5-Decision-8B-mlx-4bit` via NVIDIA's `decision_utils.py`) and an offline `rule` stand-in for testing.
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

Or run the evaluation offline with the built-in stand-in:

```sh
PYTHONPATH=src python3 -m siri_decision.cli eval --standin
```

Ask a question against a copy of your ledger:

```sh
PYTHONPATH=src python3 -m siri_decision.cli ask \
  --ledger /path/to/ledger-copy.sqlite \
  "How much did I spend on groceries last month?"
```

Start the local MLX stand-in server (requires `uv pip install -e '.[mlx]'` and downloads `pratikgx/NVIDIA-Nemotron-3.5-Decision-8B-mlx-4bit` on first request):

```sh
PYTHONPATH=src python3 -m siri_decision.cli serve-standin --backend mlx --port 47616
```
