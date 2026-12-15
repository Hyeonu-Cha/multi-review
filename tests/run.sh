#!/usr/bin/env bash
# Smoke tests for bin/multi-review, driven by a fake reviewer CLI — no real AI CLI,
# network, or gh needed (bash + jq + git only). Run: bash tests/run.sh
#
# Covers: fan-out + findings capture, JSON salvage (fence/prose-wrapped output),
# per-finding sanitization (malformed findings dropped), related-file context,
# workspace collision, context budgets, the posting path (fake gh), and flag plumbing.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0
ok()  { pass=$((pass+1)); echo "ok   - $1"; }
bad() { fail=$((fail+1)); echo "FAIL - $1"; }

# ---- fixtures ----------------------------------------------------------------
cat > "$TMP/fixture.patch" <<'EOF'
diff --git a/src/app.py b/src/app.py
index 0000000..1111111 100644
--- a/src/app.py
+++ b/src/app.py
@@ -1,3 +1,4 @@
 def main():
+    x = 1 / 0
     return 0
EOF

mkconfig() {  # mkconfig <fake reviewer script> [reconciler cmd] — config for the fakes
  local rec="${2:-true}"
  cat > "$TMP/config.json" <<EOF
{
  "reviewers": [ { "name": "fake", "enabled": true, "cmd": "bash $1 {OUT}" } ],
  "instruction": "review {DIFF} per {PROMPT}; write findings to {OUT}",
  "reconciler": { "name": "true", "cmd": "$rec" }
}
EOF
}

run_engine() {  # run_engine — fan-out-only run with the current config; echoes output
  (cd "$ROOT" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
    bash bin/multi-review --diff "$TMP/fixture.patch" --no-reconcile --timeout 60 2>&1)
}

findings_path() { grep -o 'FINDINGS\[fake\]=.*' <<<"$1" | cut -d= -f2; }

# ---- test 1: fan-out captures clean JSON findings ------------------------------
cat > "$TMP/fake1.sh" <<'EOF'
#!/usr/bin/env bash
cat > "$1" <<'JSON'
{"reviewer":"fake","findings":[{"file":"src/app.py","line":2,"side":"RIGHT","severity":"high","category":"bug","title":"division by zero","detail":"1/0 always raises","suggestion":null,"confidence":0.95}]}
JSON
EOF
mkconfig "$TMP/fake1.sh"
out="$(run_engine)"
if grep -q 'FINDINGS\[fake\]=' <<<"$out"; then ok "fan-out reports findings file"; else bad "fan-out reports findings file: $out"; fi
f="$(findings_path "$out")"
if [ -n "$f" ] && jq -e '.findings | length == 1' "$f" >/dev/null 2>&1; then
  ok "clean JSON findings pass through intact"
else bad "clean JSON findings pass through intact"; fi

# ---- test 2: fence/prose-wrapped JSON is salvaged, not dropped -----------------
cat > "$TMP/fake2.sh" <<'EOF'
#!/usr/bin/env bash
cat > "$1" <<'JSON'
Here are my findings:
```json
{"reviewer":"fake","findings":[{"file":"src/app.py","line":2,"side":"RIGHT","severity":"high","category":"bug","title":"division by zero","detail":"1/0 always raises","suggestion":null,"confidence":0.95}]}
```
JSON
EOF
mkconfig "$TMP/fake2.sh"
out="$(run_engine)"
f="$(findings_path "$out")"
if [ -n "$f" ] && jq -e '.findings | length == 1' "$f" >/dev/null 2>&1; then
  ok "fence/prose-wrapped JSON salvaged"
else bad "fence/prose-wrapped JSON salvaged: $out"; fi
if [ -n "$f" ] && [ -f "$f.raw" ]; then ok "salvage keeps the raw original"; else bad "salvage keeps the raw original"; fi

# ---- test 3: malformed individual findings are dropped, valid ones kept --------
cat > "$TMP/fake3.sh" <<'EOF'
#!/usr/bin/env bash
cat > "$1" <<'JSON'
{"reviewer":"fake","findings":[
  {"file":"src/app.py","line":2,"side":"RIGHT","severity":"high","category":"bug","title":"good","detail":"d","suggestion":null,"confidence":0.9},
  {"file":"src/app.py","line":"not-a-number","severity":"high","title":"bad line type"},
  {"line":3,"severity":"low","title":"missing file"}
]}
JSON
EOF
mkconfig "$TMP/fake3.sh"
out="$(run_engine)"
f="$(findings_path "$out")"
if [ -n "$f" ] && jq -e '.findings | length == 1' "$f" >/dev/null 2>&1 \
   && jq -e '.findings[0].title == "good"' "$f" >/dev/null 2>&1; then
  ok "malformed findings dropped, valid kept"
else bad "malformed findings dropped, valid kept: $out"; fi

# ---- test 4: related unchanged files attached as context -----------------------
# A temp repo where the changed file has a same-folder sibling and an import target;
# both should land in the "Related unchanged files" prompt section, within budget.
REPO="$TMP/repo"
mkdir -p "$REPO/src" "$REPO/lib"
printf 'import util\n\ndef main():\n    return 0\n'      > "$REPO/src/app.py"
printf 'def guarded_handler():\n    check_auth()\n'      > "$REPO/src/sibling.py"
printf 'def util():\n    pass\n'                         > "$REPO/lib/util.py"
git -C "$REPO" init -q
git -C "$REPO" -c user.name=t -c user.email=t@t add -A
git -C "$REPO" -c user.name=t -c user.email=t@t commit -qm init
mkconfig "$TMP/fake1.sh"
out="$(cd "$REPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --diff "$TMP/fixture.patch" --no-reconcile --timeout 60 2>&1)"
ws="$(grep -o 'WORKSPACE=.*' <<<"$out" | cut -d= -f2)"
if [ -n "$ws" ] && grep -q '## Related unchanged files' "$ws/prompt.md" \
   && grep -q '### src/sibling.py' "$ws/prompt.md"; then
  ok "same-folder sibling attached as related context"
else bad "same-folder sibling attached as related context: $out"; fi
if [ -n "$ws" ] && grep -q '### lib/util.py' "$ws/prompt.md"; then
  ok "imported file attached as related context"
else bad "imported file attached as related context"; fi
# changed file must appear once (changed section), never again under related
if [ -n "$ws" ] && [ "$(grep -c '### src/app.py' "$ws/prompt.md")" -eq 1 ]; then
  ok "changed file not re-attached as related"
else bad "changed file not re-attached as related"; fi
# budget 0 disables the feature entirely
out="$(cd "$REPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" RELATED_TOTAL_CAP=0 \
  bash "$ROOT/bin/multi-review" --diff "$TMP/fixture.patch" --no-reconcile --timeout 60 2>&1)"
ws="$(grep -o 'WORKSPACE=.*' <<<"$out" | cut -d= -f2)"
if [ -n "$ws" ] && ! grep -q '## Related unchanged files' "$ws/prompt.md"; then
  ok "RELATED_TOTAL_CAP=0 disables related context"
else bad "RELATED_TOTAL_CAP=0 disables related context"; fi

# ---- test 5: same-second runs get distinct workspaces ---------------------------
mkconfig "$TMP/fake1.sh"
o1="$(run_engine)"; o2="$(run_engine)"
w1="$(grep -o 'WORKSPACE=.*' <<<"$o1" | cut -d= -f2)"
w2="$(grep -o 'WORKSPACE=.*' <<<"$o2" | cut -d= -f2)"
if [ -n "$w1" ] && [ -n "$w2" ] && [ "$w1" != "$w2" ]; then
  ok "same-second runs get distinct workspaces"
else bad "same-second runs get distinct workspaces: '$w1' vs '$w2'"; fi

# ---- test 6: FULLFILE_TOTAL_CAP omits changed-file content beyond the budget ----
out="$(cd "$REPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" FULLFILE_TOTAL_CAP=1 \
  bash "$ROOT/bin/multi-review" --diff "$TMP/fixture.patch" --no-reconcile --timeout 60 2>&1)"
ws="$(grep -o 'WORKSPACE=.*' <<<"$out" | cut -d= -f2)"
if [ -n "$ws" ] && grep -q 'omitted here by the total context budget' "$ws/prompt.md" \
   && grep -q '1 omitted by total cap' <<<"$out"; then
  ok "FULLFILE_TOTAL_CAP omits over-budget changed files with a note"
else bad "FULLFILE_TOTAL_CAP omits over-budget changed files with a note: $out"; fi

# ---- tests 7-9: posting path, driven by a fake `gh` ------------------------------
# The riskiest code (writes to real PRs) gets a shim: fake gh serves the diff,
# intent, head SHA, and existing comments, and captures the reviews-API POST.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'EOF'
#!/usr/bin/env bash
args="$*"
case "$args" in
  "pr diff"*)              cat "$FAKE_GH_DIFF";;
  *"--json title,body"*)   printf 'Title: fix div by zero\n\nintent body\n';;
  # FAKE_GH_SHA_FILE, when set, lets a test move the head mid-run (a push during the review)
  *"--json headRefOid"*)   cat "${FAKE_GH_SHA_FILE:-}" 2>/dev/null || echo "$FAKE_GH_SHA";;
  *"--json url"*)          echo "";;   # no URL → snapshot falls back to working tree
  *"--json owner,name"*)   echo "own repo";;
  *"pulls/7/comments"*)    cat "$FAKE_GH_COMMENTS" 2>/dev/null || true;;
  *"pulls/7/reviews"*)     prev=""; for a in "$@"; do
                             if [ "$prev" = "--input" ]; then
                               # Mimic the reviews API: with FAKE_GH_REJECT_INLINE=1 a payload
                               # carrying ANY inline comment is refused wholesale (that is what
                               # GitHub does for one out-of-range line); a body-only payload
                               # still succeeds, which is exactly what the retry sends.
                               if [ "${FAKE_GH_REJECT_INLINE:-0}" = 1 ] \
                                  && [ "$(jq '.comments|length' "$a")" -gt 0 ]; then
                                 echo '{"message":"Validation Failed","errors":[{"field":"line","code":"invalid"}]}' >&2
                                 exit 1
                               fi
                               cp "$a" "$FAKE_GH_POSTED"
                             fi
                             prev="$a"
                           done;;
  *) echo "fake-gh: unhandled: $args" >&2; exit 1;;
