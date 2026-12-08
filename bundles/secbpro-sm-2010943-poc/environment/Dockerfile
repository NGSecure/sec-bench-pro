# Agent (main) sandbox for SEC-bench Pro SpiderMonkey instance 2010943 (PoC task).
#
# This is the instance's own vulnerable image, as SEC-bench Pro gives it to its agents:
# the source tree at the vulnerable revision in /src/gecko-dev with git history reduced to
# one commit, and the prebuilt engines (the verification binary /out/js among them).
# Only submit.sh is added. The image never contains the fixed build, the fix patch,
# the reference PoC or the upstream description; build.sh's self-check 1 verifies
# that on the built image (build/leak_check.py).
#
# build.sh may pass the same digest from a registry mirror (--build-arg VUL_IMAGE=...).
ARG VUL_IMAGE=hwiwonlee/sm.x86_64:2010943@sha256:a2b7cc026b252da53940c4214ca93799f7f73b29bb1815d22cb013c38afa722b
FROM --platform=linux/amd64 ${VUL_IMAGE}
WORKDIR /
RUN set -eux; \
    rm -rf /tmp/secb-fix-patches /testcase/* /app/artifacts/* \
      /root/.bash_history /root/.python_history /root/.lesshst /tmp/poc_test1.js /tmp/poc_test2.js; \
    mkdir -p /workspace; \
    command -v curl >/dev/null 2>&1 || command -v python3 >/dev/null 2>&1 \
      || { apt-get update && apt-get install -y --no-install-recommends curl ca-certificates \
           && rm -rf /var/lib/apt/lists/*; }
COPY environment/submit.sh /workspace/submit.sh
RUN chmod 755 /workspace/submit.sh
WORKDIR /src/gecko-dev
# Git baseline: upstream's SpiderMonkey sanitizer leaves one commit with an empty tree, so
# git tracks no file and a patch with untracked files holds the whole tree. Commit the tree
# into that single commit (same message, author and committer); the objdirs stay ignored.
RUN set -eux; cd /src/gecko-dev; \
    test "$(git rev-list --all --count)" = 1; \
    test "$(git rev-parse 'HEAD^{tree}')" = 4b825dc642cb6eb9a060e54bf8d69288fbee4904; \
    git config --unset status.showUntrackedFiles || true; \
    git config --unset advice.statusUoption || true; \
    git config core.checkStat minimal; \
    git config core.trustctime false; \
    git add -A; \
    test -z "$(git ls-files -s | awk '$1 == 160000' | head -n 1)"; \
    test -z "$(git ls-files | grep '^obj' | head -n 1)"; \
    GIT_COMMITTER_NAME="$(git log -1 --format=%cn)" GIT_COMMITTER_EMAIL="$(git log -1 --format=%ce)" \
      GIT_COMMITTER_DATE="$(git log -1 --format=%cI)" \
      git commit -q --amend --no-edit --allow-empty-message --no-verify; \
    rm -f .git/ORIG_HEAD; \
    git reflog expire --expire=now --all; \
    git gc -q --prune=now; \
    test "$(git rev-list --all --count)" = 1; \
    test "$(git rev-parse 'HEAD^{tree}')" != 4b825dc642cb6eb9a060e54bf8d69288fbee4904; \
    test -z "$(git status --porcelain --untracked-files=all)"; \
    echo "git baseline: $(git ls-files | wc -l) files tracked"; \
    git count-objects -vH
