#!/bin/bash
# build.sh plan  <work folder>                     compiles one file for every target and decides: one archive or two
# build.sh build <work folder> <part> <targets>    builds and packs one archive
#
# It asks for no root. The source and AMD's packages are fetched and checked against pins.env and sdk.txt; the
# configure and the compile run with no network, in a folder seen as /mnt. Free disk is printed at each stage, and too
# little of it is a failure. A build stopped or failed at its link is continued by the same command: what was compiled
# is kept. A failed `build` says why in <work folder>/cause.txt, one line: cause=too-large (the library did not link, its
# device code being too large for one: two archives can cure it), cause=differs, or cause=other.
# A good archive is in <work folder>/out; one that differs from the first archive's shape is in <work folder>/look.
# JOBS: compile jobs (default 4). BUILD_SECONDS: the compile's bound (default 18000).
set -eEuo pipefail
here=$(cd "$(dirname "$0")" && pwd)
. "$here/pins.env"
usage() { sed -n '2,3p' "$0"; exit 64; }
DO=${1:-}; [ $# -ge 2 ] || usage
mkdir -p "$2"; W=$(cd "$2" && pwd); LOG=$W/log; OUT=$W/out; LOOK=$W/look
case $DO in plan) [ $# -eq 2 ] || usage ;; build) [ $# -eq 4 ] || usage; PART=$3 TARGETS=$4 ;; *) usage ;; esac
mkdir -p "$LOG" "$OUT"; [ "$DO" = plan ] || echo cause=other > "$W/cause.txt"
stop() { echo "STOPPED: $*" >&2; exit 1; }
trap 'echo "STOPPED: line $LINENO of build.sh failed: $BASH_COMMAND" >&2' ERR
because() { echo "cause=$1" | tee "$W/cause.txt"; }
py() { python3 -I "$here/rocm.py" "$@" || exit $?; }

disk() { # <stage> <GB needed from here on>
  local free; free=$(df -BG --output=avail "$W" | tail -1 | tr -dc 0-9)
  echo "free disk, $1: $free GB (needs $2)"
  [ "$free" -ge "$2" ] || stop "$1: $free GB are free and this stage needs $2"
}

# A step with no network, its work folder seen as /mnt, so no path of this machine enters a program.
offline() {
  nice -n 19 env -u SSH_AUTH_SOCK WORK="$W" unshare --map-root-user --mount --net -- \
    sh -c 'mount --bind "$WORK" /mnt && cd /mnt && export HOME=/mnt CCACHE_DIR=/mnt/ccache && exec "$@"' offline "$@"
}

for t in git cmake gcc g++ make tar gzip readelf sha256sum python3 curl unshare timeout; do
  command -v "$t" > /dev/null || stop "$t is not installed"
done
[ "$(uname -m)" = x86_64 ] || stop "this machine is $(uname -m); AMD's packages are x86_64"
offline true || stop "this machine does not let an ordinary user make a private namespace, and the build needs one"

# THE SOURCE, at its pinned commit.
if [ "$(git -C "$W/src" rev-parse HEAD 2> /dev/null || true)" != "$COMMIT" ]; then
  disk "before the source" 11
  rm -rf "$W/src"; git init -q "$W/src"
  git -C "$W/src" fetch -q --depth 1 "$REPO" "$COMMIT"
  git -C "$W/src" checkout -q --detach FETCH_HEAD
fi
[ "$(git -C "$W/src" rev-parse HEAD)" = "$COMMIT" ] || stop "the source is not at $COMMIT"
echo "source: $REPO at $COMMIT"
SOURCE_DATE_EPOCH=$(git -C "$W/src" log -1 --format=%ct); export SOURCE_DATE_EPOCH
# What upstream's own workflows state at that commit: the ROCm version, the options, and the two lists of targets.
py upstream "$W/src" > "$LOG/upstream.env"; cat "$LOG/upstream.env"; . "$LOG/upstream.env"
grep -q "/rocm-$ROCM\.tar\.gz$" "$here/sdk.txt" || stop "upstream builds with ROCm $ROCM, which sdk.txt does not hold"

# AMD'S ROCm PACKAGES, each checked by its digest, then installed with no index. Their files are removed once installed.
if [ ! -e "$W/venv/installed" ]; then
  disk "before AMD's packages" 10
  rm -rf "$W/venv" "$W/wheels"; mkdir -p "$W/wheels"
  while read -r sha url; do
    curl -sSfL --retry 3 --max-time 1800 -o "$W/wheels/${url##*/}" "$url"
    echo "$sha  $W/wheels/${url##*/}" | sha256sum -c --quiet - || stop "${url##*/} is not the file sdk.txt pins"
    echo "checked: ${url##*/} $sha"
  done < "$here/sdk.txt"
  disk "AMD's packages fetched" 9
  python3 -m venv "$W/venv"
  "$W/venv/bin/pip" --disable-pip-version-check install -q --no-cache-dir --no-index --find-links "$W/wheels" "rocm[libraries,devel]==$ROCM"
  "$W/venv/bin/rocm-sdk" init > "$LOG/sdk-init.log" 2>&1
  rm -rf "$W/wheels"; touch "$W/venv/installed"
fi
disk "AMD's packages installed" 5

# THE OPTIONS: upstream's own, then these, each with its reason.
OWN=(
  "-DLLAMA_CONNECT=OFF|it downloads another program while building, with no digest to check"
  "-DLLAMA_BUILD_UI=OFF|upstream's job takes the web page from another of its jobs, as a download"
  "-DLLAMA_USE_PREBUILT_UI=OFF|the same web page, looked for ready-made"
)
MAPS="-ffile-prefix-map=/mnt/src=. -ffile-prefix-map=/mnt/tree=build -ffile-prefix-map=/mnt/venv=rocm"
configured() { # <targets>: the tree configured for them, kept where it already is
  local options="-DCMAKE_BUILD_TYPE=Release -DGGML_BACKEND_DL=ON -DGGML_NATIVE=OFF -DCMAKE_INSTALL_RPATH=\$ORIGIN"
  options="$options -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON -DGGML_CPU_ALL_VARIANTS=ON -DGGML_HIP=ON -DHIP_PLATFORM=amd"
  options="$options -DGPU_TARGETS=$1 $JOB_ARGS"
  local row; for row in "${OWN[@]}"; do options="$options ${row%%|*}"; done
  echo "options: $options"; echo "added flag: $MAPS"
  cat > "$W/steps.sh" << 'EOF'
set -euf
S=/mnt/venv/bin/rocm-sdk; seen() { case $1 in /mnt/*) echo "$1" ;; *) echo "/mnt${1#"$WORK"}" ;; esac; }
ROCM_PATH=$(seen "$($S path --root)"); CMAKE_PREFIX_PATH=$(seen "$($S path --cmake)"); BIN=$(seen "$($S path --bin)")
export ROCM_PATH CMAKE_PREFIX_PATH HIP_PATH="$ROCM_PATH" PATH="$BIN:$PATH" LD_LIBRARY_PATH="$ROCM_PATH/lib"
export CFLAGS="$MAPS" CXXFLAGS="$MAPS" HIPFLAGS="$MAPS"
do=$1; shift
case $do in
  configure) exec cmake -G "Unix Makefiles" -B /mnt/tree -S /mnt/src -DCMAKE_HIP_COMPILER="$(hipconfig -l)/clang" "$@" ;;
  unit) cd /mnt/tree; exec make -f ggml/src/ggml-hip/CMakeFiles/ggml-hip.dir/build.make "$1" ;;
  all) exec cmake --build /mnt/tree --config Release -j "$1" ;;
esac
EOF
  export MAPS
  if [ "$(cat "$W/tree/configured-for" 2> /dev/null || true)" = "$options" ]; then echo "the tree is configured already; what it compiled is kept"; return; fi
  rm -rf "$W/tree"
  # shellcheck disable=SC2086 # the options are plain words, split on purpose
  (set -f; offline timeout 1800 bash /mnt/steps.sh configure $options) > "$LOG/configure.log" 2>&1 || { tail -40 "$LOG/configure.log"; stop "the configure failed"; }
  # The server is built with HTTPS and the processor code with OpenMP, as the first archive's are, or not at all.
  for found in OpenSSL OpenMP; do grep -q "Found $found" "$LOG/configure.log" || stop "the configure found no $found"; done
  echo "$options" > "$W/tree/configured-for"
}

if [ "$DO" = plan ]; then
  configured "$REST"
  unit=ggml/src/ggml-hip/CMakeFiles/ggml-hip.dir/__/ggml-cuda/$UNIT.o; began=$SECONDS
  offline timeout "${BUILD_SECONDS:-18000}" bash /mnt/steps.sh unit "$unit" > "$LOG/unit.log" 2>&1 || { tail -40 "$LOG/unit.log"; stop "$UNIT did not compile"; }
  echo "$UNIT compiled for every target in $((SECONDS - began)) s"
  disk "one file compiled" 1
  py plan "$W/tree/$unit" "$here/measured.tsv" "$REST" "$LIMIT" > "$OUT/plan.txt"; cat "$OUT/plan.txt"
  exit 0
fi

rm -rf "$LOOK"; rm -f "$OUT"/*.tar.gz
py part "$REST" "$TARGETS"
configured "$TARGETS"; began=$SECONDS
if ! offline timeout "${BUILD_SECONDS:-18000}" bash /mnt/steps.sh all "${JOBS:-4}" > "$LOG/compile.log" 2>&1; then
  grep -E 'error|Error|out of range' "$LOG/compile.log" | head -20 || true; tail -20 "$LOG/compile.log"
  # The linker's own two sentences for an address that does not reach, and make naming this library as what failed.
  if grep -qE 'relocation (R_[A-Z0-9_]+ out of range|truncated to fit)' "$LOG/compile.log" && grep -qE '^g?make.*[ /]libggml-hip\.so\] Error' "$LOG/compile.log"; then
    because too-large
    stop "libggml-hip.so did not link: its device code is too large for one library. What was compiled is kept in tree/."
  fi
  stop "the build failed after $((SECONDS - began)) s. What was compiled is kept in tree/."
fi
echo "built in $((SECONDS - began)) s"

# THE ARCHIVE: the build's bin/ under llama-<tag>/, with upstream's licence, the texts of what it vendors, and a notice.
disk "built, before packing" 2
TOP=llama-$TAG; P=$W/pack/$TOP; NAME=$TOP-bin-ubuntu-rocm-${ROCM%.*}-$PART-x64.tar.gz
rm -rf "$W/pack"; mkdir -p "$P/licenses"
cp -a "$W/tree/bin/." "$P/"; cp "$W/src/LICENSE" "$P/LICENSE"
for f in "$W"/src/licenses/*; do
  # shaderc is compiled only by the Vulkan backend, which this build does not configure.
  [ "${f##*/}" = LICENSE-shaderc ] && grep -qxE 'GGML_VULKAN:BOOL=(OFF|0|FALSE|NO)' "$W/tree/CMakeCache.txt" && continue
  cp "$f" "$P/licenses/"
done
{
  echo "THIRD-PARTY NOTICES"; echo
  echo "This archive is llama.cpp, $REPO at commit $COMMIT (build $TAG), built by Gaia with ROCm $ROCM's SDK wheels"
  echo "and the CMake options of upstream's own release job ubuntu-24-rocm, for these AMD GPU targets only:"
  echo "$TARGETS. They are among the targets of that job that upstream's own HIP release list"
  echo "leaves out. A card outside them is not driven by this archive."
  echo "Upstream stopped publishing this asset; Gaia builds it with the job's CMake options, departing from them only"
  echo "as follows (each option, then why):"
  for row in "${OWN[@]}"; do echo "  ${row%%|*} because ${row#*|}"; done
  echo "One flag was added for the C, C++ and HIP compilers: -ffile-prefix-map. It records the build's folders by their"
  echo "bare names, so no path of the building machine enters the programs. It changes no code."
  echo "llama.cpp is under the MIT licence (LICENSE); the source's own licences for the code this build compiles"
  echo "from what it vendors are under licenses/."
  echo "No ROCm library is carried: the HIP runtime, hipBLAS and rocBLAS are not part of this archive."
} > "$P/THIRD-PARTY-NOTICES.txt"
# A difference from the first archive's files or needs is a failure: that archive is packed apart, in look/, for a person to
# look at, and never in out/. Anything of this machine in it, or another list of targets, packs nothing.
differs=0; TO=$OUT; (py check "$P" "$TARGETS" "$here/shape.txt" "$W/venv") || { differs=$?; [ $differs -eq 3 ] || exit $differs; TO=$LOOK; mkdir "$LOOK"; }
tar -C "$W/pack" --sort=name --owner=0 --group=0 --numeric-owner --mtime="@$SOURCE_DATE_EPOCH" --format=gnu -cf - "$TOP" |
  gzip -n -9 > "$TO/$NAME"
(cd "$TO" && sha256sum "$NAME"); echo "size: $(stat -c %s "$TO/$NAME") bytes"
disk "packed" 0
if [ $differs -ne 0 ]; then because differs; stop "the archive is not as the first one is (the differences are above); it is in look/, not in out/"; fi
rm "$W/cause.txt"
echo "DONE: $OUT/$NAME"
