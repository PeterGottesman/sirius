---
name: sirius-aws-benchmark
description: Plan and run Distributed Sirius benchmarks on AWS EC2 using the distributed gateway and GPU workers. Use for AWS distributed tests of Sirius commits, PRs, patches, worker configurations, Parquet datasets, or GPU instance types.
---

# AWS Distributed Sirius benchmarks

Use the Distributed Sirius execution path. The bundled runner starts one gateway and one worker per selected GPU on a single EC2 instance. Use a separate run matrix for each instance type. All resources listed below are relative to this skill directory.

- Read `references/aws.md` for region and instance selection, EFA networking, staging, regional dataset generation and upload, and the instance lifecycle.
- Read `references/distributed.md` for source resolution, worker configuration, distributed execution, validation, and result collection.
- Stage the skill directory as a unit. `scripts/` contains the harness and `assets/` contains its default worker YAML. The source checkout supplies the engine, its distributed launchers, and the built-in workload SQL.

Establish the intended revision, worker configuration, dataset, and instance for each comparison arm. Use the requested query order, or Q1–Q22 for a full TPC-H run. Keep the dataset, query order, and worker count consistent for comparisons unless the user requests a change. For a plan or review, resolve and document these inputs before any AWS mutations.
