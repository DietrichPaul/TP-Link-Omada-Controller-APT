#!/usr/bin/env bash
set -Eeuo pipefail

# Usage:
#   build_repository.sh <history.json> [output-directory]
#
# Environment:
#   GPG_KEY_ID      GPG key ID or fingerprint used to sign the repository.
#   GPG_PASSPHRASE  Optional passphrase for GPG key signing.

HISTORY_FILE="${1:-omada-controller-history.json}"
OUTPUT_DIR="${2:-./repository}"

ARCHITECTURE="amd64"

if [[ -z "$HISTORY_FILE" ]]; then
    echo "Usage: $0 <history.json> [output-directory]"
    exit 1
fi

if [[ ! -f "$HISTORY_FILE" ]]; then
    echo "Error: History file not found: $HISTORY_FILE"
    exit 1
fi

if [[ -z "${GPG_KEY_ID:-}" ]]; then
    echo "Error: GPG_KEY_ID environment variable is required."
    exit 1
fi

if ! jq -e '
    .schema_version == 1 and
    (.repository | type == "object") and
    (.packages | type == "array")
' "$HISTORY_FILE" >/dev/null; then
    echo "Error: Invalid or unsupported history JSON."
    exit 1
fi

if ! gpg --list-secret-keys "$GPG_KEY_ID" >/dev/null 2>&1; then
    echo "Error: GPG secret key not found: $GPG_KEY_ID"
    exit 1
fi

# Read repository configuration.
REPOSITORY_NAME=$(jq -r '.repository.name // "TP-Link Omada Controller APT Repository"' "$HISTORY_FILE")
DISTRIBUTION=$(jq -r '.repository.distribution // "stable"' "$HISTORY_FILE")
COMPONENT=$(jq -r '.repository.component // "main"' "$HISTORY_FILE")
ORIGIN=$(jq -r '.repository.origin // "omada-community"' "$HISTORY_FILE")
LABEL=$(jq -r '.repository.label // .repository.name // "Omada Controller"' "$HISTORY_FILE")

# Output paths.
DIST_DIR="$OUTPUT_DIR/dists/$DISTRIBUTION"
COMPONENT_DIR="$DIST_DIR/$COMPONENT"
BINARY_DIR="$COMPONENT_DIR/binary-$ARCHITECTURE"
POOL_DIR="$OUTPUT_DIR/pool/$COMPONENT"

mkdir -p "$BINARY_DIR" "$POOL_DIR"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

PACKAGES_FILE="$BINARY_DIR/Packages"

: > "$PACKAGES_FILE"

echo "Building APT repository..."
echo "History:       $HISTORY_FILE"
echo "Output:        $OUTPUT_DIR"
echo "Pool:          $POOL_DIR"
echo "Distribution:  $DISTRIBUTION"
echo "Component:     $COMPONENT"
echo "Architecture:  $ARCHITECTURE"
echo

PACKAGE_COUNT=0

