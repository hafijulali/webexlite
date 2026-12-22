#!/bin/sh
set -eu

if [ "${1-}" != v0.2.8 ]; then
  printf '%s\n' 'Expected historical tag v0.2.8.' >&2
  exit 1
fi

version=$(awk '/^version:/ {print $2}' pubspec.yaml)
if [ "$version" != 0.2.8+2026 ]; then
  printf '%s\n' 'Expected historical source version 0.2.8+2026.' >&2
  exit 1
fi

printf '%s\n' 'Verified WebexLite v0.2.8 source version.'