esac
EOF
chmod +x "$TMP/bin/gh"
# Reconciler emits REQUEST_CHANGES + 3 comments: two share line+severity but differ
# by title (regression check for the fp-collision fix), one is lowest-ranked.
cat > "$TMP/fakerec.sh" <<'EOF'
#!/usr/bin/env bash
cat > "$1" <<'JSON'
{"body":"combined review","event":"REQUEST_CHANGES","comments":[
  {"path":"src/app.py","line":2,"side":"RIGHT","body":"[[high]] div by zero A\ndetail A"},
  {"path":"src/app.py","line":2,"side":"RIGHT","body":"[[high]] div by zero B\ndetail B"},
  {"path":"src/app.py","line":2,"side":"RIGHT","body":"[[low]] minor C\ndetail C"}]}
JSON
EOF
export FAKE_GH_DIFF="$TMP/fixture.patch" FAKE_GH_SHA="0123456789abcdef0123456789abcdef01234567"
export FAKE_GH_COMMENTS="$TMP/gh-comments.txt" FAKE_GH_POSTED="$TMP/gh-posted.json"
mkconfig "$TMP/fake1.sh" "bash $TMP/fakerec.sh {OUT}"
post_run() {  # post_run [extra engine flags...] — PR-mode --post run under the fake gh
  (cd "$REPO" && PATH="$TMP/bin:$PATH" MULTI_REVIEW_CONFIG="$TMP/config.json" \
    bash "$ROOT/bin/multi-review" 7 --post --max-comments 2 --timeout 60 "$@" 2>&1)
}

# test 7: first post — pinned, downgraded, capped, fingerprinted
rm -f "$FAKE_GH_POSTED"; : > "$FAKE_GH_COMMENTS"
out="$(post_run)"
if [ -f "$FAKE_GH_POSTED" ] \
   && jq -e --arg sha "$FAKE_GH_SHA" '.commit_id == $sha' "$FAKE_GH_POSTED" >/dev/null \
   && jq -e '.event == "COMMENT"' "$FAKE_GH_POSTED" >/dev/null \
   && jq -e '.comments | length == 2' "$FAKE_GH_POSTED" >/dev/null \
   && jq -e '.body | contains("omitted by --max-comments")' "$FAKE_GH_POSTED" >/dev/null \
   && jq -e '[.comments[].body | contains("multi-review:fp:")] | all' "$FAKE_GH_POSTED" >/dev/null; then
  ok "post: commit_id pinned, REQUEST_CHANGES downgraded, capped at 2, fp markers added"
else bad "post: commit_id pinned, REQUEST_CHANGES downgraded, capped at 2, fp markers added: $out"; fi
if jq -r '.comments[].body' "$FAKE_GH_POSTED" 2>/dev/null \
   | grep -o 'multi-review:fp:[0-9a-f]\{12\}' | sort | uniq -d | grep -q .; then
  bad "post: same-line same-severity findings get distinct fingerprints"
else ok "post: same-line same-severity findings get distinct fingerprints"; fi

# test 8: re-run with those comments already on the PR — the two already posted are skipped
# and the third, which the cap cut last time, now posts: the cap is applied AFTER dedupe.
# Capping first let the already-posted pair fill both slots, so on a PR with more findings
# than the cap a re-run reported "nothing new" forever and the rest never surfaced.
jq -r '.comments[].body' "$FAKE_GH_POSTED" > "$FAKE_GH_COMMENTS"
rm -f "$FAKE_GH_POSTED"
out="$(post_run)"
if grep -q 'skipped 2 finding(s) already posted' <<<"$out" \
   && [ -f "$FAKE_GH_POSTED" ] \
   && jq -e '.comments | length == 1' "$FAKE_GH_POSTED" >/dev/null \
   && jq -e '.comments[0].body | contains("minor C")' "$FAKE_GH_POSTED" >/dev/null \
   && jq -e '.body | contains("omitted by --max-comments") | not' "$FAKE_GH_POSTED" >/dev/null; then
  ok "post: re-run skips already-posted findings and surfaces the one the cap cut"
else bad "post: re-run skips posted, surfaces capped: $out"; fi
# a third run, with all three on the PR, posts nothing
jq -r '.comments[].body' "$FAKE_GH_POSTED" >> "$FAKE_GH_COMMENTS"
rm -f "$FAKE_GH_POSTED"
out="$(post_run)"
if grep -q 'skipped 3 finding(s) already posted' <<<"$out" \
   && grep -q 'nothing new to post' <<<"$out" && [ ! -f "$FAKE_GH_POSTED" ]; then
  ok "post: re-run with everything already posted posts nothing"
else bad "post: re-run with everything posted posts nothing: $out"; fi

# test 9: --block lets REQUEST_CHANGES through
: > "$FAKE_GH_COMMENTS"; rm -f "$FAKE_GH_POSTED"
out="$(post_run --block)"
if [ -f "$FAKE_GH_POSTED" ] && jq -e '.event == "REQUEST_CHANGES"' "$FAKE_GH_POSTED" >/dev/null; then
  ok "post: --block preserves REQUEST_CHANGES"
else bad "post: --block preserves REQUEST_CHANGES: $out"; fi

# ---- test 10: help/flag plumbing -------------------------------------------------
if bash "$ROOT/bin/multi-review" --help | grep -q -- '--max-comments'; then
  ok "--max-comments documented in --help"
else bad "--max-comments documented in --help"; fi
if out="$(cd "$ROOT" && bash bin/multi-review --max-comments x 2>&1)"; [ $? -ne 0 ] && grep -q 'positive integer' <<<"$out"; then
  ok "--max-comments rejects non-numeric values"
else bad "--max-comments rejects non-numeric values"; fi

# ---- test 11: non-integer cap env vars are coerced, not crashed ------------------
# A non-integer cap used to spam "integer expression expected" (one per changed file)
# and silently disable the budget. It must now coerce to the default with a warning and
# still produce findings. $REPO (from test 4) has src/app.py, matching fixture.patch.
mkconfig "$TMP/fake1.sh"
out="$(cd "$REPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" FULLFILE_TOTAL_CAP=abc \
  bash "$ROOT/bin/multi-review" --diff "$TMP/fixture.patch" --no-reconcile --timeout 60 2>&1)"
if ! grep -q 'integer expression expected' <<<"$out" \
   && grep -q "ignoring non-integer FULLFILE_TOTAL_CAP='abc'" <<<"$out" \
   && grep -q 'FINDINGS\[fake\]=' <<<"$out"; then
  ok "non-integer cap env var coerced to default with a warning, no crash"
else bad "non-integer cap env var coerced to default with a warning, no crash: $out"; fi

# ---- test 12: none-backend timeout kills the reviewer's whole subtree ------------
# A hung reviewer's child used to be orphaned on timeout — the engine killed only the
# wrapper bash, leaving the CLI (and its children) running and burning credits. Job control
# (set -m) now puts each reviewer in its own process group so the timeout kills the whole
# group. Gated on non-Windows (Git Bash has no reliable portable subtree kill).
GC_PID="$TMP/orphan.pid"; rm -f "$GC_PID"
cat > "$TMP/fake_hang.sh" <<EOF
#!/usr/bin/env bash
# spawn a grandchild that would outlive an orphaned wrapper, record it, then hang. sleep is
# long enough that it can't exit on its own within the test window (which would false-pass).
( exec sleep 300 ) &
echo \$! > "$GC_PID"
wait
EOF
mkconfig "$TMP/fake_hang.sh"
out="$(cd "$ROOT" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash bin/multi-review --diff "$TMP/fixture.patch" --no-reconcile --timeout 1 2>&1)"
sleep 2  # let the kill propagate
# Mirror the engine's subtree-kill capability: job control on non-Windows, taskkill on
# Windows. Both tests 12 and 13 now exercise a real kill on Git Bash too.
if [[ "$OSTYPE" != msys* && "$OSTYPE" != cygwin* && "$OSTYPE" != win* ]]; then subtree_kill=1
elif command -v taskkill >/dev/null 2>&1; then subtree_kill=1
else subtree_kill=0; fi
if [ "$subtree_kill" -eq 0 ]; then
  ok "none-backend timeout subtree kill (skipped: no process-group support)"
elif grep -q timeout <<<"$out" && [ -f "$GC_PID" ] && gc="$(cat "$GC_PID")" \
     && [ -n "$gc" ] && ! kill -0 "$gc" 2>/dev/null; then
  ok "none-backend timeout kills the reviewer's whole subtree"
else
  [ -f "$GC_PID" ] && kill "$(cat "$GC_PID")" 2>/dev/null
  bad "none-backend timeout kills the reviewer's whole subtree (orphan survived): $out"
fi

# ---- test 13: INT/TERM cleans up reviewers (Ctrl-C must not orphan them) ----------
# Reviewers run in their own process groups (set -m), so the engine's trap must group-kill
# them on interrupt — without it a Ctrl-C kills the engine but leaves the CLIs running. Same
# capability gate as test 12; reuses $subtree_kill computed above.
GC_PID2="$TMP/orphan2.pid"; rm -f "$GC_PID2"
cat > "$TMP/fake_hang2.sh" <<EOF
#!/usr/bin/env bash
( exec sleep 300 ) &
echo \$! > "$GC_PID2"
wait
EOF
mkconfig "$TMP/fake_hang2.sh"
( cd "$ROOT" || exit; export MULTI_REVIEW_CONFIG="$TMP/config.json"
  exec bash bin/multi-review --diff "$TMP/fixture.patch" --no-reconcile --timeout 60 ) >/dev/null 2>&1 &
engine_pid=$!
gc2=""
for _ in $(seq 1 60); do gc2="$(cat "$GC_PID2" 2>/dev/null)"; [ -n "$gc2" ] && break; sleep 0.5; done  # reviewer up (<=30s)
if [ "$subtree_kill" -eq 0 ]; then
  ok "INT/TERM reviewer cleanup (skipped: no process-group support)"
elif [ -z "$gc2" ]; then
  bad "INT/TERM cleanup: reviewer never started (setup issue, not the trap)"
else
  kill -TERM "$engine_pid" 2>/dev/null
  # bash defers a trapped signal until the running foreground command returns, and the wait
  # loop sits in `sleep 5`, so cleanup can lag up to ~5s — poll well past that (grandchild
  # sleeps 300, so a long poll can't false-pass).
  dead=0
  for _ in $(seq 1 32); do ! kill -0 "$gc2" 2>/dev/null && { dead=1; break; }; sleep 0.5; done
  if [ "$dead" -eq 1 ]; then ok "INT/TERM group-kills reviewers (no orphan on interrupt)"
  else bad "INT/TERM group-kills reviewers (orphan survived on interrupt)"; fi
