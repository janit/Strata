#!/usr/bin/env bash
# Build a Strata image of an upstream ref with kv-export injected.  Needs only a checkout of this branch (kvx).
#
#   ./build.sh <upstream-ref> [--archs "86;89;120"] [--tag <image>] [--with-dsv41] [--skip-tests]
#              [--target <stage>] [--build-arg K=V ...] [--no-build] [--shape q4_lite]
#
#   <upstream-ref>   a tag of upstream Strata (v0.2.13.1), a branch of it (main: always upstream's branch, never a
#                    local one) or a commit id (all 40 digits, or 4-40 when $STRATA_REPO has it)
#   --archs          CUDA_ARCHITECTURES for the image (default "86;89;120": A4000/3090, 4090, 5090)
#   --tag            image name (default strata-cuda:<upstream-ref>-kvx, or strata-cuda:<upstream-ref>-kvx-<stage>
#                    with --target, so a stage never takes the runnable image's name)
#   --with-dsv41     also apply the optional Dockerfile patch that builds strata-dsv41
#   --skip-tests     do not run the CPU tests before the build
#   --target         build only that Dockerfile stage (engine-build is the quick compile check)
#   --build-arg      passed to docker build as it is (repeatable)
#   --no-build       stop after the tests
#   --shape <name>   also build that model-shape engine from the PATCHED tree and add it to the image under
#                    /opt/strata/components/shapes/<name>/engine/ (patches/Dockerfile.q4lite; today q4_lite, the
#                    Qwen4-35B-A3B shape). Upstream's image carries the feed's shape packages, which are built from
#                    upstream's UNPATCHED tree and so have no kv-export: a model on them cannot save or import a
#                    session. Without --tag the image gains "-<shape>" (strata-cuda:<ref>-kvx-q4); with --tag the
#                    shape image takes that tag as it is.
#
# Environment: STRATA_UPSTREAM (default https://github.com/Niko1221/Strata.git), STRATA_REPO (optional: a local
# Strata clone whose objects the scratch checkout borrows, so nothing is downloaded that it already has; without it
# the ref is fetched from upstream with --depth 1), KVX_SCRATCH (default ~/strata-kvx-build).
#
# Steps: a scratch checkout of the ref in $KVX_SCRATCH/<ref>/src (lib.sh, kvx_checkout); ./apply.sh applies the
# patches (a 3-way merge is reported; a conflict stops the build); the result is committed in the scratch checkout
# with a fixed author and the upstream commit's own date (so the same upstream commit and patches give the same
# commit id, whichever way it was fetched; that id becomes STRATA_COMMIT and the engine's --version build id); the
# CPU session-file tests and serve/test_kv_export.py run; `nice -n 10 docker build` builds the image.  Nothing is
# pushed, tagged or changed in $STRATA_REPO.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
usage() { sed -n '2,/^set /{/^#/p}' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
# shellcheck source=lib.sh
. "$here/lib.sh"

ref='' archs="86;89;120" image='' dsv41=0 tests=1 build=1 target='' shape=''
extra=()
while [ $# -gt 0 ]; do
    case "$1" in
        --archs) archs=${2:?--archs needs a value}; shift 2 ;;
        --tag) image=${2:?--tag needs a value}; shift 2 ;;
        --with-dsv41) dsv41=1; shift ;;
        --skip-tests) tests=0; shift ;;
        --no-build) build=0; shift ;;
        --target) target=${2:?--target needs a value}; shift 2 ;;
        --shape) shape=${2:?--shape needs a value}; shift 2 ;;
        --build-arg) extra+=(--build-arg "${2:?--build-arg needs K=V}"); shift 2 ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "build: unknown option $1" >&2; usage >&2; exit 2 ;;
        *) [ -z "$ref" ] || { echo "build: one upstream ref only" >&2; exit 2; }; ref=$1; shift ;;
    esac
done
[ -n "$ref" ] || { usage >&2; exit 2; }
case "$shape" in
    ''|q4_lite) ;;
    *) echo "build: --shape $shape: only q4_lite has a Dockerfile here (patches/Dockerfile.q4lite)" >&2; exit 2 ;;
