#!/usr/bin/env python3
"""Compare a run with stored DuckDB references in Python tuple format."""

import argparse
import ast
import csv
import datetime
import re
import subprocess
import sys
import tempfile
from pathlib import Path

Q11_ROW = re.compile(r"\((-?\d+), Decimal\('(-?\d+(?:\.\d+)?)'\)\)")


class ReferenceLiterals(ast.NodeTransformer):
    def visit_Call(self, node):
        if node.keywords:
            raise ValueError("Unexpected keyword argument in reference row")
        args = [ast.literal_eval(arg) for arg in node.args]
        if isinstance(node.func, ast.Name) and node.func.id == "Decimal":
            value, = args
            return ast.Constant(value=value)
        if (
            isinstance(node.func, ast.Attribute)
            and isinstance(node.func.value, ast.Name)
            and node.func.value.id == "datetime"
            and node.func.attr == "date"
        ):
            return ast.Constant(value=datetime.date(*args).isoformat())
        raise ValueError("Unexpected function in reference row")


def convert_reference(source, target, query, tpch=True):
    with source.open() as input_file, target.open("w", newline="") as output_file:
        csv_rows = csv.writer(output_file)
        csv_rows.writerow(["reference"])  # The comparator reads column names from the client.
        for line in input_file:
            line = line.strip()
            if not line:
                continue
            if tpch and query == 11 and (match := Q11_ROW.fullmatch(line)):
                csv_rows.writerow(match.groups())
                continue
            expr = ReferenceLiterals().visit(ast.parse(line, mode="eval"))
            csv_rows.writerow(ast.literal_eval(expr))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkout", type=Path, help="checkout used for the run")
    parser.add_argument("run", type=Path, help="output directory from run.sh")
    parser.add_argument("references", type=Path, help="directory containing q<N>/result.txt")
    parser.add_argument("--custom", action="store_true", help="compare without TPC-H tie rules")
    args = parser.parse_args()

    with (args.run / "queries.csv").open() as stream:
        queries = {int(row["query"]) for row in csv.DictReader(stream)}
    with tempfile.TemporaryDirectory(prefix="reference-csv-", dir=args.run) as directory:
        references = Path(directory)
        for query in sorted(queries):
            source = args.references / f"q{query}/result.txt"
            convert_reference(source, references / f"q{query:02}.csv", query, tpch=not args.custom)
        tie_rules = [] if args.custom else [
            "--ties", "3:revenue,o_orderdate", "--ties", "18:o_totalprice,o_orderdate",
        ]
        return subprocess.call([
            sys.executable, str(args.checkout / "scripts/compare_answers.py"),
            str(args.run / "private/client.txt"),
            "--ref-dir", str(references),
            *tie_rules,
        ])


if __name__ == "__main__":
    sys.exit(main())
