#!/usr/bin/env bash
set -Eeuo pipefail

assets=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
target=${1:?Pass the mounted Dibuntu root as the first argument}
[[ $EUID == 0 && $(readlink "$target/sbin/init") == /usr/bin/dinit-init ]]
mountpoint -q "$target"
bash "$assets/prepare-desktop-as-root.sh" "$target"