esac
[ -z "$shape" ] || [ -z "$target" ] || { echo "build: --shape with --target $target: the shape image builds onto the runnable one, so it needs a full build" >&2; exit 2; }

# the ref names a directory below (and the rm -rf of its src/), so it is checked before anything is touched
safe=$(kvx_safe "$ref" build)
scratch=${KVX_SCRATCH:-$HOME/strata-kvx-build}/$safe
image=${image:-strata-cuda:$safe-kvx${target:+-$(printf '%s' "$target" | tr -c 'A-Za-z0-9._-' '-')}${shape:+-$shape}}
src=$scratch/src
log() { printf '\n== kvx: %s\n' "$*"; }

# the overlay's own commit, for the image label: "dirty" when this checkout has changes, "unknown" outside git
overlay=unknown
if top=$(git -C "$here" rev-parse --show-toplevel 2>/dev/null) && [ "$(cd "$top" && pwd -P)" = "$(cd "$here" && pwd -P)" ]; then
    if [ -n "$(git -C "$here" status --porcelain)" ]; then overlay=dirty; else overlay=$(git -C "$here" rev-parse HEAD); fi
fi

log "scratch checkout of $ref in $src${STRATA_REPO:+ (objects shared with $STRATA_REPO)}"
mkdir -p "$scratch"
kvx_checkout "$src" "$ref" shared
commit=$kvx_commit
echo "kvx: upstream $ref = $commit; overlay $overlay"

log "applying the overlay"
apply_args=("$src")
[ "$dsv41" = 1 ] && apply_args+=(--with-dsv41)
"$here/apply.sh" "${apply_args[@]}"
[ -z "$(git -C "$src" diff --name-only --diff-filter=U)" ] || { echo "build: conflicts left in $src" >&2; exit 1; }

git -C "$src" add -A
if git -C "$src" diff --cached --quiet "$commit"; then
    echo "build: the overlay is already in $ref ($commit): applying it changed nothing, so there is no kv-export to" >&2
    echo "  add; build an upstream ref, not one that carries the overlay" >&2
    exit 1
fi
# The commit is made with commit-tree from fixed inputs alone: commit-tree runs no hooks, the identity and dates come
# from the environment (which outranks any config), the encoding and signing are pinned, and the message is passed
# with no trailing whitespace, since commit-tree does no clean-up.  So the same upstream commit and patches give the
# same id on any machine.
date=$(git -C "$src" log -1 --format=%cI "$commit")
tree=$(git -C "$src" write-tree)
msg1="kvx: kv-export on $ref"
if [ "$dsv41" = 1 ]; then msg1+=" (with strata-dsv41)"; fi
msg2=$(printf 'upstream %s; patches %s' "$commit" "$(kvx_patch_sums "$dsv41")" | sed 's/[[:space:]]*$//')
built=$(GIT_AUTHOR_NAME=kvx GIT_AUTHOR_EMAIL=kvx@localhost GIT_AUTHOR_DATE=$date \
        GIT_COMMITTER_NAME=kvx GIT_COMMITTER_EMAIL=kvx@localhost GIT_COMMITTER_DATE=$date \
        git -C "$src" -c i18n.commitEncoding=UTF-8 commit-tree --no-gpg-sign "$tree" -p "$commit" -m "$msg1" -m "$msg2")
git -C "$src" update-ref --no-deref HEAD "$built"
echo "kvx: patched tree committed in the scratch checkout as $built"

if [ "$tests" = 1 ]; then
    log "CPU tests"
    kvx_tests "$src" "$scratch/bin"
fi

[ "$build" = 1 ] || { log "done (no build): $src at $built"; exit 0; }

