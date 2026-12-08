# Distributed Sirius execution

## Pin source and worker configuration

Resolve each commit or PR before building. To test a PR at its published head, fetch `refs/pull/<number>/head` from the owning repository and verify the fetched SHA against the advertised head. To test the PR on another base, inspect the PR and apply its commits in order. `--range` accepts a linear ancestral range. A merge commit requires explicit parent semantics. Preserve the requested order of commits and local patches.

```bash
scripts="$SKILL_DIR/scripts"
bash "$scripts/prepare-source.sh" "$staging/base" "$base_sha"
bash "$scripts/prepare-source.sh" "$staging/candidate" "$base_sha" \
  --commit "$commit_one" --commit "$commit_two" --patch "$patch_file"
```

`prepare-source.sh` creates a self-contained Git bundle in an isolated checkout. It records the base, applied commits, patch checksums, and resulting revision. Stage the bundle directories on the instance and build each distinct revision in a separate checkout.

```bash
scripts="$WORK_DIR/harness/scripts"
bash "$scripts/build-source.sh" "$WORK_DIR/source-base" "$WORK_DIR/checkout-base"
```

Pass whole worker YAML files or use `configure.py` to render targeted edits. `--set` accepts a dotted path and a YAML value. `--unset` removes a setting to exercise engine defaults. The bundled `assets/worker-defaults.yaml` enables spill compression and leaves operator settings at engine defaults.

The bundled host pool uses 1 MiB blocks and 512 blocks per pool. Before starting workers, the runner divides Linux `MemAvailable` by the selected worker count. On a multi-NUMA host it also checks each GPU-backed memory node's free RAM per assigned worker and uses the smallest share. The runner reserves 10% of that budget for other allocations and rounds down to whole pools to set the initial pool count and host capacity. Keep `initial_number_pools` and `capacity_bytes` set to `auto` to use sizing, or supply both explicitly. You can run `configure.py --gpu-ids 0,1` on the target instance to fix the measured pool size across multiple arms.

Size disk and other resource settings for the selected instance. When a disk mapping is present, the runner points it at the arm's spill directory. The effective YAML is saved with the results.

```bash
python3 "$scripts/configure.py" "$base_yaml" "$candidate_yaml" \
  --set 'sirius.executor.pipeline.num_threads=8'
```

## Run the distributed matrix

Run on an otherwise idle instance in a durable session. Each arm creates fresh workers. `GPU_IDS` defaults to `all` or accepts comma-separated NVIDIA indices. Tables stream from S3 by default. Set `LOCAL_TABLES` to a space-separated subset to stage on the instance. Provide `SESSION_SQL` for nonsecret SQL settings when needed. The generated SQL appears in the exported results.

Set `DATA_REGION`, `DATA_URI`, and `WORK_DIR` before launching. For TPC-H, set the required `SCALE_FACTOR`. The runner adjusts Q11 for that scale. To use supplied SQL, set `QUERY_DIR` to a directory of `q1.sql` through `q<QUERY_COUNT>.sql`, set `QUERY_COUNT`, and set `TABLES` if the table set differs from TPC-H. Supplied SQL owns its scale-dependent logic.

```bash
run="$WORK_DIR/runs/compare-$(date -u +%Y%m%dT%H%M%S)"
mkdir -p "$WORK_DIR/runs"
bash "$scripts/run-matrix.sh" "$run" \
  --arm base "$WORK_DIR/checkout-base" "$WORK_DIR/harness/assets/worker-defaults.yaml" \
  --arm candidate "$WORK_DIR/checkout-candidate" "$WORK_DIR/configs/candidate.yaml"
```

Add `--` followed by ordered query numbers for a subset. The matrix attempts later queries and arms after a query error and records each arm's status. `STATEMENT_TIMEOUT` overrides the gateway default. Set `REFERENCE_DIR` to check answers against corresponding DuckDB references. This directory holds one Python-style tuple per row in `q<N>/result.txt`. The built-in TPC-H validator recognizes ties at the Q3 and Q18 limits.

## Inspect and collect results

Check `matrix.csv`, worker readiness, per-arm `queries.csv`, and `validation.md` when references exist. Confirm GPU execution from worker logs, especially on the first run of a new revision. Use `log-analyzer` for plan, memory pressure, spill, or fallback investigations. A failed startup can be retried with the same inputs under a new arm label after diagnosing the failure.

- `s3-retries.csv` groups retry counts by query and worker. `samples.csv` and the network snapshots contain NIC and TCP counters, and the samples also contain CPU and GPU counters. Report NIC bytes as interface traffic.
- `config.yaml`, `run.sql`, and `environment.txt` record the effective settings, workload, and revision. Retain the source manifests and EC2 instance metadata with the exported results.
- `private/` contains worker and client logs and stays on the instance. Include reviewed, credential-free plan excerpts when useful. The exporter includes only shareable result files.

```bash
bash "$scripts/export-results.sh" "$run" > results.tar.gz
sha256sum results.tar.gz
tar -tzf results.tar.gz
```
