# Judge

LLM-based grader for Excel-task attempts. This README walks through the minimum
setup to grade the bundled `Bread_And_Butter` test case.

## Prerequisites

- Python 3.12.12
- [uv](https://docs.astral.sh/uv/)
- LibreOffice (path defaults to `/Applications/LibreOffice.app/Contents/MacOS/soffice`)
- An OpenRouter API key

## 1. Install dependencies

From the [judge/](.) directory:

```bash
bash setups/setup.sh
source .venv/bin/activate
```

The script creates `judge/.venv` with Python 3.12.12 and installs the pinned
versions in [setups/requirements.txt](setups/requirements.txt).

## 2. Configure

Edit [project_configs.yaml](project_configs.yaml):

- `keys.gemini_key` — required, your Gemini API key
- `paths.libreoffice_path` — adjust if LibreOffice lives elsewhere
- `paths.scratch_path` — temp dir for extracted CSVs (default: `/tmp/judge`)

Values are loaded into env vars automatically by `utils.misc_utils.load_project_configs()`
on judge startup — no separate `source` step needed.

## 3. Grade Bread_And_Butter

The test case is already staged at
[scratch/test_cases/Bread_And_Butter/](scratch/test_cases/Bread_And_Butter/):

```
Bread_And_Butter/
  ai_attempt.xlsx
  solution/MO15 Round 1 - Sec 2 - Bread and Butter - Live attempt.xlsx
```

Run the standard judge from the [judge/](.) directory:

```bash
python main_scripts/judge.py -f scratch/test_cases/Bread_And_Butter
```

Or use the agentic (multi-turn tool-calling) judge:

```bash
python main_scripts/judge.py -f scratch/test_cases/Bread_And_Butter --agentic
```

## 4. Inspect results

Output is written to
`scratch/test_cases/Bread_And_Butter/judge_results/`:

- `judge.log` — full run log
- `conversation_messages_<Category>.json` — per-category LLM transcripts
- `judgement.json` / `score.json` — parsed judgement + final scores
- `<workbook>/<sheet>_full.csv`, `<sheet>_additional_format.txt` — extracted CSVs

## Useful flags

- `--nocall` — skip the API call (test file extraction only)
- `--no-use-existing false` — reuse cached CSVs instead of re-extracting
- `--model <openrouter-model>` — override the judge model from config
- `--on-overflow shorten` — use legacy CSV-shortening instead of agentic handoff
  when CSVs exceed the char budget

See `python main_scripts/judge.py --help` for the full list.

## More Spreadsheet Tasks

FMWC tasks are available here: https://fmworldcup.com/product/all-case-studies/
WSP tasks are available here: https://www.wallstreetprep.com/self-study-programs/premium-package/
