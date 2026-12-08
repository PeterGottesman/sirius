#!/usr/bin/env python3
"""Render a worker configuration with optional targeted YAML edits."""

import argparse
from collections import Counter
from pathlib import Path
import re
import subprocess

import yaml


def parent_mapping(mapping, path, create=False):
    parts = path.split(".")
    if not all(parts):
        raise ValueError(f"Invalid configuration path: {path!r}")
    for key in parts[:-1]:
        if key not in mapping and not create:
            return None, parts[-1]
        if create:
            mapping.setdefault(key, {})
        mapping = mapping[key]
        if not isinstance(mapping, dict):
            raise ValueError(f"Expected a mapping at {key!r} in {path!r}")
    return mapping, parts[-1]


def byte_count(value):
    match = re.fullmatch(r"([1-9][0-9]*)\s*(B|[KMGT](?:iB?|B)?)?", str(value))
    if not match:
        raise ValueError(f"Expected a positive byte size, got {value!r}")
    amount, suffix = match.groups()
    exponent = ("BKMGT".index(suffix[0]) if suffix else 0)
    return int(amount) * (1024 if suffix and "i" in suffix else 1000) ** exponent


def memory_value(path, key, optional=False):
    for line in path.read_text().splitlines():
        name, _, value = line.partition(":")
        if name.split()[-1:] == [key]:
            amount, unit = value.split()
            if unit == "kB":
                return int(amount) * 1024
            break
    if optional:
        return 0
    raise ValueError(f"Cannot read {key} from {path}")


def per_worker_memory(gpus):
    available = memory_value(Path("/proc/meminfo"), "MemAvailable")
    limits = [available // len(gpus)]
    nodes = {
        int(node.name.removeprefix("node")): node / "meminfo"
        for node in Path("/sys/devices/system/node").glob("node[0-9]*")
        if (node / "cpulist").read_text().strip()
        and memory_value(node / "meminfo", "MemTotal", optional=True)
    }
    if len(nodes) > 1:
        pci = subprocess.check_output(
            ["nvidia-smi", "--query-gpu=pci.bus_id", "--format=csv,noheader", "--id=" + ",".join(gpus)],
            text=True,
        )
        counts = Counter()
        for bus in pci.splitlines():
            domain, address = bus.strip().lower().split(":", 1)
            numa_file = Path(f"/sys/bus/pci/devices/{int(domain, 16):04x}:{address}/numa_node")
            if numa_file.exists():
                node = int(numa_file.read_text())
                if node in nodes:
                    counts[node] += 1
        unknown = len(gpus) - sum(counts.values())
        limits.extend(
            memory_value(meminfo, "MemFree") // (counts[node] + unknown)
            for node, meminfo in nodes.items() if counts[node] + unknown
        )
    return min(limits) * 9 // 10


def size_host(config, gpu_ids):
    host, _ = parent_mapping(config, "sirius.memory.host.capacity_bytes")
    keys = ("capacity_bytes", "initial_number_pools")
    if host is None or all(host.get(key) != "auto" for key in keys):
        return
    if any(host.get(key) != "auto" for key in keys) or "capacity_fraction" in host:
        raise ValueError("Host auto sizing requires both capacity_bytes and initial_number_pools set "
                         "to auto and no capacity_fraction")
    gpus = gpu_ids.split(",")
    if len(set(gpus)) != len(gpus) or any(not re.fullmatch(r"[0-9]+", gpu) for gpu in gpus):
        raise ValueError("Provide the selected GPU indices for host auto sizing")
    block = byte_count(host["block_size"])
    blocks_per_pool = host["pool_size"]
    if type(blocks_per_pool) is not int or blocks_per_pool < 1:
        raise ValueError("Host pool_size must be a positive integer")
    pool_bytes = ((block + 15) // 16 * 16) * blocks_per_pool
    pools = per_worker_memory(gpus) // pool_bytes
    if pools < 1:
        raise ValueError("Insufficient available memory for one host pool per worker")
    host["initial_number_pools"] = pools
    host["capacity_bytes"] = pools * pool_bytes


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--unset", action="append", default=[], metavar="DOTTED.PATH")
    parser.add_argument("--set", action="append", default=[], metavar="DOTTED.PATH=YAML")
    parser.add_argument("--spill-dir", type=Path)
    parser.add_argument("--gpu-ids", help="resolve auto host pools using these GPU indices")
    args = parser.parse_args()
    try:
        config = yaml.safe_load(args.source.read_text())
        if not isinstance(config, dict) or not isinstance(config.get("sirius"), dict):
            raise ValueError("Worker YAML must contain a sirius mapping")
        for path in args.unset:
            parent, key = parent_mapping(config, path)
            if parent is not None:
                parent.pop(key, None)
        for setting in args.set:
            path, separator, value = setting.partition("=")
            if not separator:
                raise ValueError(f"Expected DOTTED.PATH=YAML: {setting!r}")
            parent, key = parent_mapping(config, path, create=True)
            parent[key] = yaml.safe_load(value)
        if args.gpu_ids:
            size_host(config, args.gpu_ids)
        if args.spill_dir:
            parent, key = parent_mapping(config, "sirius.memory.disk.downgrade_root_dirs")
            if parent is not None:
                parent[key] = str(args.spill_dir.resolve())
        args.output.write_text(yaml.safe_dump(config, sort_keys=False))
    except (KeyError, OSError, ValueError, subprocess.CalledProcessError, yaml.YAMLError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
