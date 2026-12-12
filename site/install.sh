#!/bin/sh
set -eu
setup=$(mktemp -d "${TMPDIR:-/tmp}/glass-setup.XXXXXX")
trap 'rm -rf "$setup"' 0
curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 --retry-all-errors --connect-timeout 10 --max-time 120 'https://metalnakls.github.io/glass/installers/01a3e204876b67755955e18f450dc7c7d6697c66ecf6f820ac2f0b926f72e75e.sh' -o "$setup/install.sh"
printf '%s  %s\n' '01a3e204876b67755955e18f450dc7c7d6697c66ecf6f820ac2f0b926f72e75e' "$setup/install.sh" | shasum -a 256 -c -
/bin/bash "$setup/install.sh" "$@"
