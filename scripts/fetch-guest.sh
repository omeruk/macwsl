#!/bin/sh
# Downloads the guest kernel and initramfs built by the Guest workflow, verifies them, and
# installs them where mawd looks for them.
#
# Usage: scripts/fetch-guest.sh [<branch>]   (default: main)
#
# Takes the maw-guest artifact of the newest successful Guest workflow run on <branch>, from this
# repository, and installs it only if its files match this checkout's HEAD: the run's commit is
# HEAD, or an ancestor of HEAD with no path that .github/workflows/guest.yml watches changed
# since. Verifies every file against its SHA256SUMS and the manifest's commit, and installs the
# files into ~/Library/Application Support/maw/kernel/. Requires the GitHub CLI (`gh`), signed in.
#
# Environment:
#   MAW_KERNEL_DIR  install directory (default: ~/Library/Application Support/maw/kernel)

set -eu
# Paths such as Guest/** are patterns for git, never for the shell.
set -f

branch=${1:-main}
if [ "$#" -gt 1 ] || [ "$branch" = -h ] || [ "$branch" = --help ]; then
    sed -n '5,14s/^# \{0,1\}//p' "$0" >&2
    exit 64
fi
kernel_dir=${MAW_KERNEL_DIR:-$HOME/Library/Application Support/maw/kernel}
case $kernel_dir in
    /*) ;;
    *) kernel_dir=$PWD/$kernel_dir ;;
esac
files="Image initramfs.cpio.gz kernel.config manifest.json SHA256SUMS"
# The Guest runs that one search reads at most, in pages of 100, newest first.
maximum_pages=10

fail() {
    echo "fetch-guest: $*" >&2
    exit 1
}

note() {
    echo "fetch-guest: $*"
}

# The first 12 characters of a commit.
short() {
    printf '%s' "$1" | cut -c 1-12
}

# The checkout is the one this script belongs to, also when it runs through a symbolic link;
# gh's {owner}/{repo} resolve from it too.
script=$(realpath "$0")
repository=$(CDPATH='' cd -- "$(dirname -- "$script")/.." && pwd -P)
cd "$repository"
top=$(git rev-parse --show-toplevel 2> /dev/null) || top=""
[ "$top" = "$repository" ] ||
    fail "$repository is not a git checkout. The script installs only guest files that match" \
        "the checkout's HEAD, so run it from the repository's working tree."
head=$(git rev-parse --verify --quiet 'HEAD^{commit}') ||
    fail "the checkout has no commit at HEAD."
checked_out=$(git symbolic-ref --quiet --short HEAD) || checked_out=""
[ "$(git rev-parse --is-shallow-repository)" = false ] ||
    fail "the checkout is a shallow clone, whose history cannot show which runs match HEAD." \
        "Run 'git fetch --unshallow', then try again."

# The paths that the Guest workflow watches, from HEAD's committed guest.yml, so that an edit
# in the working tree cannot change the list that the checks use: the entries of its
# `paths: &guest-paths` list, read past blank lines and comments as GitHub reads them. GitHub
# matches them as globs, where ** crosses directories and * does not; git's :(glob) pathspecs
# match them the same way.
workflow=$(git show 'HEAD:.github/workflows/guest.yml' 2> /dev/null) ||
    fail "HEAD has no .github/workflows/guest.yml."
guest_paths=$(printf '%s\n' "$workflow" | awk '
    found && /^[[:space:]]*(#.*)?$/ { next }
    found && /^[[:space:]]*- / {
        entry = $0
        sub(/^[[:space:]]*- /, "", entry)
        sub(/[[:space:]]+#.*$/, "", entry)
        sub(/[[:space:]]+$/, "", entry)
        if (entry ~ /^'\''.*'\''$/ || entry ~ /^".*"$/) {
            entry = substr(entry, 2, length(entry) - 2)
        }
        print entry
        next
    }
    found { exit }
    /paths: &guest-paths[[:space:]]*$/ { found = 1 }
')
unreadable="could not read the paths: &guest-paths list of HEAD's .github/workflows/guest.yml."
# Every entry is one word: the pathspecs below are split on white space.
if printf '%s\n' "$guest_paths" | grep -Eq "^\$|[[:space:]'\"]"; then
    fail "$unreadable"
fi
case " $(printf '%s' "$guest_paths" | tr '\n' ' ') " in
    *" Guest/** "*) ;;
    *) fail "$unreadable" ;;
esac
# GitHub reads an entry that starts with ! as an exclusion, and git would not.
case "
$guest_paths" in
    *"
!"*) fail "the paths: &guest-paths list of HEAD's .github/workflows/guest.yml excludes a" \
        "path with !, which this script cannot match as GitHub does." ;;
esac
# GitHub gives ** a meaning in any position, and ?, +, and [ ] their own; git's :(glob) agrees
# only on ** as a whole path component, and on *.
for path in $guest_paths; do
    case $(printf '/%s/\n' "$path" | sed 's#/\*\*/#/#g') in
        *'**'* | *'?'* | *'+'* | *'['* | *']'*)
            fail "the paths: &guest-paths list of HEAD's .github/workflows/guest.yml has the" \
                "entry $path, whose pattern this script cannot match as GitHub does." ;;
    esac