fi
[ -n "$gc2" ] && kill "$gc2" 2>/dev/null; kill "$engine_pid" 2>/dev/null; true

# ---- test 14: reconcile input carries the code context ---------------------------
# The reconciler judges each finding's CLAIM against the source, so its input must carry the
# same changed-file snapshots the reviewers got. With only the diff it can confirm a line
# exists but never whether the asserted defect is real — which is what lets plausible-but-
# false findings survive on agreement alone.
RECON_COPY="$TMP/recon_in.md"; rm -f "$RECON_COPY"
cat > "$TMP/fakerec.sh" <<EOF
#!/usr/bin/env bash
cp "\$1" "$RECON_COPY"
printf '%s' '{"body":"ok","event":"COMMENT","comments":[]}' > "\$2"
EOF
mkconfig "$TMP/fake1.sh" "bash $TMP/fakerec.sh {PROMPT} {OUT}"
out="$(cd "$REPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --diff "$TMP/fixture.patch" --timeout 60 2>&1)"
if [ -f "$RECON_COPY" ] \
   && grep -q 'Code under review' "$RECON_COPY" \
   && grep -q 'Full content of changed files' "$RECON_COPY" \
   && grep -q 'src/app.py' "$RECON_COPY"; then
  ok "reconcile input carries changed-file context for claim verification"
else bad "reconcile input carries changed-file context: $out"; fi

# ---- test 15: FULLFILE_LINE_CAP=0 means unlimited, not "truncate to nothing" ------
# 0 is the "no limit" sentinel for the other caps. Without special-casing it here, 0 meant
# head -n 0 per changed file (an empty fenced block) AND skipped every related file, because
# the related loop drops anything larger than the per-file cap — silently emptying context.
mkconfig "$TMP/fake1.sh"
out="$(cd "$REPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" FULLFILE_LINE_CAP=0 \
  bash "$ROOT/bin/multi-review" --diff "$TMP/fixture.patch" --no-reconcile --timeout 60 2>&1)"
ws="$(grep -o 'WORKSPACE=.*' <<<"$out" | cut -d= -f2 | tr -d '\r')"
if [ -n "$ws" ] && [ -f "$ws/prompt.md" ] \
   && grep -q 'def main' "$ws/prompt.md" \
   && ! grep -q 'showing first 0' "$ws/prompt.md" \
   && grep -q 'sibling.py' "$ws/prompt.md"; then
  ok "FULLFILE_LINE_CAP=0 disables the per-file limit instead of emptying context"
else bad "FULLFILE_LINE_CAP=0 disables the per-file limit: $out"; fi

# ---- test 16: C# type references resolve to related context ----------------------
# C# `using` names a NAMESPACE, not a file, so Tier 2 reduced `using MyApp.Services;` to
# `Services` and matched no filename — a changed .cs file got zero forward context. Tier 3
# resolves referenced type identifiers to same-named files instead. Framework types must
# NOT drag anything in (there is no Task.cs), and the same-folder sibling still applies.
# FooService lives in a DIFFERENT folder, so Tier 1 (same-folder siblings) cannot reach it —
# Tier 3 is the only path, which is what makes this test fail on the pre-fix engine.
CSREPO="$TMP/csrepo"
mkdir -p "$CSREPO/src/Api" "$CSREPO/src/Services"
cat > "$CSREPO/src/Services/FooService.cs" <<'EOF'
namespace MyApp.Services;
public class FooService {
    public string Get(string id) => id;
}
EOF
cat > "$CSREPO/src/Api/FooController.cs" <<'EOF'
using System.Threading.Tasks;
using MyApp.Services;
namespace MyApp.Api;
public class FooController {
    public string Handle(string id) => new FooService().Get(id);
}
EOF
git -C "$CSREPO" init -q
git -C "$CSREPO" -c user.name=t -c user.email=t@t add -A
git -C "$CSREPO" -c user.name=t -c user.email=t@t commit -qm init
cat > "$TMP/cs.patch" <<'EOF'
diff --git a/src/Api/FooController.cs b/src/Api/FooController.cs
index 1111111..2222222 100644
--- a/src/Api/FooController.cs
+++ b/src/Api/FooController.cs
@@ -3,4 +3,5 @@ namespace MyApp.Api;
 public class FooController {
     public string Handle(string id) => new FooService().Get(id);
+    public string Extra(string id) => new FooService().Get(id);
 }
EOF
mkconfig "$TMP/fake1.sh"
out="$(cd "$CSREPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --diff "$TMP/cs.patch" --no-reconcile --timeout 60 2>&1)"
ws="$(grep -o 'WORKSPACE=.*' <<<"$out" | cut -d= -f2 | tr -d '\r')"
if [ -n "$ws" ] && [ -f "$ws/prompt.md" ] && grep -q 'FooService.cs' "$ws/prompt.md"; then
  ok "C# type reference resolves to related context (Tier 3)"
else bad "C# type reference resolves to related context: $out"; fi

# ---- test 17: hunk parser maps diff lines to real file line numbers --------------
# The whole point: a finding's line must be the NEW-FILE line number, not its position in
# the diff text. This is what localization scoring checks against, and what tells a
# pre-existing `context` line apart from an `added` one.
cat > "$TMP/hunks.patch" <<'EOF'
diff --git a/src/app.py b/src/app.py
index 0000000..1111111 100644
--- a/src/app.py
+++ b/src/app.py
@@ -1,3 +1,4 @@
 def main():
+    x = 1 / 0
     return 0
@@ -10,2 +11,2 @@ def other():
-    old_line()
+    new_line()
EOF
dl="$(bash "$ROOT/lib/diff-lines.sh" "$TMP/hunks.patch")"
if grep -qx 'src/app.py	RIGHT	2	added'   <<<"$dl" \
   && grep -qx 'src/app.py	RIGHT	1	context' <<<"$dl" \
   && grep -qx 'src/app.py	RIGHT	3	context' <<<"$dl" \
   && grep -qx 'src/app.py	LEFT	10	removed' <<<"$dl" \
   && grep -qx 'src/app.py	RIGHT	11	added'  <<<"$dl"; then
  ok "hunk parser maps added/context/removed lines to file line numbers"
else bad "hunk parser maps added/context/removed lines: $dl"; fi

# ---- test 18: blank context line doesn't desync the hunk parser ------------------
# Some diff producers emit a blank context line with the leading space trimmed. Treating it
# as "end of hunk" silently dropped every later line in that hunk and shifted the numbering
# of everything after it — a wrong line number here is an unpostable finding, not a warning.
printf 'diff --git a/x.py b/x.py\n--- a/x.py\n+++ b/x.py\n@@ -1,4 +1,5 @@\n line1\n\n+added\n line4\n' > "$TMP/blank.patch"
dlb="$(bash "$ROOT/lib/diff-lines.sh" "$TMP/blank.patch")"
if grep -qx 'x.py	RIGHT	2	context' <<<"$dlb" \
   && grep -qx 'x.py	RIGHT	3	added' <<<"$dlb" \
   && grep -qx 'x.py	RIGHT	4	context' <<<"$dlb"; then
  ok "blank context line keeps hunk line numbering in sync"
else bad "blank context line keeps hunk line numbering in sync: $dlb"; fi

# ---- test 19: judge input carries the added-line set ------------------------------
# The judge must not charge a pre-existing defect to this PR, and reading `+` prefixes off
# the diff is exactly the call it gets wrong. The fixture adds ONE line (src/app.py:2);
# lines 1 and 3 are context, so the annotation must say "2" and nothing else.
RECON_COPY2="$TMP/recon_in2.md"; rm -f "$RECON_COPY2"
cat > "$TMP/fakerec2.sh" <<EOF
#!/usr/bin/env bash
cp "\$1" "$RECON_COPY2"
printf '%s' '{"body":"ok","event":"COMMENT","comments":[]}' > "\$2"
EOF
mkconfig "$TMP/fake1.sh" "bash $TMP/fakerec2.sh {PROMPT} {OUT}"
out="$(cd "$REPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --diff "$TMP/fixture.patch" --timeout 60 2>&1)"
if [ -f "$RECON_COPY2" ] \
   && grep -q 'Lines this change introduced' "$RECON_COPY2" \
   && grep -qx 'src/app.py: 2' "$RECON_COPY2"; then
  ok "judge input lists the lines the change actually introduced"
else bad "judge input lists introduced lines: $out"; fi

# ---- test 20: an unpostable line is filtered out, not left to sink the review -----
# The reviews API rejects the WHOLE review if one comment names a line the diff doesn't
# expose. The fixture diff exposes src/app.py lines 1-3 only, so a finding on line 4242 must
# be stripped from .comments and its text carried into .body instead of being lost.
cat > "$TMP/fake_badline.sh" <<'EOF'
#!/usr/bin/env bash
cat > "$1" <<'JSON'
{"reviewer":"fake","findings":[
 {"file":"src/app.py","line":2,"side":"RIGHT","severity":"high","category":"bug","title":"real one","detail":"on a diff line","suggestion":null,"confidence":0.9},
 {"file":"src/app.py","line":4242,"side":"RIGHT","severity":"high","category":"bug","title":"ghost line","detail":"not in the diff","suggestion":null,"confidence":0.9}
]}
JSON
EOF
cat > "$TMP/passthru_rec.sh" <<'EOF'
#!/usr/bin/env bash
jq '{body:"## PR Review", event:"COMMENT",
     comments:[.findings[]|{path:.file,line:.line,side:.side,body:("[[HIGH]] "+.title)}]}' \
  "$(ls -1 "$(dirname "$1")"/*.json | grep -v '_' | head -1)" > "$2"
EOF
mkconfig "$TMP/fake_badline.sh" "bash $TMP/passthru_rec.sh {PROMPT} {OUT}"
rm -f "$FAKE_GH_POSTED"; : > "$FAKE_GH_COMMENTS"
out="$(post_run)"
if [ -f "$FAKE_GH_POSTED" ] \
   && jq -e '[.comments[].line] | index(4242) | not' "$FAKE_GH_POSTED" >/dev/null \
   && jq -e '[.comments[].line] | index(2) != null' "$FAKE_GH_POSTED" >/dev/null \
   && jq -e '.body | contains("4242")' "$FAKE_GH_POSTED" >/dev/null; then
  ok "post: off-diff comment filtered out and carried into the review body"
