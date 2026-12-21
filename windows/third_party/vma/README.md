# Vulkan Memory Allocator

Vulkan Memory Allocator v3.3.0 (https://github.com/GPUOpen-LibrariesAndSDKs/VulkanMemoryAllocator), the allocator veil uses, built against Vulkan-Headers v1.4.337. The license is in `LICENSE.txt`.

veil builds its own copy against the Visual C++ runtime DLLs, which Windows doesn't include. `vma_windows_x86_64.lib` here is the same code linked with the static runtime, so `kuraapp.exe` starts on any PC. `build.odin` puts it beside veil's bindings in `build/shared` and refuses a veil that moved to another version.

To rebuild it, clone both repositories at those tags, then from `windows`:

```
mkdir build
odin run third_party/vma/make_lib.odin -file -out:build/make_vma.exe -- <VulkanMemoryAllocator> <Vulkan-Headers>
```

The output does not depend on where the checkouts are. With cl 19.44.35229 (toolset 14.44.35207) the result is 646,036 bytes with SHA-256 `880904ac62d6c61500f04445c4b5e682bd12cf80b9dbe690a9d2e902e5747778`.