done
pathspecs=$(for path in $guest_paths; do printf ':(glob)%s\n' "$path"; done)
runs_start="Guest runs start only for pull requests and pushes to main."

# Uncommitted changes to a Guest path would go into the daemon that scripts/sign-dev.sh builds,
# but into no Guest run.
# git status leaves out ignored files, but SwiftPM compiles a source file in an ignored directory
# such as build/ all the same; Guest/ is built by Guest/build.sh, whose output is ignored.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Writes git status for the given arguments to $work/status, one entry a line, names unquoted;
# a failure of git status ends the script rather than pass for a clean tree.
status() {
    git status --porcelain -z --no-renames --untracked-files=all "$@" > "$work/status.z" ||
        fail "could not read the status of the working tree with git status."
    tr '\0' '\n' < "$work/status.z" > "$work/status"
}
status -- $pathspecs
dirty=$(cut -c 4- "$work/status")
source_pathspecs=$(printf '%s\n' "$pathspecs" | grep -v '^:(glob)Guest/' || true)
ignored=""
if [ -n "$source_pathspecs" ]; then
    status --ignored -- $source_pathspecs
    # SwiftPM skips hidden files, such as the ._ files that macOS writes on other volumes.
    ignored=$(sed -n 's/^!! //p' "$work/status" | grep -Ev '(^|/)\.' |
        grep -E '\.(swift|c|cc|cpp|h|m|mm|s|S|modulemap)$' || true)
fi
dirty=$(printf '%s\n%s\n' "$dirty" "$ignored" | grep . || true)
if [ -n "$dirty" ]; then
    fail "these paths that the Guest workflow builds from have uncommitted changes, which no" \
        "Guest run contains: $(printf '%s\n' "$dirty" | tr '\n' ' ')Commit and push them and" \
        "wait for their Guest run, or stash them, then try again; $runs_start"
fi
# The newest commit in HEAD's history that changed a Guest path: a run whose commit includes it
# and is HEAD, or an ancestor of HEAD, built files that match HEAD.
last_change=$(git rev-list -1 HEAD -- $pathspecs)

command -v gh > /dev/null 2>&1 ||
    fail "the GitHub CLI (gh) is not installed. Install it from https://cli.github.com."
gh auth status > /dev/null 2>&1 || fail "the GitHub CLI is not signed in. Run 'gh auth login'."

# Where a commit stands against HEAD: equal, ancestor, ahead, diverged, or missing.
relation_to_head() {
    if [ "$1" = "$head" ]; then
        echo equal
    elif ! git cat-file -e "$1^{commit}" 2> /dev/null; then
        echo missing
    elif git merge-base --is-ancestor "$1" "$head"; then
        echo ancestor
    elif git merge-base --is-ancestor "$head" "$1"; then
        echo ahead
    else
        echo diverged
    fi
}

# Advice that names the newest listed run of this repository whose commit includes
# $last_change and is HEAD, an ancestor of HEAD, or ahead of HEAD; nothing if there is none.
advice_on_run() {
    [ -n "$last_change" ] || return 0
    while read -r id commit status conclusion created url origin; do
        [ "$origin" = same ] || continue
        git cat-file -e "$commit^{commit}" 2> /dev/null || continue
        git merge-base --is-ancestor "$last_change" "$commit" || continue
        case $(relation_to_head "$commit") in
            equal | ancestor) pull="" ;;
            ahead) pull=" run 'git pull --ff-only'," ;;
            *) continue ;;
        esac
        which="Guest run $id of $(short "$commit"), which includes $(short "$last_change"),"
        if [ "$status" != completed ]; then
            echo "$which is $status: wait for it ($url),$pull then try again."
        elif [ "$conclusion" = success ]; then
            echo "$which succeeded:$pull then try again."
        else
            echo "$which ended with '$conclusion': look at $url."
        fi
        return 0
    done < "$work/runs"
}

