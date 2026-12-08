#!/usr/bin/env python3
"""Resolve or publish a Hive-style Parquet benchmark dataset in the EC2 region."""

import argparse
import fcntl
import hashlib
import json
import re
import subprocess
import sys
import tempfile
import uuid
from pathlib import Path

TPCH_TABLES = ("customer", "lineitem", "orders", "part", "partsupp", "supplier", "nation", "region")
UPLOAD = "_SIRIUS_UPLOAD"
READY = "_SIRIUS_DATASET_READY"


class Dataset:
    def __init__(self, region, uri, tables):
        match = re.fullmatch(r"s3://([a-z0-9][a-z0-9.-]*)/([A-Za-z0-9_./-]+)", uri.rstrip("/"))
        if not match or any(part in ("", ".", "..") for part in match[2].split("/")):
            raise ValueError(f"Expected an S3 bucket and safe dataset prefix: {uri}")
        self.region = region
        self.bucket, self.prefix = match.groups()
        self.uri = f"s3://{self.bucket}/{self.prefix}"
        self.tables = tables

    def aws(self, *args, stdout=subprocess.PIPE):
        return subprocess.run(
            ["aws", "--region", self.region, "--no-cli-pager", *map(str, args)],
            check=True, text=True, stdout=stdout,
        ).stdout

    def check_region(self):
        response = self.aws("s3api", "get-bucket-location", "--bucket", self.bucket, "--output", "json")
        location = (json.loads(response or "{}") or {}).get("LocationConstraint")
        actual = {None: "us-east-1", "EU": "eu-west-1"}.get(location, location)
        if actual != self.region:
            raise ValueError(f"{self.bucket} is in {actual}; the benchmark region is {self.region}")

    def inventory(self):
        response = self.aws(
            "s3api", "list-objects-v2", "--bucket", self.bucket, "--prefix", f"{self.prefix}/",
            "--query", "Contents[].{Key:Key,Size:Size}", "--output", "json",
        )
        return {
            row["Key"][len(self.prefix) + 1:]: row["Size"] for row in (json.loads(response) or [])
        }

    def parquet(self, inventory):
        return {
            key: size for key, size in inventory.items()
            if key.count("/") == 1 and key.split("/")[0] in self.tables
            and key.endswith(".parquet") and size > 0
        }

    def complete(self, inventory):
        return {key.split("/")[0] for key in self.parquet(inventory)} == set(self.tables)

    def put_once(self, name, file):
        self.aws(
            "s3api", "put-object", "--bucket", self.bucket, "--key", f"{self.prefix}/{name}",
            "--body", file, "--if-none-match", "*", stdout=sys.stderr,
        )

    def publish(self, args, work):
        inventory = self.inventory()
        if self.usable(inventory):
            return
        if inventory and UPLOAD not in inventory:
            raise ValueError(f"Existing prefix has incomplete tables. Choose a fresh prefix: {self.uri}")
        owner = work / "upload-id"
        if not owner.exists():
            owner.write_text(str(uuid.uuid4()))
        if UPLOAD in inventory:
            self.check_upload_owner(owner)
        local = self.prepare_local(args, work)
        files = self.local_inventory(local)
        local_state = work / "local-source.json"
        source = json.dumps({
            "directory": str(local),
            "files": {key: [size, (local / key).stat().st_mtime_ns] for key, size in files.items()},
        }, sort_keys=True)
        if UPLOAD in inventory and local_state.read_text() != source:
            raise ValueError("The local dataset changed since upload started. Select a fresh prefix.")
        local_state.write_text(source)
        if UPLOAD not in inventory:
            self.put_once(UPLOAD, owner)
        for table in self.tables:
            self.aws(
                "s3", "sync", "--no-follow-symlinks", "--only-show-errors", "--size-only",
                "--exclude", "*", "--include", "*.parquet", "--exclude", "*/*.parquet",
                f"{local / table}/", f"{self.uri}/{table}/",
                stdout=sys.stderr,
            )
        if self.parquet(self.inventory()) != files:
            raise ValueError(f"Uploaded Parquet names or sizes differ from {local}")
        self.put_once(READY, owner)

    def usable(self, inventory):
        if READY in inventory and not self.complete(inventory):
            raise ValueError(f"Published prefix has missing tables: {self.uri}")
        return (UPLOAD not in inventory or READY in inventory) and self.complete(inventory)

    def check_upload_owner(self, owner):
        other = self.aws("s3", "cp", "--only-show-errors", f"{self.uri}/{UPLOAD}", "-")
        if other != owner.read_text():
            raise ValueError(f"Another workspace owns the incomplete upload at {self.uri}. "
                             "Resume from that workspace or select a fresh prefix.")

    def local_inventory(self, local):
        files = {}
        for table in self.tables:
            folder = local / table
            paths = [p for p in folder.glob("*.parquet") if p.is_file() and not p.is_symlink()]
            if not paths or any(p.stat().st_size == 0 for p in paths):
                raise ValueError(f"No complete Parquet files for {table} in {local}")
            files.update({f"{table}/{p.name}": p.stat().st_size for p in paths})
        return files

    def prepare_local(self, args, work):
        if args.dataset_dir:
            return args.dataset_dir.resolve()
        if set(self.tables) != set(TPCH_TABLES) or not (args.generator_checkout and args.scale):
            raise ValueError("Supply --dataset-dir from dataset-manager for a custom dataset, "
                             "or --generator-checkout and --scale to generate TPC-H")
        local = work / "generated"
        if not local.exists():
            staging = Path(tempfile.mkdtemp(prefix="generation-", dir=work)) / "parquet"
            generator_dir = args.generator_checkout.resolve() / "test/tpch_performance"
            subprocess.run(
                ["pixi", "run", "bash", "generate_tpch_data.sh", str(args.scale), "--format",
                 "parquet", "--output", str(staging)],
                cwd=generator_dir, check=True, stdout=sys.stderr,
            )
            self.local_inventory(staging)
            staging.rename(local)
            staging.parent.rmdir()
        return local


