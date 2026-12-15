#!/usr/bin/env bash
set -euo pipefail

downloads=${1:?pass the directory containing the downloaded build artifacts}
staging=${2:?pass a fresh flat release staging directory}
scripts="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -d "${downloads}" ]]
mkdir -- "${staging}"
# Keep checksum metadata out of the flat release directory and propagate
# traversal failures as well as validation failures.
find "${downloads}" \( -type f -o -type l \) \
  \( -name 'SOFT.Connect.Desk-Support-*' -o -name 'SOFT.Connect.Desk-Operator-*' \) -print0 |
(
  declare -A checksums=()

  while IFS= read -r -d '' source; do
    name=${source##*/}
    if [[ ! -s "${source}" || -L "${source}" ]]; then
      printf 'Invalid downloaded artifact: %s\n' "${name}" >&2
      exit 1
    fi
    case "${name}" in
      SOFT.Connect.Desk-Support-macos-x86_64-unsigned.dmg.sha256|\
      SOFT.Connect.Desk-Support-macos-arm64-unsigned.dmg.sha256|\
      SOFT.Connect.Desk-Operator-macos-x86_64-unsigned.dmg.sha256|\
      SOFT.Connect.Desk-Operator-macos-arm64-unsigned.dmg.sha256)
        package=${name%.sha256}
        if [[ ${checksums[$package]+present} == present ]]; then
          printf 'Duplicate DMG checksum: %s\n' "${name}" >&2
          exit 1
        fi
        checksums["${package}"]="${source}"
        ;;
      *)
        if [[ -e "${staging}/${name}" ]]; then
          printf 'Duplicate desktop package: %s\n' "${name}" >&2
          exit 1
        fi
        cp -- "${source}" "${staging}/${name}"
        ;;
    esac
  done

  bash "${scripts}/verify-desktop-assets.sh" "${staging}"
  for path in "${staging}"/SOFT.Connect.Desk-*-macos-*-unsigned.dmg; do
    name=${path##*/}
    if [[ ${checksums[$name]+present} != present ]]; then
      printf 'Missing DMG checksum: %s.sha256\n' "${name}" >&2
      exit 1
    fi
    digest="$(sha256sum < "${path}")"
    # Compare the complete sidecar without treating a filename from it as a path.
    if ! cmp -s -- "${checksums[$name]}" <(printf '%s  %s\n' "${digest%% *}" "${name}"); then
      printf 'DMG checksum mismatch: %s\n' "${name}" >&2
      exit 1
    fi
  done
)
