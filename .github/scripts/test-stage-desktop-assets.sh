#!/usr/bin/env bash
set -euo pipefail

scripts="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/desk-release-fixture.XXXXXXXX")"
trap 'find "${fixture}" -depth -delete' EXIT
downloads="${fixture}/downloads"
mkdir -p "${downloads}"/{windows-x64/{Support,Operator},windows-arm64/{Support,Operator}}

for role in Support Operator; do
  client=Portable
  if [[ "${role}" == Support ]]; then client=QS; fi
  prefix="SOFT.Connect.Desk-${role}"
  for arch in x64 arm64; do
    dir="${downloads}/windows-${arch}/${role}"
    stem="${prefix}"
    if [[ "${arch}" == arm64 ]]; then stem+="-arm64"; fi
    for package in "${stem}-${client}.exe" "${stem}-install.exe" "${prefix}-windows-${arch}.msi"; do
      printf 'fixture: %s\n' "${package}" > "${dir}/${package}"
    done
  done
  for arch in x86_64 arm64; do
    dir="${downloads}/macos-${arch}-${role}"
    mkdir "${dir}"
    package="${prefix}-macos-${arch}-unsigned.dmg"
    printf 'fixture: %s\n' "${package}" > "${dir}/${package}"
    (cd "${dir}" && shasum -a 256 "${package}" > "${package}.sha256")
  done
done
printf 'unrelated runner output\n' > "${downloads}/windows-x64/SHA256SUMS.txt"

bash "${scripts}/stage-desktop-assets.sh" "${downloads}" "${fixture}/good"
shopt -s nullglob
staged=("${fixture}/good/"*)
sidecars=("${fixture}/good/"*.sha256)
[[ ${#staged[@]} == 16 && ${#sidecars[@]} == 0 ]]

expect_failure() {
  local test_name=$1 expected=$2 output
  if output="$(bash "${scripts}/stage-desktop-assets.sh" "${downloads}" "${fixture}/${test_name}" 2>&1)"; then
    printf 'Expected the %s fixture to fail.\n' "${test_name}" >&2
    exit 1
  fi
  if [[ "${output}" != *"${expected}"* ]]; then
    printf 'The %s fixture failed for an unexpected reason: %s\n' "${test_name}" "${output}" >&2
    exit 1
  fi
}

dmg="${downloads}/macos-arm64-Operator/SOFT.Connect.Desk-Operator-macos-arm64-unsigned.dmg"
mv -- "${dmg}.sha256" "${fixture}/saved.sha256"
expect_failure missing-checksum 'Missing DMG checksum:'
mv -- "${fixture}/saved.sha256" "${dmg}.sha256"
cp -- "${dmg}.sha256" "${downloads}/"
expect_failure duplicate-checksum 'Duplicate DMG checksum:'
mv -- "${downloads}/${dmg##*/}.sha256" "${fixture}/saved.sha256"
cp -- "${dmg}" "${downloads}/"
expect_failure duplicate-package 'Duplicate desktop package:'
mv -- "${downloads}/${dmg##*/}" "${fixture}/duplicate.dmg"
mv -- "${dmg}" "${fixture}/original.dmg"
expect_failure missing-package 'Missing or invalid desktop package:'
mv -- "${fixture}/original.dmg" "${dmg}"
printf 'modified\n' >> "${dmg}"
expect_failure tampered-package 'DMG checksum mismatch:'
mv -- "${fixture}/duplicate.dmg" "${dmg}"
digest="$(sha256sum < "${dmg}")"
printf '%s  ../../wrong.dmg\n' "${digest%% *}" > "${dmg}.sha256"
expect_failure mismatched-checksum-name 'DMG checksum mismatch:'
mv -- "${fixture}/saved.sha256" "${dmg}.sha256"
ln -s -- "${dmg}" "${downloads}/${dmg##*/}"
expect_failure linked-package 'Invalid downloaded artifact:'
mv -- "${downloads}/${dmg##*/}" "${fixture}/linked.dmg"
printf 'unexpected artifact\n' > "${downloads}/SOFT.Connect.Desk-Operator-linux.AppImage"
expect_failure unexpected-platform 'Unexpected desktop package:'

echo 'Desktop artifact staging fixtures passed.'
