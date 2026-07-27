# EnterpriseBench (Neurips)

End-to-end pipeline for running AI agents on Excel modeling tasks and grading
the resulting workbooks. Two stages, two folders:

| Stage        | Folder                                   | Role                                                                                                       |
| ------------ | ---------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| **1. Run**   | [gui-agents-master/](gui-agents-master/) | Drives Claude.ai / ChatGPT through their browser GUIs to attempt tasks and uploads each run automatically. |
| **2. Grade** | [judge/](judge/)                         | LLM-based grader that scores an attempt against a golden solution under a rubric.                          |

This README walks through the minimum end-to-end flow: configure gui-agents to
auto-upload runs, execute one or more tasks, then grade the resulting attempts
with the judge.

---

## 1. Run tasks with auto-upload

Full setup (Chrome + CDP, browser login, prompts, parallel runs, troubleshooting)
lives in [gui-agents-master/README.md](gui-agents-master/README.md). The
condensed path:

### 1a. Install and log in

```bash
cd gui-agents-master
uv sync
.venv/bin/python -m playwright install chromium
```

Launch Chrome with CDP and log into claude.ai (or chatgpt.com) — see
[gui-agents-master/README.md § Setup](gui-agents-master/README.md#setup) for the
exact `--remote-debugging-port=9222 --user-data-dir=...` invocation.

### 1b. Turn on auto-upload (postgres + S3 sink)

The infra layer ships a `postgres_s3` sink that, after every successful run,
pushes the attempt workbook and prompt artifacts to S3 and inserts a row into
the `task_attempts` table — no manual copy step. Enable it by creating
[gui-agents-master/infra/configs/configs.yaml](gui-agents-master/infra/configs/)
(gitignored — schema is in
[configs.default.yaml](gui-agents-master/infra/configs/configs.default.yaml)):

```yaml
sink:
  kind: "postgres_s3"
  schema: "enterprisebench"

source:
  kind: "postgres_s3"   # or "yaml" for hand-written task lists
  schema: "enterprisebench"

database:
  url_env: "ENTERPRISEBENCHJUDGE_KEYS_DATABASE_URL"   # or set url.value directly

aws:
  s3_bucket: "enterprise-bench"
  s3_prefix: "EnterpriseBench/attempts"
  # access_key_id_env / secret_access_key_env default to AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY
```

Export the credentials referenced above in your shell, then verify with
`--dry-run` before live runs.

> Local-only alternative: leave `sink.kind: "local"` (the default) and
> attempts stay under `gui-agents-master/outputs/`, with one row per run
> appended to `outputs/attempts.ndjson`.

### 1c. Execute tasks

Single task (task-shaped run-config — defines the task and any per-task overrides
in one file):

```bash
.venv/bin/python -m infra.run \
  --run-config infra/configs/run_configs/local_run_examples/sample_task.yaml
```

The bundled [sample_task.yaml](gui-agents-master/infra/configs/run_configs/local_run_examples/sample_task.yaml)
runs `Sample_Task` (Bread and Butter) through Claude. For ChatGPT use
[sample_task_chatgpt.yaml](gui-agents-master/infra/configs/run_configs/local_run_examples/sample_task_chatgpt.yaml).

Pull-from-DB mode (when `source.kind: "postgres_s3"`): omit `--run-config`
and the runner pulls eligible tasks from the configured DB filters
(`task_ids`, `task_sources`, `skip_already_attempted`).

For multi-task batches over a stable set of EC2 boxes, see
[gui-agents-master/infra/README.md](gui-agents-master/infra/README.md)
(`dispatch spinup`, `dispatch assign`, `dispatch status`).

---

## 2. Grade attempts with the judge

Full judge setup is in [judge/README.md](judge/README.md). The condensed path:

### 2a. Install and configure

```bash
cd judge
bash setups/setup.sh
source .venv/bin/activate
```

Edit [judge/project_configs.yaml](judge/project_configs.yaml) and set
`keys.open_router_api_key`. Adjust `paths.libreoffice_path` if LibreOffice
isn't at the default location.

### 2b. Stage a task folder

The judge grades one task at a time from a folder with this layout:

```
task_folder/
  ai_attempt.xlsx                    # the run produced by gui-agents
  solution/<golden>.xlsx             # reference solution
  context.pdf | context.txt          # optional task brief
  rubric.json | rubric_weights.json  # optional, falls back to project_configs.yaml
```

If you ran with auto-upload, fetch the attempt from
`s3://{s3_bucket}/{s3_prefix}/{agent_folder}/task_source=<src>/task_id=<id>/...`
and rename it to `ai_attempt.xlsx`. Drop the golden into `solution/` and the
brief next to it.

A pre-staged example lives at
[judge/scratch/test_cases/Bread_And_Butter/](judge/scratch/test_cases/Bread_And_Butter/) — useful as a sanity check.

### 2c. Run the judge

```bash
python main_scripts/judge.py -f scratch/test_cases/Bread_And_Butter
```

For long / oversized workbooks, add `--agentic` to use the multi-turn
tool-calling judge. Output (logs, per-category transcripts, parsed
`judgement.json` and final `score.json`) lands in
`<task_folder>/judge_results/`.

## Layout

```
_EnterpriseBenchNeurips/
├── data/                 # Task set (61 ModelOff tasks) as files: starting_files, solution_files, metadata.json
├── gui-agents-master/    # Stage 1: run AI agents through browser GUIs, auto-upload attempts
├── judge/                # Stage 2: score attempts vs. golden solutions
├── cli-agents-master/    # Alternate runner: CLI-based agents (not used in the GUI flow above)
└── excel-agents-master/  # Alternate runner: Excel-add-in agents
```

`cli-agents-master/` and `excel-agents-master/` are independent runners that
plug into the same judge with the same task-folder convention; their READMEs
cover their own setup.

---

## Task data (`data/`)

[data/](data/) holds the ModelOff-sourced task set exported from the benchmark
database — **all 61 tasks, deprecated ones included** — as plain files ~44 MB.

One folder per task, named `task_id=<db_id>_<task_name>`:

```
data/
└── task_id=358_MO14_Round_2_-_Sec_3_-_Stepping_Up/
    ├── starting_files/     # what the agent is given: workbook(s) + the PDF brief
    ├── solution_files/     # golden solution workbook(s); absent when none exists
    └── metadata.json
```

### metadata.json

Six fields, one file per task:

```json
{
  "task_source": "modeloff",
  "difficulty type": "MEDIUM",
  "main_task_type": {
    "primary": "3-Statements Models",
    "weights": { "3-Statements Models": 0.7, "FP&A Models": 0.15, "Debt & Equity Models": 0.15 }
  },
  "subtask_task_type": {
    "primary": "Integrated Three-statement Model",
    "weights": { "Integrated Three-statement Model": 0.467, "Working Capital Modeling": 0.233, "...": 0.15 }
  },
  "deprecated": false,
  "deprecated_reasons": []
}
```

| Field                | Notes                                                                                                                                                                                                           |
| -------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `task_source`        | `"modeloff"` for every task in this export.                                                                                                                                                                     |
| `difficulty type`    | Human difficulty label. Seven levels are in use, not three: `VERY-EASY` (1), `EASY` (6), `MEDIUM` (25), `MEDIUM-HARD` (4), `HARD` (2), `VERY-HARD` (1), and `null` (22).                                        |
| `main_task_type`     | Parent financial-model category. `weights` is a soft assignment summing to 1 across categories (a task can be part valuation, part debt schedule); `primary` is the argmax. Zero-weight categories are dropped. |
| `subtask_task_type`  | Same shape, one level down the taxonomy (e.g. `DCF (Discounted Cash Flow)`, `Debt Schedule / Waterfall Modeling`).                                                                                              |
| `deprecated`         | 23 of 61 tasks are deprecated — kept here deliberately, excluded from headline benchmark.                                                                                                                       |
| `deprecated_reasons` | List, empty when active: `Non-financial case` (11), `Non-Excel case` (10), `Requires previous case context...` (1), `No Solution` (1).                                                                          |

Note the folder layout here is the *export* layout, not the layout
[§ 2b](#2b-stage-a-task-folder) expects. To grade one of these, copy the agent's
attempt in as `ai_attempt.xlsx`, move `solution_files/<golden>.xlsx` to
`solution/`, and rename the brief PDF to `context.pdf`.

---
