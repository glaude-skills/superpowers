#!/usr/bin/env bash
# Tests for skills/finishing-a-development-branch/scripts/sweep-worktrees.
# Builds one throwaway repo with a worktree per case, then checks what the
# report says, what --remove deletes, and what survives in the archive.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SWEEP="$(cd "$SCRIPT_DIR/../.." && pwd)/skills/finishing-a-development-branch/scripts/sweep-worktrees"

FAILURES=0
pass() { echo "  [PASS] $1"; }
fail() {
    echo "  [FAIL] $1"
    FAILURES=$((FAILURES + 1))
}
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

T=$(mktemp -d)
HOLDER=""
cleanup() {
    [[ -n $HOLDER ]] && kill "$HOLDER" 2>/dev/null
    rm -rf "$T"
}
trap cleanup EXIT

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
is_windows() { case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) return 0 ;; *) return 1 ;; esac; }
link_dir() { # link_dir TARGET LINK: a junction on Windows, a symlink elsewhere
    if is_windows; then
        MSYS_NO_PATHCONV=1 cmd /c mklink /J "$(cygpath -w "$2")" "$(cygpath -w "$1")" >/dev/null
    else
        ln -s "$1" "$2"
    fi
}

git init -q --bare "$T/origin.git"
git init -q -b main "$T/repo"
cd "$T/repo" || exit 1
git remote add origin "$T/origin.git"
printf 'tmp/\nnode_modules/\n' > .gitignore
echo one > tracked.txt
git add . && git commit -qm base && git push -q origin main
git fetch -q origin

add() { git worktree add -q -b "$1" "$T/wt/$1" origin/main 2>/dev/null; }
mkdir -p "$T/wt" "$T/outside"
echo precious > "$T/outside/original.txt"

add merged-clean
add merged-files
mkdir -p "$T/wt/merged-files/tmp/deep dir" "$T/wt/merged-files/node_modules/x"
echo ignored > "$T/wt/merged-files/tmp/deep dir/한글 이름.txt"
echo untracked > "$T/wt/merged-files/note.md"
echo cache > "$T/wt/merged-files/node_modules/x/i.js"
echo two >> "$T/wt/merged-files/tracked.txt"
add merged-link
mkdir -p "$T/wt/merged-link/tmp"
link_dir "$T/outside" "$T/wt/merged-link/tmp/out"
add pushed
(cd "$T/wt/pushed" && echo p > p.txt && git add p.txt && git commit -qm p && git push -q origin pushed)
add unpushed
(cd "$T/wt/unpushed" && echo u > u.txt && git add u.txt && git commit -qm u)
add locked
git worktree lock "$T/wt/locked"
add nested
git init -q "$T/wt/nested/inner"
add busy
add recent
add fresh-file
# Every worktree but "recent" was last touched long ago.
for w in merged-clean merged-files merged-link pushed unpushed locked nested busy fresh-file; do
    find "$T/wt/$w" -type f -exec touch -t 202001010000 {} +
    touch -t 202001010000 "$T/repo/.git/worktrees/$w/HEAD" "$T/repo/.git/worktrees/$w/logs/HEAD"
done
mkdir -p "$T/wt/fresh-file/tmp" && echo now > "$T/wt/fresh-file/tmp/log"
# A process whose command line names the "busy" worktree.
bash -c 'while :; do sleep 1; done' "$T/wt/busy/run" &
HOLDER=$!

echo "sweep-worktrees: report"
out=$(bash "$SWEEP" 2>&1)
row() { grep -E "^$1 .*/wt/$2( |\$)" <<<"$out" >/dev/null; }
check "merged worktrees are removable" 'row removable merged-clean && row removable merged-files && row removable merged-link'
check "pushed but unmerged is kept" 'row keep pushed'
check "unpushed is kept" 'row keep unpushed'
check "locked is kept" 'row keep locked'
check "nested repository is kept" 'row keep nested'
check "worktree named by a running process is kept" 'row keep busy'
check "a recent checkout is kept" 'row keep recent'
check "a recently written ignored file keeps it" 'row keep fresh-file'
check "the main checkout is not listed" '! grep -qE "/repo( |\$)" <<<"$out"'
check "a report deletes nothing" '[[ $(git worktree list | wc -l) -eq 11 ]]'

