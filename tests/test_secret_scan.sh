#!/usr/bin/env bash
# Secret scan: gitleaks, pinned by version and sha256, with this repo's .gitleaks.toml.
#
#   tests/test_secret_scan.sh             the gate: self-test, gate test, then --range
#   tests/test_secret_scan.sh --range     scan the commits this branch adds (SECRET_SCAN_BASE..HEAD; the base defaults
#                                         to origin/develop, else origin/main, else origin/master): their diffs, a
#                                         merge's own change (its remerge diff: what the merge adds beyond git's
#                                         automatic merge, never the other side's commits) and their messages
#   tests/test_secret_scan.sh --staged    pre-commit: scan the staged change (.githooks/pre-commit); when committing
#                                         a merge, only lines the merge adds beyond both sides
#   tests/test_secret_scan.sh --pre-push REMOTE  pre-push: the commits being pushed to REMOTE (refs on stdin) that its
#                                         tracking refs lack, and annotated tag messages (.githooks/pre-push);
#                                         this also covers commits the pre-commit hook never saw (cherry-pick, rebase,
#                                         revert, a clean merge, --no-verify)
#   tests/test_secret_scan.sh --history   report every finding in all history (file:line, rule, commit; no values)
#   tests/test_secret_scan.sh --self-test the self-test and the gate test only (no repo history needed)
#
# What is covered is listed exactly in .gitleaks.toml's header. The self-test plants 42 credentials (gitleaks' own
# rules and our password-assignment rule, each covered shape), one more in a merge's conflict resolution and two in
# commit messages (one not UTF-8), in a repo whose committed .gitattributes marks files -diff and binary, a clean set (env lookups, references, constant names, gitleaks:allow lines), the cases gitleaks'
# global allowlist drops (pinned, so an upgrade that changes them is noticed) and a merge whose other side holds a
# credential, in a throwaway repo; scans them the way the gate does; and fails unless every planted one is found and
# nothing else is. Values are random per run and the templates are split with @@, so this file holds no credential
# and scans clean itself. The gate test runs the hooks for real and checks the refusals below.
#
# Settings: a commit is scanned with the staged .gitleaks.toml and a pushed or ranged commit with its own committed
# copy, never the working copy (an unstaged edit changes nothing).
# Output names file:line, rule and commit only, never a value or the line around it. A .gitleaksignore file is
# refused (gitleaks would silently drop findings with it). A branch that changes .gitleaks.toml is also scanned with
# its base's copy; a branch that changes the scan itself (.gitleaks.toml, this script, the hooks, .gitattributes) fails until
# SECRET_SCAN_CONFIG_REVIEWED=1 says a reviewer read that diff.
# Same file in every Dividia repo; only .gitleaks.toml differs.
set -euo pipefail

GITLEAKS_VERSION=8.30.1
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="$ROOT/.gitleaks.toml"
SCANNER_FILES=(.gitleaks.toml tests/test_secret_scan.sh .githooks .husky .gitattributes)
cd "$ROOT"  # gitleaks also reads a .gitleaksignore in the current directory; only $ROOT's is checked (and refused)
ZERO_SHA=0000000000000000000000000000000000000000
# A merge commit's own change: the difference from what git's automatic merge would have produced (a credential
# typed while resolving a conflict, or added to a merge), never the other side's commits it brings in.
DIFF_MERGES=--diff-merges=remerge
# The repo's committed .gitattributes is ignored (a "-diff" or "binary" entry would hide a text file as "Binary files
# differ"): attributes come from the empty tree (git 2.40). A developer's own git settings and attribute files are
# out of scope (see .gitleaks.toml's header): the run that counts is on a fresh clone.
export GIT_ATTR_SOURCE=4b825dc642cb6eb9a060e54bf8d69288fbee4904
WORK="$(mktemp -d "${TMPDIR:-/tmp}/secret-scan.XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

die() { echo "secret-scan: $*" >&2; exit 2; }

# The scan's settings come from what is being judged, never from the working copy (Ryan, 12-09): a commit is scanned
# with the staged .gitleaks.toml, a pushed or ranged commit with its own committed copy, as the gate's fresh clone
# does. One that has none (a branch from before the scanner, such as an old release branch, or a tag of a tree) uses
# HEAD's committed copy, else the base branch's; with none of those the scan stops.
read_config() {  # rev out ("" = the index): only a non-empty blob counts (an intent-to-add entry is empty; a tree or
    git -C "$ROOT" cat-file blob "$1:.gitleaks.toml" > "$2" 2>/dev/null && [[ -s "$2" ]]  # a gitlink is not a blob)
}
find_config() {  # rev out ("" = the index); fails when none of the three has one
    local rev
    for rev in "$1" HEAD $(default_base "$ROOT"); do read_config "$rev" "$2" && return 0; done
    return 1
}
config_for() {  # rev out ("" = the index)
    find_config "$1" "$2" ||
        die "no committed .gitleaks.toml at ${1:-the index}$([[ $1 == HEAD ]] || echo ', HEAD') or the base branch (git fetch origin?)"
}

sha256() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
    else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# The release tarball for this machine, checked against the sha256 of gitleaks' own checksums file
# (github.com/gitleaks/gitleaks/releases/tag/v8.30.1). Cached; every run copies it out of the cache, checks the copy
# and extracts that same copy, so nothing can swap the file between the check and the extract.
ensure_gitleaks() {
    local platform sum
    case "$(uname -s)_$(uname -m)" in
        Darwin_arm64)                platform=darwin_arm64 sum=b40ab0ae55c505963e365f271a8d3846efbc170aa17f2607f13df610a9aeb6a5 ;;
        Darwin_x86_64)               platform=darwin_x64   sum=dfe101a4db2255fc85120ac7f3d25e4342c3c20cf749f2c20a18081af1952709 ;;
        Linux_x86_64)                platform=linux_x64    sum=551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb ;;
        Linux_aarch64|Linux_arm64)   platform=linux_arm64  sum=e4a487ee7ccd7d3a7f7ec08657610aa3606637dab924210b3aee62570fb4b080 ;;
        *) die "no pinned gitleaks build for $(uname -s) $(uname -m)" ;;
    esac
    local name="gitleaks_${GITLEAKS_VERSION}_${platform}.tar.gz"
    local cache="${GITLEAKS_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/dividia-gitleaks}"
    local copy="$WORK/$name"
    if ! cp "$cache/$name" "$copy" 2>/dev/null || [[ "$(sha256 "$copy")" != "$sum" ]]; then
        local url="https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/$name"
        curl -fsSL --retry 2 --max-time 120 -o "$copy" "$url" || die "could not download $url"
        [[ "$(sha256 "$copy")" == "$sum" ]] || die "$name does not match its pinned sha256; refusing to run it"
        mkdir -p "$cache" && cp "$copy" "$cache/$name.$$" && mv "$cache/$name.$$" "$cache/$name"
    fi
    mkdir -p "$WORK/bin"
    tar -xzf "$copy" -C "$WORK/bin" gitleaks
    GITLEAKS="$WORK/bin/gitleaks"
}