# The Guest workflow's runs on the branch, newest first, page by page, until the first that
# succeeded in this repository and that HEAD contains: built from HEAD or from an ancestor of
# HEAD. Runs from forks, runs without a head repository, and runs that are queued, in progress,
# failed, or cancelled are passed over; newer successful runs that HEAD does not contain are
# skipped and named. Each line: id, commit, status, conclusion, creation time, URL, and "same"
# for a run of this repository.
: > "$work/runs"
: > "$work/skipped"
run=""
stale=""
page=1
while [ "$page" -le "$maximum_pages" ]; do
    listed=$(gh api --method GET 'repos/{owner}/{repo}/actions/workflows/guest.yml/runs' \
        -f branch="$branch" -f per_page=100 -f page="$page" \
        --jq '.workflow_runs[] | [.id, .head_sha, .status, (.conclusion // "none"),
            .created_at, .html_url,
            (if .head_repository != null and .repository != null
                and .head_repository.full_name == .repository.full_name
             then "same" else "other" end)] | map(tostring) | join(" ")') ||
        fail "could not list the Guest workflow's runs on branch '$branch' (page $page)."
    [ -n "$listed" ] || break
    # Commits go to git as arguments: only full commit ids are accepted.
    printf '%s\n' "$listed" | awk 'NF != 7 || $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9a-f]+$/ ||
        length($2) != 40 { exit 1 }' ||
        fail "the runs API listed a Guest run on branch '$branch' (page $page) that this script" \
            "cannot read."
    # Runs created while the script reads move older runs to later pages: a run read twice
    # counts once.
    printf '%s\n' "$listed" | awk -v runs="$work/runs" '
        BEGIN { while ((getline line < runs) > 0) { split(line, field, " "); seen[field[1]] = 1 } }
        !($1 in seen) { seen[$1] = 1; print }' > "$work/page"
    cat "$work/page" >> "$work/runs"
    while read -r id commit status conclusion created url origin; do
        [ "$conclusion" = success ] && [ "$origin" = same ] || continue
        relation=$(relation_to_head "$commit")
        case $relation in
            equal)
                run="$id $commit $created $url $relation"
                break
                ;;
            ancestor)
                if git diff --quiet "$commit" "$head" -- $pathspecs; then
                    run="$id $commit $created $url $relation"
                    break
                fi
                # The API lists runs by creation time, not by commit: an older run may still
                # have built a later commit whose files match HEAD.
                [ -n "$stale" ] || stale="$id $commit $created $url $relation"
                relation=stale
                ;;
        esac
        echo "$id $commit $relation" >> "$work/skipped"
    done < "$work/page"
    [ -z "$run" ] || break
    page=$((page + 1))
done
count=$(grep -c . "$work/runs" || true)
if [ "$count" = 1 ]; then
    listed="1 run listed"
else
    listed="$count runs listed"
fi
if [ "$page" -gt "$maximum_pages" ]; then
    listed="$listed, the most that the script reads"
fi
# Without a run whose files match HEAD, the newest successful ancestor's refusal below says
# which Guest path changed.
[ -n "$run" ] || run=$stale

if [ -z "$run" ]; then
    advice=""
    wait_advice=yes
    if [ -s "$work/skipped" ]; then
        read -r id commit relation < "$work/skipped"
        newest="the newest successful Guest run on '$branch', $id, built $(short "$commit"),"
        case $relation in
            missing)
                reason="$newest which is not in this repository."
                advice="Run 'git fetch', then try again."
                wait_advice=""
                ;;
            ahead)
                reason="$newest which is ahead of HEAD $(short "$head")."
                wait_advice=""
                if [ "$branch" = "$checked_out" ]; then
                    advice="Run 'git pull --ff-only', then try again."
                elif [ -n "$checked_out" ]; then
                    advice="Check out '$branch' and run 'git pull --ff-only', or run"
                    advice="$advice scripts/fetch-guest.sh $checked_out."
                else
                    advice="Check out '$branch' and run 'git pull --ff-only'."
                fi
                ;;
            *)
                reason="$newest which is on another line of history than HEAD $(short "$head")."
                if [ "$branch" = "$checked_out" ]; then
                    advice="Push HEAD and wait for its Guest run, then try again; $runs_start"
                else
                    advice="Check out the branch whose guest files you want, or pass the branch"
                    advice="$advice that is checked out."
                fi
                ;;
        esac
        reason="$reason No other successful run was built from HEAD or an ancestor of it"
        reason="$reason ($listed)."
    elif [ "$page" -gt "$maximum_pages" ]; then
        reason="none of the newest $count Guest workflow runs on branch '$branch' succeeded in"
        reason="$reason this repository."
    else
        reason="no successful Guest workflow run of this repository found on branch '$branch'"
        reason="$reason ($listed)."
    fi
    # The listed runs are of the branch asked for: they help only when it is checked out.
    if [ -n "$wait_advice" ] && [ "$branch" = "$checked_out" ]; then
        run_advice=$(advice_on_run)
        [ -z "$run_advice" ] || advice=$run_advice
    fi
    fail "$reason${advice:+ $advice}"