# A drive that records no owner: Git trusts the main checkout only.
printf '[safe]\n\tdirectory = %s\n' "$(git rev-parse --show-toplevel)" > "$T/gitconfig"
out=$(GIT_TEST_ASSUME_DIFFERENT_OWNER=1 GIT_CONFIG_GLOBAL="$T/gitconfig" bash "$SWEEP" --no-fetch 2>&1)
check "a worktree on a drive without owners is still judged" 'row removable merged-clean && row keep unpushed && ! grep -q "cannot read" <<<"$out"'

echo "sweep-worktrees: usage"
bash "$SWEEP" --remove --all >/dev/null 2>&1
rc=$?
check "--remove without --archive is refused" '[[ $rc -eq 2 && -d $T/wt/merged-files ]]'

echo "sweep-worktrees: an archive that cannot be written"
echo blocker > "$T/not-a-dir"
bash "$SWEEP" --archive "$T/not-a-dir" --remove "$T/wt/merged-files" >/dev/null 2>&1
rc=$?
check "exits non-zero and keeps the worktree" '[[ $rc -ne 0 && -f $T/wt/merged-files/note.md ]]'

echo "sweep-worktrees: --remove --all"
out=$(bash "$SWEEP" --archive "$T/archive" --remove --all 2>&1)
A=$(echo "$T"/archive/merged-files-*)
check "merged worktrees are gone" '[[ ! -e $T/wt/merged-clean && ! -e $T/wt/merged-files && ! -e $T/wt/merged-link ]]'
check "the rest is still there" '[[ -d $T/wt/pushed && -d $T/wt/unpushed && -d $T/wt/locked && -d $T/wt/nested && -d $T/wt/busy && -d $T/wt/recent && -d $T/wt/fresh-file ]]'
check "ignored file archived, name intact" '[[ $(cat "$A/tmp/deep dir/한글 이름.txt") == ignored ]]'
check "untracked file archived" '[[ $(cat "$A/note.md") == untracked ]]'
check "tracked edit archived as a patch" 'grep -q "^+two" "$A/_uncommitted.patch"'
check "node_modules is not archived" '[[ ! -e $A/node_modules ]]'
check "origin of the archive is recorded" 'grep -q "wt/merged-files" "$A/_worktree.txt" && grep -q "$(git rev-parse origin/main)" "$A/_worktree.txt"'
check "the link target outside survives" '[[ $(cat "$T/outside/original.txt") == precious ]]'
check "the link is recorded" 'grep -q "tmp/out" "$T"/archive/merged-link-*/_links.txt'
check "branches stay" 'git rev-parse -q --verify merged-files >/dev/null'

echo "sweep-worktrees: named worktrees"
bash "$SWEEP" --archive "$T/archive" --remove "$T/wt/pushed" >/dev/null 2>&1
check "a pushed worktree goes when named" '[[ ! -e $T/wt/pushed ]]'
bash "$SWEEP" --archive "$T/archive" --remove "$T/wt/unpushed" >/dev/null 2>&1
rc=$?
check "an unpushed worktree stays even when named" '[[ $rc -ne 0 && -f $T/wt/unpushed/u.txt ]]'
bash "$SWEEP" --archive "$T/archive" --remove "$T/wt/busy" >/dev/null 2>&1
check "a busy worktree stays even when named" '[[ -d $T/wt/busy ]]'

echo "sweep-worktrees: a worktree this session just finished"
bash "$SWEEP" --archive "$T/archive" --remove "$T/wt/recent" >/dev/null 2>&1
check "naming it is not enough within the idle hours" '[[ -d $T/wt/recent ]]'
bash "$SWEEP" --archive "$T/archive" --idle-hours 0 --remove "$T/wt/recent" "$T/wt/fresh-file" >/dev/null 2>&1
check "--idle-hours 0 removes it" '[[ ! -e $T/wt/recent && ! -e $T/wt/fresh-file ]]'
check "and archives what it just wrote" '[[ $(cat "$T"/archive/fresh-file-*/tmp/log) == now ]]'

echo
if [[ $FAILURES -eq 0 ]]; then echo "All sweep-worktrees tests passed"; else echo "$FAILURES sweep-worktrees test(s) failed"; exit 1; fi
