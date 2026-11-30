#!/bin/bash
# Source from another script after assigning AER_ROOT.
if [ -x "$AER_ROOT/.toolchains/cargo/bin/cargo" ]; then
    export RUSTUP_HOME="$AER_ROOT/.toolchains/rustup"
    export CARGO_HOME="$AER_ROOT/.toolchains/cargo"
    AER_CARGO="$CARGO_HOME/bin/cargo"
else
    AER_CARGO="$(command -v cargo || true)"
fi
if [ -z "$AER_CARGO" ]; then
    printf '%s\n' 'Rust не найден. Установите toolchain с https://rustup.rs/ для сборки проекта.' >&2
    exit 1
fi
export MACOSX_DEPLOYMENT_TARGET=14.0
