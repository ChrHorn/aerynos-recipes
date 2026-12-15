#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 aerynOS Developers
# SPDX-License-Identifier: MPL-2.0

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RECIPES_DIR="$ROOT/recipes"
WORKFLOW="build.yaml"
GH_REF="${GH_REF:-main}"

die() {
    echo "error: $*" >&2
    exit 1
}

usage() {
    cat <<'EOF' >&2
Usage:
  gh-recipe.sh build <package>
  gh-recipe.sh fetch [recipe|directory ...]
EOF
    exit 2
}

[ -d "$RECIPES_DIR" ] || die "recipes directory not found at $RECIPES_DIR"
command -v gh >/dev/null 2>&1 || die "gh CLI is not installed"

# Print a run URL if possible.
run_url() {
    local run_id="$1"
    gh run view "$run_id" --json url --jq '.url // empty' 2>/dev/null </dev/null || true
}

# Remove the saved run ID only if it still refers to the run just processed.
clear_run_id() {
    local dir="$1"
    local run_id="$2"
    local file="$dir/.gh-run"
    [ -f "$file" ] || return 0
    local saved
    saved="$(tr -d '[:space:]' < "$file")"
    if [ "$saved" = "$run_id" ]; then
        rm -f "$file"
    fi
}

# Read the saved run ID for a recipe directory.
read_run_id() {
    local dir="$1"
    local file="$dir/.gh-run"
    [ -f "$file" ] || return 1
    local id
    id="$(tr -d '[:space:]' < "$file")"
    [[ "$id" =~ ^[0-9]+$ ]] || die "invalid run ID in ${file#"$ROOT"/}: '$id'"
    printf '%s\n' "$id"
}

recipe_display() {
    local dir="$1"
    printf '%s' "${dir#"$ROOT"/}"
}

to_epoch() {
    local ts="$1"
    [ -n "$ts" ] || return 1
    date -u -d "$ts" +%s 2>/dev/null || return 1
}

format_duration() {
    local total="$1"
    [ "$total" -lt 0 ] && total=0
    local hours=$((total / 3600))
    local minutes=$(((total % 3600) / 60))
    local seconds=$((total % 60))
    if [ "$hours" -gt 0 ]; then
        printf '%dh%02dm%02ds' "$hours" "$minutes" "$seconds"
    elif [ "$minutes" -gt 0 ]; then
        printf '%dm%02ds' "$minutes" "$seconds"
    else
        printf '%ds' "$seconds"
    fi
}

