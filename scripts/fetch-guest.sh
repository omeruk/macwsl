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

# The checkout is the one this script belongs to; gh's {owner}/{repo} resolve from it too.
repository=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$repository"
top=$(git rev-parse --show-toplevel 2> /dev/null) || top=""
[ "$top" = "$repository" ] ||
    fail "$repository is not a git checkout. The script installs only guest files that match" \
        "the checkout's HEAD, so run it from the repository's working tree."
head=$(git rev-parse --verify --quiet 'HEAD^{commit}') ||
    fail "the checkout has no commit at HEAD."
checked_out=$(git symbolic-ref --quiet --short HEAD) || checked_out=""

# The paths that the Guest workflow watches, from HEAD's committed guest.yml, so that an edit
# in the working tree cannot change the list that the checks use: the entries of its
# `paths: &guest-paths` list. GitHub matches them as globs, where ** crosses directories and *
# does not; git's :(glob) pathspecs match them the same way.
workflow=$(git show 'HEAD:.github/workflows/guest.yml' 2> /dev/null) ||
    fail "HEAD has no .github/workflows/guest.yml."
guest_paths=$(printf '%s\n' "$workflow" | awk '
    found && /^[[:space:]]*#/ { next }
    found && /^[[:space:]]*- / {
        entry = $0
        sub(/^[[:space:]]*- /, "", entry)
        gsub(/^["'\'']|["'\''][[:space:]]*$/, "", entry)
        print entry
        next
    }
    found { exit }
    /paths: &guest-paths[[:space:]]*$/ { found = 1 }
')
case " $(printf '%s' "$guest_paths" | tr '\n' ' ') " in
    *" Guest/** "*) ;;
    *) fail "could not read the paths: &guest-paths list of HEAD's .github/workflows/guest.yml." ;;
esac
# GitHub reads an entry that starts with ! as an exclusion, and git would not.
case "
$guest_paths" in
    *"
!"*) fail "the paths: &guest-paths list of HEAD's .github/workflows/guest.yml excludes a" \
        "path with !, which this script cannot match as GitHub does." ;;
esac

# Uncommitted changes to a Guest path would go into the daemon that scripts/sign-dev.sh builds,
# but into no Guest run.
set --
for path in $guest_paths; do
    set -- "$@" ":(glob)$path"
done
dirty=$(git status --porcelain --untracked-files=all -- "$@")
if [ -n "$dirty" ]; then
    fail "these paths that the Guest workflow builds from have uncommitted changes, which no" \
        "Guest run contains: $(printf '%s\n' "$dirty" | cut -c 4- | tr '\n' ' ')Commit and push" \
        "them and wait for their Guest run, or stash them, then try again."
fi

command -v gh > /dev/null 2>&1 ||
    fail "the GitHub CLI (gh) is not installed. Install it from https://cli.github.com."
gh auth status > /dev/null 2>&1 || fail "the GitHub CLI is not signed in. Run 'gh auth login'."

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The Guest workflow's runs on the branch, newest first, page by page, until the first that
# succeeded in this repository. Runs from forks, runs without a head repository, and runs that
# are queued, in progress, failed, or cancelled are skipped. Each line: id, commit, status,
# conclusion, creation time, URL, and "same" for a run of this repository.
: > "$work/runs"
run=""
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
    printf '%s\n' "$listed" >> "$work/runs"
    run=$(awk '$4 == "success" && $7 == "same" { print; exit }' "$work/runs")
    [ -z "$run" ] || break
    page=$((page + 1))
done
if [ -z "$run" ]; then
    count=$(grep -c . "$work/runs" || true)
    if [ "$page" -gt "$maximum_pages" ]; then
        fail "none of the newest $count Guest workflow runs on branch '$branch' succeeded in" \
            "this repository."
    fi
    fail "no successful Guest workflow run of this repository found on branch '$branch'" \
        "($count runs listed)."
fi
set -- $run
run_id=$1 run_commit=$2 created_at=$5 run_url=$6
case $run_id in
    '' | *[!0-9]*) fail "the runs API gave a run id that is not a number: $run_id." ;;
