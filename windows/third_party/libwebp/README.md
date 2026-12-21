# libwebp

The decoder and demuxer from libwebp v1.6.0 (commit `4fa21912338357f89e4fd51cf2368325b59e9bd9`, https://chromium.googlesource.com/webm/libwebp), used by `src/sys/webp.odin` to decode still and animated WebP. The encoder, mux library, NEON/MIPS/MSA code and tools are left out. The sources are unmodified. The license is in `COPYING` and `PATENTS`.

`libwebp.lib` is a static library built from these sources with MSVC. To rebuild it, from `windows`:

```
mkdir build
odin run third_party/libwebp/make_lib.odin -file -out:build/make_lib.exe
```

`make_lib.odin` finds the Visual Studio C++ build tools with vswhere, compiles into `build/deps/libwebp` with `/O2 /MT /Zl /GS- /Brepro /experimental:deterministic` and source paths mapped to `.`, and archives with `lib /Brepro`. The output does not depend on the checkout path. With cl 19.44.35229 (toolset 14.44.35207) the result is 873,216 bytes with SHA-256 `fd245bbaa4507e699970a0d0877c2766a0c29f82bd78ed701d001bc3eb446203`.