# Read and validate all packages.
while IFS= read -r PACKAGE_JSON; do

    PACKAGE=$(jq -r '.package // empty' <<< "$PACKAGE_JSON")
    VERSION=$(jq -r '.version // empty' <<< "$PACKAGE_JSON")
    PACKAGE_ARCH=$(jq -r '.architecture // empty' <<< "$PACKAGE_JSON")

    SIZE=$(jq -r '.integrity.size // empty' <<< "$PACKAGE_JSON")
    SHA256=$(jq -r '.integrity.sha256 // empty' <<< "$PACKAGE_JSON")

    SOURCE_URL=$(jq -r '.source.url // empty' <<< "$PACKAGE_JSON")

    if [[ -z "$PACKAGE" || -z "$VERSION" || -z "$PACKAGE_ARCH" ]]; then
        echo "Error: Package is missing required identity fields."
        exit 1
    fi

    if [[ "$PACKAGE_ARCH" != "all" && "$PACKAGE_ARCH" != "$ARCHITECTURE" ]]; then
        echo "Error: Unsupported architecture '$PACKAGE_ARCH' for $PACKAGE."
        echo "This build currently supports '$ARCHITECTURE' and 'all'."
        exit 1
    fi

    if [[ ! "$SIZE" =~ ^[0-9]+$ ]]; then
        echo "Error: Invalid package size for $PACKAGE."
        exit 1
    fi

    if [[ ! "$SHA256" =~ ^[a-fA-F0-9]{64}$ ]]; then
        echo "Error: Invalid SHA256 checksum for $PACKAGE."
        exit 1
    fi

    # Source URL must be a valid HTTP(S) target for the PHP redirect.
    if [[ ! "$SOURCE_URL" =~ ^https?:// ]] || [[ "$SOURCE_URL" == *$'\n'* || "$SOURCE_URL" == *$'\r'* ]]; then
        echo "Error: Invalid or missing source.url for $PACKAGE."
        exit 1
    fi

    # Flat pool filename without deep upstream folder trees.
    SAFE_PACKAGE=${PACKAGE//[^a-zA-Z0-9._-]/_}
    SAFE_VERSION=${VERSION//[^a-zA-Z0-9._+-]/_}
    SHORT_SHA=${SHA256:0:12}
    PHP_FILENAME="pool/${COMPONENT}/${SAFE_PACKAGE}_${SAFE_VERSION}_${PACKAGE_ARCH}_${SHORT_SHA}.deb.php"
    REDIRECT_FILE="$OUTPUT_DIR/$PHP_FILENAME"

    PHP_ESCAPED_URL=${SOURCE_URL//\\/\\\\}
    PHP_ESCAPED_URL=${PHP_ESCAPED_URL//\'/\\\'}

    cat > "$REDIRECT_FILE" <<EOF
<?php
declare(strict_types=1);

\$targetUrl = '${PHP_ESCAPED_URL}';

header('Referrer-Policy: no-referrer');
header('Cache-Control: no-store, no-cache, must-revalidate, max-age=0');
header('Location: ' . \$targetUrl, true, 303);
exit;
EOF

    echo "Adding: $PACKAGE ($VERSION, $PACKAGE_ARCH) -> $PHP_FILENAME"

    # Required fields.
    {
        printf 'Package: %s\n' "$PACKAGE"
        printf 'Version: %s\n' "$VERSION"
        printf 'Architecture: %s\n' "$PACKAGE_ARCH"
        printf 'Filename: %s\n' "$PHP_FILENAME"
        printf 'Size: %s\n' "$SIZE"
        printf 'SHA256: %s\n' "$SHA256"
    } >> "$PACKAGES_FILE"

    # Optional single-line metadata fields.
    for FIELD in \
        section \
        priority \
        maintainer \
        installed_size \
        homepage \
        depends \
        pre_depends \
        conflicts \
        provides \
        replaces
    do
        VALUE=$(jq -r --arg field "$FIELD" \
            '.metadata[$field] // empty' <<< "$PACKAGE_JSON")

        if [[ -n "$VALUE" ]]; then
            # Map JSON field names to Debian control field names.
            case "$FIELD" in
                section)        DEB_FIELD="Section" ;;
                priority)       DEB_FIELD="Priority" ;;
                maintainer)     DEB_FIELD="Maintainer" ;;
                installed_size) DEB_FIELD="Installed-Size" ;;
                homepage)       DEB_FIELD="Homepage" ;;
                depends)        DEB_FIELD="Depends" ;;
                pre_depends)    DEB_FIELD="Pre-Depends" ;;
                conflicts)      DEB_FIELD="Conflicts" ;;
                provides)       DEB_FIELD="Provides" ;;
                replaces)       DEB_FIELD="Replaces" ;;
            esac

            # Control fields must not contain unexpected line breaks.
            if [[ "$VALUE" == *$'\n'* ]]; then
                echo "Error: Unexpected newline in metadata field '$FIELD'."
                exit 1
            fi

            printf '%s: %s\n' "$DEB_FIELD" "$VALUE" >> "$PACKAGES_FILE"
        fi
    done

    # Description is a multiline Debian control field.
    DESCRIPTION=$(jq -r '.metadata.description // empty' <<< "$PACKAGE_JSON")

    if [[ -n "$DESCRIPTION" ]]; then
        FIRST_LINE=1

        while IFS= read -r LINE || [[ -n "$LINE" ]]; do
            if [[ "$FIRST_LINE" -eq 1 ]]; then
                printf 'Description: %s\n' "$LINE" >> "$PACKAGES_FILE"
                FIRST_LINE=0
            else
                # Preserve Debian continuation-line indentation.
                if [[ -z "$LINE" ]]; then
                    printf ' .\n' >> "$PACKAGES_FILE"
                elif [[ "$LINE" == " "* ]]; then
                    printf '%s\n' "$LINE" >> "$PACKAGES_FILE"
                else
                    printf ' %s\n' "$LINE" >> "$PACKAGES_FILE"
                fi
            fi
        done <<< "$DESCRIPTION"
    fi

    # Separate package stanzas with an empty line.
    printf '\n' >> "$PACKAGES_FILE"

    PACKAGE_COUNT=$((PACKAGE_COUNT + 1))

