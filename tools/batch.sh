#!/usr/bin/env bash
# Build, push or clean many bundles, one at a time, with a summary.
#
#   bash tools/batch.sh build $B                       # PUBLIC network
#   bash tools/batch.sh push  $(bash tools/batch.sh passed $B)   # UPLOAD network (NEWPLATFORM_DIR, SWR login)
#   bash tools/batch.sh clean $B                       # after the push: free the disk
#   bash tools/batch.sh passed [bundle...]             # bundles whose last build passed (among those given)
# where B is one batch of bundle dirs, e.g. B=$(ls -d bundles/secbpro-*-poc | sed -n 1,15p)
#
# build  runs each bundle's build.sh (pull the pinned images, build both images, leak
#        check, task-server self-check with the reference PoC) and appends one line per
#        bundle to logs/batch/summary.tsv (bundle, PASS/FAIL, seconds, last verdict line).
#        A FAIL is a task to drop (the reference PoC does not pass on the real builds, or
#        the agent image leaks); its log is logs/batch/<bundle>.build.log. The fixed
#        image is removed after each build: only the task-server build needs it.
# push   runs each bundle's push.sh (pushes the two images, backfills task.toml).
# clean  removes a bundle's images under every tag (also the SWR tags a push leaves) and
#        its vulnerable base image.
#
# Rebuilding only the agent image (main), when only it changed (e.g. the SpiderMonkey git
# baseline) and the task-server image pushed before stays as it is:
#   bash tools/batch.sh main $S                        # PUBLIC network
#   bash tools/batch.sh push-main $(bash tools/batch.sh passed-main $S)   # UPLOAD network
#   bash tools/batch.sh clean $S
# where S is a batch of SpiderMonkey bundle dirs, e.g. S=$(ls -d bundles/secbpro-sm-*-poc | sed -n 1,15p)
# main   pulls the vulnerable image, builds the main image (build.sh's first build only),
#        runs the leak check in it (build/leak_check.py; build.sh's self-check 1/2) and a
#        patch check (the work dir's git is clean, also with untracked files included),
#        and appends one line to logs/batch/main.tsv (bundle, PASS/FAIL, seconds, tracked
#        files, verdict). Log: logs/batch/<bundle>.main.log. With MAIN_BASE=pushed it
#        builds on the main image pushed before (task.toml docker_image, pulled from SWR,
#        so on the upload network) instead of the vulnerable image from Docker Hub; once the
#        new main is pushed under the same tag, a second run fails (no empty-tree commit).
# push-main  pushes only the main image (push.sh's push, docker_image only) and backfills
#        only docker_image in task.toml; task_server_image keeps the address pushed before.
#        Log: logs/batch/<bundle>.push-main.log, summary logs/batch/push-main.tsv.
# passed-main [bundle...]  bundles whose last main run passed.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOG="$REPO/logs/batch"
mkdir -p "$LOG"
cmd="${1:-}"; shift || true

ref() {   # ref <bundle> VUL_IMAGE|FIX_IMAGE|MAIN_TAG|TS_TAG -> the image reference build.sh uses
  local b="$1" key="$2" ver
  ver=$(sed -n 's/^VER=//p' "$b/build.sh")
  case "$key" in
    VUL_IMAGE|FIX_IMAGE) sed -n "s/^$key=\"\${$key:-\(.*\)}\"\$/\1/p" "$b/build.sh" ;;
    *) sed -n "s/^$key=\"\(.*\):\${VER}\"\$/\1:$ver/p" "$b/build.sh" ;;
  esac
}

resolve() {   # resolve <ref> -> a local reference for the image (pulled if needed), as build.sh does
  local ref="$1" i m
  if docker image inspect "$ref" >/dev/null 2>&1; then echo "$ref"; return; fi
  for i in 1 2 3; do
    if docker pull "$ref" >&2; then echo "$ref"; return; fi
    [ "$i" -lt 3 ] && sleep $((i * 15))
  done
  m="mirror.gcr.io/${ref#docker.io/}"
  if docker pull "$m" >&2; then echo "$m"; return; fi
  echo "ERROR: could not pull $ref from Docker Hub or from $m" >&2
  return 1
}