fi
set -- $run
run_id=$1 run_commit=$2 created_at=$3 run_url=$4 relation=$5
echo "fetch-guest: run $run_id on '$branch', commit $(short "$run_commit"), $created_at"

if [ "$branch" != "$checked_out" ]; then
    if [ -n "$checked_out" ]; then
        note "'$branch' is not the checked-out branch, '$checked_out'; its run is checked" \
            "against HEAD $(short "$head") all the same."
    else
        note "HEAD $(short "$head") is detached; the run of '$branch' is checked against it."
    fi
fi
while read -r id commit skipped_relation; do
    [ "$id" != "$run_id" ] || break
    case $skipped_relation in
        missing) where="which is not in this repository" ;;
        ahead) where="which is ahead of HEAD" ;;
        stale) where="whose files do not match HEAD" ;;
        *) where="which is on another line of history" ;;
    esac
    note "skipped the newer successful run $id of $(short "$commit"), $where."
done < "$work/skipped"

# The run's files match HEAD when the run built HEAD, or an ancestor of HEAD with the same
# content at every Guest path.
if [ "$relation" = ancestor ]; then
    if ! git diff --quiet "$run_commit" "$head" -- $pathspecs; then
        changed_paths=$(git diff --name-only "$run_commit" "$head" -- $pathspecs | head -n 5 |
            tr '\n' ' ')
        reason="a path that the Guest workflow builds from changed after the run's commit"
        reason="$reason $(short "$run_commit"): $changed_paths(last in $(short "$last_change")),"
        reason="$reason so the run's files do not match HEAD $(short "$head")."
        if [ "$branch" != "$checked_out" ]; then
            # A run of the change may exist, but on another branch than the one asked for.
            if [ -n "$checked_out" ]; then
                fail "$reason Run scripts/fetch-guest.sh $checked_out."
            fi
            fail "$reason HEAD is detached: check out the branch whose guest files you want."
        fi
        run_advice=$(advice_on_run)
        if [ -z "$run_advice" ]; then
            run_advice="No Guest run on '$branch' includes $(short "$last_change"): push it and"
            run_advice="$run_advice wait for its Guest run, or run 'git fetch' and check that its"
            run_advice="$run_advice Guest run started; $runs_start"
        fi
        fail "$reason $run_advice"
    fi
    note "run $run_id built $(short "$run_commit"), an ancestor of HEAD $(short "$head"); no" \
        "path that the Guest workflow builds from changed between them, so its files match HEAD."
fi

gh run download "$run_id" --name maw-guest --dir "$work/download" ||
    fail "could not download the maw-guest artifact of run $run_id ($run_url). If it has" \
        "expired, run 'gh workflow run guest.yml --ref $branch', wait for that run, then try" \
        "again."

for file in $files; do
    [ -f "$work/download/$file" ] || fail "the artifact of run $run_id has no $file."
done
for file in Image initramfs.cpio.gz kernel.config manifest.json; do
    awk -v file="$file" 'NF == 2 && $2 == file && length($1) == 64 && $1 !~ /[^0-9a-f]/ {
        found = 1 } END { exit !found }' "$work/download/SHA256SUMS" ||
        fail "the SHA256SUMS of run $run_id has no checksum for $file."
done
# Only the four files are installed; the check after the install covers every line.
awk 'NF > 0 { lines++ } END { exit lines != 4 }' "$work/download/SHA256SUMS" ||
    fail "the SHA256SUMS of run $run_id lists other files than the four guest files."
(cd "$work/download" && shasum -a 256 --check --strict SHA256SUMS) ||
    fail "the files from run $run_id do not match their SHA256SUMS."
manifest_commit=$(plutil -extract gitCommit raw -o - "$work/download/manifest.json" 2> /dev/null) ||
    fail "the manifest.json of run $run_id has no gitCommit."
[ "$manifest_commit" = "$run_commit" ] ||
    fail "the files of run $run_id were built from commit $(short "$manifest_commit"), not from" \
        "the run's commit $(short "$run_commit")."

# Stage the files next to their destination, then move each one into place. A rename within
# one directory is atomic, so a reader never sees a partially written file.
mkdir -p "$kernel_dir"
staging=$(mktemp -d "$kernel_dir/.fetch-guest.XXXXXX")
trap 'rm -rf "$work" "$staging"' EXIT
for file in $files; do
    cp "$work/download/$file" "$staging/$file"
done
for file in $files; do
    mv -f "$staging/$file" "$kernel_dir/$file"
done

(cd "$kernel_dir" && shasum -a 256 --check --strict SHA256SUMS > /dev/null) ||
    fail "the installed files in $kernel_dir do not match their SHA256SUMS."
echo "fetch-guest: installed and verified in $kernel_dir:"
(cd "$kernel_dir" && ls -l $files | awk '{ printf "  %-20s %12s bytes\n", $NF, $5 }')
