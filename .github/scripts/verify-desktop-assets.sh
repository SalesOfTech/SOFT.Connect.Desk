#!/usr/bin/env bash
set -euo pipefail

staging=${1:?pass the flat release staging directory}
declare -A required=()
for role in Support Operator; do
  for arch in x64 arm64; do
    stem="SOFT.Connect.Desk-${role}"
    if [[ "${arch}" == arm64 ]]; then variant="${stem}-arm64"; else variant="${stem}"; fi
    if [[ "${role}" == Support ]]; then executable=QS; else executable=Portable; fi
    required["${variant}-${executable}.exe"]=1
    required["${variant}-install.exe"]=1
    required["${stem}-windows-${arch}.msi"]=1
  done
  for arch in x86_64 arm64; do
    required["SOFT.Connect.Desk-${role}-macos-${arch}-unsigned.dmg"]=1
  done
done

for asset in "${!required[@]}"; do
  if [[ ! -s "${staging}/${asset}" || -L "${staging}/${asset}" ]]; then
    printf 'Missing or invalid desktop package: %s\n' "${asset}" >&2
    exit 1
  fi
done

shopt -s nullglob
for asset in "${staging}"/SOFT.Connect.Desk-{Support,Operator}-*; do
  name=${asset##*/}
  if [[ ${required[$name]+present} != present ]]; then
    printf 'Unexpected desktop package: %s\n' "${name}" >&2
    exit 1
  fi
done
