# VIctory xmem

[VIctory](https://github.com/Marvisak/VIctory) on Linux with an AMD card.
A patched RADV maps the title's memory straight into the GPU, the way the
console shares it, so nothing is copied back and forth every frame.

No game files in here. Bring your own dump.

## Status (2026-11-27)

About 44 fps at 1080p (Series X profile, ray tracing off) on the one machine
tested: Ryzen 9 5950X, 32 GB, RX 9070 XT, Arch, Wine 11.22.

## Run

```sh
./setup.sh
echo 'GAME=/path/to/your/dump' > run.conf
./run.sh shaders
./run.sh play
```

`setup.sh` fetches and builds the required Windows SDK, vkd3d-proton,
Wine components and VIctory itself. The default AMD setup also builds the
patched Mesa/RADV driver. Saves, caches and logs stay in `local/`.

### Experimental NVIDIA path

Set `GPU_BACKEND=nvidia` in `run.conf` before setup:

```sh
printf 'GPU_BACKEND=nvidia\nGAME=/path/to/your/dump\n' > run.conf
./setup.sh
./run.sh shaders
./run.sh play
```

The NVIDIA path selects the installed proprietary NVIDIA Vulkan ICD and
does not build the patched AMD-only Mesa/RADV driver. XMem pages are backed
by explicitly committed pagefile sections and mapped into the title's
virtual address space with Windows placeholder mappings. When the D3D12
driver supports `ID3D12Device3::OpenExistingHeapFromFileMapping`, VIctory
imports each section as a system-memory heap and exposes placed UAV buffers
to the GPU. This lets GPU writes reach the same shared pages without a
separate readback.

This is **not VRAM**: accesses use system memory, and scattered GPU accesses
can be dramatically slower than local video memory. Sections are split below
4 GiB (the measured D3D12 file-mapping heap limit is 4095 MiB), and each is
represented by 1 GiB placed buffers. If the D3D12 import is unavailable,
the current experimental fallback uses copy-backed resources and does not
provide the same in-place write guarantees.

NVIDIA support is experimental. Published synthetic tests confirmed alias
correctness on native Windows with RTX 5080 and RTX 4070 Ti, but did not test
Wine/Proton, game workloads, resource teardown during GPU work, or this fork.

## Patches

`patches/` holds what changes in Mesa, vkd3d-proton and Wine
(`<name>.<submodule>.patch`: in a submodule of it). Edit under
`deps/<name>`, rebuild with `./setup.sh <name>`, save with
`tools/patch.sh <name>`.

## Credits

[VIctory](https://github.com/Marvisak/VIctory) by Marvisak and contributors,
through [avatarmanz](https://github.com/avatarmanz/VIctory-7900XTX),
[fxceless](https://github.com/fxceless/victory-fork),
[DexNom](https://github.com/DexNom/VIctory),
[Belobug](https://github.com/Belobug/VIctory-Belobug-AMD),
[FQY55kai](https://github.com/FQY55kai/ZJOU-VICTORY),
[myokex](https://github.com/myokex/victory-amd),
[triippywhale](https://github.com/triippywhale/VIctory-7900XTX),
[trustno1-coder](https://github.com/trustno1-coder/VIctory-NVIDIA),
[PastiiJay](https://github.com/PastiiJay/klbf-lab), Geckomacabre,
cxy0072019-sketch and [gassy](https://codeberg.org/erry/coasting/src/branch/sex) for being a larper

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