esac
printf '%s\n' "$run_commit" | grep -Eqx '[0-9a-f]{40}' ||
    fail "the runs API gave run $run_id a commit that is not a full commit id: $run_commit."
echo "fetch-guest: run $run_id on '$branch', commit $(short "$run_commit"), $created_at"

if [ "$branch" != "$checked_out" ]; then
    if [ -n "$checked_out" ]; then
        note "'$branch' is not the checked-out branch, '$checked_out'; its run is checked" \
            "against HEAD $(short "$head") all the same."
    else
        note "HEAD $(short "$head") is detached; the run of '$branch' is checked against it."
    fi
fi

# The run's files match HEAD when the run built HEAD, or an ancestor of HEAD with the same
# content at every Guest path.
if [ "$run_commit" != "$head" ]; then
    git cat-file -e "$run_commit^{commit}" 2> /dev/null ||
        fail "the run's commit $(short "$run_commit") is not in this repository. Run 'git fetch'," \
            "then try again."
    if git merge-base --is-ancestor "$head" "$run_commit"; then
        fail "the run's commit $(short "$run_commit") is ahead of HEAD $(short "$head")." \
            "Run 'git pull --ff-only', then try again."
    fi
    git merge-base --is-ancestor "$run_commit" "$head" ||
        fail "the run's commit $(short "$run_commit") and HEAD $(short "$head") are on" \
            "different lines of history. Check out the branch whose guest files you want, or" \
            "pass the branch that is checked out."
    set --
    for path in $guest_paths; do
        set -- "$@" ":(glob)$path"
    done
    if ! git diff --quiet "$run_commit" "$head" -- "$@"; then
        changed_paths=$(git diff --name-only "$run_commit" "$head" -- "$@" | head -n 5 |
            tr '\n' ' ')
        changed=$(git log -1 --format=%H "$run_commit..$head" -- "$@")
        [ -n "$changed" ] || changed=$head
        reason="a path that the Guest workflow builds from changed after the run's commit"
        reason="$reason $(short "$run_commit"): $changed_paths(last in $(short "$changed")), so"
        reason="$reason the run's files do not match HEAD $(short "$head")."
        if [ "$branch" != "$checked_out" ]; then
            # A run of the change may exist, but on another branch than the one asked for.
            if [ -n "$checked_out" ]; then
                fail "$reason Run scripts/fetch-guest.sh $checked_out."
            fi
            fail "$reason HEAD is detached: check out the branch whose guest files you want."
        fi
        # The newest run of this repository, newer than the selected one, whose commit contains
        # the change and is HEAD or an ancestor of it.
        including=""
        while read -r id commit status conclusion created url origin; do
            [ "$id" != "$run_id" ] || break
            [ "$origin" = same ] || continue
            git cat-file -e "$commit^{commit}" 2> /dev/null || continue
            if git merge-base --is-ancestor "$changed" "$commit" &&
                git merge-base --is-ancestor "$commit" "$head"; then
                including="$id $commit $status $conclusion $url"
                break
            fi
        done < "$work/runs"
        if [ -z "$including" ]; then
            fail "$reason No Guest run on '$branch' includes $(short "$changed"): push it, or" \
                "check that its Guest run started."
        fi
        set -- $including
        if [ "$3" = completed ]; then
            fail "$reason Guest run $1 of $(short "$2"), which includes that change, ended with" \
                "'$4': look at $5."
        fi
        fail "$reason Guest run $1 of $(short "$2"), which includes that change, is $3: wait" \
            "for it ($5), then try again."
    fi
    note "run $run_id built $(short "$run_commit"), an ancestor of HEAD $(short "$head"); no" \
        "path that the Guest workflow builds from changed between them, so its files match HEAD."
fi

gh run download "$run_id" --name maw-guest --dir "$work/download" ||
    fail "could not download the maw-guest artifact of run $run_id ($run_url)."

for file in $files; do
    [ -f "$work/download/$file" ] || fail "the artifact of run $run_id has no $file."
done
for file in Image initramfs.cpio.gz kernel.config manifest.json; do
    grep -Eq "^[0-9a-f]{64}  $file\$" "$work/download/SHA256SUMS" ||
        fail "the SHA256SUMS of run $run_id has no checksum for $file."
done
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
