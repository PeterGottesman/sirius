#!/usr/bin/env bash
set -euo pipefail

if [[ ${1:-} == --help ]]; then
  echo "Usage: $0 NEW_OUTPUT_DIR BASE [--commit REF | --range BASE..HEAD | --patch FILE]..."
  exit 0
fi
if [[ $# -lt 2 ]]; then
  echo "Usage: $0 NEW_OUTPUT_DIR BASE [--commit REF | --range BASE..HEAD | --patch FILE]..." >&2
  exit 2
fi

repo=$(git rev-parse --show-toplevel)
output=$(realpath -m "$1")
[[ ! -e $output ]] || { echo "Output already exists: $output" >&2; exit 2; }
base=$(git -C "$repo" rev-parse --verify --end-of-options "$2^{commit}")
shift 2

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
git clone --quiet --shared --no-checkout -- "$repo" "$scratch/source"
git -C "$scratch/source" checkout --quiet --detach "$base"
printf 'base %s\n' "$base" > "$scratch/revisions.txt"

while (( $# > 0 )); do
  if (( $# < 2 )); then echo "Missing value for $1" >&2; exit 2; fi
  case $1 in
    --commit)
      sha=$(git -C "$repo" rev-parse --verify --end-of-options "$2^{commit}")
      git -C "$scratch/source" -c user.name='Sirius benchmark' -c user.email=benchmark@localhost cherry-pick "$sha"
      printf 'commit %s\n' "$sha" >> "$scratch/revisions.txt"
      ;;
    --range)
      [[ $2 == *..* && $2 != *...* ]] || { echo 'Use BASE..HEAD for a range.' >&2; exit 2; }
      start=$(git -C "$repo" rev-parse --verify --end-of-options "${2%%..*}^{commit}")
      end=$(git -C "$repo" rev-parse --verify --end-of-options "${2#*..}^{commit}")
      git -C "$repo" merge-base --is-ancestor "$start" "$end"
      commits=$(git -C "$repo" rev-list --reverse --topo-order "$start..$end")
      [[ -n $commits ]] || { echo "Empty commit range: $2" >&2; exit 2; }
      while IFS= read -r sha; do
        git -C "$scratch/source" -c user.name='Sirius benchmark' -c user.email=benchmark@localhost cherry-pick "$sha"
        printf 'commit %s\n' "$sha" >> "$scratch/revisions.txt"
      done <<< "$commits"
      ;;
    --patch)
      patch=$(realpath "$2")
      patch_digest=$(sha256sum < "$patch")
      git -C "$scratch/source" apply --index --3way -- "$patch"
      git -C "$scratch/source" -c user.name='Sirius benchmark' -c user.email=benchmark@localhost \
        -c core.hooksPath=/dev/null commit -m "Apply benchmark patch $(basename "$patch")"
      printf 'patch %s %s\n' "${patch_digest%% *}" "$(basename "$patch")" >> "$scratch/revisions.txt"
      ;;
    *) echo "Unknown source option: $1" >&2; exit 2 ;;
  esac
  shift 2
done

git -C "$scratch/source" rev-parse HEAD > "$scratch/expected-revision"
git -C "$scratch/source" bundle create "$scratch/source.bundle" HEAD
mkdir -- "$output"
mv -- "$scratch/"{source.bundle,expected-revision,revisions.txt} "$output/"
cat "$output/expected-revision"