# Expand arguments into recipe directories.
# Each argument may be a recipe name, a recipe directory, or a directory
# containing recipe directories. With no arguments, use all recipes.
resolve_targets() {
    local -a result=()
    local -A seen=()
    local -a queue=("$@")

    if [ "$#" -eq 0 ]; then
        queue=("$RECIPES_DIR")
    fi

    local target dir candidate
    for target in "${queue[@]}"; do
        if [ -d "$target" ]; then
            dir="$(cd "$target" && pwd)"
        elif [ -d "$ROOT/$target" ]; then
            dir="$(cd "$ROOT/$target" && pwd)"
        elif [ -d "$RECIPES_DIR/$target" ]; then
            dir="$(cd "$RECIPES_DIR/$target" && pwd)"
        else
            die "unknown recipe or directory: $target"
        fi

        if [ -f "$dir/stone.yaml" ]; then
            if [ -z "${seen[$dir]+x}" ]; then
                seen[$dir]=1
                result+=("$dir")
            fi
        else
            local child
            for child in "$dir"/*/; do
                [ -d "$child" ] || continue
                candidate="${child%/}"
                if [ -f "$candidate/stone.yaml" ] && [ -z "${seen[$candidate]+x}" ]; then
                    seen[$candidate]=1
                    result+=("$candidate")
                fi
            done
        fi
    done

    printf '%s\n' "${result[@]}"
}

download_artifact() {
    local dir="$1"
    local run_id="$2"
    local pkg
    pkg="$(basename "$dir")"

    local tmp extract_dir
    tmp="$(mktemp -d)"
    extract_dir="$tmp/extract"
    mkdir -p "$extract_dir"

    local attempt tarball=""
    for attempt in 1 2 3; do
        if gh run download "$run_id" -n "$pkg" -D "$tmp" >/dev/null 2>&1 </dev/null; then
            tarball="$(find "$tmp" -maxdepth 1 -type f -name '*.tar.gz' -print -quit)"
            if [ -n "$tarball" ]; then
                break
            fi
        fi
        if [ "$attempt" -lt 3 ]; then
            sleep 2
        fi
    done

    if [ -z "$tarball" ]; then
        rm -rf "$tmp"
        echo "FAILED ${pkg}: could not download artifact for run ${run_id}" >&2
        return 1
    fi

    if ! tar -xzf "$tarball" -C "$extract_dir"; then
        rm -rf "$tmp"
        echo "FAILED ${pkg}: could not extract artifact for run ${run_id}" >&2
        return 1
    fi

    local src_dir="$extract_dir/$pkg"
    local -a stones=()
    local stone
    while IFS= read -r -d '' stone; do
        stones+=("$stone")
    done < <(find "$src_dir" -maxdepth 1 -type f -name '*.stone' -print0 2>/dev/null)

    if [ "${#stones[@]}" -eq 0 ]; then
        rm -rf "$tmp"
        echo "FAILED ${pkg}: artifact for run ${run_id} contains no .stone files" >&2
        return 1
    fi

    for stone in "${stones[@]}"; do
        cp -f "$stone" "$dir/"
        echo "Downloaded $(recipe_display "$dir")/$(basename "$stone")"
    done

    rm -rf "$tmp"
    return 0
}

cmd_build() {
    [ "$#" -eq 1 ] || usage
    local input="$1"
    local dir

    if [ -d "$input" ] && [ -f "$input/stone.yaml" ]; then
        dir="$(cd "$input" && pwd)"
    elif [ -d "$RECIPES_DIR/$input" ] && [ -f "$RECIPES_DIR/$input/stone.yaml" ]; then
        dir="$(cd "$RECIPES_DIR/$input" && pwd)"
    else
        die "recipe not found: $input"
    fi

    local pkg
    pkg="$(basename "$dir")"
    local rel="${dir#"$ROOT"/}"
    echo "Triggering build of ${pkg} on ref ${GH_REF}..."

    local before_id
    before_id="$(gh run list --workflow "$WORKFLOW" --limit 1 --json databaseId --jq '.[0].databaseId // 0')"

    local dispatch_output
    if ! dispatch_output="$(cd "$ROOT" && gh workflow run "$WORKFLOW" --ref "$GH_REF" -f "package=$pkg" 2>&1)"; then
        printf '%s\n' "$dispatch_output" >&2
        die "failed to dispatch workflow"
    fi

    # gh workflow run prints the created run URL, so extract the run ID directly.
    local run_id=""
    run_id="$(printf '%s\n' "$dispatch_output" | grep -oE 'actions/runs/[0-9]+' | head -n1 | cut -d/ -f3 || true)"

    if [ -z "$run_id" ]; then
        # Fallback for gh versions that do not print the run URL.
        local deadline=$((SECONDS + 30))
        local escaped_pkg
        escaped_pkg="${pkg//\\/\\\\}"
        escaped_pkg="${escaped_pkg//\"/\\\"}"
        while [ "$SECONDS" -lt "$deadline" ]; do
            run_id="$(cd "$ROOT" && gh run list --workflow "$WORKFLOW" --event workflow_dispatch --limit 30 \
                --json databaseId,displayTitle \
                --jq "[.[] | select(.databaseId > $before_id and .displayTitle == \"Build $escaped_pkg\") | .databaseId] | sort | first // empty")"
            if [ -n "$run_id" ]; then
                break
            fi
            sleep 1
        done
    fi

    if [ -z "$run_id" ]; then
        die "workflow was dispatched but no matching run appeared within 30s"
    fi

    printf '%s\n' "$run_id" > "$dir/.gh-run"
    echo "Run ${run_id}: $(run_url "$run_id")"
    echo "Saved run ID to ${rel}/.gh-run"
    echo "Use 'just gh-fetch ${pkg}' to collect the result."
}

# Returns 0 on success, 2 if pending, 1 on failure.
fetch_one() {
    local dir="$1"
    local display
    display="$(recipe_display "$dir")"

    local run_id
    if ! run_id="$(read_run_id "$dir")"; then
        echo "SKIP ${display}: no .gh-run file"
        return 2
    fi

    local meta status conclusion created_at started_at updated_at
    if ! meta="$(gh run view "$run_id" --json status,conclusion,createdAt,startedAt,updatedAt --jq '[.status, (.conclusion // "" | if . == "" then "-" else . end), (.createdAt // "" | if . == "" then "-" else . end), (.startedAt // "" | if . == "" then "-" else . end), (.updatedAt // "" | if . == "" then "-" else . end)] | @tsv' 2>/dev/null </dev/null)"; then
        echo "FAILED ${display}: could not query run ${run_id}" >&2
        return 1
    fi
    IFS=$'\t' read -r status conclusion created_at started_at updated_at <<< "$meta"
    [ "$conclusion" = "-" ] && conclusion=""
    [ "$created_at" = "-" ] && created_at=""
    [ "$started_at" = "-" ] && started_at=""
    [ "$updated_at" = "-" ] && updated_at=""

    local start_epoch end_epoch duration_info=""
    if start_epoch="$(to_epoch "$started_at")"; then
        :
    elif start_epoch="$(to_epoch "$created_at")"; then
        :
    else
        start_epoch=""
    fi

    if [ "$status" != "completed" ]; then
        if [ -n "$start_epoch" ]; then
            duration_info=", $(format_duration $(( $(date +%s) - start_epoch ))) elapsed"
        fi
        echo "PENDING ${display}: run ${run_id} is ${status//_/ }${duration_info}"
        return 2
    fi

    if end_epoch="$(to_epoch "$updated_at")" && [ -n "$start_epoch" ]; then
        duration_info=", took $(format_duration $((end_epoch - start_epoch)))"
    fi

    if [ "$conclusion" != "success" ]; then
        echo "FAILED ${display}: run ${run_id} concluded with ${conclusion:-unknown}${duration_info}" >&2
        return 1
    fi

    echo "COMPLETED ${display}: run ${run_id} succeeded${duration_info}"
    if ! download_artifact "$dir" "$run_id"; then
        return 1
    fi
    clear_run_id "$dir" "$run_id"
    return 0
}

cmd_fetch() {
    local -a targets=()
    mapfile -t targets < <(resolve_targets "$@" | sed '/^$/d')

    local successes=0 pending=0 failures=0
    local dir rc
    for dir in "${targets[@]}"; do
        [ -f "$dir/.gh-run" ] || continue
        set +e
        fetch_one "$dir"
        rc=$?
        set -e
        case "$rc" in
            0) successes=$((successes + 1)) ;;
            2) pending=$((pending + 1)) ;;
            *) failures=$((failures + 1)) ;;
        esac
    done

    if [ $((successes + pending + failures)) -gt 0 ]; then
        echo "Summary: ${successes} downloaded, ${pending} pending, ${failures} failed"
    fi
    [ "$failures" -eq 0 ]
}

case "${1:-}" in
    build)
        shift
        cmd_build "$@"
        ;;
    fetch)
        shift
        cmd_fetch "$@"
        ;;
    *)
        usage
        ;;
esac
