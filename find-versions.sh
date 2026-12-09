#!/usr/bin/env bash
#
# Look up the component versions that belong to a Canton release and,
# optionally, write them into latest/open-source/<major.minor>.yaml.
#
# Requires: oras, crane, mikefarah/yq (v4), sort (GNU, for -V), grep

set -euo pipefail

REGISTRY="europe-docker.pkg.dev/da-images/public"
COMPONENTS=("canton-open-source" "codegen" "daml-new" "daml-script" "damlc" "upgrade-check" "scribe" "daml-shell")
SDK_REPO="${REGISTRY}/sdk-manifests/open-source"

usage() {
    cat >&2 <<EOF
Usage: $0 [--update] <major.minor.patch>

  <major.minor.patch>  Canton version to look up (e.g. 3.7.6)
  --update             Write the versions found into
                       latest/open-source/<major.minor>.yaml (next to this script)
EOF
    exit 1
}

# Validate input
UPDATE=false
ARGS=()
for arg in "$@"; do
    case "$arg" in
        --update) UPDATE=true ;;
        -*) usage ;;
        *) ARGS+=("$arg") ;;
    esac
done
[[ ${#ARGS[@]} -eq 1 ]] || usage

INPUT_VERSION="${ARGS[0]}"

if [[ ! "$INPUT_VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
    echo "Error: version must be major.minor.patch" >&2
    exit 1
fi

MAJOR="${BASH_REMATCH[1]}"
MINOR="${BASH_REMATCH[2]}"

for cmd in oras crane yq sort grep; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "Error: required command '$cmd' not found" >&2
        exit 1
    }
done


# Temp file used by --update; removed on any exit if it was not moved into place.
TMP_FILE=""
trap '[[ -z "$TMP_FILE" ]] || rm -f "$TMP_FILE"' EXIT

# Prints one of:
#   <version>  the version found
#   N/A        no matching version in the registry
#   ERROR      the registry could not be queried
get_component_version() {
    local component="$1"
    local repo="${REGISTRY}/components/${component}"

    local tags
    tags=$(oras repo tags "$repo" 2>/dev/null) || {
        echo "Warning: unable to retrieve tags for $component" >&2
        echo "ERROR"
        return 0
    }

    # canton-open-source must match the requested version exactly
    if [[ "$component" == "canton-open-source" ]]; then
        # here-string (not a pipe) so grep -q exiting early cannot trip pipefail
        if grep -qxF "$INPUT_VERSION" <<<"$tags"; then
            echo "$INPUT_VERSION"
        else
            echo "N/A"
        fi
        return 0
    fi

    # Highest available patch for the requested major.minor
    local latest
    latest=$(
        grep -E "^${MAJOR}\.${MINOR}\.[0-9]+$" <<<"$tags" |
            sort -V |
            tail -n 1
    ) || true

    if [[ -z "$latest" ]]; then
        echo "N/A"
    else
        echo "$latest"
    fi
}

echo "Component versions (requested: ${INPUT_VERSION})"
echo "-----------------------------------------------"

FOUND_VERSIONS=()
for component in "${COMPONENTS[@]}"; do
    version=$(get_component_version "$component")
    FOUND_VERSIONS+=("$version")
    printf "%-20s %s\n" "$component" "$version"
done

# Write the found versions into latest/open-source/<major.minor>.yaml.
# All checks run before the file is touched, and the edit is applied to a
# temporary copy that only replaces the real file if every step succeeded.
update_yaml_file() {
    local file
    file="$(dirname "$0")/latest/open-source/${MAJOR}.${MINOR}.yaml"

    echo
    echo "Updating ${file}..."

    if [[ ! -f "$file" ]]; then
        echo "Error: $file not found" >&2
        return 1
    fi

    # 1. Canton itself must exist, otherwise the file would mix releases.
    if [[ "${FOUND_VERSIONS[0]}" != "$INPUT_VERSION" ]]; then
        echo "Error: canton-open-source ${INPUT_VERSION} was not found in the registry; not updating" >&2
        return 1
    fi

    # 2. A registry error is not the same as "no version"; don't write partial data.
    local i
    for i in "${!COMPONENTS[@]}"; do
        if [[ "${FOUND_VERSIONS[$i]}" == "ERROR" ]]; then
            echo "Error: could not query the registry for ${COMPONENTS[$i]}; not updating" >&2
            return 1
        fi
    done

    # 3. Only update when the requested version is strictly newer than the file's.
    local current
    current=$(yq -r '.version // ""' "$file")
    if [[ -n "$current" ]]; then
        if [[ "$current" == "$INPUT_VERSION" ]]; then
            echo "File is already at ${current}; nothing to update"
            return 0
        fi
        local highest
        highest=$(printf '%s\n%s\n' "$current" "$INPUT_VERSION" | sort -V | tail -n 1)
        if [[ "$highest" != "$INPUT_VERSION" ]]; then
            echo "Error: ${INPUT_VERSION} is older than the ${current} already in the file; not updating" >&2
            return 1
        fi
    fi

    # 4. Every component must already have an entry. yq would otherwise create a
    #    bare one without the 'platforms' list that daml-new/damlc need.
    local old
    for i in "${!COMPONENTS[@]}"; do
        old=$(C="${COMPONENTS[$i]}" yq -r '.components[strenv(C)].version // ""' "$file")
        if [[ -z "$old" ]]; then
            echo "Error: ${COMPONENTS[$i]} has no entry under .components in $file; not updating" >&2
            return 1
        fi
    done

    # Apply to a temp copy (same dir, same mode), then move into place.
    local tmp
    tmp=$(mktemp "${file}.XXXXXX")
    TMP_FILE="$tmp"
    cp -p "$file" "$tmp"

    local version
    for i in "${!COMPONENTS[@]}"; do
        version="${FOUND_VERSIONS[$i]}"
        if [[ "$version" == "N/A" ]]; then
            echo "Error: no version found for ${COMPONENTS[$i]}; not updating" >&2
            return 1
        fi
        old=$(C="${COMPONENTS[$i]}" yq -r '.components[strenv(C)].version' "$file")
        if [[ "$old" != "$version" ]] &&
            [[ "$(printf '%s\n%s\n' "$old" "$version" | sort -V | tail -n 1)" == "$version" ]]; then
            C="${COMPONENTS[$i]}" V="$version" \
                yq -i '.components[strenv(C)].version = strenv(V)' "$tmp"
            printf "  %-20s %s -> %s\n" "${COMPONENTS[$i]}" "$old" "$version"
        else
            printf "  %-20s %s (unchanged)\n" "${COMPONENTS[$i]}" "$old"
        fi
    done

    V="$INPUT_VERSION" yq -i '.version = strenv(V)' "$tmp"
    printf "  %-20s %s -> %s\n" "version" "${current:-<unset>}" "$INPUT_VERSION"

    mv "$tmp" "$file"
    TMP_FILE=""
    echo "Done."
}

if [[ "$UPDATE" == true ]]; then
    update_yaml_file
fi

# Find the SDK bundle containing a specific Canton version
find_sdk_bundle() {
    local canton_version="$1"

    echo
    echo "Searching SDK bundles for Canton ${canton_version}..."
    echo "-----------------------------------------------"

    local tags
    tags=$(oras repo tags "$SDK_REPO" 2>/dev/null) || {
        echo "Error: unable to retrieve SDK manifest tags" >&2
        return 1
    }

    # Only inspect stable SDK bundle versions matching the requested
    # major.minor version, newest first.
    local sdk_tags
    sdk_tags=$(
        grep -E "^${MAJOR}\.${MINOR}\.[0-9]+$" <<<"$tags" |
            sort -Vr
    ) || true

    local found=""
    local tag bundle_canton

    while IFS= read -r tag; do
        [[ -z "$tag" ]] && continue

        bundle_canton=$(
            crane export "${SDK_REPO}:${tag}" - 2>/dev/null </dev/null |
                yq -r '.spec.components."canton-open-source".version // ""' 2>/dev/null
        ) || continue

        if [[ "$bundle_canton" == "$canton_version" ]]; then
            found="$tag"
            break
        fi
    done <<<"$sdk_tags"

    if [[ -n "$found" ]]; then
        echo "Canton version: ${canton_version}"
        echo "SDK bundle:     ${found}"
    else
        echo "No SDK bundle found for Canton ${canton_version}"
    fi
}

find_sdk_bundle "$INPUT_VERSION"
