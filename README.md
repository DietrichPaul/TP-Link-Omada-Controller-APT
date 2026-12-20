# TP-Link Omada Controller APT Repository

This project makes the TP-Link Omada SDN Controller available as the `omadac`
Debian package through APT. Instead of downloading and installing each upstream
`.deb` manually, users can install the package with APT and receive repository
metadata that APT can verify.

The project tracks package metadata and checksums, but does not store the large
upstream `.deb` files. Each package entry points to TP-Link's download server;
the repository serves a small PHP endpoint that redirects package downloads to
that upstream URL.

## Table of contents

- [How the repository works](#how-the-repository-works)
- [Repository contents](#repository-contents)
- [Automation and workflows](#automation-and-workflows)
- [Scripts](#scripts)
- [Package history and integrity](#package-history-and-integrity)
- [Signing keys and trust](#signing-keys-and-trust)
- [Install the repository](#install-the-repository)
- [Example setup on Debian 13](#example-setup-on-debian-13)
- [Hosting and deployment infrastructure](#hosting-and-deployment-infrastructure)
- [Requirements and limitations](#requirements-and-limitations)

## How the repository works

The repository is assembled from [`controller-package-history.json`](controller-package-history.json).
For each package version, that file records Debian package metadata, the
upstream download URL, the package size, and a SHA-256 checksum. The build
script turns those entries into APT package indexes, `Release` metadata, and
redirect endpoints.

The `.deb` itself remains on TP-Link's server. When APT downloads a package, it
requests the repository's generated PHP endpoint, which responds with an HTTP
302 redirect to the upstream file. APT verifies the downloaded package against
the checksum in the repository index; that index is covered by the signed
repository metadata.

## Repository contents

| File | Purpose |
| --- | --- |
| [`controller-package-history.json`](controller-package-history.json) | Versioned record of discovered packages, their source URLs, Debian metadata, sizes, and SHA-256 checksums. This is the build input and package-history source of truth. |
| [`scripts/update_history.sh`](scripts/update_history.sh) | Fetches TP-Link's Omada download page, downloads matching Debian packages temporarily, extracts their metadata and checksums, and appends previously unseen package versions to the history. |
| [`scripts/build_repository.sh`](scripts/build_repository.sh) | Builds the APT indexes and release metadata, generates PHP redirect endpoints, and signs the repository metadata with the configured GPG key. |
| [`.github/workflows/update-omada.yml`](.github/workflows/update-omada.yml) | Runs the history updater daily or on demand, then commits the history file if it changed. |
| [`.github/workflows/update-repository.yml`](.github/workflows/update-repository.yml) | Builds and signs the APT repository, then uploads it to the web-server origin over FTP. Runs on pushes, on demand, and after the package-history workflow completes successfully. |
| [`repository/omada-archive-keyring.asc`](repository/omada-archive-keyring.asc) | ASCII-armored public key used by APT clients to authenticate repository metadata. |
| [`repository/omada-archive-keyring.gpg`](repository/omada-archive-keyring.gpg) | Binary/dearmored form of the public repository key, also present in the repository tree. |

The deployment workflow generates additional files under `repository/`, such
as `dists/stable/Release`, `InRelease`, `Release.gpg`, `Packages`,
`Packages.gz`, and the PHP redirect endpoints. These are build artifacts and
are uploaded to the web server; they are not maintained as source files in
this Git repository.

## Automation and workflows

### Package-history workflow

[`update-omada.yml`](.github/workflows/update-omada.yml) runs every day at
00:00 UTC and supports manual dispatch. It checks out the repository, runs
`scripts/update_history.sh controller-package-history.json`, and commits and
pushes the history only when new package entries were found.

After the history workflow completes successfully, the repository build and
deployment workflow runs automatically. This completion trigger is explicit:
GitHub suppresses downstream `push` workflow runs for commits pushed with the
standard `GITHUB_TOKEN`.

### Repository build and deployment workflow

[`update-repository.yml`](.github/workflows/update-repository.yml) runs on
repository pushes, supports manual dispatch, and follows a successful
completion of the package-history workflow. For the latter trigger, it skips
deployment if the history workflow failed. It installs the build tools,
enables Cloudflare WARP and checks connectivity, imports the private signing
key from GitHub Actions secrets, and runs:

```bash
bash scripts/build_repository.sh controller-package-history.json ./repository
```

It then mirrors `./repository` to `apt/tplink_omada` on the FTP server. The
mirror uses `--delete`, so files removed from the local build output are also
removed from the remote destination.

The workflow expects these repository-level Actions secrets:

| Secret | Used for |
| --- | --- |
| `GPG_PRIVATE_KEY` | Private signing key imported by the workflow. |
| `GPG_KEY_ID` | Key ID or fingerprint passed to the build script. |
| `GPG_PASSPHRASE` | Passphrase for the signing key; may be empty for an unprotected key. |
| `FTP_HOST` | FTP server hostname. |
| `FTP_PORT` | FTP server port; defaults to `21` if not set. |
| `FTP_USERNAME` | FTP deployment username. |
| `FTP_PASSWORD` | FTP deployment password. |

Keep the private key and deployment credentials in GitHub Actions secrets;
never commit them to this repository. The workflow enables FTP TLS options but
disables TLS certificate verification in its `lftp` configuration, so the
server certificate is not authenticated by that connection.

## Scripts

### `scripts/update_history.sh`

This script takes one optional argument: the history JSON path. If omitted, it
uses `omada-controller-history.json`; the workflows pass the actual project
file explicitly.

```bash
bash scripts/update_history.sh controller-package-history.json
```

It downloads TP-Link's Omada Controller download page and selects matching
`linux_x64` `SDN_Controller` `.deb` links. Before downloading, it checks that
each link's host is `static.tp-link.com`. For each new Debian package identity
(package name, version, and architecture), it downloads the package to a
temporary directory, reads its control metadata with `dpkg-deb`, calculates
its byte size and SHA-256, and appends the entry to the JSON history. Temporary
downloads are removed when the script exits.

Existing package identities are skipped. If the bytes for a version already
in the history have a different SHA-256, the script fails instead of silently
accepting the changed package.

Required tools: Bash, `curl`, `grep` with PCRE support, `sort`, `sed`, `dpkg-deb`,
`jq`, and standard GNU utilities including `sha256sum`.

### `scripts/build_repository.sh`

The script accepts a history JSON file and an output directory:

```bash
GPG_KEY_ID="YOUR_KEY_ID_OR_FINGERPRINT" \
  bash scripts/build_repository.sh controller-package-history.json ./repository
```

The signing key must already be available in the local GPG keyring. Set
`GPG_PASSPHRASE` in the environment when the key is protected by a passphrase.
The history file and `GPG_KEY_ID` are required; the script defaults to
`omada-controller-history.json` and `./repository` if arguments are omitted.

The build is currently for `amd64` and accepts package entries with
architecture `amd64` or `all`. It validates package identity, architecture,
size, SHA-256, and HTTP(S) source URL, then:

1. Writes Debian package stanzas to `Packages` and compresses the index as
   `Packages.gz`.
2. Creates a PHP endpoint for each package. Each endpoint sends an HTTP 302
   redirect to the package's upstream URL.
3. Writes `Release` metadata with MD5, SHA-1, and SHA-256 checksums for the
   repository indexes.
4. Signs `Release` as both a clear-signed `InRelease` file and a detached
   `Release.gpg` signature.

Required tools include Bash, `jq`, `gpg`, `gzip`, and standard GNU utilities.
The GitHub workflow also installs `dpkg-dev`, `curl`, and `lftp` for its
complete build and deployment job.

## Package history and integrity

Each package entry in
[`controller-package-history.json`](controller-package-history.json) contains
the source URL and host, Debian package identity and metadata, the package's
byte size, and its SHA-256 checksum. The updater calculates the checksum from
the bytes it downloads from TP-Link. It does not download or validate a
separate TP-Link publisher signature; the checksum records the bytes observed
when that version was added.

APT's integrity chain works as follows:

1. APT verifies the repository's `InRelease` signature (or the detached
   `Release.gpg` signature) using the configured repository public key.
2. The signed release metadata contains checksums for the package indexes.
3. The package index contains the package size and SHA-256 checksum.
4. APT checks the downloaded `.deb` against that size and checksum, including
   after following the HTTP redirect to TP-Link.

This protects clients against an untrusted or corrupted mirror changing the
published indexes or package bytes, provided the signing key is trusted and
kept secure. It does not independently prove that TP-Link authored or signed
the package.

## Signing keys and trust

The public key distributed for APT is
[`repository/omada-archive-keyring.asc`](repository/omada-archive-keyring.asc).
Its fingerprint is:

```text
4454 275A 8EE7 8279 BC47  8CD3 E1A4 424E FD23 5D23
```

Its SHA-512 checksum is:

```text
2f6cea88d51d3159ff7f09fa3b32a26e6aba0b74991230e3733bca5d475bd3f159c91d213467c28df2e7dd1d38ce991fcec682ae27d73346816b9b46b7a4a45e
```

When installing the key, check the checksum before importing it and configure
APT with `signed-by=` so this key is trusted only for this repository. The
checksum and fingerprint should be compared with a trusted copy of this
project's information; downloading both a key and its checksum from the same
untrusted location would not establish trust.

The public key is safe to distribute. The corresponding private key is used
only by the repository build workflow to sign release metadata and must remain
private. If the signing key is compromised, replace it, update the published
keyring and its independently communicated fingerprint/checksum, and rebuild
the repository.

## Install the repository

Run these commands in a terminal in order. Check that the checksum command
prints `OK` before continuing with the following commands. The key is installed
as an APT-scoped keyring; this does not require `curl` or `gpg`.

```bash
# Download the repository's public signing key.
wget -O /tmp/omada-archive-keyring.asc https://raw.githubusercontent.com/DietrichPaul/TP-Link-Omada-Controller-APT/refs/heads/main/repository/omada-archive-keyring.asc

# Verify the downloaded key. Confirm the result is "OK" before continuing.
echo "2f6cea88d51d3159ff7f09fa3b32a26e6aba0b74991230e3733bca5d475bd3f159c91d213467c28df2e7dd1d38ce991fcec682ae27d73346816b9b46b7a4a45e  /tmp/omada-archive-keyring.asc" | sha512sum -c -

# Install the verified public key for this repository.
sudo install -d -m 0755 /etc/apt/keyrings
sudo install -m 0644 /tmp/omada-archive-keyring.asc /etc/apt/keyrings/omada-archive-keyring.asc
rm /tmp/omada-archive-keyring.asc

# Add the Omada APT source.
echo "deb [signed-by=/etc/apt/keyrings/omada-archive-keyring.asc] https://apt.dietrichpaul.com/tplink_omada/ stable main" | sudo tee /etc/apt/sources.list.d/omada.list >/dev/null

# Refresh package indexes and verify the repository metadata.
sudo apt update
```

## Example setup on Debian 13

This is an example of installing `omadac` from this APT repository, not a
complete production-hardening guide. First complete the steps in
[Install the repository](#install-the-repository), then update APT's package
indexes:

```bash
sudo apt update
```

### Install Java and JSVC

Install Debian's default JDK and JSVC. JSVC is required by the Omada package:

```bash
sudo apt install default-jdk jsvc
java -version
jsvc -version
```

The current package requires a Java 17 runtime or newer. Check the
`java -version` output before proceeding. If the selected Java version is older
than 17, the Omada package's APT dependencies will not be satisfied; use a
supported newer Debian release or install a compatible Temurin runtime. Do not
force-install the package while its Java dependency is unmet. TP-Link's
current installation guide specifies Java 21 or later for Omada Controller
6.4.0 and newer, so check the requirements for the controller version you
intend to install.

### Install MongoDB

Omada requires **MongoDB**, not MariaDB. Follow
[MongoDB's official Debian installation instructions](https://www.mongodb.com/docs/manual/administration/install-community-linux/?linux-method=pkg&linux-distro=debian#install)
and TP-Link's [Omada Linux installation guide](https://support.omadanetworks.com/us/document/13088/)
to select a MongoDB release supported by both Debian and your Omada Controller
version.

Check the package dependency before choosing a MongoDB release:
[`controller-package-history.json`](controller-package-history.json) currently
requires `mongodb-server`/`mongodb-org-server` version 3.0 or newer but below
8.1.0. MongoDB 9.x therefore does not satisfy the current package dependency.
MongoDB's version 8.0 Debian installation guide currently lists Debian 12
(Bookworm), not Debian 13 (Trixie), as a supported platform. Do not assume the
Bookworm repository is supported on Trixie; verify the current MongoDB
platform support and Omada compatibility before proceeding.

### Install Omada Controller

Once the Java, JSVC, and compatible MongoDB prerequisites are installed, install
the controller package from the configured APT repository:

```bash
sudo apt install omadac
```

APT will report an unsatisfied dependency if the available Java or MongoDB
packages do not meet the requirements. Resolve the prerequisite/version
mismatch rather than bypassing package dependency checks.

Chromium is optional and may be needed for exporting reports, such as PDF
reports. Consult TP-Link's installation guide for the Chromium versions
compatible with the Omada Controller release you install. For controller
upgrades, check that guide and the release-specific requirements again,
including Java, MongoDB, and Chromium/report-export compatibility.

## Hosting and deployment infrastructure

The project source, history, and automation live in this GitHub repository.
The generated APT repository is deployed to the project owner's private web
server using the FTP destination configured in GitHub Actions. Cloudflare sits
in front of that origin to cache and protect access to the repository.

Package downloads are redirected from the repository endpoint to TP-Link's
official download host; the large `.deb` files are not mirrored by this
project's web server.

## Requirements and limitations

- The package index currently targets `amd64`; package entries may use
  `amd64` or `all`.
- Package binaries are fetched from `static.tp-link.com`, not hosted in this
  Git repository.
- A successful package-history workflow completion automatically triggers
  repository publication; failed history updates do not trigger deployment.
- Repository metadata is signed with the project's GPG key. Clients must
  install and scope the matching public key as shown above to verify it.
- The deployment mirror uses `--delete` on its remote destination; ensure the
  FTP path points to the intended APT repository directory.