else bad "post: off-diff comment filtered: $out"; fi

# ---- test 21: a rejected inline post degrades to body-only, not to nothing --------
# If GitHub still refuses the inline comments, the whole review used to be lost under set -e.
# It must retry body-only so the findings still reach the PR.
rm -f "$FAKE_GH_POSTED"; : > "$FAKE_GH_COMMENTS"
out="$(FAKE_GH_REJECT_INLINE=1 post_run)"
if [ -f "$FAKE_GH_POSTED" ] \
   && jq -e '.comments | length == 0' "$FAKE_GH_POSTED" >/dev/null \
   && jq -e '.body | contains("rejected the inline comments")' "$FAKE_GH_POSTED" >/dev/null \
   && jq -e '.body | contains("src/app.py:2")' "$FAKE_GH_POSTED" >/dev/null; then
  ok "post: inline rejection falls back to a body-only review instead of losing it"
else bad "post: inline rejection falls back to body-only: $out"; fi

# ---- test 22: reverse references attach the CONSUMER of a changed symbol ----------
# web/routes.py calls handle_request(), which svc/handler.py defines. Nothing in tiers 1-3
# can reach it: it's in a different folder (not a Tier 1 sibling), handler.py doesn't import
# it (Tier 2 looks the other way), and Tier 3 is .cs/.java/.kt only. Only a reverse-reference
# lookup finds a caller — which is where wiring/guard evidence actually lives.
RVREPO="$TMP/rvrepo"; mkdir -p "$RVREPO/svc" "$RVREPO/web"
cat > "$RVREPO/svc/handler.py" <<'EOF'
def handle_request(session, payload):
    return {"ok": True}
EOF
cat > "$RVREPO/web/routes.py" <<'EOF'
from svc.handler import handle_request


def route(session, payload):
    return handle_request(session, payload)
EOF
git -C "$RVREPO" init -q
git -C "$RVREPO" -c user.name=t -c user.email=t@t add -A
git -C "$RVREPO" -c user.name=t -c user.email=t@t commit -qm init
cat > "$TMP/rv.patch" <<'EOF'
diff --git a/svc/handler.py b/svc/handler.py
index 1111111..2222222 100644
--- a/svc/handler.py
+++ b/svc/handler.py
@@ -1,2 +1,3 @@
 def handle_request(session, payload):
+    audit(session)
     return {"ok": True}
EOF
mkconfig "$TMP/fake1.sh"
out="$(cd "$RVREPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --diff "$TMP/rv.patch" --no-reconcile --timeout 60 2>&1)"
ws="$(grep -o 'WORKSPACE=.*' <<<"$out" | cut -d= -f2 | tr -d '\r')"
if [ -n "$ws" ] && [ -f "$ws/prompt.md" ] && grep -q 'web/routes.py' "$ws/prompt.md"; then
  ok "reverse references attach a consumer of the changed symbol (Tier 4)"
else bad "reverse references attach a consumer: $out"; fi

# ---- test 23: `from pkg import mod` attaches mod, even past the sibling cap --------
# Reproduces a miss the benchmark caught end-to-end. Tier 1 attaches at most 3 same-folder
# siblings; here app/ holds four, so one is cut. Tier 2 must rescue the one the change
# actually imports — it used to extract only `app` (the package DIRECTORY, matching no
# file), so app/util.py was never attached, the judge could not confirm a real
# broken-reference finding against it, and dropped the bug.
IMPREPO="$TMP/imprepo"; mkdir -p "$IMPREPO/app"
printf 'def helper():\n    return 42\n'                    > "$IMPREPO/app/util.py"
printf 'def check(session):\n    pass\n'                   > "$IMPREPO/app/auth.py"
printf 'def a():\n    pass\n'                              > "$IMPREPO/app/aaa.py"
printf 'def b():\n    pass\n'                              > "$IMPREPO/app/bbb.py"
printf 'def c():\n    pass\n'                              > "$IMPREPO/app/ccc.py"
printf 'from app import util\n\n\ndef go():\n    return util.helper()\n' > "$IMPREPO/app/stats.py"
git -C "$IMPREPO" init -q
git -C "$IMPREPO" -c user.name=t -c user.email=t@t add -A
git -C "$IMPREPO" -c user.name=t -c user.email=t@t commit -qm init
cat > "$TMP/imp.patch" <<'EOF'
diff --git a/app/stats.py b/app/stats.py
index 1111111..2222222 100644
--- a/app/stats.py
+++ b/app/stats.py
@@ -3,3 +3,4 @@ from app import util
 def go():
+    return util.helper_all()
     return util.helper()
EOF
mkconfig "$TMP/fake1.sh"
out="$(cd "$IMPREPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --diff "$TMP/imp.patch" --no-reconcile --timeout 60 2>&1)"
ws="$(grep -o 'WORKSPACE=.*' <<<"$out" | cut -d= -f2 | tr -d '\r')"
if [ -n "$ws" ] && [ -f "$ws/prompt.md" ] && grep -q '### app/util.py' "$ws/prompt.md"; then
  ok "from-import attaches the imported module past the sibling cap"
else bad "from-import attaches the imported module: $out"; fi

# ---- test 24: malformed multi-line keys are sanitised, not propagated -------------
# start_line arrives null, as a string, or swapped past `line` so the range runs backwards;
# the reviews API refuses every one. The finding itself is still real, so the bad KEYS are
# dropped and it posts as a single-line comment — and dropped means ABSENT, since an
# explicit null is rejected too. A genuine range (start_line < line) must survive intact.
cat > "$TMP/fake_ml.sh" <<'EOF'
#!/usr/bin/env bash
cat > "$1" <<'JSON'
{"reviewer":"fake","findings":[
 {"file":"src/app.py","line":2,"side":"right","severity":"high","category":"bug","title":"lowercase side","detail":"d","confidence":0.9},
 {"file":"src/app.py","line":2,"start_line":null,"start_side":null,"severity":"high","category":"bug","title":"null range","detail":"d","confidence":0.9},
 {"file":"src/app.py","line":2,"start_line":9,"start_side":"RIGHT","severity":"high","category":"bug","title":"backwards range","detail":"d","confidence":0.9},
 {"file":"src/app.py","line":3,"start_line":1,"start_side":"right","severity":"high","category":"bug","title":"good range","detail":"d","confidence":0.9}
]}
JSON
EOF
mkconfig "$TMP/fake_ml.sh"
out="$(run_engine)"
f="$(findings_path "$out")"
if [ -n "$f" ] \
   && [ "$(jq -r '[.findings[] | select(.title=="lowercase side") | .side] | first' "$f")" = "RIGHT" ] \
   && [ "$(jq -r '[.findings[] | select(.title=="null range") | has("start_line")] | first' "$f")" = "false" ] \
   && [ "$(jq -r '[.findings[] | select(.title=="backwards range") | has("start_line")] | first' "$f")" = "false" ] \
   && [ "$(jq -r '[.findings[] | select(.title=="backwards range")] | length' "$f")" = "1" ] \
   && [ "$(jq -r '[.findings[] | select(.title=="good range") | .start_line] | first' "$f")" = "1" ] \
   && [ "$(jq -r '[.findings[] | select(.title=="good range") | .start_side] | first' "$f")" = "RIGHT" ]; then
  ok "malformed multi-line keys dropped, valid range and side normalised"
else bad "malformed multi-line keys sanitised: $(cat "$f" 2>/dev/null)"; fi

# ---- test 25: test-coverage signal appears only when no test was touched ----------
# It must be a SIGNAL, not a verdict: emitted when a source-only change ships no test, and
# absent the moment the change does touch one — otherwise reviewers would be nudged toward a
# "no tests" finding on changes that legitimately have none.
# Runs in an ISOLATED repo, not $ROOT: the related-context tiers would otherwise attach
# multi-review's own bin/ and tests/ sources, which contain both this assertion string and
# the line that emits the heading — so the grep would match the tool's source rather than an
# emitted section, and pass no matter what the engine did. Anchored to the heading too.
TCREPO="$TMP/tcrepo"; mkdir -p "$TCREPO/src" "$TCREPO/tests"
printf 'def main():\n    return 0\n'        > "$TCREPO/src/app.py"
printf 'def test_main():\n    pass\n'       > "$TCREPO/tests/test_app.py"
git -C "$TCREPO" init -q
git -C "$TCREPO" -c user.name=t -c user.email=t@t add -A
git -C "$TCREPO" -c user.name=t -c user.email=t@t commit -qm init
mkconfig "$TMP/fake1.sh"
out="$(cd "$TCREPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --diff "$TMP/fixture.patch" --no-reconcile --timeout 60 2>&1)"
ws="$(grep -o 'WORKSPACE=.*' <<<"$out" | cut -d= -f2 | tr -d '\r')"
src_only_has_signal=0
[ -n "$ws" ] && grep -qx '## Test coverage signal' "$ws/prompt.md" 2>/dev/null && src_only_has_signal=1
cat > "$TMP/withtest.patch" <<'EOF'
diff --git a/src/app.py b/src/app.py
index 0000000..1111111 100644
--- a/src/app.py
+++ b/src/app.py
@@ -1,3 +1,4 @@
 def main():
+    x = 1 / 0
     return 0
diff --git a/tests/test_app.py b/tests/test_app.py
index 0000000..2222222 100644
--- a/tests/test_app.py
+++ b/tests/test_app.py
@@ -1,2 +1,3 @@
 def test_main():
+    assert True
     pass
EOF
out2="$(cd "$TCREPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --diff "$TMP/withtest.patch" --no-reconcile --timeout 60 2>&1)"
ws2="$(grep -o 'WORKSPACE=.*' <<<"$out2" | cut -d= -f2 | tr -d '\r')"
with_test_has_signal=0
[ -n "$ws2" ] && grep -qx '## Test coverage signal' "$ws2/prompt.md" 2>/dev/null && with_test_has_signal=1
if [ "$src_only_has_signal" -eq 1 ] && [ "$with_test_has_signal" -eq 0 ]; then
  ok "test-coverage signal fires on a source-only change and not when a test is touched"
else bad "test-coverage signal gating (src_only=$src_only_has_signal with_test=$with_test_has_signal)"; fi

