#!/usr/bin/env bash
set -Eeuo pipefail

URL="https://support.omadanetworks.com/us/product/omada-software-controller/?resourceType=download"
HISTORY_FILE="${1:-controller-package-history.json}"

TMP_FILE=$(mktemp)
trap 'rm -f "$TMP_FILE"' EXIT

echo "Checking Omada Controller download page..."

# Download the page and extract matching Debian packages
curl -fsSL "$URL" |
    grep -oP 'href="\K[^"]+\.deb' |
    grep 'linux_x64' |
    grep 'SDN_Controller' |
    sort -u > "$TMP_FILE"

if [[ ! -s "$TMP_FILE" ]]; then
    echo "No matching packages found."
    exit 1
fi

# Initialize history file if it does not exist
if [[ ! -f "$HISTORY_FILE" ]]; then
    echo '[]' > "$HISTORY_FILE"
fi

# Validate existing JSON
if ! jq empty "$HISTORY_FILE" >/dev/null 2>&1; then
    echo "Error: Invalid JSON in $HISTORY_FILE"
    exit 1
fi

# Add new packages while preserving existing entries
jq --arg date "$(date --iso-8601=seconds)" \
   --rawfile links "$TMP_FILE" '

    . as $history |

    ($links | split("\n") | map(select(length > 0))) as $new_links |

    reduce $new_links[] as $link (
        $history;
        if any(.[]; .url == $link) then
            .
        else
            . + [{
                package: ($link | split("/")[-1]),
                url: $link,
                added_at: $date
            }]
        end
    )

    | sort_by(.package)
' "$HISTORY_FILE" > "${HISTORY_FILE}.tmp"

mv "${HISTORY_FILE}.tmp" "$HISTORY_FILE"

echo "Controller package history updated successfully."
echo "Discovered packages: $(wc -l < "$TMP_FILE")"
echo "Archived entries: $(jq length "$HISTORY_FILE")"
echo "History file: $HISTORY_FILE"
