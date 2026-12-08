# AWS setup and regional data

## Select and prepare the instance

Use `aws-compute` for EC2 provisioning or lifecycle work and the official AWS connector for AWS control-plane operations when available. Use the default AWS profile unless the user specifies another. Verify the account, actual region, requested instance type and offering, and compatible NVIDIA driver, CUDA and AMI architecture. For a reused instance, read its current settings and use its actual region.

Choose a writable `WORK_DIR` on a volume sized for the source builds, datasets, and aggregate spill budgets. Check the GPU inventory, available RAM and disk, and the checkout's minimum Pixi version. The instance also needs AWS CLI v2, Python with PyYAML in the benchmark environment, and access to the regional S3 data. Use instance profile credentials on the host and the existing authorized access path. S3 dataset discovery requires bucket location and list access. Generation needs write access to the destination prefix.

Stage the whole skill directory at a path such as `$WORK_DIR/harness`. Stage the source bundles and worker YAML files next to it. Keep the same harness for all comparison arms.

### EFA security group

Place instances in the same Availability Zone and VPC for inter-node EFA tests.
https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/efa.html

For EFA arms, associate every participating EFA interface with the same dedicated benchmark
security group. Add an all-traffic inbound rule whose source is that group and an all-traffic
outbound rule whose destination is that group. Inspect the group actually attached to each EFA
interface and verify both self-references before starting, including for single-instance runs.
Require the outbound group-ID reference alongside any IPv4 CIDR egress rules. Verify the
transport with a small exchange and EFA hardware counters before collecting timings.
https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/create-efa.html

## Resolve or generate a regional dataset

Identify the account's authorized S3 bucket for the actual EC2 region. Use the supplied dataset URI when present, or the account's configured regional bucket. Pass `--uri` for an exact dataset prefix, or `--bucket` and `--scale` for the conventional TPC-H prefix `datasets/tpch_parquet_sf<SF>`. The layout is `<prefix>/<table>/*.parquet`.

Run the resolver on the instance or a data staging host in the same region. It verifies the bucket's actual region and looks for nonempty Parquet in each expected table. A successful probe prints the URI. Exit status 3 means missing or incomplete data. Exit status 1 includes AWS API and credential failures. Resolve access or region errors before attempting to generate data.

If the dataset is missing, follow `dataset-manager`. For TPC-H, `dataset.py --prepare --generator-checkout` invokes that skill's Parquet generator. The generator checkout must contain `test/tpch_performance/generate_tpch_data.sh` and a working Pixi environment. For a different supported workload, use its registered Parquet generator and pass the resulting directory with `--dataset-dir`, `--uri`, and `--tables`. Run generation within the chosen region and upload to the verified regional bucket.

```bash
harness="$WORK_DIR/harness"
# Omit --prepare and the remaining arguments on that line to probe only.
DATA_URI=$(python3 "$harness/scripts/dataset.py" --region "$DATA_REGION" \
  --bucket "$DATA_BUCKET" --scale "$SCALE_FACTOR" \
  --prepare --work-dir "$WORK_DIR/datasets" --generator-checkout "$GENERATOR_CHECKOUT") || exit
export DATA_URI
```

Run all arms against the emitted URI. A generated dataset becomes available after its Parquet inventory matches the files on disk. Resume an incomplete harness-owned upload from the same workspace with the same files. For a partially populated external prefix, select an unused prefix and report the resolved URI.

## Release the instance

Verify the result archive on the controller before stopping or terminating the instance. Instance store data is lost on stop or termination. Follow the requested lifecycle and poll EC2 through the resulting state. Leave a reused instance running when the request does not specify a lifecycle change.