# ---- test 26: --with-content appends the line text; the default output is unchanged ---
# The static checks need the text of each added line; other consumers key on fields 1-4 and
# must see exactly what they saw before. Content may itself contain tabs (field 5+).
printf 'diff --git a/x.py b/x.py\n--- a/x.py\n+++ b/x.py\n@@ -1,2 +1,3 @@\n line1\n+\tadded\twith tabs\n-gone\n' > "$TMP/wc.patch"
dl0="$(bash "$ROOT/lib/diff-lines.sh" "$TMP/wc.patch")"
dl1="$(bash "$ROOT/lib/diff-lines.sh" --with-content "$TMP/wc.patch")"
if grep -qx $'x.py\tRIGHT\t2\tadded' <<<"$dl0" && grep -qx $'x.py\tLEFT\t2\tremoved' <<<"$dl0" \
   && grep -qx $'x.py\tRIGHT\t2\tadded\t\tadded\twith tabs' <<<"$dl1" \
   && grep -qx $'x.py\tLEFT\t2\tremoved\tgone' <<<"$dl1" \
   && grep -qx $'x.py\tRIGHT\t1\tcontext\tline1' <<<"$dl1"; then
  ok "diff-lines --with-content carries the line text; default output unchanged"
else bad "diff-lines --with-content: [$dl0] [$dl1]"; fi

# ---- test 27: findings are grounded in the diff before anyone judges them ---------------
# Path canonicalised (`a/`-prefixed → changed-file path), on_diff/introduced stamped from the
# hunk parser (line 1 is context, line 2 was added, 4242 is nowhere), and a finding on an
# attached RELATED file (src/sibling.py, attached in test 4's repo) dropped outright.
cat > "$TMP/fake_ground.sh" <<'EOF2'
#!/usr/bin/env bash
cat > "$1" <<'JSON'
{"reviewer":"fake","findings":[
 {"file":"a/src/app.py","line":2,"side":"RIGHT","severity":"high","category":"bug","title":"added line","detail":"d","confidence":0.9},
 {"file":"src/app.py","line":1,"side":"RIGHT","severity":"low","category":"bug","title":"context line","detail":"d","confidence":0.9},
 {"file":"src/app.py","line":4242,"side":"RIGHT","severity":"low","category":"bug","title":"ghost line","detail":"d","confidence":0.9},
 {"file":"src/sibling.py","line":2,"side":"RIGHT","severity":"high","category":"bug","title":"on related file","detail":"d","confidence":0.9}
]}
JSON
EOF2
mkconfig "$TMP/fake_ground.sh"
out="$(cd "$REPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --diff "$TMP/fixture.patch" --no-reconcile --timeout 60 2>&1)"
f="$(findings_path "$out" | tr -d '\r')"
if [ -n "$f" ] \
   && [ "$(jq -r '.findings | length' "$f")" = "3" ] \
   && [ "$(jq -r '[.findings[] | select(.title=="added line") | .file, .on_diff, .introduced] | join(",")' "$f")" = "src/app.py,true,true" ] \
   && [ "$(jq -r '[.findings[] | select(.title=="context line") | .on_diff, .introduced] | join(",")' "$f")" = "true,false" ] \
   && [ "$(jq -r '[.findings[] | select(.title=="ghost line") | .on_diff, .introduced] | join(",")' "$f")" = "false,false" ] \
   && grep -q '1 dropped (on related files)' <<<"$out"; then
  ok "findings grounded: canonical path, on_diff/introduced stamped, related-file finding dropped"
else bad "findings grounded: $out $(cat "$f" 2>/dev/null)"; fi

# ---- test 28: a mis-numbered finding is relocated by its quoted evidence ---------------
# Reviewers count positions in the diff text instead of file lines. With the flagged line
# quoted in `evidence`, the finding moves to the diff line whose content matches (7 → 2)
# instead of dying as a 422; a correct line is confirmed (evidence_ok) and left alone; an
# evidence string found nowhere is marked false and the line kept. A multi-line range that
# the move turns backwards loses the range, not the finding. Needs the post-change file on
# disk, so a fresh repo whose working tree IS the post-change state.
EVREPO="$TMP/evrepo"; mkdir -p "$EVREPO/src"
printf 'def main():\n    x = 1 / 0\n    return 0\n' > "$EVREPO/src/app.py"
git -C "$EVREPO" init -q
git -C "$EVREPO" -c user.name=t -c user.email=t@t add -A
git -C "$EVREPO" -c user.name=t -c user.email=t@t commit -qm init
cat > "$TMP/fake_evidence.sh" <<'EOF2'
#!/usr/bin/env bash
cat > "$1" <<'JSON'
{"reviewer":"fake","findings":[
 {"file":"src/app.py","line":7,"side":"RIGHT","severity":"high","category":"bug","title":"moved","detail":"d","evidence":"x = 1 / 0","confidence":0.9},
 {"file":"src/app.py","line":2,"side":"RIGHT","severity":"high","category":"bug","title":"confirmed","detail":"d","evidence":"    x = 1 / 0","confidence":0.9},
 {"file":"src/app.py","line":2,"side":"RIGHT","severity":"high","category":"bug","title":"unfound","detail":"d","evidence":"y = totally different","confidence":0.9},
 {"file":"src/app.py","line":9,"start_line":3,"start_side":"RIGHT","side":"RIGHT","severity":"high","category":"bug","title":"range","detail":"d","evidence":"x = 1 / 0","confidence":0.9}
]}
JSON
EOF2
mkconfig "$TMP/fake_evidence.sh"
out="$(cd "$EVREPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --diff "$TMP/fixture.patch" --no-reconcile --timeout 60 2>&1)"
f="$(findings_path "$out" | tr -d '\r')"
if [ -n "$f" ] \
   && [ "$(jq -r '[.findings[] | select(.title=="moved") | .line, .relocated_from, .evidence_ok, .on_diff, .introduced] | join(",")' "$f")" = "2,7,true,true,true" ] \
   && [ "$(jq -r '[.findings[] | select(.title=="confirmed") | .line, .evidence_ok, has("relocated_from")] | join(",")' "$f")" = "2,true,false" ] \
   && [ "$(jq -r '[.findings[] | select(.title=="unfound") | .line, .evidence_ok] | join(",")' "$f")" = "2,false" ] \
   && [ "$(jq -r '[.findings[] | select(.title=="range") | .line, has("start_line")] | join(",")' "$f")" = "2,false" ] \
   && grep -q '2 relocated by evidence' <<<"$out"; then
  ok "evidence relocates a mis-numbered finding, confirms a correct one, keeps an unfound one"
else bad "evidence relocation: $out $(cat "$f" 2>/dev/null)"; fi

# ---- test 29: the static reviewer flags added lines only, and skips documented examples --
# A conflict marker, a real-looking AWS key and a debugger call on ADDED lines are reported
# as reviewer "static"; AWS's documented example key (line 4) is skipped; the context line
# with a marker is not this change's doing; a prose mention of "debugger" is not a statement.
# Disabled via config, the reviewer must not appear at all.
cat > "$TMP/static.patch" <<'EOF2'
diff --git a/src/cfg.py b/src/cfg.py
index 0000000..1111111 100644
--- a/src/cfg.py
+++ b/src/cfg.py
@@ -1,2 +1,7 @@
 KEY = "AKIAIOSFODNN7EXAMPLE"
+<<<<<<< HEAD
+AWS_KEY = "AKIAABCDEFGHIJKLMNOP"
+DOC_KEY = "AKIAIOSFODNN7EXAMPLE"
+breakpoint()
+x = "the debugger says hi"
 >>>>>>> feature
EOF2
mkconfig "$TMP/fake1.sh"
out="$(cd "$ROOT" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash bin/multi-review --diff "$TMP/static.patch" --no-reconcile --timeout 60 2>&1)"
sf="$(grep -o 'FINDINGS\[static\]=.*' <<<"$out" | cut -d= -f2 | tr -d '\r')"
if [ -n "$sf" ] && [ -f "$sf" ] \
   && [ "$(jq -r '.reviewer' "$sf")" = "static" ] \
   && [ "$(jq -r '[.findings[] | .line] | sort | join(",")' "$sf")" = "2,3,5" ] \
   && jq -e '[.findings[] | select(.line==2) | .detail | contains("conflict-marker")] | all and length==1' "$sf" >/dev/null \
   && jq -e '[.findings[] | select(.line==3) | .severity=="critical"] | all and length==1' "$sf" >/dev/null \
   && jq -e '[.findings[] | select(.line==5) | .detail | contains("debug-leftover")] | all and length==1' "$sf" >/dev/null \
   && jq -e '[.findings[] | .on_diff and .introduced] | all' "$sf" >/dev/null \
   && grep -q 'static checks: 3 finding(s)' <<<"$out"; then
  ok "static reviewer flags conflict marker, real key, debugger on added lines; skips example key"
else bad "static reviewer: $out $(cat "$sf" 2>/dev/null)"; fi
cat > "$TMP/config.json" <<EOF2
{ "reviewers": [ { "name": "fake", "enabled": true, "cmd": "bash $TMP/fake1.sh {OUT}" } ],
  "instruction": "review {DIFF} per {PROMPT}; write findings to {OUT}",
  "reconciler": { "name": "true", "cmd": "true" },
  "static": { "enabled": false } }
EOF2
out="$(cd "$ROOT" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash bin/multi-review --diff "$TMP/static.patch" --no-reconcile --timeout 60 2>&1)"
if ! grep -q 'FINDINGS\[static\]' <<<"$out" && grep -q 'FINDINGS\[fake\]' <<<"$out"; then
  ok "static reviewer can be disabled in config"
else bad "static reviewer disabled: $out"; fi

