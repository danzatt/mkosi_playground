#!/bin/bash
# Generate package.provided entries for all IDEPEND atoms found in a
# binary package repository's Packages index.
#
# When ROOT != /, portage resolves IDEPEND against the running host (/).
# In a sandbox where the host has an empty vardb, this causes failures.
# By adding IDEPEND packages to package.provided on the HOST side,
# portage treats them as already installed and skips installation.
#
# Usage: gen_package_provided.sh <BINHOST_URL> <output_file>
#
# The script:
#   1. Fetches the Packages index from BINHOST_URL
#   2. Extracts all IDEPEND atoms
#   3. For each atom, finds a matching CPV in the index (preferred)
#      or synthesizes a CPV from the atom's version constraint
#   4. Writes unique CPV entries to the output file

set -euo pipefail

BINHOST_URL="${1:?Usage: $0 <BINHOST_URL> <output_file>}"
OUTPUT_FILE="${2:?Usage: $0 <BINHOST_URL> <output_file>}"

# Strip trailing slash from URL
BINHOST_URL="${BINHOST_URL%/}"

echo "Fetching Packages index from ${BINHOST_URL}/Packages ..."
PACKAGES_DATA=$(curl -sfL "${BINHOST_URL}/Packages") || {
    echo "ERROR: Failed to fetch ${BINHOST_URL}/Packages" >&2
    exit 1
}

# ── Step 1: Extract all IDEPEND values ────────────────────────────────
# IDEPEND lines look like:
#   IDEPEND: >=app-eselect/eselect-pinentry-0.7.4
#   IDEPEND: sys-apps/kmod[tools]
#   IDEPEND: sys-libs/libcap
idepend_atoms=$(echo "$PACKAGES_DATA" \
    | grep '^IDEPEND: ' \
    | sed 's/^IDEPEND: //' \
    | tr ' ' '\n' \
    | grep '/' \
    | sort -u)

if [[ -z "$idepend_atoms" ]]; then
    echo "No IDEPEND atoms found in Packages index."
    : > "$OUTPUT_FILE"
    exit 0
fi

echo "Found IDEPEND atoms:"
echo "$idepend_atoms" | sed 's/^/  /'

# ── Step 2: Extract all CPVs from the index ───────────────────────────
all_cpvs=$(echo "$PACKAGES_DATA" | grep '^CPV: ' | sed 's/^CPV: //')

# ── Step 3: For each IDEPEND atom, resolve to a CPV ──────────────────
#
# atom_to_catpn: strip version operators and USE/slot deps to get category/name
# Examples:
#   >=app-eselect/eselect-pinentry-0.7.4  → app-eselect/eselect-pinentry
#   sys-apps/kmod[tools]                   → sys-apps/kmod
#   sys-libs/libcap                        → sys-libs/libcap
#   =dev-libs/openssl-3.5.5               → dev-libs/openssl
#   dev-libs/openssl:0/3=                  → dev-libs/openssl
atom_to_catpn() {
    local atom="$1"
    # Strip leading version operators: >=, <=, =, >, <, ~, !
    atom="${atom#>=}"
    atom="${atom#<=}"
    atom="${atom#=}"
    atom="${atom#>}"
    atom="${atom#<}"
    atom="${atom#~}"
    atom="${atom#!}"
    atom="${atom#!}"  # handle !! (blockers)

    # Strip trailing [use-deps]
    atom="${atom%%\[*}"

    # Strip trailing :slot
    atom="${atom%%:*}"

    # Now atom is either "cat/name" or "cat/name-version(-revision)"
    # We need to extract "cat/name" by removing the version suffix.
    #
    # Portage version format: name-<digit>...
    # Strategy: find the last "-" followed by a digit, and remove from there.
    local cat="${atom%%/*}"
    local pnv="${atom#*/}"

    # Remove version: strip from the last -<digit> pattern
    # We iterate backwards through the segments. Use bash regex.
    local pn="$pnv"
    if [[ "$pnv" =~ ^(.*)-[0-9] ]]; then
        pn="${BASH_REMATCH[1]}"
    fi

    echo "${cat}/${pn}"
}

# atom_to_version: extract version from a versioned atom
# >=app-eselect/eselect-pinentry-0.7.4 → 0.7.4
atom_to_version() {
    local atom="$1"
    atom="${atom#>=}"
    atom="${atom#<=}"
    atom="${atom#=}"
    atom="${atom#>}"
    atom="${atom#<}"
    atom="${atom#~}"
    atom="${atom#!}"
    atom="${atom#!}"
    atom="${atom%%\[*}"
    atom="${atom%%:*}"

    local pnv="${atom#*/}"
    if [[ "$pnv" =~ ^.*-([0-9].*) ]]; then
        echo "${BASH_REMATCH[1]}"
    fi
}

declare -A provided_cpvs

for atom in $idepend_atoms; do
    catpn=$(atom_to_catpn "$atom")

    # Try to find a matching CPV in the Packages index
    # Match: CPV starts with "catpn-" followed by a digit (version)
    matched_cpv=$(echo "$all_cpvs" | grep -E "^${catpn}-[0-9]" | tail -1 || true)

    if [[ -n "$matched_cpv" ]]; then
        provided_cpvs["$matched_cpv"]=1
        echo "  $atom → $matched_cpv (from bincache)"
    else
        # Not in bincache — synthesize from atom version if present
        ver=$(atom_to_version "$atom")
        if [[ -n "$ver" ]]; then
            cpv="${catpn}-${ver}"
            provided_cpvs["$cpv"]=1
            echo "  $atom → $cpv (from atom version)"
        else
            # No version at all — use a high fake version so any dep is satisfied
            cpv="${catpn}-99999"
            provided_cpvs["$cpv"]=1
            echo "  $atom → $cpv (synthetic, no version in atom)"
        fi
    fi
done

# ── Step 4: Write to output file ─────────────────────────────────────
mkdir -p "$(dirname "$OUTPUT_FILE")"

# Sort for determinism
printf '%s\n' "${!provided_cpvs[@]}" | sort > "$OUTPUT_FILE"

echo ""
echo "Generated $OUTPUT_FILE with $(wc -l < "$OUTPUT_FILE") entries:"
cat "$OUTPUT_FILE" | sed 's/^/  /'