# --diff-merges=remerge needs git 2.36, GIT_ATTR_SOURCE 2.40.
ensure_git() {
    local v major minor
    v="$(git --version | sed -E 's/^git version ([0-9]+)\.([0-9]+).*/\1 \2/')"
    read -r major minor <<<"$v"
    (( major > 2 || (major == 2 && minor >= 40) )) || die "git 2.40 or later is needed (this is $(git --version); on a Mac: brew install git)"
}

default_base() {  # repo; prints nothing when there is none
    local b
    for b in origin/develop origin/main origin/master; do
        git -C "$1" rev-parse -q --verify "$b^{commit}" >/dev/null && { echo "$b"; return 0; }
    done
    return 0
}

# gitleaks applies a .gitleaksignore it finds without saying so; a finding is fixed or marked gitleaks:allow instead.
refuse_ignore_file() {  # repo [revs...]
    local repo="$1"; shift
    if [[ -e "$repo/.gitleaksignore" ]] || git -C "$repo" ls-files --error-unmatch .gitleaksignore >/dev/null 2>&1 ||
        { [[ $# -gt 0 ]] && [[ -n "$(git -C "$repo" log --format=%H "$@" -- .gitleaksignore)" ]]; }; then
        die "a .gitleaksignore file is not allowed (gitleaks drops findings with it, silently). Take the credential out, or put gitleaks:allow on a line that is not one."
    fi
}

# Commit messages of the revs, scanned as one stream; each finding is mapped back to its commit.
scan_messages() {  # repo config out revs...
    python3 -I - "$GITLEAKS" "$@" <<'PY'
import json, subprocess, sys
gitleaks, repo, config, out, *revs = sys.argv[1:]
raw = subprocess.run(["git", "-C", repo, "log", "-z", "--format=%H%n%B", *revs], check=True, capture_output=True,
                     encoding="utf-8", errors="replace").stdout  # a message that is not UTF-8 is still scanned
stream, owner = [], []
for chunk in raw.split("\0"):
    chunk = chunk.lstrip("\n")
    if not chunk:
        continue
    sha, _, body = chunk.partition("\n")
    for line in body.split("\n"):
        stream.append(line); owner.append(sha)
found = []
if stream:
    rep = out + ".raw"
    p = subprocess.run([gitleaks, "stdin", "--no-banner", "--redact", "--exit-code", "0", "--config", config,
                        "--report-format", "json", "--report-path", rep], input="\n".join(stream) + "\n",
                       capture_output=True, text=True)
    if p.returncode != 0:
        print(f"secret-scan: gitleaks failed on the commit messages (exit {p.returncode})", file=sys.stderr); sys.exit(2)
    for f in json.load(open(rep)):
        i = min(max(f["StartLine"], 1), len(owner)) - 1
        found.append({"File": "(commit message)", "StartLine": 0, "RuleID": f["RuleID"], "Commit": owner[i]})
json.dump(found, open(out, "w"))
PY
}

# An annotated tag's message (pushed tags), as a finding of "(tag message)".
scan_tag_message() {  # repo config tag-object out
    git -C "$1" cat-file tag "$3" > "$WORK/tag.txt"
    "$GITLEAKS" stdin --no-banner --redact --exit-code 0 --config "$2" --report-format json \
        --report-path "$WORK/tag-raw.json" < "$WORK/tag.txt" >/dev/null 2>&1 || die "gitleaks failed on tag $3"
    python3 -I -c 'import json,sys; json.dump([{"File": "(tag message)", "StartLine": 0, "RuleID": f["RuleID"], "Commit": sys.argv[2]}
        for f in json.load(open(sys.argv[1]))], open(sys.argv[3], "w"))' "$WORK/tag-raw.json" "$3" "$4"
}

# The diffs (a merge: its remerge diff) and messages of the revs, with one config. Fails closed: no report, exit 2.
scan_revs_with() {  # repo config tag revs...
    local repo="$1" config="$2" tag="$3"; shift 3
    local rc=0
    "$GITLEAKS" git --no-banner --redact --exit-code 0 --config "$config" --log-opts="$DIFF_MERGES $*" \
        --report-format json --report-path "$WORK/$tag-diff.json" "$repo" >"$WORK/$tag.log" 2>&1 || rc=$?
    [[ $rc -eq 0 && -f "$WORK/$tag-diff.json" ]] || die "gitleaks failed (exit $rc) on $*"
    # gitleaks names a file in a merge's remerge diff "b/<path>": put the real path back (only for merge commits).
    python3 -I - "$repo" "$WORK/$tag-diff.json" <<'PY'
import json, subprocess, sys
repo, path = sys.argv[1:3]
findings, merges = json.load(open(path)), {}
for f in findings:
    c = f.get("Commit", "")
    if c not in merges:
        parents = subprocess.run(["git", "-C", repo, "rev-list", "--parents", "-n", "1", c], capture_output=True, text=True).stdout.split()
        merges[c] = len(parents) > 2
    if merges[c] and f["File"].startswith("b/"):
        f["File"] = f["File"][2:]
json.dump(findings, open(path, "w"))
PY
    scan_messages "$repo" "$config" "$WORK/$tag-msg.json" "$@" || die "the commit message scan failed on $*"
}

# Print findings (file:line, rule, commit; never a value) from report files; exit status = whether there were any.
print_findings() {
    python3 -I - "$@" <<'PY'
import json, sys
seen = []
for path in sys.argv[1:]:
    for f in json.load(open(path)):
        key = (f["File"], f["StartLine"], f["RuleID"], f.get("Commit", ""))
        if key not in seen:
            seen.append(key)
for file, line, rule, commit in seen:
    message = file in ("(commit message)", "(tag message)")
    where = f"{file[1:-1]} of {commit[:10]}" if message else f"{file}:{line}"
    print(f"  {where}  {rule}" + (f"  {commit[:10]}" if commit and not message else ""))
sys.exit(1 if seen else 0)
PY
}

fix_hint() {
    cat >&2 <<'EOF'

A credential is in the commits above. Take it out of every commit that adds it (amend, or rebase and edit), not
with a later commit: git history keeps it. If it was ever pushed, treat it as leaked and have it rotated.
Not a credential? Put gitleaks:allow in a comment on that line (there are no exception lists, and a .gitleaksignore
file is refused).
EOF
}

# Scan revs with this config, and also with the base's .gitleaks.toml when this one differs from it.
# Sets SCANNER_CHANGED to the scanner files (config, this script, hooks) that differ between base and tip, when the
# base already had this script. Exit 1 on a finding.
scan_commits() {  # repo base tip label revs...
    local repo="$1" base="$2" tip="$3" label="$4"; shift 4
    local reports=()
    SCANNER_CHANGED=""
    if [[ -n "$base" ]] && git -C "$repo" cat-file -e "$base:tests/test_secret_scan.sh" 2>/dev/null; then
        SCANNER_CHANGED="$(git -C "$repo" diff --name-only "$base" "$tip" -- "${SCANNER_FILES[@]}" | tr '\n' ' ')"
    fi
    refuse_ignore_file "$repo" "$@"
    config_for "$tip" "$WORK/tip.toml"
    scan_revs_with "$repo" "$WORK/tip.toml" head "$@"
    reports+=("$WORK/head-diff.json" "$WORK/head-msg.json")
    if [[ -n "$base" ]] && read_config "$base" "$WORK/base.toml"; then
        if ! cmp -s "$WORK/base.toml" "$WORK/tip.toml"; then
            scan_revs_with "$repo" "$WORK/base.toml" base "$@"
            reports+=("$WORK/base-diff.json" "$WORK/base-msg.json")
        fi
    fi
    if ! print_findings "${reports[@]}"; then fix_hint; echo "FAIL: secret scan, $label"; return 1; fi
}

config_guard() {  # base tip
    [[ -n "${SCANNER_CHANGED:-}" ]] || return 0
    if [[ "${SECRET_SCAN_CONFIG_REVIEWED:-}" != 1 ]]; then
        echo "FAIL: this branch changes the secret scan itself: $SCANNER_CHANGED" >&2
        echo "      A reviewer reads 'git diff $1 $2 -- ${SCANNER_FILES[*]}' (an allowlist can hide a credential, gitleaks" >&2
        echo "      never scans .gitleaks.toml, and the gate runs the branch's own script); then rerun with SECRET_SCAN_CONFIG_REVIEWED=1." >&2
        return 1
    fi
    echo "note: the secret scan's own files changed ($SCANNER_CHANGED); reviewed (SECRET_SCAN_CONFIG_REVIEWED=1); a changed .gitleaks.toml was also scanned with $1's copy"
}

scan_range() {
    local base="${SECRET_SCAN_BASE:-$(default_base "$ROOT")}"
    [[ -n "$base" ]] || die "no origin/develop, origin/main or origin/master: git fetch origin, or set SECRET_SCAN_BASE"
    git -C "$ROOT" rev-parse -q --verify "$base^{commit}" >/dev/null ||
        die "base $base not found: git fetch origin, or set SECRET_SCAN_BASE (e.g. origin/release/2026.12.1)"
    # A shallow clone has no merge base: base..HEAD would reach the shallow root, whose diff is the whole tree.
    git -C "$ROOT" merge-base "$base" HEAD >/dev/null 2>&1 ||
        die "no merge base with $base (a shallow clone? git fetch --unshallow)"
    local count label
    count="$(git -C "$ROOT" rev-list --count "$base..HEAD")"
    label="$base..HEAD ($count commits)"
    scan_commits "$ROOT" "$base" HEAD "$label" "$base..HEAD" || exit 1
    config_guard "$base" HEAD || exit 1
    echo "PASS: secret scan, $label"
}

scan_pre_push() {  # remote (the hook's $1): only commits that remote's tracking refs already have count as pushed
    local remote="${1:-}" local_ref local_sha remote_ref remote_sha failed=0 pushed
    [[ -n "$remote" ]] || die "--pre-push needs the remote name (the hook passes its \$1)"
    pushed="--remotes=$remote"  # a URL, or a remote with no tracking refs, matches nothing: the whole range is scanned
    while read -r local_ref local_sha remote_ref remote_sha; do
        [[ -n "$local_sha" && "$local_sha" != "$ZERO_SHA" ]] || continue
        local revs base
        if [[ "$(git -C "$ROOT" cat-file -t "$local_sha" 2>/dev/null)" == tag ]]; then
            config_for "$local_sha^{commit}" "$WORK/tag.toml"
            scan_tag_message "$ROOT" "$WORK/tag.toml" "$local_sha" "$WORK/tagmsg.json"
            if ! print_findings "$WORK/tagmsg.json"; then fix_hint; echo "FAIL: secret scan, push of $local_ref"; failed=1; fi
        fi
        if [[ "$remote_sha" != "$ZERO_SHA" ]] && git -C "$ROOT" cat-file -e "$remote_sha^{commit}" 2>/dev/null; then
            # --not: commits another branch already brought to this remote (develop's, after a merge) are not this push's
            revs="$remote_sha..$local_sha --not $pushed" base="$remote_sha"
        else  # a new branch (or one whose remote tip we lack): every commit this remote's branches lack
            revs="$local_sha --not $pushed" base="$(default_base "$ROOT")"
            [[ -z "$base" ]] || base="$(git -C "$ROOT" merge-base "$local_sha" "$base" 2>/dev/null || true)"
        fi
        # shellcheck disable=SC2086  # revs is word-split on purpose
        [[ "$(git -C "$ROOT" rev-list --count $revs)" != 0 ]] || continue  # nothing new (a tag of a pushed commit)
        if ! scan_commits "$ROOT" "$base" "$local_sha" "push of $local_ref" $revs || ! config_guard "${base:-base}" "$local_sha"; then
            failed=1
        fi
    done
    if [[ $failed -ne 0 ]]; then
        echo "Push stopped by the secret scan (skip once, only for a false positive: add --no-verify to the push)." >&2
        exit 1
    fi
}

scan_staged() {
    refuse_ignore_file "$ROOT"
    local reports=("$WORK/staged.json") rc=0
    # The staged copy; a staged deletion (or an empty, intent-to-add entry) falls back to HEAD's, then the base's.
    config_for "" "$WORK/staged.toml"
    (cd "$ROOT" && "$GITLEAKS" git --no-banner --redact --exit-code 0 --pre-commit --staged --config "$WORK/staged.toml" \
        --report-format json --report-path "$WORK/staged.json" . >"$WORK/staged.log" 2>&1) || rc=$?
    [[ $rc -eq 0 && -f "$WORK/staged.json" ]] || die "gitleaks failed (exit $rc) on the staged change"
    # A staged edit to .gitleaks.toml: the staged change is also scanned with HEAD's copy (the base's if HEAD has none;
    # neither exists on the commit that first adds the scanner).
    if find_config HEAD "$WORK/head.toml" && ! cmp -s "$WORK/head.toml" "$WORK/staged.toml"; then
        (cd "$ROOT" && "$GITLEAKS" git --no-banner --redact --exit-code 0 --pre-commit --staged --config "$WORK/head.toml" \
            --report-format json --report-path "$WORK/staged-head.json" . >>"$WORK/staged.log" 2>&1) || die "gitleaks failed on the staged change"
        reports+=("$WORK/staged-head.json")
    fi
    # Committing a merge: the staged diff against HEAD holds the other side's commits too. Keep only lines the merge
    # itself adds (added against MERGE_HEAD as well), as the range scan's remerge diff does.
    if git -C "$ROOT" rev-parse -q --verify MERGE_HEAD >/dev/null; then
        python3 -I - "$ROOT" "${reports[@]}" <<'PY'
import json, re, subprocess, sys
root, paths = sys.argv[1], sys.argv[2:]
added = {}
def added_lines(file):
    if file not in added:
        out = subprocess.run(["git", "-C", root, "diff", "--cached", "-U0", "MERGE_HEAD", "--", ":(literal)" + file],
                             capture_output=True, encoding="utf-8", errors="replace").stdout
        lines = set()
        for m in re.finditer(r"^@@ -\S+ \+(\d+)(?:,(\d+))? @@", out, re.M):
            start, n = int(m.group(1)), int(m.group(2) or 1)
            lines.update(range(start, start + n))
        added[file] = lines
    return added[file]
for path in paths:
    findings = [f for f in json.load(open(path)) if f["StartLine"] in added_lines(f["File"])]
    json.dump(findings, open(path, "w"))
PY
    fi
    if ! print_findings "${reports[@]}"; then
        fix_hint
        echo "Commit stopped by the secret scan (skip once, only for a false positive: git commit --no-verify)." >&2
        exit 1
    fi
}

scan_history() {
    local rc=0
    config_for HEAD "$WORK/history.toml"
    "$GITLEAKS" git --no-banner --redact --config "$WORK/history.toml" --log-opts="--all $DIFF_MERGES" \
        --report-format json --report-path "$WORK/history.json" "$ROOT" >/dev/null 2>&1 || rc=$?
    [[ -s "$WORK/history.json" ]] || die "gitleaks wrote no report (exit $rc)"
    python3 -I - "$WORK/history.json" "$ROOT" <<'PY'
import json, subprocess, sys
findings, root = json.load(open(sys.argv[1])), sys.argv[2]
head = set(subprocess.run(["git", "-C", root, "ls-files"], capture_output=True, text=True).stdout.split("\n"))
seen = set()
for f in sorted(findings, key=lambda f: (f["File"], f["StartLine"])):
    key = (f["File"], f["StartLine"], f["RuleID"])
    if key in seen:
        continue
    seen.add(key)
    where = "in HEAD" if f["File"] in head else "history only"
    print(f"{f['File']}:{f['StartLine']}  {f['RuleID']}  {f['Commit'][:10]}  {f['Date'][:10]}  ({where})")
print(f"{len(seen)} distinct findings ({len(findings)} total) across all history")
PY
}

# The throwaway repos below must not pick up this machine's git config (a global hooksPath, commit signing).
isolated_git() {
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
    export GIT_AUTHOR_NAME=selftest GIT_AUTHOR_EMAIL=selftest@example.com
    export GIT_COMMITTER_NAME=selftest GIT_COMMITTER_EMAIL=selftest@example.com
}

self_test() {
    local repo="$WORK/selftest"
    python3 -I - "$repo" "$WORK/expect.json" <<'PY'
import base64, json, os, secrets, string, subprocess, sys

repo, expect_path = sys.argv[1:3]
A = string.ascii_letters + string.digits
def r(n, chars=A): return "".join(secrets.choice(chars) for _ in range(n))
# gitleaks' generic rule drops a value that contains one of its stopwords (English words), so the values only that
# rule catches alternate letter and digit: no word can form, and the self-test is the same every run.
def rw(n): return "".join(secrets.choice(string.ascii_letters if i % 2 else string.digits) for i in range(n))
def b64(n): return base64.b64encode(secrets.token_bytes(n)).decode()
def b64url(obj): return base64.urlsafe_b64encode(json.dumps(obj).encode()).decode().rstrip("=")
def pw():  # a real-looking password, the kind row 68 found: a word, a symbol (one of them $), digits
    return secrets.choice(["Falcon", "Cedar", "Harbor", "Granite", "Juniper", "Maple"]) + secrets.choice("#!=%$") + r(4, string.digits)
def pem(kind): return (f"-----BEGIN {kind}PRIV@@ATE KEY-----\n" + "\n".join(b64(48) for _ in range(6)) +
                       f"\n-----END {kind}PRIV@@ATE KEY-----")

jwt = ("ey@@J" + b64url({"alg": "HS256", "typ": "JWT"})[2:] + "." +
       b64url({"sub": "nvr-" + r(8), "iat": 1700000000}) + "." + r(43, A + "-_"))
LEAKS = [  # (file, text): every one must be found
    ("deploy/aws.env", "aws_access_key_id = AK@@IA" + r(16, string.ascii_uppercase + "234567")),
    ("deploy/aws.env", "aws_secret_access_key = " + rw(40)),
    ("scripts/release.sh", "export GH_TOKEN=gh@@p_" + r(36)),
    ("scripts/release.sh", 'TOKEN="github_@@pat_' + r(22) + "_" + r(59) + '"'),
    ("scripts/release.sh", "OAUTH=gh@@o_" + r(36)),
    ("config/notify.js", "const slack = 'xox@@b-" + r(11, string.digits) + "-" + r(12, string.digits) + "-" + r(24) + "'"),
    ("config/notify.js", "const hook = 'https://hooks.sl@@ack.com/services/T" + r(8, string.ascii_uppercase) +
        "/B" + r(10, string.ascii_uppercase) + "/" + r(24) + "'"),
    ("config/billing.js", "const stripeKey = 'sk_li@@ve_" + r(24) + "'"),
    ("keys/server.key", pem("RSA ")),
    ("keys/deploy_key", pem("OPENSSH ")),
    ("keys/ec.pem", pem("EC ")),
    ("helper/upload-trucks", 'TOKEN = "' + jwt + '"'),
    ("config/maps.js", "const mapsKey = 'AI@@za" + r(35, A + "-_") + "'"),
    ("config/mail.js", "const sendgrid = 'S@@G." + r(22) + "." + r(43) + "'"),
    ("config/sms.js", "const twilioKey = 'S@@K" + r(32, "0123456789abcdef") + "'"),
    (".npmrc", "//registry.npmjs.org/:_authToken=np@@m_" + r(36)),
    ("ai/client.py", 'OPENAI_API_KEY = "sk-pro@@j-' + r(74) + "T3Blb@@kFJ" + r(74) + '"'),
    ("ai/client.py", 'ANTHROPIC_API_KEY = "sk-a@@nt-api03-' + r(93) + 'AA"'),
    ("scripts/mirror.sh", "GITLAB_TOKEN=glp@@at-" + r(20)),
    ("config/azure.js", "const clientSecret = '" + r(3) + "8@@Q~" + r(34) + "'"),
    ("config/vendor.js", 'const api_key = "' + rw(32) + '"'),
    ("docs/api-calls.md", 'cu@@rl -H "Authorization: Bearer ' + r(40) + '" https://api.example.com/v1/sites'),
    # password-assignment: quoted anywhere, unquoted when the value ends the line
    ("config/db.js", "  pass@@word: '" + pw() + "',"),
    ("config/mailer.js", "  auth: { user: 'support', pa@@ss: '" + pw() + "' },"),
    ("docs/login.md", '{"sUser":"support","sPass@@word":"' + pw() + '"}'),
    (".env.production", "DB_PASS@@WORD=" + pw()),
    (".env.production", "SMTP_PA@@SS=" + pw() + "  # mail relay"),
    ("deploy/values.yaml", "  pass@@word: " + pw()),
    ("docker-compose.yml", "      - MYSQL_ROOT_PASS@@WORD=" + pw()),
    ("Dockerfile", "ENV DB_PASS@@WORD=" + pw()),
    ("scripts/env.sh", "export DB_PW@@D=" + pw()),
    ("app/settings.py", "SECRET@@_KEY = '" + pw() + "'"),
    ("config/app.js", 'const apiTok@@en = "' + rw(24) + '"'),
    ("app/tests/e2e/staging-flow.js", "  pass@@word: 'Passw0rd!" + r(4, string.digits) + "',"),
    ("deploy/win.env", "DB_PASS@@WORD=" + pw() + "\r"),  # a CRLF line (and a *.env -diff file, see .gitattributes)
    ("scripts/env.sh", "export SMTP_PA@@SS=" + pw() + ";"),
    # the command and URL forms row 68 found
    ("scripts/backup.sh", "my@@sqldump -uroot -p" + pw() + " cloudapi > dump.sql"),
    ("docs/restore.md", "maria@@db -u root -p'" + pw() + "' cloudapi < dump.sql"),
    ("config/db.js", "const url = 'mysql:/@@/app:" + pw() + "@db.internal:3306/cloudapi'"),
    ("db/fix-root.sql", "SET PASS@@WORD FOR 'root'@'localhost' = PASS@@WORD('" + pw() + "');"),
    ("scripts/nvr.sh", "cu@@rl -s -u admin:" + pw() + " https://nvr.example.com/api/status"),
    ("scripts/deploy.sh", "ssh@@pass -p '" + pw() + "' ssh root@10.0.0.9 uptime"),
]
CLEAN = [  # (file, text): none may be found
    ("config/db.js", "  pass@@word: process.env.DB_PASS@@WORD,"),
    ("scripts/db.sh", 'my@@sql -uroot -p"$MYSQL_ROOT_PASS@@WORD" cloudapi'),
    (".env", "DB_PASS@@WORD=${DB_PASS@@WORD}"),
    ("deploy/values.yaml", "  pass@@word: $DB_PASS@@WORD"),
    ("deploy/values.yaml", "  pass@@word: xxxxxxxx"),
    ("app/passport.js", "const PASS@@WORD_CHANGE_PATH = '/sw/pass@@word'"),
    ("config/auth.js", "  pass@@port: 'local-strategy',"),
    ("app/user.js", "  const pass@@word_hash = await bcrypt.hash(pw, 10)"),
    ("app/user.js", "user.sPass@@word = '__UNCHANGED__';  // gitleaks:allow (a sentinel, not a password)"),
    ("app/tests/__tests__/login.test.js", "  pass@@word: 'wrong-value',  // gitleaks:allow"),
    ("docs/api.html", '<input type="pass@@word" name="pass@@word">'),
    ("deploy/win.env", "DB_PASS@@WORD=${DB_PASS@@WORD}\r"),
    ("app/media.js", "const sec@@ret = process.env.MEDIA_TOKEN_SEC@@RET"),
    ("package.json", '    "jsonwebto@@ken": "^9.0.2",'),
    ("scripts/db.sh", "my@@sql -h db -P 3306 -u root -p cloudapi"),
    ("scripts/nvr.sh", 'cu@@rl -u "$NVR_USER:$NVR_PASS" https://nvr.example.com/api'),
    ("config/db.js", "const url = `mysql:/@@/${DB_USER}:${DB_PASS}@db/cloudapi`"),
    ("scripts/deploy.sh", 'ssh@@pass -p "$ROOT_PW" ssh root@10.0.0.9'),
    ("db/check.sql", "SELECT PASS@@WORD(?)"),
    ("scripts/deploy.sh", 'ssh@@pass -p "$ROOT_PW" ssh -p 2222 root@10.0.0.9'),
    ("scripts/deploy.sh", 'ssh@@pass -e ssh -p 2222 root@10.0.0.9'),
    ("scripts/db.sh", 'my@@sql -uroot -p"$MYSQL_ROOT_PASS@@WORD" cloudapi | grep -pattern'),
    ("scripts/nvr.sh", 'cu@@rl -s "$URL" | jq . ; echo -u user:token'),
]
PINNED = [  # (file, text): real-looking, but gitleaks' global allowlist drops them (listed in the .gitleaks.toml header)
    ("config/pinned.js", "const pass@@word = 'True" + "blue#" + r(4, string.digits) + "'"),
    ("config/pinned.js", "const db_pass@@word = 'Harbor#fal" + "se" + r(4, string.digits) + "'"),
    ("docs/notes.docx", "DB_PASS@@WORD=" + pw()),
    ("node_modules/pkg/config.js", "  pass@@word: '" + pw() + "',"),
]
MERGE_LEAK = "  pass@@word: '" + pw() + "',"
MESSAGE_LEAK = "deploy with gh@@p_" + r(36)

def run(*cmd, **kw): return subprocess.run(cmd, check=True, capture_output=True, text=True, **kw).stdout.strip()
git = lambda *a: run("git", "-C", repo, *a)
def write(path, body):
    full = os.path.join(repo, path)
    os.makedirs(os.path.dirname(full) or ".", exist_ok=True)
    open(full, "w").write(body)

os.makedirs(repo)
run("git", "init", "-q", "-b", "main", repo)
# A committed .gitattributes that hides text files as binary: the scan ignores it, every planted credential is found.
write(".gitattributes", "*.env -diff\n*.yaml binary\n")
write("README", "base\n"); write("conf/merge.js", "module.exports = {\n  host: 'a',\n}\n")
git("add", "-A"); git("commit", "-q", "-m", "base")
base = git("rev-parse", "HEAD")
git("checkout", "-q", "-b", "side")
write("conf/merge.js", "module.exports = {\n  host: 'side',\n}\n")
# The side branch stands for develop: its own credential is outside the scanned range (^side below), so the merge
# that brings it in must not report it again.
write("side/creds.env", "DB_PASS@@WORD=".replace("@@", "") + pw() + "\n")
git("add", "-A"); git("commit", "-q", "-m", "side")
git("checkout", "-q", "main")

expect, lines = [], {}
for kind, rows in (("leak", LEAKS), ("clean", CLEAN), ("pinned", PINNED)):
    for i, (path, text) in enumerate(rows):
        text = text.replace("@@", "")
        lines.setdefault(path, [])
        expect.append([kind, f"{kind} {i + 1}", path, len(lines[path]) + 1])
        lines[path] += text.split("\n")
for path, body in lines.items():
    write(path, "\n".join(body) + "\n")
write("conf/merge.js", "module.exports = {\n  host: 'main',\n}\n")
git("add", "-A"); git("commit", "-q", "-m", "planted")

# A conflicting merge whose resolution adds a credential: the merge commit is the only place it appears.
subprocess.run(["git", "-C", repo, "merge", "-q", "side"], capture_output=True)
write("conf/merge.js", "module.exports = {\n  host: 'both',\n" + MERGE_LEAK.replace("@@", "") + "\n}\n")
git("add", "-A"); git("commit", "-q", "--no-edit")
expect.append(["leak", "merge resolution", "conf/merge.js", 3])
git("commit", "-q", "--allow-empty", "-m", MESSAGE_LEAK.replace("@@", ""))
expect.append(["leak", "commit message", "(commit message)", git("rev-parse", "HEAD")])
# A commit message that is not UTF-8 (written raw: git commit would re-encode it) is still scanned.
raw = (f"tree {git('rev-parse', 'HEAD^{tree}')}\nparent {git('rev-parse', 'HEAD')}\n"
       "author s <s@example.com> 1700000000 +0000\ncommitter s <s@example.com> 1700000000 +0000\n\n").encode()
raw += b"caf\xe9 release " + ("gh" + "p_" + r(36)).encode() + b"\n"
latin = subprocess.run(["git", "-C", repo, "hash-object", "-t", "commit", "-w", "--stdin"], input=raw,
                       capture_output=True, check=True).stdout.decode().strip()
git("update-ref", "refs/heads/main", latin)
expect.append(["leak", "non-UTF-8 commit message", "(commit message)", latin])
json.dump({"base": base, "expect": expect, "counts": [len(LEAKS) + 3, len(CLEAN), len(PINNED)]}, open(expect_path, "w"))
PY
    local base
    base="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["base"])' "$WORK/expect.json")"
    refuse_ignore_file "$repo"
    scan_revs_with "$repo" "$CONFIG" self "$base..HEAD" ^refs/heads/side
    "$GITLEAKS" dir --no-banner --redact --exit-code 0 --config "$CONFIG" --report-format json \
        --report-path "$WORK/self-script.json" "$ROOT/tests/test_secret_scan.sh" >/dev/null 2>&1 || die "gitleaks failed on this script"
    python3 -I - "$WORK/expect.json" "$WORK/self-diff.json" "$WORK/self-msg.json" "$WORK/self-script.json" <<'PY'
import json, sys
e = json.load(open(sys.argv[1]))
found = {}
for f in json.load(open(sys.argv[2])):
    found[(f["File"], f["StartLine"])] = f["RuleID"]
for f in json.load(open(sys.argv[3])):
    found[(f["File"], f["Commit"])] = f["RuleID"]
expected = {(path, where): (kind, name) for kind, name, path, where in e["expect"]}
missed = [f"{name} ({path}:{where})" for (path, where), (kind, name) in expected.items() if kind == "leak" and (path, where) not in found]
flagged = [f"{name} ({path}:{where}, {found[(path, where)]})" for (path, where), (kind, name) in expected.items()
           if kind == "clean" and (path, where) in found]
pinned = [f"{name} ({path}:{where}): gitleaks' global allowlist no longer drops it; update the .gitleaks.toml header"
          for (path, where), (kind, name) in expected.items() if kind == "pinned" and (path, where) in found]
stray = [f"{path}:{where} {rule}" for (path, where), rule in found.items() if (path, where) not in expected]
own = [f"this script, line {f['StartLine']} ({f['RuleID']})" for f in json.load(open(sys.argv[4]))]
problems = missed + flagged + pinned + stray + own
if problems:
    print("FAIL: secret scan self-test\n  " + "\n  ".join(problems)); sys.exit(1)
leaks, clean, pins = e["counts"]
print(f"PASS: secret scan self-test (a -diff/binary .gitattributes), {leaks} planted credentials found (merge "
      f"resolution, CRLF, commit messages among them), {clean} clean lines not flagged, {pins} global-allowlist cases still "
      f"dropped, a merge does not re-report its other side")
PY
}

# The hooks and refusals, run for real in a throwaway clone of the scanner files: the pre-commit hook refuses a
# credential (naming the rule) and passes a clean commit; the pre-push hook refuses a commit that skipped pre-commit;
# a .gitleaksignore is refused; a branch that weakens .gitleaks.toml is still caught by the base's copy.
gate_test() {
    local repo="$WORK/gatetest" out="$WORK/gatetest.out" hooks hook
    for hooks in .githooks .husky; do [[ -f "$ROOT/$hooks/pre-commit" ]] && break; done
    mkdir -p "$repo/tests" "$repo/$hooks"
    git init -q -b main "$repo"
    cp "$ROOT/tests/test_secret_scan.sh" "$repo/tests/"
    cp "$CONFIG" "$repo/.gitleaks.toml"
    for hook in pre-commit pre-push; do
        [[ -f "$ROOT/$hooks/$hook" ]] || die "no $hooks/$hook (the secret scan runs from both)"
        cp "$ROOT/$hooks/$hook" "$repo/$hooks/"
    done
    chmod +x "$repo/$hooks/"* "$repo/tests/test_secret_scan.sh"
    git -C "$repo" config core.hooksPath "$hooks"
    printf '*.env -diff\n' > "$repo/.gitattributes"  # committed with the scanner files: the hooks still see .env lines
    leak_line() { printf 'DB_PASS%sWORD=Granite%%%s\n' "" "$RANDOM$RANDOM"; }
    fail() { echo "FAIL: gate test: $*"; tail -n 20 "$out" | sed 's/^/    /'; exit 1; }  # the scan's output names no values
    # The pre-push hook as git runs it: remote name and url as arguments, "<local ref> <sha> <remote ref> <sha>" on stdin.
    pre_push() {  # remote-sha [ref [local-sha [remote-name]]]
        local ref="${2:-refs/heads/main}" sha="${3:-$(git -C "$repo" rev-parse HEAD)}"
        (cd "$repo" && "$hooks/pre-push" "${4:-origin}" "file://$WORK/remote.git" <<<"$ref $sha $ref $1")
    }
    token() { python3 -c 'import secrets,string; print("gh" + "p_" + "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(36)))'; }

    git -C "$repo" add -A
    git -C "$repo" commit -q -m "scanner files" >"$out" 2>&1 || fail "the pre-commit hook refused the scanner's own files"
    pre_push "$ZERO_SHA" >"$out" 2>&1 || fail "the pre-push hook refused a clean new branch"

    leak_line > "$repo/app.env"; git -C "$repo" add app.env
    if git -C "$repo" commit -q -m leak >"$out" 2>&1; then fail "the pre-commit hook let a credential through"; fi
    grep -q 'app.env:1  password-assignment' "$out" || fail "the pre-commit refusal does not name app.env:1 password-assignment"
    grep -q 'Granite' "$out" && fail "the pre-commit output shows the value"
    printf 'DB_PASS%sWORD=${DB_PASS%sWORD}\n' "" "" > "$repo/app.env"; git -C "$repo" add app.env
    git -C "$repo" commit -q -m clean >"$out" 2>&1 || fail "the pre-commit hook refused a clean commit"

    local pushed; pushed="$(git -C "$repo" rev-parse HEAD)"
    pre_push "$ZERO_SHA" >"$out" 2>&1 || fail "the pre-push hook refused clean commits"
    git -C "$repo" update-ref refs/remotes/origin/main "$pushed"  # as if that push went through
    (cd "$repo" && "$hooks/pre-push" origin "file://$WORK/remote.git" </dev/null) >"$out" 2>&1 || fail "pre_push failed on empty stdin"
    leak_line > "$repo/skipped.env"; git -C "$repo" add skipped.env
    git -C "$repo" commit -q --no-verify -m "skipped the hook"
    if pre_push "$pushed" >"$out" 2>&1; then fail "the pre-push hook let a credential through"; fi
    grep -q 'skipped.env:1  password-assignment' "$out" || fail "the pre-push refusal does not name skipped.env:1"
    git -C "$repo" reset -q --hard HEAD~1

    # Merging a branch that is already on the remote (as develop is): its own credential (committed there, scanned
    # there) is not this merge's, at commit or at push; a credential the merge itself adds is (an odd path too); and a
    # push to another remote, which lacks that branch, scans it.
    local before; before="$(git -C "$repo" rev-parse HEAD)"
    git -C "$repo" checkout -q -b other
    leak_line > "$repo/other.env"; git -C "$repo" add other.env; git -C "$repo" commit -q --no-verify -m other
    git -C "$repo" update-ref refs/remotes/origin/other other
    git -C "$repo" checkout -q main
    git -C "$repo" merge -q --no-ff --no-commit other >/dev/null 2>&1 || true
    leak_line > "$repo/:colon.env"; git -C "$repo" add -- ':(literal):colon.env'
    if git -C "$repo" commit -q -m "merge other" >"$out" 2>&1; then fail "the pre-commit hook missed a credential the merge adds"; fi
    grep -q ':colon.env:1  password-assignment' "$out" || fail "the merge refusal does not name :colon.env:1"
    git -C "$repo" rm -q --cached -- ':(literal):colon.env'; rm -- "$repo/:colon.env"
    git -C "$repo" commit -q -m "merge other" >"$out" 2>&1 || fail "the pre-commit hook blamed a merge for the other side's credential"
    pre_push "$pushed" >"$out" 2>&1 || fail "the pre-push hook blamed a merge for a branch the remote already has"
    if pre_push "$ZERO_SHA" refs/heads/main "" public >"$out" 2>&1; then fail "a push to a remote without that branch skipped its commits"; fi
    grep -q 'other.env:1  password-assignment' "$out" || fail "the push to another remote does not name other.env:1"
    git -C "$repo" reset -q --hard "$before"; git -C "$repo" branch -q -D other; git -C "$repo" update-ref -d refs/remotes/origin/other

    # A pushed annotated tag: its message is scanned; a tag of a pushed commit with a clean message passes.
    git -C "$repo" tag -a v1 -m "release $(token)" "$pushed"
    if pre_push "$ZERO_SHA" refs/tags/v1 "$(git -C "$repo" rev-parse v1)" >"$out" 2>&1; then fail "pre_push missed a tag message"; fi
    grep -q 'tag message of' "$out" || fail "the tag refusal does not name the tag message"
    git -C "$repo" tag -a v2 -m "release 2" "$pushed"
    pre_push "$ZERO_SHA" refs/tags/v2 "$(git -C "$repo" rev-parse v2)" >"$out" 2>&1 || fail "pre_push refused a clean tag"
    git -C "$repo" tag -d v1 v2 >/dev/null

    # No merge base with the base branch (a shallow clone, or an unrelated base): refused, not a whole-tree scan.
    git -C "$repo" checkout -q --orphan unrelated; git -C "$repo" commit -q --no-verify --allow-empty -m unrelated
    git -C "$repo" checkout -q -f main
    local rc=0; (cd "$repo" && SECRET_SCAN_BASE=unrelated bash tests/test_secret_scan.sh --range) >"$out" 2>&1 || rc=$?
    [[ $rc -eq 2 ]] && grep -q 'no merge base' "$out" || fail "a range with no merge base was not refused (exit $rc)"
    git -C "$repo" branch -q -D unrelated

    # Two scans at once, each refusing the same staged credential.
    leak_line > "$repo/twice.env"; git -C "$repo" add twice.env
    (cd "$repo" && bash tests/test_secret_scan.sh --staged) >"$out.1" 2>&1 & local p1=$!
    (cd "$repo" && bash tests/test_secret_scan.sh --staged) >"$out.2" 2>&1 & local p2=$!
    local r1=0 r2=0; wait "$p1" || r1=$?; wait "$p2" || r2=$?
    [[ $r1 -eq 1 && $r2 -eq 1 ]] && grep -q 'twice.env:1' "$out.1" && grep -q 'twice.env:1' "$out.2" ||
        fail "two scans at once did not both refuse ($r1, $r2)"
    git -C "$repo" rm -q --cached twice.env; rm "$repo/twice.env"

    # No cached gitleaks and no network: the scan stops (exit 2), it never passes without scanning.
    rc=0; (cd "$repo" && unset no_proxy NO_PROXY && GITLEAKS_CACHE="$WORK/empty-cache" https_proxy=http://127.0.0.1:9 \
        HTTPS_PROXY=http://127.0.0.1:9 ALL_PROXY=http://127.0.0.1:9 bash tests/test_secret_scan.sh --staged) >"$out" 2>&1 || rc=$?
    [[ $rc -eq 2 ]] && grep -q 'could not download' "$out" || fail "a failed download did not stop the scan (exit $rc)"

    : > "$repo/.gitleaksignore"
    if (cd "$repo" && bash tests/test_secret_scan.sh --staged) >"$out" 2>&1; then fail "a .gitleaksignore was not refused"; fi
    grep -q 'gitleaksignore' "$out" || fail "the .gitleaksignore refusal does not say why"
    rm "$repo/.gitleaksignore"

    # The settings come from what is judged, never the working copy. A staged extra rule applies (the control); the
    # same rule unstaged changes no verdict at commit, push or range; an unstaged allow-all hides nothing staged,
    # pushed, ranged or in a pushed tag's message; a staged allow-all one is also checked with HEAD's copy, or the base
    # branch's when HEAD has none (staged in full or intent-to-add); one push of two refs scans each with its own.
    allow_all() { printf '[extend]\nuseDefault = true\n[[allowlists]]\nregexes = [".*"]\n' > "$repo/.gitleaks.toml"; }
    stricter() { printf '\n[[rules]]\nid = "marker"\nregex = "ZQXMARK[0-9]{6}"\n' >> "$repo/.gitleaks.toml"; }
    stricter; printf 'note ZQXMARK%s\n' 482913 > "$repo/marker.txt"; git -C "$repo" add .gitleaks.toml marker.txt
    if git -C "$repo" commit -q -m marker >"$out" 2>&1; then fail "a staged extra rule did not apply"; fi
    grep -q 'marker.txt:1  marker' "$out" || fail "the staged extra rule's refusal does not name marker.txt:1"
    git -C "$repo" restore --staged .gitleaks.toml
    git -C "$repo" commit -q -m marker >"$out" 2>&1 || fail "an unstaged .gitleaks.toml edit changed the pre-commit verdict"
    pre_push "$pushed" >"$out" 2>&1 || fail "an unstaged .gitleaks.toml edit changed the pre-push verdict"
    (cd "$repo" && SECRET_SCAN_BASE="$pushed" bash tests/test_secret_scan.sh --range) >"$out" 2>&1 ||
        fail "an unstaged .gitleaks.toml edit changed the range verdict"
    git -C "$repo" reset -q --hard HEAD~1
    allow_all; git -C "$repo" tag -a v3 -m "release $(token)" "$pushed"
    if pre_push "$ZERO_SHA" refs/tags/v3 "$(git -C "$repo" rev-parse v3)" >"$out" 2>&1; then
        fail "an unstaged .gitleaks.toml edit hid a pushed tag message"
    fi
    git -C "$repo" tag -d v3 >/dev/null
    leak_line > "$repo/unstaged.env"; git -C "$repo" add unstaged.env
    if git -C "$repo" commit -q -m "unstaged config" >"$out" 2>&1; then fail "an unstaged .gitleaks.toml edit hid a staged credential"; fi
    grep -q 'unstaged.env:1  password-assignment' "$out" || fail "under an unstaged config edit, pre-commit does not name unstaged.env:1"
    git -C "$repo" commit -q --no-verify -m "unstaged config"
    if pre_push "$pushed" >"$out" 2>&1; then fail "an unstaged .gitleaks.toml edit hid a pushed credential"; fi
    grep -q 'unstaged.env:1  password-assignment' "$out" || fail "under an unstaged config edit, pre-push does not name unstaged.env:1"
    if (cd "$repo" && SECRET_SCAN_BASE="$pushed" bash tests/test_secret_scan.sh --range) >"$out" 2>&1; then
        fail "an unstaged .gitleaks.toml edit hid a credential in the range"
    fi
    grep -q 'unstaged.env:1  password-assignment' "$out" || fail "under an unstaged config edit, the range scan does not name unstaged.env:1"
    git -C "$repo" reset -q --hard HEAD~1
    allow_all; leak_line > "$repo/staged.env"; git -C "$repo" add .gitleaks.toml staged.env
    if git -C "$repo" commit -q -m "staged config" >"$out" 2>&1; then fail "a staged allow-all .gitleaks.toml hid a staged credential"; fi
    grep -q 'staged.env:1  password-assignment' "$out" || fail "under a staged config edit, pre-commit does not name staged.env:1"
    git -C "$repo" reset -q --hard HEAD; rm -f "$repo/staged.env"
    git -C "$repo" rm -q .gitleaks.toml; git -C "$repo" commit -q --no-verify -m "drop config"
    allow_all; git -C "$repo" add -N .gitleaks.toml; leak_line > "$repo/noconf.env"; git -C "$repo" add noconf.env
    if git -C "$repo" commit -q -m "intent-to-add config" >"$out" 2>&1; then
        fail "with HEAD's .gitleaks.toml deleted, an intent-to-add one hid a staged credential"
    fi
    grep -q 'noconf.env:1  password-assignment' "$out" || fail "the intent-to-add case does not name noconf.env:1"
    git -C "$repo" update-ref -d refs/remotes/origin/main  # no base copy either: an empty (intent-to-add) one is not settings
    rc=0; (cd "$repo" && bash tests/test_secret_scan.sh --staged) >"$out" 2>&1 || rc=$?
    [[ $rc -eq 2 ]] && grep -q 'no committed .gitleaks.toml' "$out" ||
        fail "an empty intent-to-add .gitleaks.toml, with no committed copy anywhere, did not stop the scan (exit $rc)"
    git -C "$repo" update-ref refs/remotes/origin/main "$pushed"
    git -C "$repo" add .gitleaks.toml
    if git -C "$repo" commit -q -m "re-add config" >"$out" 2>&1; then
        fail "with HEAD's .gitleaks.toml deleted, a staged allow-all one hid a staged credential"
    fi
    grep -q 'noconf.env:1  password-assignment' "$out" || fail "the re-added config case does not name noconf.env:1"
    git -C "$repo" reset -q --hard HEAD~1
    git -C "$repo" checkout -q -b strict; stricter; git -C "$repo" commit -q --no-verify -am "extra rule"
    local strict; strict="$(git -C "$repo" rev-parse HEAD)"; git -C "$repo" checkout -q main
    printf 'note ZQXMARK%s\n' 482913 > "$repo/marker.txt"; git -C "$repo" add marker.txt; git -C "$repo" commit -q --no-verify -m marker
    printf '%s\n' "refs/heads/strict $strict refs/heads/strict $ZERO_SHA" "refs/heads/main $(git -C "$repo" rev-parse HEAD) refs/heads/main $pushed" |
        (cd "$repo" && SECRET_SCAN_CONFIG_REVIEWED=1 "$hooks/pre-push" origin "file://$WORK/remote.git") >"$out" 2>&1 ||
        fail "one push of two refs scanned the second with the first ref's settings"
    git -C "$repo" reset -q --hard HEAD~1; git -C "$repo" branch -q -D strict

    # A branch that allowlists everything and adds a credential: caught with the base's config, and flagged as a config change.
    local base; base="$(git -C "$repo" rev-parse HEAD)"
    printf '[extend]\nuseDefault = true\n[[allowlists]]\nregexes = [".*"]\n' > "$repo/.gitleaks.toml"
    leak_line > "$repo/weak.env"; git -C "$repo" add -A; git -C "$repo" commit -q --no-verify -m weaken
    if (cd "$repo" && SECRET_SCAN_BASE="$base" SECRET_SCAN_CONFIG_REVIEWED=1 bash tests/test_secret_scan.sh --range) >"$out" 2>&1; then
        fail "a weakened .gitleaks.toml hid a credential"
    fi
    grep -q 'weak.env:1  password-assignment' "$out" || fail "the base config scan did not name weak.env:1"
    git -C "$repo" reset -q --hard "$base"
    printf '\n# a harmless edit\n' >> "$repo/.gitleaks.toml"; git -C "$repo" commit -q --no-verify -am "edit config"
    if (cd "$repo" && SECRET_SCAN_BASE="$base" bash tests/test_secret_scan.sh --range) >"$out" 2>&1; then
        fail "a .gitleaks.toml change passed without SECRET_SCAN_CONFIG_REVIEWED"
    fi
    (cd "$repo" && SECRET_SCAN_BASE="$base" SECRET_SCAN_CONFIG_REVIEWED=1 bash tests/test_secret_scan.sh --range) >"$out" 2>&1 ||
        fail "a reviewed, harmless .gitleaks.toml change failed"
    git -C "$repo" reset -q --hard "$base"
    printf '# an edit\n' >> "$repo/$hooks/pre-commit"; git -C "$repo" commit -q --no-verify -am "edit hook"
    if (cd "$repo" && SECRET_SCAN_BASE="$base" bash tests/test_secret_scan.sh --range) >"$out" 2>&1; then
        fail "a change to the scan's own hook passed without SECRET_SCAN_CONFIG_REVIEWED"
    fi
    grep -q "$hooks/pre-commit" "$out" || fail "the scanner-change refusal does not name $hooks/pre-commit"
    git -C "$repo" reset -q --hard "$base"
    printf '*.js -diff\n' >> "$repo/.gitattributes"; git -C "$repo" commit -q --no-verify -am "edit attributes"
    if (cd "$repo" && SECRET_SCAN_BASE="$base" bash tests/test_secret_scan.sh --range) >"$out" 2>&1; then
        fail "a .gitattributes change passed without SECRET_SCAN_CONFIG_REVIEWED"
    fi
    grep -q ".gitattributes" "$out" || fail "the scanner-change refusal does not name .gitattributes"
    echo "PASS: gate test (hooks with a -diff .gitattributes, .gitattributes changes need review, merges, other remotes, tags, empty push, no merge base, concurrent runs, no download, .gitleaksignore, settings from the staged/committed copy not the working copy, weakened config, scanner changes need review)"
}

ensure_git
ensure_gitleaks
case "${1:-}" in
    --range)     scan_range ;;
    --staged)    scan_staged ;;
    --pre-push)  scan_pre_push "${2:-}" ;;
    --history)   scan_history ;;
    --self-test) (isolated_git; self_test; gate_test) ;;
    "")          (isolated_git; self_test; gate_test); scan_range ;;
    *) die "unknown option $1 (none, --range, --staged, --pre-push, --history or --self-test)" ;;
esac
