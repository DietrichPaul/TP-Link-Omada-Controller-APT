
#!/usr/bin/env bash
set -Eeuo pipefail

URL="https://support.omadanetworks.com/us/product/omada-software-controller/?resourceType=download"
HISTORY_FILE="${1:-controller-package-history.json}"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

LINKS_FILE="$TMP_DIR/links.txt"

# Extract a Debian control field.
get_field() {
    dpkg-deb -f "$1" "$2" 2>/dev/null || true
}

# Convert an empty string to JSON null.
json_value() {
    if [[ -n "$1" ]]; then
        jq -n --arg value "$1" '$value'
    else
        echo "null"
    fi
}

echo "Checking Omada Controller download page..."

# Download the page and extract matching Debian packages.
curl -fsSL "$URL" |
    grep -oP 'href="\K[^"]+\.deb' |
    grep 'linux_x64' |
    grep 'SDN_Controller' |
    sort -u > "$LINKS_FILE" || true

if [[ ! -s "$LINKS_FILE" ]]; then
    echo "No SDN Controller packages found."
    echo "Nothing to update. Keeping existing history."
    exit 0
fi

# Initialize the history file if it does not exist.
if [[ ! -f "$HISTORY_FILE" ]]; then
    jq -n '{
        schema_version: 1,
        repository: {
            name: "Omada Controller APT Repository",
            distribution: "stable",
            component: "main"
        },
        packages: []
    }' > "$HISTORY_FILE"
fi

# Validate and migrate the old JSON array format if necessary.
if ! jq empty "$HISTORY_FILE" >/dev/null 2>&1; then
    echo "Error: Invalid JSON in $HISTORY_FILE"
    exit 1
fi