# The image's Dockerfile: upstream's own (Dockerfile.src), with the kvx packaging fixes applied.  v0.2.28's engine
# and vision binaries carry a RUNPATH into the build machine's /usr/local/cuda-13.0, which tools/packaging/elf_check.py
# refuses in a package; the fix is two cmake flags, added here (the overlay's patches never touch the Dockerfile, so
# this is the one place it lives, and a release that changes those lines fails here loudly rather than at packaging).
# Each of the two cmake lines (the engine's, and strata-vision's under BUILD_VISION) gains the flags before its
# backslash, on a line of its own; a line that already has them is left alone.
dockerfile=$scratch/Dockerfile.kvx
cp "$(kvx_dockerfile "$src")" "$dockerfile"
python3 - "$dockerfile" <<'PY'
import re, sys
p = sys.argv[1]
lines = open(p).read().split('\n')
flags = ['-DCMAKE_BUILD_WITH_INSTALL_RPATH=ON', '"-DCMAKE_INSTALL_RPATH=\\$ORIGIN"']
out, n, i = [], 0, 0
while i < len(lines):
    line = lines[i]
    out.append(line)
    if ('cmake -G Ninja' in line and line.rstrip().endswith('\\')
            and not any(f in line for f in flags)):
        indent = line[:len(line) - len(line.lstrip())]
        out.append(indent + ' '.join(flags) + ' \\')
        n += 1
    i += 1
if n < 2:
    sys.exit(f"kvx: {p}: expected an engine and a vision cmake line to fix, found {n}")
open(p, 'w').write('\n'.join(out))
print(f"kvx: {p}: {n} cmake lines carry the install RPATH (elf_check)")
PY

log "docker build -> $image (archs $archs${target:+, target $target})"
cmd=(nice -n 10 docker build
     --build-arg "CUDA_ARCHITECTURES=$archs" --build-arg "STRATA_COMMIT=$built"
     --label "kvx.upstream=$ref" --label "kvx.upstream-commit=$commit" --label "kvx.commit=$built"
     --label "kvx.dsv41=$dsv41" --label "kvx.overlay=$overlay")
[ -n "$target" ] && cmd+=(--target "$target")
cmd+=("${extra[@]}" -f "$dockerfile" -t "$image" "$src")
printf '%q ' "${cmd[@]}"; echo
start=$SECONDS
"${cmd[@]}"
log "built $image ($(docker image inspect -f '{{.Id}}' "$image")) from $ref + kv-export in $(( (SECONDS - start) / 60 )) min"

# --shape: the same patched tree compiled for one model shape (-DSTRATA_GEOMETRY), packaged with upstream's own
# package_engine.py and added to the image just built, under components/shapes/<shape>/engine/.  The feed's shape
# packages are built from upstream's unpatched tree and carry no kv-export, so a Qwen4 model on one of them cannot
# save or import a session; this one can.  The kvx image must exist first (it is what the shape stage builds onto).
if [ -n "$shape" ]; then
    # the kvx image the shape stage builds onto: with --tag it is that tag, else the default one without -<shape>
    if [ -n "$image" ]; then qshape=$image
    else qshape=strata-cuda:$safe-kvx${target:+-$(printf '%s' "$target" | tr -c 'A-Za-z0-9._-' '-')}; fi
    log "docker build -> ${image} (--shape $shape: the patched tree a second time, -DSTRATA_GEOMETRY=$shape)"
    qcmd=(nice -n 10 docker build
          --build-arg "CUDA_ARCHITECTURES=$archs" --build-arg "KVX_IMAGE=$qshape"
          --label "kvx.upstream=$ref" --label "kvx.upstream-commit=$commit" --label "kvx.commit=$built"
          --label "kvx.overlay=$overlay" --label "kvx.shape=$shape")
    qcmd+=("${extra[@]}" -f "$here/patches/Dockerfile.q4lite" -t "$image" "$src")
    printf '%q ' "${qcmd[@]}"; echo
    qstart=$SECONDS
    "${qcmd[@]}"
    log "built $image ($(docker image inspect -f '{{.Id}}' "$image")) with the $shape engine in $(( (SECONDS - qstart) / 60 )) min"
    echo "kvx: a $shape model's JSON names /opt/strata/components/shapes/$shape/engine/<version>-linux-x86_64-cuda-cuda13/strata as its \"exe\" (the version is the package's; \"lib_dirs\" names that same directory)"
fi