done < <(jq -c '.packages[]' "$HISTORY_FILE")

if [[ "$PACKAGE_COUNT" -eq 0 ]]; then
    echo "Error: No packages found in history."
    exit 1
fi

# Create compressed package index.
gzip -n -9 -c "$PACKAGES_FILE" > "$BINARY_DIR/Packages.gz"

echo
echo "Generated Packages:"
echo "  $BINARY_DIR/Packages"
echo "  $BINARY_DIR/Packages.gz"

# Generate Release metadata.
RELEASE_FILE="$DIST_DIR/Release"

DATE=$(date -Ru)

cat > "$RELEASE_FILE" <<EOF
Origin: $ORIGIN
Label: $LABEL
Suite: $DISTRIBUTION
Codename: $DISTRIBUTION
Date: $DATE
Architectures: $ARCHITECTURE
Components: $COMPONENT
Description: $REPOSITORY_NAME
EOF

# Add checksums for repository index files.
(
    cd "$DIST_DIR"

    echo "MD5Sum:"
    find "$COMPONENT" -type f -print0 |
        sort -z |
        while IFS= read -r -d '' FILE; do
            printf ' %s %s %s\n' \
                "$(md5sum "$FILE" | awk '{print $1}')" \
                "$(stat -c '%s' "$FILE")" \
                "$FILE"
        done

    echo "SHA1:"
    find "$COMPONENT" -type f -print0 |
        sort -z |
        while IFS= read -r -d '' FILE; do
            printf ' %s %s %s\n' \
                "$(sha1sum "$FILE" | awk '{print $1}')" \
                "$(stat -c '%s' "$FILE")" \
                "$FILE"
        done

    echo "SHA256:"
    find "$COMPONENT" -type f -print0 |
        sort -z |
        while IFS= read -r -d '' FILE; do
            printf ' %s %s %s\n' \
                "$(sha256sum "$FILE" | awk '{print $1}')" \
                "$(stat -c '%s' "$FILE")" \
                "$FILE"
        done

) >> "$RELEASE_FILE"

# Sign Release metadata.
echo
echo "Signing repository metadata..."

gpg --batch --yes \
    --pinentry-mode loopback \
    --passphrase "${GPG_PASSPHRASE:-}" \
    --local-user "$GPG_KEY_ID" \
    --clearsign \
    --output "$DIST_DIR/InRelease" \
    "$RELEASE_FILE"

gpg --batch --yes \
    --pinentry-mode loopback \
    --passphrase "${GPG_PASSPHRASE:-}" \
    --local-user "$GPG_KEY_ID" \
    --armor \
    --detach-sign \
    --output "$DIST_DIR/Release.gpg" \
    "$RELEASE_FILE"

echo
echo "Repository successfully built."
echo "Packages: $PACKAGE_COUNT"
echo "Output:   $OUTPUT_DIR"
echo
echo "Repository structure:"
find "$OUTPUT_DIR" -type f | sort