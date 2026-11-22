#!/usr/bin/env bash
# Lock evilflowers-worker to the kit's `master` head, for this CI run only (nothing is committed).
#
# Every build of this repository (develop, main, tags v*.*.*, PRs, other branches) is pinned to the kit's `master`:
# no release-tag resolution. The nightly rebuilds develop when master moves.
#
#   KIT_REF=<ref> in the env → that ref instead (a hold on a known-good tag, or a test of a kit branch); in CI the
#                              repository variable KIT_REF, which also pauses the nightly
#
# Edits [tool.uv.sources] in pyproject.toml only when KIT_REF names a ref other than master (branch = "master" →
# tag = "<tag>" or branch = "<branch>"), then runs `uv lock --upgrade-package evilflowers-worker`. The caller hands
# pyproject.toml + uv.lock to the image build.
#
# Output ($GITHUB_OUTPUT, or stdout): ref (master, or KIT_REF), revision (the 40-hex commit uv.lock pins).
set -euo pipefail

cd "${PROJECT_DIR:-.}"
kit_url="${KIT_URL:-https://github.com/EvilFlowersCatalog/evilflowers-worker}"
out="${GITHUB_OUTPUT:-/dev/stdout}"

ref="${KIT_REF:-master}"

if [ "$ref" != master ]; then
  grep -q 'evilflowers-worker = { git = .*, branch = "master" }' pyproject.toml \
    || { echo "::error::pyproject.toml: [tool.uv.sources] evilflowers-worker is not on branch = \"master\""; exit 1; }
  # A tag (v1.2.3) or another branch: uv's source keys are `tag` and `branch`.
  key=branch
  if git ls-remote --exit-code --tags "$kit_url" "refs/tags/$ref" > /dev/null; then key=tag; fi
  sed -i.bak -E "s#(evilflowers-worker = \{ git = \"[^\"]+\", )branch = \"master\"#\1${key} = \"${ref}\"#" pyproject.toml
  rm -f pyproject.toml.bak
fi

uv lock --upgrade-package evilflowers-worker
revision=$(grep -oE 'evilflowers-worker\?[^#"]*#[0-9a-f]{40}' uv.lock | head -n1 | cut -d'#' -f2)
[ -n "$revision" ] || { echo "::error::no evilflowers-worker commit in uv.lock"; exit 1; }

{
  echo "ref=$ref"
  echo "revision=$revision"
} >> "$out"
echo "::notice::evilflowers-worker ${ref} = ${revision}"
