#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
generator=${PROTOC_GEN_SWIFT:-"$repo_root/.build/checkouts/swift-protobuf/.build/out/Products/Debug/protoc-gen-swift"}

if ! command -v protoc >/dev/null 2>&1; then
    echo "protoc is required (for example: brew install protobuf)" >&2
    exit 1
fi
if [ ! -x "$generator" ]; then
    echo "protoc-gen-swift not found at $generator" >&2
    echo "Build it with: swift build --package-path .build/checkouts/swift-protobuf --product protoc-gen-swift" >&2
    exit 1
fi

PATH="$(dirname -- "$generator"):$PATH" protoc \
    --proto_path="$repo_root/Protos" \
    --swift_out="$repo_root/Sources/GMProto" \
    --swift_opt=Visibility=Public \
    "$repo_root"/Protos/*.proto \
    "$repo_root"/Protos/vendor/*.proto