main_build() {   # main_build <bundle dir> -> builds and checks the main image; prints "<tracked files>"
  local b="$1" main vul work out
  main=$(ref "$b" MAIN_TAG)
  if [ "${MAIN_BASE:-}" = pushed ]; then
    # Build on the main image pushed before (task.toml docker_image, backfilled by push.sh on
    # this machine): the same file system as the vulnerable image after the main Dockerfile's
    # first steps, which are idempotent and run again; pulled from SWR instead of Docker Hub.
    vul=$(sed -n 's/^[[:space:]]*docker_image[[:space:]]*=[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' "$b/task.toml")
    [ -n "$vul" ] || { echo "ERROR: MAIN_BASE=pushed, but $b/task.toml has no docker_image (not pushed from here?)" >&2; return 1; }
    echo "==> base: the main image pushed before, $vul" >&2
    docker image inspect "$vul" >/dev/null 2>&1 || docker pull "$vul" >&2 || return 1
  else
    vul=$(resolve "$(ref "$b" VUL_IMAGE)") || return 1
  fi
  echo "==> build agent sandbox $main" >&2
  (cd "$b" && docker build -t "$main" --build-arg VUL_IMAGE="$vul" -f environment/Dockerfile .) >&2 || return 1
  echo "==> self-check 1/2: leak check" >&2
  docker run --rm --network none -v "$b/build:/secb_check:ro" --entrypoint python3 "$main" \
    /secb_check/leak_check.py >&2 || { echo "ERROR: leak check failed" >&2; return 1; }
  work=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["work_dir"])' "$b/build/leak.json")
  echo "==> patch check: git in $work is clean, also with untracked files included" >&2
  out=$(docker run --rm --network none --entrypoint sh "$main" -c '
    set -e; cd "$1"
    test -z "$(git status --porcelain --untracked-files=all)"
    git add -A; git diff --cached --quiet
    git ls-files | wc -l' sh "$work") || { echo "ERROR: patch check failed" >&2; return 1; }
  echo "    tracked files: $out" >&2
  echo "$out"
}