if jq -e 'type == "array"' "$HISTORY_FILE" >/dev/null; then
    echo "Migrating legacy history format..."

    jq '
        {
            schema_version: 1,
            repository: {
                name: "Omada Controller APT Repository",
                distribution: "stable",
                component: "main"
            },
            packages: [
                .[] | {
                    package: null,
                    version: null,
                    architecture: null,
                    filename: .package,
                    source: {
                        url: .url,
                        host: ((.url // "") | sub("^https?://"; "") | split("/")[0])
                    },
                    repository: {
                        filename: (
                            "redirect/" +
                            ((.url // "") | sub("^https?://[^/]+"; "") | split("?")[0])
                        )
                    },
                    integrity: {
                        size: null,
                        sha256: null
                    },
                    metadata: {},
                    added_at: .added_at
                }
            ]
        }
    ' "$HISTORY_FILE" > "$TMP_DIR/migrated.json"

    mv "$TMP_DIR/migrated.json" "$HISTORY_FILE"
fi

# Validate the new JSON structure.
jq -e '
    .schema_version == 1 and
    (.packages | type == "array")
' "$HISTORY_FILE" >/dev/null || {
    echo "Error: Unsupported history format."
    exit 1
}

NEW_PACKAGES=0
SKIPPED_PACKAGES=0

while IFS= read -r DOWNLOAD_URL; do
    echo
    echo "Processing: $DOWNLOAD_URL"

    # Validate the download host.
    DOWNLOAD_HOST=$(
        printf '%s' "$DOWNLOAD_URL" |
        sed -E 's#^https?://([^/]+).*#\1#'
    )

    if [[ "$DOWNLOAD_HOST" != "static.tp-link.com" ]]; then
        echo "Skipping untrusted download host: $DOWNLOAD_HOST"
        continue
    fi

    FILENAME="${DOWNLOAD_URL##*/}"
    URL_PATH=$(
        printf '%s' "$DOWNLOAD_URL" |
        sed -E 's#^https?://[^/]+/##; s/[?#].*$//'
    )

    # Download the package temporarily.
    DEB_FILE="$TMP_DIR/$FILENAME"

    curl -fL --retry 3 --retry-delay 2 \
        "$DOWNLOAD_URL" \
        -o "$DEB_FILE"

    # Read actual Debian package metadata.
    PACKAGE=$(get_field "$DEB_FILE" Package)
    VERSION=$(get_field "$DEB_FILE" Version)
    ARCHITECTURE=$(get_field "$DEB_FILE" Architecture)

    if [[ -z "$PACKAGE" || -z "$VERSION" || -z "$ARCHITECTURE" ]]; then
        echo "Error: Could not read required Debian metadata."
        exit 1
    fi

    MAINTAINER=$(get_field "$DEB_FILE" Maintainer)
    DESCRIPTION=$(get_field "$DEB_FILE" Description)
    SECTION=$(get_field "$DEB_FILE" Section)
    PRIORITY=$(get_field "$DEB_FILE" Priority)
    DEPENDS=$(get_field "$DEB_FILE" Depends)
    PRE_DEPENDS=$(get_field "$DEB_FILE" Pre-Depends)
    CONFLICTS=$(get_field "$DEB_FILE" Conflicts)
    PROVIDES=$(get_field "$DEB_FILE" Provides)
    REPLACES=$(get_field "$DEB_FILE" Replaces)
    INSTALLED_SIZE=$(get_field "$DEB_FILE" Installed-Size)
    HOMEPAGE=$(get_field "$DEB_FILE" Homepage)

    SIZE=$(stat -c '%s' "$DEB_FILE")
    SHA256=$(sha256sum "$DEB_FILE" | awk '{print $1}')
    ADDED_AT=$(date --iso-8601=seconds)

    # Construct the APT download path used by the Cloudflare redirect.
    REPOSITORY_FILENAME="redirect/$URL_PATH"

    echo "Package:      $PACKAGE"
    echo "Version:      $VERSION"
    echo "Architecture: $ARCHITECTURE"
    echo "Size:         $SIZE bytes"
    echo "SHA256:       $SHA256"

    # Build the package JSON entry.
    ENTRY=$(
        jq -n \
            --arg package "$PACKAGE" \
            --arg version "$VERSION" \
            --arg architecture "$ARCHITECTURE" \
            --arg filename "$FILENAME" \
            --arg url "$DOWNLOAD_URL" \
            --arg host "$DOWNLOAD_HOST" \
            --arg repository_filename "$REPOSITORY_FILENAME" \
            --argjson size "$SIZE" \
            --arg sha256 "$SHA256" \
            --arg maintainer "$MAINTAINER" \
            --arg description "$DESCRIPTION" \
            --arg section "$SECTION" \
            --arg priority "$PRIORITY" \
            --arg depends "$DEPENDS" \
            --arg pre_depends "$PRE_DEPENDS" \
            --arg conflicts "$CONFLICTS" \
            --arg provides "$PROVIDES" \
            --arg replaces "$REPLACES" \
            --arg installed_size "$INSTALLED_SIZE" \
            --arg homepage "$HOMEPAGE" \
            --arg added_at "$ADDED_AT" \
            '{
                package: $package,
                version: $version,
                architecture: $architecture,
                filename: $filename,

                source: {
                    url: $url,
                    host: $host
                },

                repository: {
                    filename: $repository_filename
                },

                integrity: {
                    size: $size,
                    sha256: $sha256
                },

                metadata: {
                    maintainer: $maintainer,
                    description: $description,
                    section: $section,
                    priority: $priority,
                    depends: $depends,
                    pre_depends: $pre_depends,
                    conflicts: $conflicts,
                    provides: $provides,
                    replaces: $replaces,
                    installed_size: (
                        if $installed_size == "" then null
                        else ($installed_size | tonumber)
                        end
                    ),
                    homepage: $homepage
                },

                added_at: $added_at
            }'
    )

    # Check whether this exact package version already exists.
    IDENTITY_EXISTS=$(
        jq -r \
            --arg package "$PACKAGE" \
            --arg version "$VERSION" \
            --arg architecture "$ARCHITECTURE" \
            '
            any(
                .packages[];
                .package == $package and
                .version == $version and
                .architecture == $architecture
            )
            ' "$HISTORY_FILE"
    )

    if [[ "$IDENTITY_EXISTS" == "true" ]]; then
        # Never silently accept changed bytes for an existing version.
        EXISTING_SHA256=$(
            jq -r \
                --arg package "$PACKAGE" \
                --arg version "$VERSION" \
                --arg architecture "$ARCHITECTURE" \
                '
                .packages[]
                | select(
                    .package == $package and
                    .version == $version and
                    .architecture == $architecture
                )
                | .integrity.sha256 // empty
                ' "$HISTORY_FILE" |
                head -n 1
        )

        if [[ -n "$EXISTING_SHA256" && "$EXISTING_SHA256" != "$SHA256" ]]; then
            echo "ERROR: SHA256 changed for an existing package version!"
            echo "Existing: $EXISTING_SHA256"
            echo "Current:  $SHA256"
            exit 1
        fi

        echo "Already archived: $PACKAGE $VERSION ($ARCHITECTURE)"
        SKIPPED_PACKAGES=$((SKIPPED_PACKAGES + 1))
        continue
    fi

    # Append the new package to the history.
    jq \
        --argjson entry "$ENTRY" \
        '.packages += [$entry] | .packages |= sort_by(.package, .version, .architecture)' \
        "$HISTORY_FILE" > "$TMP_DIR/history.json"

    mv "$TMP_DIR/history.json" "$HISTORY_FILE"

    echo "Added: $PACKAGE $VERSION"
    NEW_PACKAGES=$((NEW_PACKAGES + 1))

done < "$LINKS_FILE"

echo
echo "History update completed."
echo "New packages:      $NEW_PACKAGES"
echo "Skipped packages:  $SKIPPED_PACKAGES"
echo "Total entries:     $(jq '.packages | length' "$HISTORY_FILE")"
echo "History file:      $HISTORY_FILE"
