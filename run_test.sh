#!/usr/bin/env bash

cmd="check"

if [[ $# -ge 1 ]]; then
  cmd=$1
fi

zig-out/bin/sdn $cmd test.sdn
