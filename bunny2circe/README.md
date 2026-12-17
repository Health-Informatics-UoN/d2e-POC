# bunny2circe

Converts Hutch Bunny availability queries into OHDSI Circe cohort definitions.

Queries are parsed with Bunny's own models (`hutch_bunny.core.rquest_models`),
so both tools read a query the same way. hutch-bunny is pinned to a release tag,
so changes to Bunny's query format arrive as a deliberate version bump.

## Requirements

- Python 3.13+
- [uv](https://docs.astral.sh/uv/)

## Install

From this folder:

```bash
uv sync
```

This creates `.venv/` with the package, the pinned hutch-bunny and the dev tools.

## Checks and tests

```bash
uv run ruff check && uv run ruff format --check && uv run mypy && uv run pytest
```

To apply formatting and safe lint fixes:

```bash
uv run ruff format && uv run ruff check --fix
```

There is no CI for this package yet, so run the checks before pushing.

## Bumping the hutch-bunny pin

1. Change the `tag` in `[tool.uv.sources]` in `pyproject.toml`.
2. Update the lockfile and environment:

   ```bash
   uv lock --upgrade-package hutch-bunny
   uv sync
   ```

3. Run the checks and tests.
4. Check whether Bunny's query models changed between the old and new tags
   (`src/hutch_bunny/core/rquest_models/`), and update the fixtures and
   converter if they did.
5. Commit `pyproject.toml` and `uv.lock` together.

## Layout

```
src/bunny2circe/   package source
tests/             unit tests and fixtures
```