# ---- test 30: line must be a positive integer; confidence/evidence typed or absent ------
# 0, negatives and fractions all 422 on posting (and a fraction mis-anchors every lookup);
# a non-numeric confidence or non-string evidence is dropped from the finding, not fatal.
cat > "$TMP/fake_types.sh" <<'EOF2'
#!/usr/bin/env bash
cat > "$1" <<'JSON'
{"reviewer":"fake","findings":[
 {"file":"src/app.py","line":0,"severity":"high","title":"zero"},
 {"file":"src/app.py","line":-1,"severity":"high","title":"negative"},
 {"file":"src/app.py","line":2.5,"severity":"high","title":"fraction"},
 {"file":"src/app.py","line":2,"severity":"high","title":"typed","confidence":"high","evidence":42}
]}
JSON
EOF2
mkconfig "$TMP/fake_types.sh"
out="$(run_engine)"
f="$(findings_path "$out" | tr -d '\r')"
if [ -n "$f" ] && [ "$(jq -r '.findings | length' "$f")" = "1" ] \
   && [ "$(jq -r '.findings[0] | [.title, (has("confidence")|tostring), (has("evidence")|tostring)] | join(",")' "$f" | tr -d '\r')" = "typed,false,false" ]; then
  ok "non-positive/fractional line dropped; mistyped confidence/evidence stripped"
else bad "line/confidence/evidence typing: $(cat "$f" 2>/dev/null)"; fi

# ---- test 31: the output rules are restated at the END of the prompt ------------------
# The schema sits at the top, possibly tens of thousands of lines above where the findings
# are written; the recap has to be the last thing the reviewer reads.
mkconfig "$TMP/fake1.sh"
out="$(run_engine)"
ws="$(grep -o 'WORKSPACE=.*' <<<"$out" | cut -d= -f2 | tr -d '\r')"
if [ -n "$ws" ] && tail -12 "$ws/prompt.md" | grep -q '^## Before you write your findings (recap)' \
   && tail -12 "$ws/prompt.md" | grep -q 'evidence'; then
  ok "output-rules recap is the last section of the prompt"
else bad "prompt recap at end: $(tail -12 "$ws/prompt.md" 2>/dev/null)"; fi

# ---- no default timeout: a reviewer slower than one poll interval is still waited for ----
# With no --timeout the engine must wait for reviewers rather than cut them off; --timeout 1
# on the same reviewer is the control that proves the flag still caps the wait when asked.
cat > "$TMP/fake_slow.sh" <<'EOF'
#!/usr/bin/env bash
sleep 7
printf '%s' '{"reviewer":"fake","findings":[]}' > "$1"
EOF
mkconfig "$TMP/fake_slow.sh"
out="$(cd "$ROOT" && MULTI_REVIEW_CONFIG="$TMP/config.json" bash bin/multi-review --diff "$TMP/fixture.patch" --no-reconcile 2>&1)"
out_capped="$(cd "$ROOT" && MULTI_REVIEW_CONFIG="$TMP/config.json" bash bin/multi-review --diff "$TMP/fixture.patch" --no-reconcile --timeout 1 2>&1)"
if grep -q 'FINDINGS\[fake\]=' <<<"$out" && ! grep -q ' timeout' <<<"$out" && grep -q ' timeout' <<<"$out_capped"; then
  ok "no default timeout: slow reviewer is waited for; --timeout still caps when given"
else bad "no default timeout: $out"; fi

# ---- test 32: deleted files are addressable; header-lookalike lines stay content ---------
# A deleted file's removed lines are commentable (LEFT) under its old path — they used to
# vanish with `+++ /dev/null`. Inside a hunk, a removed SQL comment `-- x` reads `--- x` and an
# added `++ x` reads `+++ x`: neither is a file header, and treating them as one dropped the
# line, shifted the numbering and renamed the file mid-hunk.
cat > "$TMP/del.patch" <<'EOF'
diff --git a/old.sql b/old.sql
deleted file mode 100644
index 1111111..0000000
--- a/old.sql
+++ /dev/null
@@ -1,2 +0,0 @@
-SELECT 1;
--- a comment
diff --git a/q.sql b/q.sql
index 1111111..2222222 100644
--- a/q.sql
+++ b/q.sql
@@ -1,3 +1,3 @@
 SELECT 1;
--- old comment
+++ new counter
 SELECT 2;
EOF
dld="$(bash "$ROOT/lib/diff-lines.sh" "$TMP/del.patch")"
if grep -qx $'old.sql\tLEFT\t1\tremoved' <<<"$dld" && grep -qx $'old.sql\tLEFT\t2\tremoved' <<<"$dld" \
   && grep -qx $'q.sql\tLEFT\t2\tremoved' <<<"$dld" && grep -qx $'q.sql\tRIGHT\t2\tadded' <<<"$dld" \
   && grep -qx $'q.sql\tRIGHT\t3\tcontext' <<<"$dld" && [ "$(cut -f1 <<<"$dld" | sort -u | tr '\n' ' ')" = "old.sql q.sql " ]; then
  ok "hunk parser: deleted file's lines addressable; '--- x'/'+++ x' inside a hunk stay content"
else bad "hunk parser deleted/lookalike: $dld"; fi

# ---- test 33: callers of a deleted or renamed module are pulled into context -------------
# Neither has a `+++ b/` header (a pure rename has no hunks at all), so the change looked
# empty: no changed files, no reverse-reference search, and unchanged code still importing the
# old name — the breakage itself — never reached the reviewers. A LEFT finding on the deleted
# file must also ground as on the diff.
DELREPO="$TMP/delrepo"; mkdir -p "$DELREPO/svc" "$DELREPO/web"
printf 'def f():\n    pass\n'                    > "$DELREPO/svc/newname.py"
printf 'from lib.legacy import thing\n'          > "$DELREPO/web/use.py"
printf 'from svc import oldname\n'               > "$DELREPO/web/caller.py"
git -C "$DELREPO" init -q
git -C "$DELREPO" -c user.name=t -c user.email=t@t add -A
git -C "$DELREPO" -c user.name=t -c user.email=t@t commit -qm init
cat > "$TMP/delren.patch" <<'EOF'
diff --git a/lib/legacy.py b/lib/legacy.py
deleted file mode 100644
index 1111111..0000000
--- a/lib/legacy.py
+++ /dev/null
@@ -1,2 +0,0 @@
-def thing():
-    return 1
diff --git a/svc/oldname.py b/svc/newname.py
similarity index 100%
rename from svc/oldname.py
rename to svc/newname.py
EOF
cat > "$TMP/fake_del.sh" <<'EOF'
#!/usr/bin/env bash
cat > "$1" <<'JSON'
{"reviewer":"fake","findings":[{"file":"lib/legacy.py","line":1,"side":"LEFT","severity":"high","category":"bug","title":"still imported","detail":"web/use.py imports it","confidence":0.9}]}
JSON
EOF
mkconfig "$TMP/fake_del.sh"
out="$(cd "$DELREPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --diff "$TMP/delren.patch" --no-reconcile --timeout 60 2>&1)"
ws="$(grep -o 'WORKSPACE=.*' <<<"$out" | cut -d= -f2 | tr -d '\r')"
f="$(findings_path "$out" | tr -d '\r')"
if [ -n "$ws" ] && grep -q '### web/use.py' "$ws/prompt.md" && grep -q '### web/caller.py' "$ws/prompt.md" \
   && [ "$(jq -r '.findings[0] | [.on_diff, .introduced] | join(",")' "$f" 2>/dev/null)" = "true,true" ]; then
  ok "deleted/renamed modules: their callers attached as context; deleted-file finding on the diff"
else bad "deleted/renamed context: $out $(cat "$f" 2>/dev/null)"; fi

# ---- test 34: branch-mode diff ignores the user's diff.noprefix ---------------------------
# With diff.noprefix the headers read `+++ src/app.py`: every parser keyed on `+++ b/` found no
# files, so the run reviewed nothing addressable and posted nothing.
NPREPO="$TMP/nprepo"; mkdir -p "$NPREPO/src"
printf 'def main():\n    return 0\n' > "$NPREPO/src/app.py"
git -C "$NPREPO" init -q
git -C "$NPREPO" -c user.name=t -c user.email=t@t add -A
git -C "$NPREPO" -c user.name=t -c user.email=t@t commit -qm base
printf 'def main():\n    x = 1 / 0\n    return 0\n' > "$NPREPO/src/app.py"
git -C "$NPREPO" -c user.name=t -c user.email=t@t commit -qam change
git -C "$NPREPO" config diff.noprefix true
git -C "$NPREPO" config color.diff always
mkconfig "$TMP/fake1.sh"
out="$(cd "$NPREPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --base HEAD~1 --no-reconcile --timeout 60 2>&1)"
f="$(findings_path "$out" | tr -d '\r')"
if grep -q 'attached 1/1 changed files' <<<"$out" \
   && [ "$(jq -r '.findings[0].on_diff' "$f" 2>/dev/null)" = "true" ]; then
  ok "branch mode: diff.noprefix/color.diff=always don't hide the changed files"
else bad "branch mode with diff.noprefix: $out"; fi

# ---- test 35: posting filter fixes the path and drops a cross-hunk range ------------------
# GitHub needs the EXACT diff path, so a tolerant match (`a/src/app.py`) must be rewritten,
# not passed through to a guaranteed 422. A start_line in another hunk 422s the whole review,
# so that range is dropped (the comment stays, single-line); a same-hunk range survives.
# hunks.patch exposes RIGHT 1-3 (hunk 1) and RIGHT 11 (hunk 2).
cat > "$TMP/fakerec_ranges.sh" <<'EOF'
#!/usr/bin/env bash
cat > "$2" <<'JSON'
{"body":"r","event":"COMMENT","comments":[
  {"path":"a/src/app.py","line":2,"side":"RIGHT","body":"[[HIGH]] prefixed path"},
  {"path":"src/app.py","line":11,"start_line":2,"start_side":"RIGHT","side":"RIGHT","body":"[[HIGH]] cross hunk"},
  {"path":"src/app.py","line":3,"start_line":1,"start_side":"RIGHT","side":"RIGHT","body":"[[HIGH]] good range"}]}
JSON
EOF
mkconfig "$TMP/fake1.sh" "bash $TMP/fakerec_ranges.sh {PROMPT} {OUT}"
rm -f "$FAKE_GH_POSTED"; : > "$FAKE_GH_COMMENTS"
out="$(FAKE_GH_DIFF="$TMP/hunks.patch" post_run --max-comments 5)"
if [ -f "$FAKE_GH_POSTED" ] \
   && jq -e '.comments | length == 3' "$FAKE_GH_POSTED" >/dev/null \
   && jq -e '[.comments[].path] | all(. == "src/app.py")' "$FAKE_GH_POSTED" >/dev/null \
   && jq -e '.comments[] | select(.body | contains("cross hunk")) | has("start_line") | not' "$FAKE_GH_POSTED" >/dev/null \
   && jq -e '.comments[] | select(.body | contains("good range")) | .start_line == 1' "$FAKE_GH_POSTED" >/dev/null; then
  ok "post: tolerant path rewritten to the diff path; cross-hunk range dropped, same-hunk kept"
