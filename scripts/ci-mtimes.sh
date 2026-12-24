#!/bin/bash
# Gives each source file a modification time made from its content. A checkout stamps every file with
# the current time, and the Swift driver recompiles any file whose time differs from its last build.
# The same content always gets the same time; changed content gets another.
set -euo pipefail
cd "$(dirname "$0")/.."
git ls-files -s Package.swift Sources Tests | perl -ne '
  my ($blob, $path) = /^\d+ ([0-9a-f]+) \d+\t(.*)$/ or die "unexpected: $_";
  my $time = 978307200 + hex(substr($blob, 0, 7)) * 2;
  utime($time, $time, $path) or die "$path: $!";'
