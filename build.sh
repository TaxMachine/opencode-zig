#!/bin/sh
set -eu
cd "$(dirname "$0")"
mkdir -p out/plugins
rm -f out/plugins/*.cwasm
if ! test -f out/runtime/lib/libwasmtime.so; then
    mkdir -p out/runtime
    curl -fsSL https://github.com/bytecodealliance/wasmtime/releases/download/v48.0.11/wasmtime-v48.0.11-x86_64-linux-c-api.tar.xz -o out/runtime.tar.xz
    echo 'e19c436df3926a5e7010fd2540e21e6d6d6e4542278bb4e8a332c8020844b8b6  out/runtime.tar.xz' | sha256sum -c -
    tar xf out/runtime.tar.xz -C out/runtime --strip-components=1 --exclude='*.a'
fi
for source in plugins/*.zig; do
    test -f "$source" || continue
    # plugin.zig is the guest SDK modules import, not a standalone guest.
    case "$source" in plugins/plugin.zig) continue ;; esac
    zig build-exe -j1 -O ReleaseSmall -target wasm32-freestanding -fno-entry -rdynamic --stack 65536 --max-memory=2097152 "$source" -femit-bin="out/${source%.zig}.wasm"
done
if ls out/plugins/*.wasm >/dev/null 2>&1; then
    zig cc -O2 -Iout/runtime/include -Lout/runtime/lib -lwasmtime -Wl,-rpath,'$ORIGIN/runtime/lib' tools/precompile.c -o out/precompile
    ./out/precompile out/plugins/*.wasm
fi
if test -f src/main.zig; then
    zig build-exe -j1 -O ReleaseSmall -fstrip -fno-llvm -lc -Iout/runtime/include -Lout/runtime/lib -lwasmtime -rpath '$ORIGIN/runtime/lib' /usr/lib64/libevent-2.1.so.7 /usr/lib64/libsqlite3.so.0 /usr/lib64/libcurl.so.4 /usr/lib64/libtsm.so.4 src/main.zig -femit-bin=out/opencode-zig
fi