else bad "post: path rewrite / range check: $out $(cat "$FAKE_GH_POSTED" 2>/dev/null)"; fi

# ---- test 36: commit_id is the head that was DIFFED, not the head at post time ----------
# The fake reconciler "pushes" mid-review by moving the head. The review must still pin the
# head the diff came from — asking again at post time pinned every line number to a commit
# nobody reviewed. Fan-out mode prints that head for the skill to pin.
cat > "$TMP/fakerec_push.sh" <<EOF
#!/usr/bin/env bash
echo ffffffffffffffffffffffffffffffffffffffff > "$TMP/gh-sha.txt"
printf '%s' '{"body":"ok","event":"COMMENT","comments":[{"path":"src/app.py","line":2,"side":"RIGHT","body":"[[HIGH]] x"}]}' > "\$2"
EOF
mkconfig "$TMP/fake1.sh" "bash $TMP/fakerec_push.sh {PROMPT} {OUT}"
echo "$FAKE_GH_SHA" > "$TMP/gh-sha.txt"
rm -f "$FAKE_GH_POSTED"; : > "$FAKE_GH_COMMENTS"
out="$(FAKE_GH_SHA_FILE="$TMP/gh-sha.txt" post_run)"
echo "$FAKE_GH_SHA" > "$TMP/gh-sha.txt"
out2="$(cd "$REPO" && PATH="$TMP/bin:$PATH" MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" 7 --no-reconcile --timeout 60 2>&1)"
if [ -f "$FAKE_GH_POSTED" ] \
   && jq -e --arg sha "$FAKE_GH_SHA" '.commit_id == $sha' "$FAKE_GH_POSTED" >/dev/null \
   && grep -qx "HEAD_SHA=$FAKE_GH_SHA" <<<"$(tr -d '\r' <<<"$out2")"; then
  ok "post: commit_id pins the head captured before the diff, not the head at post time"
else bad "post: head pinned at diff time: $out $(cat "$FAKE_GH_POSTED" 2>/dev/null) // $out2"; fi

# ---- test 37: reconciler output is salvaged, and it runs in the workspace ---------------
# A fenced payload used to abort the whole run at the very end. And the reconciler must
# start in the throwaway workspace, like the reviewers, not in the repo under review.
cat > "$TMP/fakerec_fence.sh" <<EOF
#!/usr/bin/env bash
pwd > "$TMP/rec-pwd.txt"
printf '%s\n' 'Here is the review:' '\`\`\`json' '{"body":"fenced","event":"COMMENT","comments":[]}' '\`\`\`' > "\$2"
EOF
mkconfig "$TMP/fake1.sh" "bash $TMP/fakerec_fence.sh {PROMPT} {OUT}"
out="$(cd "$REPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --diff "$TMP/fixture.patch" --timeout 60 2>&1)"
ws="$(grep -o 'workspace: .*' <<<"$out" | sed 's/^workspace: //' | tr -d '\r')"
if grep -q 'COMBINED REVIEW' <<<"$out" && grep -q 'salvaged wrapped JSON' <<<"$out" \
   && [ -n "$ws" ] && [ "$(cd "$ws" && pwd)" = "$(tr -d '\r' < "$TMP/rec-pwd.txt")" ]; then
  ok "reconciler: fenced payload salvaged; runs in the workspace, not the reviewed repo"
else bad "reconciler salvage/cwd: $out (pwd: $(cat "$TMP/rec-pwd.txt" 2>/dev/null))"; fi

# ---- test 38: reviewers get /dev/null on stdin ----------------------------------------
# With job control on, a background reviewer inherited the engine's stdin; one that reads it
# (or stops at a prompt) waited forever. Feed the engine a stdin that never closes: a reviewer
# that reads to EOF must still finish. (Without job control — Git Bash — bash already gave
# background jobs /dev/null, so this guards the Linux/macOS path.)
cat > "$TMP/fake_stdin.sh" <<'EOF'
#!/usr/bin/env bash
cat > /dev/null
printf '%s' '{"reviewer":"fake","findings":[]}' > "$1"
EOF
mkconfig "$TMP/fake_stdin.sh"
out="$(cd "$ROOT" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash bin/multi-review --diff "$TMP/fixture.patch" --no-reconcile --timeout 10 2>&1 < <(sleep 20 2>/dev/null))"
if grep -q 'FINDINGS\[fake\]=' <<<"$out" && ! grep -q ' timeout' <<<"$out"; then
  ok "reviewers don't inherit the engine's stdin"
else bad "reviewer stdin: $out"; fi

# ---- test 39: only a column-1 "\ " line is the no-newline marker --------------------------
# Matching "No newline at end of file" anywhere also skipped CONTENT lines quoting it: the
# numbering shifted, the hunk counts never ran out, and (with no `diff --git` line between
# files, as `diff -u` writes) the next file's headers were read as lines of this one. GNU diff
# localises the marker, so only its "\ " prefix is reliable.
cat > "$TMP/nonl.patch" <<'EOF'
--- a/m.sh
+++ b/m.sh
@@ -1,2 +1,3 @@
 a
+echo "No newline at end of file"
 b
--- a/n.sh
+++ b/n.sh
@@ -1 +1 @@
-x
\ Kein Zeilenumbruch am Dateiende.
+y
EOF
got="$(bash "$ROOT/lib/diff-lines.sh" "$TMP/nonl.patch" | tr '\t' ' ' | tr '\n' ';')"
want="m.sh RIGHT 1 context;m.sh RIGHT 2 added;m.sh RIGHT 3 context;n.sh LEFT 1 removed;n.sh RIGHT 1 added;"
if [ "$got" = "$want" ]; then ok "hunk parser: a line quoting the no-newline text is content; localised marker skipped"
else bad "hunk parser no-newline marker: $got"; fi

# ---- test 40: a finding on a moved file grounds on the NEW path -----------------------------
# The old name of a rename has no addressable line. Listing it as a changed file let a finding
# citing the bare `handler.py` canonicalise to `a_dir/handler.py` (first match) and fall off
# the diff.
cat > "$TMP/move.patch" <<'EOF'
diff --git a/a_dir/handler.py b/z_dir/handler.py
similarity index 80%
rename from a_dir/handler.py
rename to z_dir/handler.py
index 1111111..2222222 100644
--- a/a_dir/handler.py
+++ b/z_dir/handler.py
@@ -1,2 +1,2 @@
 def h():
-    return 1
+    return 2
EOF
cat > "$TMP/fake_move.sh" <<'EOF'
#!/usr/bin/env bash
cat > "$1" <<'JSON'
{"reviewer":"fake","findings":[{"file":"handler.py","line":2,"side":"RIGHT","severity":"high","category":"bug","title":"t","detail":"d","confidence":0.9}]}
JSON
EOF
mkconfig "$TMP/fake_move.sh"
out="$(cd "$ROOT" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash bin/multi-review --diff "$TMP/move.patch" --no-reconcile --timeout 60 2>&1)"
f="$(findings_path "$out" | tr -d '\r')"
if [ "$(jq -r '.findings[0] | [.file, .on_diff] | join(",")' "$f" 2>/dev/null)" = "z_dir/handler.py,true" ]; then
  ok "moved file: a bare-basename finding grounds on the new path, on the diff"
else bad "moved file grounding: $out $(cat "$f" 2>/dev/null)"; fi

# ---- test 41: mixed-side range dropped; fingerprint uses the rewritten path ---------------
# A LEFT start in hunk 2 with a RIGHT end in hunk 1 422s the whole review, and the line set
# can't tell hunks apart across sides, so any mixed-side range is dropped (comment kept).
# The fingerprint must hash the exact diff path: a re-run whose model spells the path
# differently (`a/src/app.py` then `src/app.py`) is the same finding, not a new one.
cat > "$TMP/fakerec_mixed.sh" <<'EOF'
#!/usr/bin/env bash
printf '{"body":"r","event":"COMMENT","comments":[{"path":"%s","line":2,"side":"RIGHT","start_line":10,"start_side":"LEFT","body":"[[HIGH]] mixed"}]}' "$REC_PATH" > "$2"
EOF
mkconfig "$TMP/fake1.sh" "bash $TMP/fakerec_mixed.sh {PROMPT} {OUT}"
rm -f "$FAKE_GH_POSTED"; : > "$FAKE_GH_COMMENTS"
out="$(REC_PATH=a/src/app.py FAKE_GH_DIFF="$TMP/hunks.patch" post_run)"
mixed_ok=0
jq -e '.comments | length == 1 and (.[0] | has("start_line") or has("start_side") | not) and .[0].path == "src/app.py"' \
  "$FAKE_GH_POSTED" >/dev/null 2>&1 && mixed_ok=1
jq -r '.comments[].body' "$FAKE_GH_POSTED" > "$FAKE_GH_COMMENTS" 2>/dev/null
out2="$(REC_PATH=src/app.py FAKE_GH_DIFF="$TMP/hunks.patch" post_run)"
if [ "$mixed_ok" = 1 ] && grep -q 'skipped 1 finding(s) already posted' <<<"$out2"; then
  ok "post: mixed-side range dropped; re-run with another path spelling is deduped"
else bad "post: mixed-side / fingerprint path: $out $(cat "$FAKE_GH_POSTED" 2>/dev/null) // $out2"; fi

# ---- test 42: finding paths resolve exact-first; an ambiguous suffix resolves to nothing ----
# Real top-level a/ and b/ dirs, a root foo.py, and two index.ts files. `b/foo.py` is a path in
# this repo, not a diff-prefixed `foo.py`; `b/index.ts` names one file; a bare `index.ts` names
# two, and used to take whichever sorted first (then post there). An absolute path ends in two
# changed paths, b/foo.py and foo.py (`b/a/foo.py` likewise): the longer is the file it names.
# src/c/index.ts, unchanged, is attached as context (it names `index`): the ambiguous finding
# must not be dropped as a finding on that related file.
CANREPO="$TMP/canrepo"; mkdir -p "$CANREPO/a" "$CANREPO/b" "$CANREPO/src/a" "$CANREPO/src/b" "$CANREPO/src/c"
for p in foo.py a/foo.py b/foo.py src/a/index.ts src/b/index.ts; do printf 'x\ny\n' > "$CANREPO/$p"; done
printf 'export const index = 1;\n' > "$CANREPO/src/c/index.ts"
git -C "$CANREPO" init -q
git -C "$CANREPO" -c user.name=t -c user.email=t@t add -A
git -C "$CANREPO" -c user.name=t -c user.email=t@t commit -qm init
for p in foo.py a/foo.py b/foo.py src/a/index.ts src/b/index.ts; do
  printf 'diff --git a/%s b/%s\nindex 1111111..2222222 100644\n--- a/%s\n+++ b/%s\n@@ -1,1 +1,2 @@\n x\n+y\n' "$p" "$p" "$p" "$p"