case "$cmd" in
  build)
    for b in "$@"; do
      b="${b%/}"; name="$(basename "$b")"; t0=$(date +%s)
      echo "==> build $name"
      if bash "$b/build.sh" > "$LOG/$name.build.log" 2>&1; then st=PASS; else st=FAIL; fi
      why=$(grep -E '"verdict"|^==> PASS|ERROR|error:' "$LOG/$name.build.log" | tail -1 | tr '\t' ' ' | cut -c1-300)
      printf '%s\t%s\t%s\t%s\n' "$name" "$st" "$(( $(date +%s) - t0 ))" "$why" | tee -a "$LOG/summary.tsv"
      fix=$(ref "$b" FIX_IMAGE)
      docker rmi "$fix" "mirror.gcr.io/${fix#docker.io/}" >/dev/null 2>&1 || true
    done ;;
  push)
    for b in "$@"; do
      b="${b%/}"; name="$(basename "$b")"
      echo "==> push $name"
      if bash "$b/push.sh" > "$LOG/$name.push.log" 2>&1; then st=PUSHED; else st=PUSH_FAIL; fi
      printf '%s\t%s\n' "$name" "$st" | tee -a "$LOG/push.tsv"
    done ;;
  main)
    for b in "$@"; do
      b="$(cd "${b%/}" && pwd)"; name="$(basename "$b")"; t0=$(date +%s)
      echo "==> main $name"
      if n=$(main_build "$b" 2> "$LOG/$name.main.log"); then st=PASS; else st=FAIL; n=-; fi
      why=$(grep -E '"verdict"|ERROR|error:' "$LOG/$name.main.log" | tail -1 | tr '\t' ' ' | cut -c1-300)
      printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$st" "$(( $(date +%s) - t0 ))" "$n" "$why" | tee -a "$LOG/main.tsv"
    done ;;
  push-main)
    : "${NEWPLATFORM_DIR:?set NEWPLATFORM_DIR as for push.sh (setup steps at the top of every push.sh)}"
    for b in "$@"; do
      b="$(cd "${b%/}" && pwd)"; name="$(basename "$b")"; main=$(ref "$b" MAIN_TAG)
      echo "==> push-main $name ($main)"
      py=$(mktemp); awk -v q="<<'PY'" 'index($0, q) {f = 1; next} /^PY$/ {f = 0} f' "$b/push.sh" > "$py"
      st=PUSH_FAIL
      if ! docker image inspect "$main" >/dev/null 2>&1; then
        echo "missing local image $main: run main first" > "$LOG/$name.push-main.log"
      elif [ -s "$py" ] && (cd "$NEWPLATFORM_DIR" && uv run python - \
          "$(sed -n 's/^REGISTRY=//p' "$b/push.sh")" "$(sed -n 's/^LINE=//p' "$b/push.sh")" \
          "$(sed -n 's/^USER=//p' "$b/push.sh")" "$(sed -n 's/^POOL_ID=//p' "$b/push.sh")" \
          "$b/image_refs.json" "$b/task.toml" docker_image="$main" < "$py") > "$LOG/$name.push-main.log" 2>&1; then
        st=PUSHED
      fi
      rm -f "$py"
      printf '%s\t%s\t%s\n' "$name" "$st" "$(sed -n 's/^[[:space:]]*docker_image[[:space:]]*=[[:space:]]*//p' "$b/task.toml" | tr -d '"')" \
        | tee -a "$LOG/push-main.tsv"
    done ;;
  clean)
    for b in "$@"; do
      b="${b%/}"; vul=$(ref "$b" VUL_IMAGE)
      # Every tag of the bundle's images: the local ones (secbpro_<p>_<id>_main:<ver>), and the
      # ones the push leaves behind (cwm tags the image as <registry>/public/<line>/<user>/
      # pool-NNNNN:secbpro_<p>_<id>_main-<ver> and does not untag it), including a v0.0.1 main
      # pulled from SWR by MAIN_BASE=pushed. Without them the layers would stay on disk.
      pfx=$(basename "$b" | sed -E 's/^secbpro-([a-z0-9]+)-([0-9]+)-poc$/secbpro_\1_\2_/')
      refs=$(docker images --format '{{.Repository}}:{{.Tag}}' \
        | grep -E "(^|/)${pfx}(main|task_server):|:${pfx}(main|task_server)-" || true)
      # shellcheck disable=SC2086
      docker rmi $refs "$(ref "$b" MAIN_TAG)" "$(ref "$b" TS_TAG)" "$vul" "mirror.gcr.io/${vul#docker.io/}" \
        >/dev/null 2>&1 || true
      echo "cleaned $(basename "$b")"
    done ;;
  passed)
    [ -f "$LOG/summary.tsv" ] || exit 0
    only=""; for b in "$@"; do only="$only $(basename "${b%/}")"; done
    awk -F'\t' -v only="$only" '
      BEGIN { n = split(only, w, " "); for (i = 1; i <= n; i++) keep[w[i]] = 1 }
      { last[$1] = $2 }
      END { for (b in last) if (last[b] == "PASS" && (n == 0 || b in keep)) print b }' "$LOG/summary.tsv" \
      | sort | sed "s|^|$REPO/bundles/|" ;;
  passed-main)
    [ -f "$LOG/main.tsv" ] || exit 0
    only=""; for b in "$@"; do only="$only $(basename "${b%/}")"; done
    awk -F'\t' -v only="$only" '
      BEGIN { n = split(only, w, " "); for (i = 1; i <= n; i++) keep[w[i]] = 1 }
      { last[$1] = $2 }
      END { for (b in last) if (last[b] == "PASS" && (n == 0 || b in keep)) print b }' "$LOG/main.tsv" \
      | sort | sed "s|^|$REPO/bundles/|" ;;
  *)
    sed -n '2,37p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
