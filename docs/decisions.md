# Project decisions

## Official executable deliverables (2026-11-24)

The official delivery set contains only these three executables:

- Clang x86: `dist/http-server-clang-x86.exe`
- Clang x86 linked with Crinkler: `dist/http-server-crinkler-x86.exe`
- Clang x64: `dist/http-server-clang.exe`

Do not include GCC, LTO, or Tiny variants in project deliveries. Existing
individual build scripts and historical files may remain for maintenance and
reference; their presence does not add them to the official delivery set.

## Floating-point printf support (2026-12-06)

Official builds define `MG_ENABLE_FLOAT_PRINTF=0` because the static server does
not format floating-point values. This removes `mg_dtoa` and its helpers from
the binary while keeping integer, string, pointer, and Mongoose `%m`/`%M`
formatting. Pass `-EnableFloatPrintf` to either Clang or Crinkler build script
to include `%f` and `%g` support.