def resolve(args):
    uri = args.uri or f"s3://{args.bucket}/datasets/tpch_parquet_sf{args.scale}"
    target = Dataset(args.region, uri, args.tables)
    target.check_region()
    if target.usable(target.inventory()):
        return target.uri
    if not args.prepare:
        print(f"Dataset is missing or incomplete: {target.uri}", file=sys.stderr)
        return None
    if not args.work_dir:
        raise ValueError("--prepare requires --work-dir when the dataset is missing")
    key = hashlib.sha256(f"{args.region}:{target.uri}".encode()).hexdigest()[:24]
    work = args.work_dir.resolve() / key
    work.mkdir(parents=True, exist_ok=True)
    with (work / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        target.publish(args, work)
    return target.uri


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--region", required=True)
    parser.add_argument("--scale", type=int, help="TPC-H scale for the default prefix or generation")
    destination = parser.add_mutually_exclusive_group(required=True)
    destination.add_argument("--uri", help="explicit regional S3 dataset prefix")
    destination.add_argument("--bucket", help="regional bucket for datasets/tpch_parquet_sf<SF>")
    parser.add_argument("--tables", nargs="+", default=TPCH_TABLES, type=str)
    parser.add_argument("--prepare", action="store_true", help="generate or upload a missing dataset")
    parser.add_argument("--work-dir", type=Path, help="scratch space for generation and resumable uploads")
    parser.add_argument("--generator-checkout", type=Path, help="checkout with dataset-manager's TPC-H generator")
    parser.add_argument("--dataset-dir", type=Path, help="existing local Parquet dataset to publish")
    args = parser.parse_args()
    if args.scale is not None and args.scale < 1:
        parser.error("scale must be positive")
    if args.bucket and (not args.scale or set(args.tables) != set(TPCH_TABLES)):
        parser.error("--bucket requires --scale and the TPC-H table set. Use --uri for a custom dataset.")
    if len(set(args.tables)) != len(args.tables) or any(
        not re.fullmatch(r"[a-z_][a-z0-9_]*", table) for table in args.tables
    ):
        parser.error("use unique lowercase table names")
    try:
        uri = resolve(args)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(error, file=sys.stderr)
        return 1
    if not uri:
        return 3
    print(uri)
    return 0


if __name__ == "__main__":
    sys.exit(main())
