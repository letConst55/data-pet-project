# CI/CD & DataOps Automation (SQLFluff, Pre-Commit, Slim CI & GitHub Actions)

## Introduction

In traditional analytics workflows, SQL changes are tested manually on a developer's laptop and merged directly into the main branch—often causing silent metric regressions or overnight pipeline failures. Applying **Analytics as Code (AaC)** principles requires treating dbt models with the same engineering rigor as production software.

However, **Data CI/CD** differs fundamentally from standard backend CI/CD: SQL transformations must be validated against real data inside a cloud Data Warehouse. Rebuilding an entire DAG of hundreds of models on every Pull Request commit is prohibitively slow and burns unnecessary cloud compute credits.

To solve this, we implemented a three-pillar DataOps pipeline on the `snowflake_version` cloud branch of **Top Bikes Bangkok**:
1. **Static Analysis (Shift-Left):** Local `pre-commit` hooks and `SQLFluff` catch syntax, formatting, and SQL anti-patterns before code ever reaches GitHub or wakes up a Snowflake warehouse.
2. **Slim CI (`state:modified+` + `--defer`):** Rebuilds and tests *only* modified models and their downstream dependents inside isolated, ephemeral PR schemas (`PR_<N>`), reading untouched upstream parents directly from Production.
3. **Automated GitHub Actions (CI / Cleanup / CD):** Orchestrates fail-fast linting, Slim CI validation, automatic schema teardown on PR close, and production deployment with artifact refresh on merge.

---

## 1. Static Analysis & Shift-Left Code Hygiene

### 1.1 SQLFluff Configuration (`.sqlfluff` & `.sqlfluffignore`)

To eliminate style debates during Code Review and catch subtle SQL bugs automatically, we configured **SQLFluff** (`sqlfluff` + `sqlfluff-templater-dbt`) with the `snowflake` dialect.

* **Why `templater = dbt` instead of `jinja`:** Because the project uses `dbt_utils.generate_surrogate_key()`, custom cross-adapter macros (`json_extract`), and `target.type` branching, the native `dbt` templater ensures SQLFluff compiles the exact SQL sent to Snowflake. Compilation relies solely on Snowflake's Cloud Services metadata layer and does not consume Virtual Warehouse compute credits.
* **Tailored Style Rules (`.sqlfluff`):** Enforces consistent `lowercase` keywords/identifiers/types, 4-space indentation, trailing commas, `120`-character line limits, implicit table aliasing (`from booked b`), explicit column aliasing (`col as alias`), and consistent `GROUP BY` styles. Intentional dbt-friendly exclusions (`AM04`, `ST06`, `RF04`) prevent false positives on standard staging patterns.
* **Exclusions (`.sqlfluffignore`):** Ignores compiled artifacts (`analytics/target/`), third-party packages (`analytics/dbt_packages/`), pure Jinja macros (`analytics/macros/`), and infrastructure DDL (`snowflake/`).

**Real-World Code Improvements Caught by SQLFluff:**
Running static analysis across the codebase surfaced and resolved genuine maintainability issues beyond whitespace formatting:
* **`RF02` (`references.qualification`):** Added explicit table aliases inside correlated/nested `WHERE` subqueries across incremental models (`dim_client`, `dim_employee`, `fct_shop_order`, `fct_service_events`, `fct_client_bike_rent`) to prevent future `ambiguous column` errors.
* **`AL04` (`aliasing.unique.table`):** Resolved duplicate table references inside `brg_emp_hierarchy.sql`.
* **`ST03` (`structure.unused_cte`):** Removed an obsolete placeholder CTE (`dummy`) from `fct_client_bike_rent.sql`.

### 1.2 Local Pre-Commit Hooks (`.pre-commit-config.yaml`)

To shift quality checks as far left as possible, we configured `pre-commit` hooks triggered automatically on every `git commit`:
* **Repository Hygiene (`pre-commit-hooks`):** Validates YAML syntax (`check-yaml`), enforces trailing newlines (`end-of-file-fixer`), strips trailing whitespace (`trailing-whitespace`), blocks oversized binaries (`check-added-large-files`), and prevents accidental secret leaks (`detect-private-key`). Seed CSV files (`analytics/seeds/`) are excluded from whitespace mutators.
* **Automated SQL Linting (`scripts/lint_sql.sh`):** A lightweight local hook wrapper that sources `.env`, reuses the project's virtual environment for instant execution, and lints *only* the `.sql` files staged in the current commit.

---

## 2. Slim CI Architecture & Ephemeral PR Environments

### 2.1 State Artifact Management (`@AUDIT.DBT_ARTIFACTS_STAGE`)

Slim CI requires a reference snapshot of what is currently deployed in Production (`target/manifest.json`). Rather than introducing an external cloud storage dependency, we store the production manifest directly inside Snowflake:

* **Internal Stage:** Provisioned `TOP_BIKES_DWH.AUDIT.DBT_ARTIFACTS_STAGE` with `READ, WRITE` privileges granted to `TRANSFORMER_ROLE`.
* **Artifact CLI (`scripts/dbt_artifacts.py`):** A dedicated Python utility supporting three CI/CD lifecycle commands:
  * `upload` — Pushes the freshly compiled `analytics/target/manifest.json` to `@AUDIT.DBT_ARTIFACTS_STAGE/` (`OVERWRITE=TRUE`) after a successful production CD run.
  * `download` — Pulls the latest production `manifest.json` into `analytics/prod_artifacts/` (gitignored) at the start of every PR CI run.
  * `drop-schema --pr <N>` — Executes `DROP SCHEMA IF EXISTS TOP_BIKES_DWH.PR_<N> CASCADE;` when a PR is merged or closed.

