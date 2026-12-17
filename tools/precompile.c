#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wasmtime.h>

static void die(const char *what, const char *path) {
    fprintf(stderr, "precompile: %s %s\n", what, path ? path : "");
    exit(1);
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: precompile FILE.wasm...\n");
        return 2;
    }
    wasm_config_t *config = wasm_config_new();
    wasmtime_config_consume_fuel_set(config, true);
    wasmtime_config_parallel_compilation_set(config, false);
    wasm_engine_t *engine = wasm_engine_new_with_config(config);
    if (!engine) die("no engine", NULL);
    for (int i = 1; i < argc; i++) {
        const char *path = argv[i];
        size_t len = strlen(path);
        if (len < 5 || strcmp(path + len - 5, ".wasm")) continue;
        FILE *f = fopen(path, "rb");
        if (!f) die("open", path);
        if (fseek(f, 0, SEEK_END)) die("seek", path);
        long n = ftell(f);
        if (n < 0) die("tell", path);
        rewind(f);
        char *bytes = malloc((size_t)n);
        if (!bytes || fread(bytes, 1, (size_t)n, f) != (size_t)n) die("read", path);
        fclose(f);
        wasmtime_module_t *module = NULL;
        wasmtime_error_t *err = wasmtime_module_new(engine, (const uint8_t *)bytes, (size_t)n, &module);
        if (err) {
            wasmtime_error_delete(err);
            die("compile", path);
        }
        wasm_byte_vec_t out;
        wasmtime_module_serialize(module, &out);
        char *target = malloc(len + 2);
        if (!target) die("alloc", path);
        memcpy(target, path, len - 5);
        memcpy(target + len - 5, ".cwasm", 7);
        FILE *o = fopen(target, "wb");
        if (!o) die("create", target);
        if (fwrite(out.data, 1, out.size, o) != out.size) die("write", target);
        fclose(o);
        printf("%s\n", target);
        wasm_byte_vec_delete(&out);
        wasmtime_module_delete(module);
        free(bytes);
        free(target);
    }
    wasm_engine_delete(engine);
    return 0;
}