done > "$TMP/canon.patch"
cat > "$TMP/fake_canon.sh" <<'EOF'
#!/usr/bin/env bash
cat > "$1" <<'JSON'
{"reviewer":"fake","findings":[
 {"file":"b/foo.py","line":2,"side":"RIGHT","severity":"high","category":"bug","title":"top-level b","detail":"d","confidence":0.9},
 {"file":"b/a/foo.py","line":2,"side":"RIGHT","severity":"high","category":"bug","title":"diff-prefixed","detail":"d","confidence":0.9},
 {"file":"b/index.ts","line":2,"side":"RIGHT","severity":"high","category":"bug","title":"unique suffix","detail":"d","confidence":0.9},
 {"file":"index.ts","line":2,"side":"RIGHT","severity":"high","category":"bug","title":"ambiguous","detail":"d","confidence":0.9},
 {"file":"C:\\work\\repo\\b\\foo.py","line":2,"side":"RIGHT","severity":"high","category":"bug","title":"absolute","detail":"d","confidence":0.9}
]}
JSON
EOF
mkconfig "$TMP/fake_canon.sh"
out="$(cd "$CANREPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --diff "$TMP/canon.patch" --no-reconcile --timeout 60 2>&1)"
f="$(findings_path "$out" | tr -d '\r')"
ws="$(grep -o 'WORKSPACE=.*' <<<"$out" | cut -d= -f2 | tr -d '\r')"
if grep -q '### src/c/index.ts' "$ws/prompt.md" 2>/dev/null \
   && [ "$(jq -r '[.findings[] | "\(.title)=\(.file):\(.on_diff)"] | join(",")' "$f" 2>/dev/null)" \
   = "top-level b=b/foo.py:true,diff-prefixed=a/foo.py:true,unique suffix=src/b/index.ts:true,ambiguous=index.ts:false,absolute=b/foo.py:true" ]; then
  ok "finding paths: exact first, longest tail of a full path, ambiguous suffix left alone"
else bad "finding path resolution: $out $(cat "$f" 2>/dev/null)"; fi

# ---- test 43: a citation whose line holds the evidence stays put, even off the diff ---------
# Line 2 (unchanged) repeats line 5's text (in the hunk). The reviewer cited 2 and quoted it
# exactly: that is a pre-existing line, and moving it onto the added twin would post it on new
# code as introduced. It stays at 2, evidence_ok, off the diff (the review body takes it).
EV2REPO="$TMP/ev2repo"; mkdir -p "$EV2REPO/src"
printf 'def a():\n    return result_value\ndef b():\n    step()\n    return result_value\n' > "$EV2REPO/src/app.py"
git -C "$EV2REPO" init -q
git -C "$EV2REPO" -c user.name=t -c user.email=t@t add -A
git -C "$EV2REPO" -c user.name=t -c user.email=t@t commit -qm init
cat > "$TMP/ev2.patch" <<'EOF'
diff --git a/src/app.py b/src/app.py
index 1111111..2222222 100644
--- a/src/app.py
+++ b/src/app.py
@@ -3,2 +3,3 @@ def a():
 def b():
+    step()
     return result_value
EOF
cat > "$TMP/fake_ev2.sh" <<'EOF'
#!/usr/bin/env bash
cat > "$1" <<'JSON'
{"reviewer":"fake","findings":[
 {"file":"src/app.py","line":2,"side":"RIGHT","severity":"high","category":"bug","title":"repeated","detail":"d","evidence":"return result_value","confidence":0.9}
]}
JSON
EOF
mkconfig "$TMP/fake_ev2.sh"
out="$(cd "$EV2REPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --diff "$TMP/ev2.patch" --no-reconcile --timeout 60 2>&1)"
f="$(findings_path "$out" | tr -d '\r')"
if [ "$(jq -r '.findings[] | select(.title=="repeated") | [.line, .evidence_ok, .on_diff, has("relocated_from")] | join(",")' "$f" 2>/dev/null)" = "2,true,false,false" ]; then
  ok "evidence: a citation whose line holds the evidence is not moved onto an added twin"
else bad "evidence off-diff twin: $out $(cat "$f" 2>/dev/null)"; fi

# ---- test 44: callers of a DELETED function are pulled into context ------------------------
# old_api is gone from the post-change file, so only the diff's removed lines name it.
# web/caller.py shares nothing else with svc/handler.py (other folder, no import of it).
DFREPO="$TMP/dfrepo"; mkdir -p "$DFREPO/svc" "$DFREPO/web"
printf 'def keep_me():\n    return 1\n'          > "$DFREPO/svc/handler.py"
printf 'def run():\n    return old_api()\n'      > "$DFREPO/web/caller.py"
git -C "$DFREPO" init -q
git -C "$DFREPO" -c user.name=t -c user.email=t@t add -A
git -C "$DFREPO" -c user.name=t -c user.email=t@t commit -qm init
cat > "$TMP/delfn.patch" <<'EOF'
diff --git a/svc/handler.py b/svc/handler.py
index 1111111..2222222 100644
--- a/svc/handler.py
+++ b/svc/handler.py
@@ -1,4 +1,2 @@
-def old_api():
-    return 0
 def keep_me():
     return 1
EOF
mkconfig "$TMP/fake1.sh"
out="$(cd "$DFREPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --diff "$TMP/delfn.patch" --no-reconcile --timeout 60 2>&1)"
ws="$(grep -o 'WORKSPACE=.*' <<<"$out" | cut -d= -f2 | tr -d '\r')"
if [ -n "$ws" ] && grep -q '### web/caller.py' "$ws/prompt.md"; then
  ok "a caller of a deleted function is attached as context (Tier 4)"
else bad "deleted-function caller: $out"; fi

# ---- test 45: JS/TS `import … from` and `require(…)` attach the imported modules --------
# Neither import is line-anchored, so only the `from`/`require` rules can catch them — the ones
# that used GNU `\<`. The modules sit outside web/, so no sibling rule can attach them instead.
JSREPO="$TMP/jsrepo"; mkdir -p "$JSREPO/web" "$JSREPO/lib" "$JSREPO/util"
printf "import { helper } from '../lib/helper';\nconst strings = require('../util/strings');\nexport function run() { return helper(strings.x); }\n" > "$JSREPO/web/app.ts"
printf 'export function helper(v) { return v; }\n' > "$JSREPO/lib/helper.ts"
printf 'module.exports = { x: 1 };\n'               > "$JSREPO/util/strings.js"
git -C "$JSREPO" init -q
git -C "$JSREPO" -c user.name=t -c user.email=t@t add -A
git -C "$JSREPO" -c user.name=t -c user.email=t@t commit -qm init
cat > "$TMP/js.patch" <<'EOF'
diff --git a/web/app.ts b/web/app.ts
index 1111111..2222222 100644
--- a/web/app.ts
+++ b/web/app.ts
@@ -2,2 +2,2 @@ import { helper } from '../lib/helper';
 const strings = require('../util/strings');
-export function run() { return helper(strings.y); }
+export function run() { return helper(strings.x); }
EOF
mkconfig "$TMP/fake1.sh"
out="$(cd "$JSREPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --diff "$TMP/js.patch" --no-reconcile --timeout 60 2>&1)"
ws="$(grep -o 'WORKSPACE=.*' <<<"$out" | cut -d= -f2 | tr -d '\r')"
if [ -n "$ws" ] && grep -q '### lib/helper.ts' "$ws/prompt.md" && grep -q '### util/strings.js' "$ws/prompt.md"; then
  ok "JS/TS import-from and require() attach the imported modules"
else bad "JS/TS imports: $out"; fi

# ---- test 46: a big deletion can't crowd current names out of the caller search ----------
# 60 deleted methods sort before zeta_fn, the one current declaration. Under one alphabetical
# 50-name cap they pushed it out and its caller (web/user.py) was never attached. Dunder names
# match nearly every file, so web/noise.py (only `__init__`) must stay out.
CAPREPO="$TMP/caprepo"; mkdir -p "$CAPREPO/svc" "$CAPREPO/web"
printf 'def zeta_fn():\n    return 1\n'                      > "$CAPREPO/svc/handler.py"
printf 'def go():\n    return zeta_fn()\n'                   > "$CAPREPO/web/user.py"
printf 'class N:\n    def __init__(self):\n        pass\n'   > "$CAPREPO/web/noise.py"
git -C "$CAPREPO" init -q
git -C "$CAPREPO" -c user.name=t -c user.email=t@t add -A
git -C "$CAPREPO" -c user.name=t -c user.email=t@t commit -qm init
{ printf 'diff --git a/svc/handler.py b/svc/handler.py\nindex 1111111..2222222 100644\n--- a/svc/handler.py\n+++ b/svc/handler.py\n@@ -1,124 +1,2 @@\n'
  printf -- '-def __init__(self):\n-    pass\n'
  for i in $(seq -w 1 60); do printf -- '-def aaa_%s():\n-    pass\n' "$i"; done
  printf ' def zeta_fn():\n     return 1\n'; } > "$TMP/cap.patch"
mkconfig "$TMP/fake1.sh"
out="$(cd "$CAPREPO" && MULTI_REVIEW_CONFIG="$TMP/config.json" \
  bash "$ROOT/bin/multi-review" --diff "$TMP/cap.patch" --no-reconcile --timeout 60 2>&1)"
ws="$(grep -o 'WORKSPACE=.*' <<<"$out" | cut -d= -f2 | tr -d '\r')"
if [ -n "$ws" ] && grep -q '### web/user.py' "$ws/prompt.md" && ! grep -q '### web/noise.py' "$ws/prompt.md"; then
  ok "caller search: current names win the cap over deleted ones; dunder names ignored"
else bad "caller search cap: $out"; fi

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