### 2.2 Ephemeral PR Schema Isolation & FinOps Tagging

To prevent concurrent Pull Requests from overwriting each other or touching production tables, we introduced two isolation mechanisms:

1. **Dynamic Schema Routing (`analytics/macros/generate_schema_name.sql`):**
   When `target.name == 'ci'`, all modified models—regardless of whether they belong to `staging`, `core`, or `aggregations`—are routed into a single ephemeral schema `PR_<N>` (e.g., `TOP_BIKES_DWH.PR_1`). Production (`snowflake`) and local (`dev`) targets remain unaffected.
2. **CI/CD Profile (`analytics/ci/profiles.yml`):**
   A credential-free profile template driven entirely by environment variables (`{{ env_var(...) }}`). The `ci` target dynamically sets both the schema (`PR_{{ env_var('PR_NUMBER') }}`) and a granular FinOps `query_tag` (`dbt_top_bikes_ci_pr_<N>`), enabling per-PR compute cost attribution in Snowflake's `QUERY_HISTORY`.

### 2.3 How `--select state:modified+ --defer --favor-state` Works

When a Pull Request modifies a single model (e.g., `agg_monthly_client_kpis.sql`), dbt compares the PR's file hashes against `analytics/prod_artifacts/manifest.json`:
* **`state:modified+`** selects only the modified model and its downstream dependents.
* **`--defer`** automatically rewrites `{{ ref(...) }}` pointers for untouched upstream parents (e.g., `stats_by_clients`) to read directly from the live Production schema (`TOP_BIKES_DWH.AGGREGATIONS.STATS_BY_CLIENTS`).
* **`--favor-state`** guarantees that untouched parents always resolve to Production even if stale tables exist in the PR schema from earlier commits.

---

## 3. GitHub Actions Workflows (`.github/workflows/`)

### Branching Strategy & Security

To preserve `main` as a self-contained local PostgreSQL + Docker reference implementation, all cloud-native Snowflake and DataOps automation targets the dedicated **`snowflake_version`** branch. All Snowflake credentials (`SNOWFLAKE_ACCOUNT`, `SNOWFLAKE_USER`, `SNOWFLAKE_PASSWORD` [PAT], `SNOWFLAKE_ROLE`, `SNOWFLAKE_WAREHOUSE`, `SNOWFLAKE_DATABASE`) are stored encrypted in **GitHub Repository Secrets** and injected at runtime. A minimal `requirements-ci.txt` (4 packages) with `pip` caching keeps runner startup fast.

### Implemented Workflows

| Workflow File | Trigger (`on:`) | Core Responsibilities & Guardrails |
| :--- | :--- | :--- |
| **`dbt_ci.yml`** | `pull_request` → `snowflake_version` (`opened`, `synchronize`, `reopened`) | **Concurrency:** Cancels outdated runs if a new commit is pushed to the same PR.<br>**Job 1 (`sqlfluff_lint`):** Uses `git diff` to lint only changed `.sql` files. Implements **Fail Fast**—if linting fails, Snowflake is never woken up.<br>**Job 2 (`dbt_slim_ci`):** Depends on `sqlfluff_lint`. Downloads prod `manifest.json` and runs `dbt build --target ci --select state:modified+ --defer --state ./prod_artifacts --favor-state`. |
| **`dbt_ci_cleanup.yml`** | `pull_request` → `snowflake_version` (`closed`) | Automatically runs `python scripts/dbt_artifacts.py drop-schema --pr <N>` on both merged and abandoned PRs to keep `TOP_BIKES_DWH` free of orphaned schemas. |
| **`dbt_cd.yml`** | `push` → `snowflake_version` (filtered to `paths: ["analytics/**"]`) | Runs a full production `dbt build --target snowflake` to deploy merged changes, then uploads the refreshed `manifest.json` to `@AUDIT.DBT_ARTIFACTS_STAGE` as the new baseline for future PRs. |

---

## 4. End-to-End Verification Results

The complete CI/CD lifecycle was validated live on GitHub Actions against `TOP_BIKES_DWH`:

1. **Production CD Baseline (`dbt_cd.yml`):**
   * Pushing the cloud branch triggered `Build Production & Upload Manifest`, which installed dependencies, executed the full 207-node production build, and uploaded the baseline `manifest.json` to `@AUDIT.DBT_ARTIFACTS_STAGE` in **2m 04s**.
2. **Pull Request Validation (`PR #1` — `test/slim-ci-demo` → `snowflake_version`):**
   * Modifying `agg_monthly_client_kpis.sql` triggered `dbt CI (SQLFluff + Slim CI)`.
   * **`SQLFluff Lint (Changed SQL)`** validated only the modified file and passed cleanly.
   * **`dbt Slim CI (PR_1)`** downloaded the production manifest, skipped 203 untouched nodes, and built **1 table model (`PR_1.agg_monthly_client_kpis`) + 3 data tests in 7.04 seconds** (`PASS=4 WARN=0 ERROR=0`), reading upstream `STATS_BY_CLIENTS` from Production via `--defer`.
   * GitHub displayed **All checks have passed (2 successful checks)**, unlocking the PR for merge.
3. **Merge & Teardown:**
   * Merging `PR #1` automatically triggered `dbt_ci_cleanup.yml` (dropping `TOP_BIKES_DWH.PR_1`) and `dbt_cd.yml` (deploying the change to Production and refreshing `manifest.json`).
