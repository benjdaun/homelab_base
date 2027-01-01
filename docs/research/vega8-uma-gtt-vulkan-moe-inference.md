# Local LLM/SLM Inference on AMD Vega 8 (`gfx90c`) APUs: UMA vs. GTT, Mesa RADV Vulkan Compute, and Dense vs. Sparse MoE Architectures

**Target Node:** `beelink-amd` (AMD Ryzen 7 5800H "Cezanne", 64 GiB DDR4-3200, Pop!_OS 24.04 LTS, Linux `7.3.9`, Mesa RADV `26.1.6`)  
**Audience:** Systems, cloud, and Kubernetes engineers new to GPU memory architectures, integrated APUs, Vulkan compute, and transformer inference physics.  
**Methodology:** Every architectural claim, kernel formula, allocator path, and model specification below is verified directly against primary sources (Linux kernel `drm/amdgpu` & `ttm` source/docs, Khronos Vulkan specs, Mesa RADV docs, LLVM AMDGPU ISA docs, `ggml-org/llama.cpp` source code, and official model technical reports / Hugging Face cards).

---

## Executive Summary & TL;DR for `beelink-amd`

1. **You already have `39.48 GiB` of unified GPU memory out of the box—no immediate BIOS change required.**  
   Your live `llama-server --list-devices` output (`Vulkan0: AMD Radeon Graphics (RADV RENOIR) (40428 MiB, 38878 MiB free)`) is the exact sum of your `16.00 GiB` (`16,384 MiB`) BIOS UMA carve-out and your `23.48 GiB` (`24,044 MiB`) Linux `amdgpu` GTT pool. Because `ggml-vulkan` detects an integrated GPU (`VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU`), it sums all heaps for memory accounting and automatically spills `≤ 1 GiB` tensor chunks from BIOS UMA into GTT when UMA fills up.
2. **BIOS UMA ("VRAM") and Linux GTT run at the exact same physical speed on DDR4 APUs.**  
   Both are backed by the same dual-channel DDR4-3200 DIMMs (`51.2 GB/s` theoretical peak; your live benchmark already sustains `~47.5 GB/s`, or **~93% of theoretical peak**). The only difference is *who manages the memory*: BIOS UMA statically steals `16 GiB` from Linux/Kubernetes forever, whereas GTT dynamically allocates normal Linux RAM pages via TTM on demand and returns them to Kubernetes when `llama-server` is idle.
3. **Vulkan (Mesa RADV) is the first-class compute backend on `gfx90c`; ROCm does not officially support it.**  
   AMD's official ROCm Linux support matrix excludes Vega (`gfx900`/`gfx90c`) integrated graphics. Meanwhile, Mesa RADV + `llama.cpp`'s Vulkan backend actively maintains GCN5/Vega paths (packed FP16, Wave64 subgroups, automatic `mmap` disabling on iGPUs, and `1 GiB` suballocation chunking).
4. **LLM token generation (`decode`) is memory-bandwidth bound; Sparse Mixture-of-Experts (MoE) is a superpower on high-RAM, modest-bandwidth APUs.**  
   On a `~47.5 GB/s` DDR4 bus, a dense `14B` Q4 model crawls at `~5 tok/s` because every token streams `~9 GB` of weights. A sparse MoE model like **`Qwen3-30B-A3B`** holds `~18.6 GB` of Q4 weights in your `39.5 GiB` pool yet activates only `3.3B` parameters (`~2.0–2.2 GB`) per token—delivering **`~15–20 tok/s` decode** (3–4× faster than a 14B dense model) at 14B–32B-class reasoning quality.
5. **Best long-term memory topology for a K3s node:** Shrink BIOS UMA to `512 MiB–1 GiB` and raise Linux `ttm.pages_limit` + `ttm.page_pool_size` to `40–48 GiB` via kernel parameters (do *not* use the deprecated `amdgpu.gttsize`). That gives Kubernetes `~62.5 GiB` of allocatable RAM when idle, eliminates the two-heap split, and unlocks `~48 GiB` of unified GPU capacity while preserving `~15 GiB` of guaranteed headroom for K3s control-plane, `etcd`, and Longhorn.

---

## 0. Hardware & Measured Baseline (`beelink-amd`)

| Component | Measured / Verified Specification | Inference Relevance |
| :--- | :--- | :--- |
| **APU / CPU** | AMD Ryzen 7 5800H ("Cezanne", 7nm, Zen 3 8C/16T, 16 MiB L3; turbo disabled) | Shared die with iGPU; CPU runs at base clock (`~3.2 GHz`) for quiet thermals. |
| **Integrated GPU** | AMD Radeon Vega 8 (`gfx90c`, GCN 5th gen, 8 Compute Units / 512 shaders, up to 2000 MHz) | Peak `2.05 TFLOPS` FP32 / `4.10 TFLOPS` packed FP16. Fixed Wave64; **no** hardware `dp4a` (`v_dot4_i32_i8`) and **no** matrix/WMMA cores. |
| **Physical RAM** | 64 GiB dual-channel DDR4-3200 (128-bit bus) | Theoretical peak bandwidth = `3200 MT/s × 8 B × 2 = 51.2 GB/s` (`47.68 GiB/s`). |
| **Current Memory Split** | BIOS UMA (`mem_info_vram_total`): `16.00 GiB` (`16,384 MiB`)<br>OS-visible RAM: `46.96 GiB`<br>Linux GTT (`mem_info_gtt_total`): `23.48 GiB` (`24,044 MiB`, `ttm.pages_limit = 6,155,350`) | Combined Vulkan device memory reported by `llama-server --list-devices`: **`40,428 MiB` (`39.48 GiB`)**. |
| **OS & Graphics Stack** | Pop!_OS 24.04 LTS, Linux kernel `7.3.9`, `mesa-vulkan-drivers` `26.1.6` (RADV) | Modern TTM shrinker, `VK_EXT_memory_budget`, mature ACO shader compiler for `gfx90c`. |
| **Measured Live Benchmark** | `qwen2.5-1.5b-instruct-q4_k_m.gguf` (`1.04 GiB` / `1.12 GB`) on `llama.cpp:server-vulkan` | **Decode:** `42.4–42.8 tok/s` (`~47.5 GB/s` effective = **~93% of DDR4-3200 peak**)<br>**Prefill:** `274–288 tok/s` (`~0.73 TFLOPS` effective Q4 compute) |

---

## 1. UMA Carve-Out (`VRAM`) vs. Linux `amdgpu` GTT (`TTM`) Unified Memory

### 1.1 Physical Reality: What Unified Memory Architecture (UMA) Actually Is

If you come from cloud VMs with discrete NVIDIA/AMD GPUs (like an A100 or RX 7900 XTX), you are used to a **two-memory-island** model: the CPU owns DDR system RAM, the GPU owns its own soldered HBM/GDDR VRAM, and moving data between them crosses a relatively narrow PCIe bus (e.g., PCIe 4.0 x16 ≈ `32 GB/s` vs. `900+ GB/s` on-card VRAM).

An **APU (Accelerated Processing Unit)** like the Ryzen 7 5800H has **only one physical pool of memory**: the 64 GiB of DDR4-3200 SODIMMs plugged into the motherboard. Both the 8 Zen 3 CPU cores and the 8 Vega GPU Compute Units sit on the same monolithic silicon die, connected via AMD's Infinity Fabric to the **same Unified Memory Controller (UMC)**.

```text
+-----------------------------------------------------------------------+
|                AMD Ryzen 7 5800H "Cezanne" Die (7nm)                  |
|                                                                       |
|   +-----------------------+           +---------------------------+   |
|   |  Zen 3 CPU Complex    |           |  Vega 8 iGPU (gfx90c)     |   |
|   |  8C / 16T, 16 MiB L3  |           |  8 CUs / 512 Shaders      |   |
|   +-----------+-----------+           +-------------+-------------+   |
|               |                                     |                 |
|               +---------> Infinity Fabric <---------+                 |
|                                  |                                    |
|                     +------------+------------+                       |
|                     | Unified Memory Ctrl(UMC)|                       |
|                     +------------+------------+                       |
+----------------------------------|------------------------------------+
                                   | Dual-Channel DDR4-3200 (51.2 GB/s)
     +-----------------------------+-----------------------------+
     |                     64 GiB Physical DDR4                  |
     +-------------------+---------------------------------------+
     | BIOS UMA CarveOut |      Linux OS-Visible RAM (~47 GiB)   |
     |    (16.00 GiB)    +-------------------+-------------------+
     |  "VRAM" domain    |  GTT/TTM Pool     |  OS / K3s / Page  |
     |  Statically hid   |  (up to 23.48 GiB)|  Cache / Buffers  |
     |  from Linux OS    |  Dynamic on-demand|  (remaining RAM)  |
     +-------------------+-------------------+-------------------+
```

### 1.2 The Two Logical Domains in Linux `drm/amdgpu`

Because the Linux `amdgpu` driver manages both discrete cards and APUs using the same DRM/TTM architecture, it exposes two distinct GPU memory domains (documented in [Linux `amdgpu` Core Driver Infrastructure](https://docs.kernel.org/gpu/amdgpu/driver-core.html) and [sysfs GPU Memory Usage Information](https://docs.kernel.org/gpu/amdgpu/driver-misc.html)):

1. **`AMDGPU_GEM_DOMAIN_VRAM` (BIOS UMA Frame Buffer / `mem_info_vram_total`):**
   - At power-on, the UEFI/BIOS reserves a contiguous slice of physical DDR4 (`16.00 GiB` currently on `beelink-amd`) and removes it from the E820 memory map passed to Linux.
   - As far as the Linux kernel and Kubernetes (`kubelet`) are concerned, those `16.00 GiB` **do not exist as system RAM** (`free -h` sees only `46.9 GiB`).
   - Only `amdgpu` owns this region, presenting it as "local VRAM" so legacy graphics stacks, Windows WDDM, and Vulkan apps expecting a `DEVICE_LOCAL` heap see dedicated video memory.
2. **`AMDGPU_GEM_DOMAIN_GTT` (Graphics Translation Table / `mem_info_gtt_total`):**
   - GTT is **ordinary Linux system RAM** dynamically allocated by the kernel's **TTM (Translation Table Manager)** subsystem ([Linux DRM Memory Management / TTM](https://docs.kernel.org/gpu/drm-mm.html)) and mapped into the GPU's virtual address space via hardware page tables (GART / GPUVM).
   - Just like a Linux process's virtual memory maps scattered 4 KiB physical pages into a contiguous virtual buffer, GTT linearizes non-contiguous host RAM pages so the GPU can read/write them seamlessly.
   - Crucially, **GTT is lazy and dynamic**: when no GPU workload allocates GTT buffers, `mem_info_gtt_used` is near zero and all of that RAM remains available to Linux, Kubernetes pods, and the filesystem cache.

### 1.3 Exact Kernel Formulas Explaining `beelink-amd`'s Measured Numbers

Inspecting the upstream Linux kernel source explains your `sysfs` numbers down to the exact byte:

- **Default TTM page limit (`drivers/gpu/drm/ttm/ttm_device.c` → `ttm_global_init()`):**  
  ```c
  /* Limit the number of pages in the pool to about 50% of the total
   * system memory.
   */
  num_pages = ((u64)si.totalram * si.mem_unit) >> PAGE_SHIFT;
  num_pages /= 2;
  ```
  On `beelink-amd`, OS-visible RAM is `46.96 GiB` (`12,310,700` 4 KiB pages). Dividing by 2 gives `ttm.pages_limit = 6,155,350` pages → `6,155,350 × 4,096 = 25,212,313,600` bytes = **`23.48 GiB`** exact ([`ttm_device.c`](https://github.com/torvalds/linux/blob/master/drivers/gpu/drm/ttm/ttm_device.c), [`ttm_tt.c`](https://github.com/torvalds/linux/blob/master/drivers/gpu/drm/ttm/ttm_tt.c)).
- **How `amdgpu` sizes GTT (`drivers/gpu/drm/amd/amdgpu/amdgpu_ttm.c`):**  
  `amdgpu` initializes its GTT manager directly from `ttm_tt_pages_limit() << PAGE_SHIFT` and caps it at `totalram_pages()` on APUs ([`amdgpu_ttm.c`](https://github.com/torvalds/linux/blob/master/drivers/gpu/drm/amd/amdgpu/amdgpu_ttm.c), [`amdgpu_gtt_mgr.c`](https://github.com/torvalds/linux/blob/master/drivers/gpu/drm/amd/amdgpu/amdgpu_gtt_mgr.c)).
- **`amdgpu.gttsize` is deprecated:**  
  Both the [official `amdgpu` Module Parameters doc](https://docs.kernel.org/gpu/amdgpu/module-parameters.html) and `amdgpu_ttm.c` explicitly deprecate `amdgpu.gttsize` (`drm_warn: "Configuring gttsize via module parameter is deprecated, please use ttm.pages_limit"`).
- **The two modern kernel parameters (`ttm` module):**
  - **`ttm.pages_limit=<pages>`** (`ttm_tt.c`): Hard cap on total 4 KiB pages TTM may allocate across all GPU GTT buffer objects.
  - **`ttm.page_pool_size=<pages>`** (`drivers/gpu/drm/ttm/ttm_pool.c`): Cap on the write-combined/uncached page recycle pool kept by TTM to avoid expensive CPU cache-attribute (`set_memory_wc` / TLB flush) churn on repeated allocations ([`ttm_pool.c`](https://github.com/torvalds/linux/blob/master/drivers/gpu/drm/ttm/ttm_pool.c)). Setting both `ttm.pages_limit` and `ttm.page_pool_size` to the same target (e.g. `12582912` pages = `48 GiB`) avoids slow page-attribute setup when loading large models.
- **`adev->apu_prefer_gtt` (`amdgpu_ttm.c`):**  
  On APUs where `real_vram_size < gtt_size` (which is true on `beelink-amd`: `16 GiB < 23.48 GiB`), `amdgpu` automatically sets `adev->apu_prefer_gtt = true` so KFD/compute paths recognize that GTT is the primary large-memory pool rather than the smaller BIOS carve-out.

### 1.4 Is There Any Bandwidth or Latency Difference Between BIOS UMA and GTT?

**For LLM inference on Cezanne DDR4 APUs: effectively zero bandwidth difference.**
- Both BIOS UMA and GTT read from the exact same physical dual-channel DDR4-3200 memory controller (`51.2 GB/s`).
- The micro-architectural difference is address translation: UMA carve-out uses contiguous physical ranges with minimal GPU TLB misses, whereas GTT traverses the GPUVM page tables (2 MiB huge pages when `ttm_pool` allocates high-order pages, or 4 KiB pages under fragmentation). For sequential weight streaming in LLM matrix-vector multiplications, GPU TLB caching hides this almost completely (typically < 1–2% difference in `llama-bench`).

### 1.5 Trade-offs: Large BIOS UMA vs. Small BIOS UMA + Expanded GTT (Linux ≥ 6.9 / 7.x)

Notice the **"50% of remainder" penalty** when leaving `ttm.pages_limit` at default: every `1 GiB` you statically lock in BIOS UMA removes `1 GiB` from Linux RAM and shrinks default GTT by `0.5 GiB`.

| Configuration on 64 GiB `beelink-amd` | BIOS UMA (`VRAM`) | OS / K3s Visible RAM | `amdgpu` GTT Limit | Total Vulkan Pool (`VRAM + GTT`) | Practical Trade-off |
| :--- | :---: | :---: | :---: | :---: | :--- |
| **Current state** (BIOS 16G, default TTM) | `16.0 GiB` | `47.0 GiB` | `23.5 GiB` | **`39.5 GiB`** | Zero-change baseline; runs models up to ~35 GB today, but `16 GiB` is permanently wasted when idle and large models cross the 16 GiB heap boundary. |
| **Small UMA, default TTM** (BIOS 1G) | `1.0 GiB` | `62.0 GiB` | `31.0 GiB` | `32.0 GiB` | Reclaims `15 GiB` for Kubernetes, but lowers total GPU ceiling from `39.5 GiB` to `32.0 GiB`. |
| **Recommended K3s tuning** (BIOS `512M–1G` + `ttm.pages_limit=12582912` = 48 GiB) | `1.0 GiB` | **`62.0 GiB`** | **`48.0 GiB`** | **`49.0 GiB`** | Best of both worlds: K3s sees `62 GiB` when idle; GPU gets a single contiguous `48 GiB` GTT ceiling (no 16 GiB/23 GiB split); leaves `≥ 14 GiB` hard floor for K3s/etcd/Longhorn. |

**OOM & Pinning Quirk to Respect on a K3s Control-Plane Node:**  
Active GPU command submissions pin their referenced GTT pages in physical RAM so the GPU's DMA engines never fault mid-shader. Under Linux kernels ≥ 6.9 / 7.x, TTM registers a kernel memory shrinker (`ttm_tt_mgr_init`) that can swap out *idle* GTT buffers under pressure, **but active LLM weight buffers are hot on every token** and cannot be evicted while serving. Never set `ttm.pages_limit` near 100% of RAM on a Kubernetes control-plane node—if a rogue model load pins 58 GiB out of 62 GiB, the Linux OOM killer will shoot `kubelet`, `k3s`, or `etcd` before TTM releases active Vulkan allocations. Capping `ttm.pages_limit` at **`40–48 GiB`** (`65–75%` of RAM) plus setting a Kubernetes pod `resources.limits.memory` guard keeps the cluster safe.

---

## 2. Vulkan Compute (Mesa RADV) vs. ROCm on Vega 8 (`gfx90c`) & How `llama.cpp` Uses Vulkan Heaps

### 2.1 Why Vulkan (Mesa RADV) Beats ROCm on `gfx90c`

1. **Official ROCm Support Matrix Excludes `gfx90c`:**  
   Per [AMD's Official ROCm Linux System Requirements](https://rocm.docs.amd.com/projects/install-on-linux/en/latest/reference/system-requirements.html), legacy Vega (`gfx900`) is unsupported in modern ROCm releases, and integrated Vega APUs (`gfx90c` — Renoir/Cezanne) have **never** had an official prebuilt ROCm SDK target. Running ROCm on `gfx90c` requires fragile community workarounds (`HSA_OVERRIDE_GFX_VERSION=9.0.0`, custom-compiled `rocBLAS`/Tensile kernels, and frequent breakage across ROCm/kernel upgrades).
2. **Mesa RADV Is Mainline, Zero-Maintenance, and Actively Optimized:**  
   Mesa's open-source [RADV Vulkan driver](https://docs.mesa3d.org/drivers/radv.html) (version `26.1.6` on `beelink-amd`) ships directly in Pop!_OS/Ubuntu's standard packages, uses the fast ACO shader compiler, and supports `gfx90c` as a first-class hardware target without out-of-tree kernel modules (`amdgpu-dkms` is not needed).
3. **Exact `gfx90c` Hardware Capabilities Under RADV & `ggml-vulkan`:**  
   Cross-referencing the [LLVM AMDGPU Usage Guide](https://llvm.org/docs/AMDGPUUsage.html) and `get_device_architecture()` in [`ggml-vulkan.cpp`](https://github.com/ggml-org/llama.cpp/blob/master/ggml/src/ggml-vulkan/ggml-vulkan.cpp):
   - **Architecture classification:** Because `gfx90c` has fixed Wave64 subgroups (`minSubgroupSize == maxSubgroupSize == 64`), `ggml-vulkan` classifies it as `AMD_GCN` (distinct from RDNA's Wave32/Wave64 dual mode).
   - **Packed FP16 (`VK_KHR_shader_float16_int8`):** Supported natively at 2× FP32 rate (`4.10 TFLOPS` peak), heavily leveraged by `ggml-vulkan` compute shaders.
   - **No Cooperative Matrix (`VK_KHR_cooperative_matrix`):** RADV's hardware [cooperative matrix](https://registry.khronos.org/vulkan/specs/latest/man/html/VK_KHR_cooperative_matrix.html) (WMMA) requires RDNA3 (`gfx11`) or newer. Vega 8 executes scalar/vector subgroup shaders instead.
   - **No Hardware `dp4a` (`v_dot4_i32_i8`):** Unlike Vega 20 (`gfx906`) and RDNA2+, `gfx90c` lacks native 8-bit integer dot-product instructions, so quantized matmul shaders dequantize blocks into FP16/FP32 registers inside the compute shader. On **decode** this is practically free (you are already hitting **93% of DDR4 bandwidth!**), while on **prefill** it caps sustained Q4 throughput to `~0.7–0.85 TFLOPS`.

### 2.2 Inside `llama.cpp`'s Vulkan Memory Allocator (Verified Source Trace)

In Vulkan, a GPU driver exposes physical memory pools as **`VkMemoryHeap`** entries and access combinations as **`VkMemoryType`** entries ([Khronos `VkPhysicalDeviceMemoryProperties`](https://registry.khronos.org/vulkan/specs/latest/man/html/VkPhysicalDeviceMemoryProperties.html), [`VkMemoryPropertyFlagBits`](https://registry.khronos.org/vulkan/specs/latest/man/html/VkMemoryPropertyFlagBits.html)). On `beelink-amd`, Mesa RADV exposes two primary heaps to Vulkan:
- **Heap 0 (`DEVICE_LOCAL`):** Your `16.00 GiB` BIOS UMA carve-out, exposing `DEVICE_LOCAL | HOST_VISIBLE | HOST_COHERENT` (CPU-accessible because the entire APU carve-out is visible via BAR/aperture).
- **Heap 1 (Host/System GTT):** Your `23.48 GiB` `amdgpu` GTT pool, exposing `HOST_VISIBLE | HOST_COHERENT` (and cached host-visible types).

Here is **exactly** what `llama.cpp` does with those two heaps, verified line-by-line in [`ggml-vulkan.cpp`](https://github.com/ggml-org/llama.cpp/blob/master/ggml/src/ggml-vulkan/ggml-vulkan.cpp) and [`ggml-vulkan-buffers.cpp`](https://github.com/ggml-org/llama.cpp/blob/master/ggml/src/ggml-vulkan/ggml-vulkan-buffers.cpp):

#### A. Why `--list-devices` Reports `40,428 MiB` (`39.48 GiB`)
In `ggml_backend_vk_get_device_memory()` (`ggml-vulkan.cpp`):
```cpp
const bool is_integrated_gpu = vkdev.getProperties().deviceType == vk::PhysicalDeviceType::eIntegratedGpu;
...
for (uint32_t i = 0; i < memprops.memoryProperties.memoryHeapCount; ++i) {
    const vk::MemoryHeap & heap = memprops.memoryProperties.memoryHeaps[i];
    if (is_integrated_gpu || (heap.flags & vk::MemoryHeapFlagBits::eDeviceLocal)) {
        *total += heap.size;
        if (membudget_supported && i < budgetprops.heapUsage.size()) {
            const vk::DeviceSize budget = std::min(budgetprops.heapBudget[i], heap.size);
            *free += budget > budgetprops.heapUsage[i] ? budget - budgetprops.heapUsage[i] : 0;
        } else {
            *free += heap.size;
        }
    }
}
```
Because Vega 8 reports `eIntegratedGpu`, `llama.cpp` deliberately sums **both** the `DEVICE_LOCAL` UMA heap (`16,384 MiB`) and the GTT heap (`24,044 MiB`) and queries live free budgets via [`VK_EXT_memory_budget`](https://registry.khronos.org/vulkan/specs/latest/man/html/VK_EXT_memory_budget.html) → **`40,428 MiB total, 38,878 MiB free`**.

#### B. Chunked Allocation (`1 GiB` Suballocation Blocks) Prevents Single-Buffer Limit Failures
A common fear with two heaps (16 GiB + 23.5 GiB) or RADV's `maxMemoryAllocationSize` (often `2–4 GiB` per single `vkAllocateMemory` call) is: *"Will an 18.6 GB model fail to allocate because it doesn't fit in one 16 GiB heap or one `maxMemoryAllocationSize` buffer?"*

**No.** In `ggml-vulkan.cpp` (lines 5996–6005 & 17814):
```cpp
// Limit batching of allocations to 1GB by default to avoid fragmentation issues
device->suballocation_block_size = 1024*1024*1024;
device->suballocation_block_size = std::min(device->suballocation_block_size, device->max_memory_allocation_size);
```
`ggml_backend_vk_buffer_type_get_max_size()` returns `suballocation_block_size` (`1 GiB` by default, overrideable via `GGML_VK_SUBALLOCATION_BLOCK_SIZE`). Consequently, `llama.cpp` packs model tensors into **`≤ 1 GiB` Vulkan buffers** (~19 allocations for an 18.6 GB model). As long as no *individual tensor* exceeds `max_buffer_size` (for `Qwen3-30B-A3B` at Q4_K_M, the largest single tensor is `< 250 MiB`), the model loads cleanly across the two heaps.

#### C. Automatic UMA → GTT Spillover on Integrated GPUs
In `ggml_vk_create_buffer_device()` (`ggml-vulkan-buffers.cpp`, lines 219–261), when `device->uma == true` (set from `eIntegratedGpu`):
```cpp
} else if (device->uma) {
    // On UMA, prefer host-visible memory so direct tensor borrowing works.
    // If unavailable, fall back to device-local memory.
    buf = ggml_vk_create_buffer(device, size, {
        vk::MemoryPropertyFlagBits::eDeviceLocal | vk::MemoryPropertyFlagBits::eHostVisible | vk::MemoryPropertyFlagBits::eHostCoherent,
        vk::MemoryPropertyFlagBits::eDeviceLocal,
        vk::MemoryPropertyFlagBits::eHostVisible | vk::MemoryPropertyFlagBits::eHostCoherent
    });
}
```
Walk through what happens when loading an 18.6 GB model on `beelink-amd`'s current 16 GiB UMA + 23.5 GiB GTT split:
1. Chunks 1–15 (`~15 GiB`) match tier 1 (`DEVICE_LOCAL | HOST_VISIBLE | HOST_COHERENT`) and allocate in Heap 0 (BIOS UMA).
2. Chunk 16 hits `VK_ERROR_OUT_OF_DEVICE_MEMORY` on Heap 0. Inside `ggml_vk_create_buffer()` (lines 147–177), the exception is caught and retried against the next tier in the list.
3. Tier 2 (`DEVICE_LOCAL`) also fails on Heap 0, so it falls through to **Tier 3 (`HOST_VISIBLE | HOST_COHERENT`)**, which succeeds on Heap 1 (**Linux GTT**) for chunks 16–19 plus the KV cache!

#### D. Subtle Gotchas & Environment Variables in `ggml-vulkan`
- **`mmap` is automatically disabled on iGPUs (and you should leave it that way):**  
  In `ggml_backend_vk_device_get_props()` (`ggml-vulkan.cpp`), upstream `llama.cpp` explicitly sets:
  ```cpp
  /* .mmap_support = */ !ctx->is_integrated_gpu,
  ```
  And in [`src/llama-model.cpp`](https://github.com/ggml-org/llama.cpp/blob/master/src/llama-model.cpp), `--load-mode auto` (the default; see [`common/arg.cpp`](https://github.com/ggml-org/llama.cpp/blob/master/common/arg.cpp)) automatically sets `use_mmap = false` whenever any device reports `!mmap_support`. Why? On a discrete GPU, `mmap` reads from host RAM page cache into separate card VRAM; on a UMA APU, `mmap` pins a **second copy** of the GGUF file in Linux page cache on top of the Vulkan buffer copy in the *same* DDR4 RAM! **Never force `--load-mode mmap` on `beelink-amd`**—stick with the default `--load-mode auto` (or explicit `--load-mode none`).
- **Host buffer import disabled on AMD:**  
  `ggml_vk_host_buffer_import_usable()` (`ggml-vulkan.cpp` line 5733) returns `false` on `VK_VENDOR_ID_AMD` with the comment: `// amdgpu re-faults all pages of every imported host allocation on each submission`. `llama.cpp` already avoids that kernel trap automatically.
- **`GGML_VK_PREFER_HOST_MEMORY=1`:**  
  Reverses `ggml_vk_create_buffer_device()` to try `HOST_VISIBLE | HOST_COHERENT` *before* `DEVICE_LOCAL` (lines 222–224 of `ggml-vulkan-buffers.cpp`). Keep it unset by default since `device->uma` already falls back cleanly, but keep it in your debugging toolkit if a specific large model triggers `ErrorDeviceLost` or `amdgpu_vm_validate() failed` right at the 16 GiB UMA boundary before you shrink BIOS UMA.
- **Essential `llama-server` flags for `beelink-amd` (verified in [`common/arg.cpp`](https://github.com/ggml-org/llama.cpp/blob/master/common/arg.cpp) & [`tools/server/README.md`](https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md)):**
  - `-ngl 99` (or `--n-gpu-layers all`): Offload all layers to `Vulkan0`.
  - `-fa on` (`--flash-attn on`): Enables [FlashAttention-2](https://arxiv.org/abs/2307.08691) tiled attention kernels, keeping attention memory $O(N)$ instead of $O(N^2)$ and unlocking KV-cache quantization.
  - `-ctk q8_0 -ctv q8_0` (`--cache-type-k` / `--cache-type-v`): Cuts KV-cache memory footprint **and** KV-cache memory bandwidth reads by **~2×** versus FP16 with negligible quality loss—vital on a `51.2 GB/s` bus when serving 8K–32K contexts!
  - `--n-cpu-moe N` (`-ncmoe N`): Keeps the routed MoE expert weights of the first `N` layers on CPU while keeping attention, dense FFNs, and remaining layers on Vulkan (see Section 3.3 for when to use or skip this on an APU).

---

## 3. Dense vs. Sparse Mixture-of-Experts (MoE) Models & Quantization Physics

### 3.1 The Roofline Model: Why Decode Is Bandwidth-Bound and Prefill Is Compute-Bound

Every transformer forward pass has two completely different execution phases:

1. **Prefill (Prompt Processing, `pp`):**  
   You send a prompt of $S$ tokens (say $S = 512$ tokens). The model processes all 512 tokens **in parallel** as a matrix-matrix multiplication (**GEMM**): `[512 × d] × [d × d]`. Every weight byte read from DDR4 is reused 512 times across the batch (`arithmetic intensity ≈ 512 FLOPs/byte`).
   - On `beelink-amd`, the **ridge point** of Vega 8's Roofline is:
     $$\text{Ridge Point} = \frac{\text{Sustained Q4 Compute}}{\text{Effective Memory Bandwidth}} \approx \frac{730\text{ GFLOP/s}}{47.5\text{ GB/s}} \approx 15\text{–}20\text{ FLOPs/byte}$$
   - Since prefill has arithmetic intensity $\gg 20$, **prefill is compute-bound**—governed by Vega 8's 8 Compute Units (`~0.7–0.85 TFLOPS` effective Q4).
2. **Decode (Token Generation, `tg`):**  
   Autoregressive generation produces **1 token at a time** ($S = 1$), because token $t+1$ depends on token $t$. Each step is a matrix-vector multiplication (**GEMV**): `[1 × d] × [d × d]`. You must stream **100% of the active model weights + the accumulated KV cache** out of DDR4 just to compute **1 token** (`arithmetic intensity ≈ 2 FLOPs/byte` for FP16, or `~3.5 FLOPs/byte` for Q4_K_M).
   - Since $3.5 \ll 20$, **decode is 100% memory-bandwidth bound**. Even if Vega 8 had 10× more shaders, decode speed would barely budge!

This gives the fundamental decode speed equation for `beelink-amd`:

$$\text{tok/s}_{\text{decode}} \approx \frac{B_{\text{eff}}}{W_{\text{active}} + \text{KV}_{\text{ctx}}}$$

where $B_{\text{eff}} \approx 45\text{–}47.5\text{ GB/s}$ (your live measured bandwidth on `qwen2.5-1.5b-instruct-q4_k_m.gguf`: $1.12\text{ GB} \times 42.6\text{ tok/s} = 47.7\text{ GB/s}$).

### 3.2 Quantization Physics: Why `Q4_K_M` Is the Sweet Spot

Standard weights stored in `FP16`/`BF16` consume **2.0 bytes/parameter**. On a `47.5 GB/s` bus, even an `8B` model in `FP16` (`16 GB`) crawls at `~2.9 tok/s`.

**Quantization** compresses weights into lower-bit representations grouped into small blocks with shared high-precision scale factors (e.g., `llama.cpp`'s K-quants like `Q4_K_M`, which uses 4-bit weights for most tensors and 6-bit for sensitive attention/output tensors, averaging **~4.8–5.0 bits/parameter ≈ 0.60–0.62 bytes/parameter**):
- **~3.3× smaller footprint** and **~3.3× faster decode** than FP16 (because you stream 3.3× fewer bytes per token across DDR4).
- Minimal perplexity degradation compared to Q3/Q2, which start noticeably degrading coding and structured JSON/tool-calling reliability.
- **KV Cache & GQA ([Ainslie et al., 2023](https://arxiv.org/abs/2305.13245)):** Modern models use **Grouped-Query Attention (GQA)** (sharing 4–8 Key/Value heads across 32–40 Query heads) and sometimes **Sliding-Window Attention** (like Gemma 3's 5:1 local-to-global ratio), shrinking KV cache by 4–8×. Adding `-fa on -ctk q8_0 -ctv q8_0` halves KV cache size and bandwidth again.

### 3.3 Dense Transformers vs. Sparse Mixture-of-Experts (MoE)

In a **Dense Transformer**, every token passes through **every parameter** of every feed-forward network (FFN) layer. If a dense model has `30B` parameters, you must read all `~18 GB` of Q4 weights from DDR4 for *every single output token* → `~2.5 tok/s` (painfully slow).

In a **Sparse Mixture-of-Experts (MoE)** architecture (popularized in open weights by [Mixtral of Experts](https://arxiv.org/abs/2401.04088) and scaled to fine-grained experts in [Qwen3 Technical Report](https://arxiv.org/abs/2505.09388)):
- Each transformer layer's single large FFN is replaced by $E$ smaller independent expert FFNs (e.g., **128 experts** in `Qwen3-30B-A3B`) plus a tiny linear **router (gating) network**.
- For each token, the router scores all 128 experts and activates only the **top-$k$** (e.g., **$k = 8$ experts** in `Qwen3-30B-A3B`).
- **The magic ratio (`Total Params` vs. `Active Params`):**
  - **Total Parameters in RAM:** `30.5B` (`~18.6 GB` at Q4_K_M) → gives the model the broad world knowledge, coding fluency, and reasoning capacity of a 14B–32B class model.
  - **Active Parameters Read per Token:** Only **`3.3B`** (`~2.0–2.2 GB` at Q4_K_M) → Vega 8 skips the other 120 experts in each layer and streams only `~2.1 GB` per token!
  - **Result on `beelink-amd`:** `~15–20 tok/s` decode (factoring in ~10–15% router/sparse-dispatch overhead) instead of `~2.5 tok/s`—a **6–8× speedup** for the same total parameter count!

```text
Dense 14B (Q4_K_M = 9.0 GB)               Sparse MoE 30B-A3B (Q4_K_M = 18.6 GB)
Every token reads ALL 9.0 GB:             Every token routes to 8 of 128 experts:
[========== 9.0 GB read ==========]       [Attn + Router] -> [8 Active Experts = ~2.1 GB read]
                                                             [120 Inactive Experts = SKIPPED!]
47.5 GB/s / 9.0 GB = ~5.0 tok/s           47.5 GB/s / 2.1 GB (~85% eff.) = ~15–20 tok/s
```

#### Prefill Nuance & CPU+GPU Hybrid (`--n-cpu-moe`) on an APU
Two subtle behaviors matter specifically on `beelink-amd`:
1. **MoE Prefill Touches All Experts Across a Batch:** While *each* token in a 512-token prompt only performs `3.3B` parameters' worth of FLOPs (so prefill compute stays fast—`~70–105 tok/s`, roughly 3× faster than a dense 14B model!), across 512 distinct tokens almost all 128 experts get selected by at least one token. The GPU therefore reads the full `18.6 GB` once per prefill batch, which adds `~0.4 s` of memory-transfer overhead per batch—tiny compared to compute time.
2. **Should you use `--n-cpu-moe` (CPU+GPU hybrid split) on `beelink-amd`?**
   - On a **discrete GPU with 8–12 GB VRAM**, `--n-cpu-moe` is essential because `18.6 GB` doesn't fit in VRAM, so you put attention on GPU and overflow routed experts to CPU DDR RAM.
   - **On `beelink-amd` (UMA APU with `39.5 GiB` Vulkan pool), you should KEEP ALL LAYERS ON VULKAN (`-ngl 99`, NO `--n-cpu-moe`)!** Why?
     1. Both CPU and GPU share the *exact same* `51.2 GB/s` DDR4 bus—offloading experts to CPU buys **zero** extra memory bandwidth.
     2. Your Zen 3 CPU has turbo boost disabled (for quiet thermals) and lacks AVX-512 (Zen 3 is AVX2-only), so its FP32/FP16 matmul throughput (`~0.25–0.4 TFLOPS` sustained on 8 cores at 3.2 GHz) is significantly slower than Vega 8's 8 CUs (`~0.73 TFLOPS` sustained Q4), especially on prefill.
     3. Hybrid GPU↔CPU execution forces synchronization barriers and intermediate activation copies between Vulkan command buffers and CPU threads every single layer, actively **hurting** decode latency.
   - *Only exception:* If you ever run a massive MoE model (> 45 GB, e.g., `Llama-4-Scout` or `Qwen3-235B` heavily quantized—not practical on 64 GiB) that exceeds your Vulkan GTT pool limit, `--n-cpu-moe` acts as a graceful overflow valve.

---

## 4. 2025–2026 Open-Weight Model Survey & Projected Performance on `beelink-amd`

All estimates below are calculated directly from `beelink-amd`'s measured `45–47.5 GB/s` decode bandwidth and `~0.73 TFLOPS` effective Q4 prefill throughput (at short-to-moderate context lengths of 2K–8K tokens with `-fa on -ctk q8_0 -ctv q8_0`). Longer contexts (32K+) will slightly reduce decode speed as KV-cache reads grow.

### 4.1 Generative Chat, Coding & Reasoning Models (`Q4_K_M` GGUF)

| Model (Primary Source) | Architecture | Total / Active Params | Native Context | Q4_K_M Size | Est. Decode (`tok/s`) | Est. Prefill (`tok/s`) | Best Role on `beelink-amd` |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :--- |
| **`Qwen2.5-1.5B-Instruct`** *(Measured Baseline)* | Dense (GQA) | `1.5B` / `1.5B` | 32K | `1.04 GiB` | **42.4–42.8** *(measured)* | **274–288** *(measured)* | Ultra-fast routing, classification, smoke tests |
| **[`Llama-3.2-3B-Instruct`](https://huggingface.co/meta-llama/Llama-3.2-3B-Instruct)** | Dense (GQA) | `3.2B` / `3.2B` | 128K | `~2.0 GB` | `~20–23` | `~110–140` | Lightweight extraction, summarization |
| **[`Phi-4-mini-instruct`](https://huggingface.co/microsoft/Phi-4-mini-instruct)** / **[`Phi-4-mini-reasoning`](https://huggingface.co/microsoft/Phi-4-mini-reasoning)** ([arXiv:2503.01743](https://arxiv.org/abs/2503.01743)) | Dense (GQA 24Q/8KV, 200K vocab) | `3.8B` / `3.8B` | 128K | `~2.5 GB` | `~18–21` | `~95–125` | Compact math/logic reasoning & fast tool use |
| **[`Qwen3-4B`](https://huggingface.co/Qwen/Qwen3-4B)** ([arXiv:2505.09388](https://arxiv.org/abs/2505.09388)) | Dense (GQA 32Q/8KV, QK-Norm) | `4.0B` / `4.0B` | 32K | `~2.5 GB` | `~17–20` | `~90–120` | Best tiny all-rounder; dual `/think` & `/no_think` modes |
| **[`Gemma-3-4B-it`](https://huggingface.co/google/gemma-3-4b-it)** ([arXiv:2503.19786](https://arxiv.org/abs/2503.19786)) | Dense + SigLIP Vision, 5:1 Local/Global | `4.3B` / `~3.9B` text | 128K | `~2.5–3.1 GB` | `~17–20` | `~90–120` | Multimodal (image+text) with tiny long-context KV cache |
| **[`Qwen3-8B`](https://huggingface.co/Qwen/Qwen3-8B)** ([arXiv:2505.09388](https://arxiv.org/abs/2505.09388)) | Dense (GQA 32Q/8KV) | `8.2B` / `8.2B` | 128K | `~5.0 GB` | `~8.5–9.5` | `~45–60` | Strong small-footprint coding/chat when saving RAM |
| **[`Ministral-8B-Instruct-2410`](https://huggingface.co/mistralai/Ministral-8B-Instruct-2410)** | Dense (1:3 Full/Sliding, GQA) | `8.0B` / `8.0B` | 128K | `~4.9 GB` | `~8.5–9.5` | `~45–60` | Fast instruction following, low KV footprint |
| **[`Gemma-3-12B-it`](https://huggingface.co/google/gemma-3-12b-it)** ([arXiv:2503.19786](https://arxiv.org/abs/2503.19786)) | Dense + SigLIP Vision, 5:1 Local/Global | `12.2B` / `~11.8B` | 128K | `~7.3 GB` | `~5.8–6.5` | `~30–40` | High-quality multimodal / document analysis |
| **[`Qwen3-14B`](https://huggingface.co/Qwen/Qwen3-14B)** ([arXiv:2505.09388](https://arxiv.org/abs/2505.09388)) | Dense (GQA 40Q/8KV) | `14.8B` / `14.8B` | 128K | `~9.0 GB` | `~4.8–5.3` | `~24–32` | Strong dense model, but eclipsed in speed by `30B-A3B` |
| **[`Phi-4-reasoning`](https://huggingface.co/microsoft/Phi-4-reasoning)** ([arXiv:2504.21318](https://arxiv.org/abs/2504.21318)) | Dense (GQA) | `14.7B` / `14.7B` | 32K | `~9.0 GB` | `~4.8–5.3` | `~24–32` | Deep chain-of-thought math/code (async/offline tasks) |
| **[`Gemma-3-27B-it`](https://huggingface.co/google/gemma-3-27b-it)** ([arXiv:2503.19786](https://arxiv.org/abs/2503.19786)) | Dense + SigLIP Vision, 5:1 Local/Global | `27.4B` / `~27B` | 128K | `~16.5–17.3 GB` | `~2.5–2.8` | `~12–17` | Batch/background tasks only (too slow for interactive chat) |
| **★ [`Qwen3-30B-A3B`](https://huggingface.co/Qwen/Qwen3-30B-A3B)** ([arXiv:2505.09388](https://arxiv.org/abs/2505.09388)) | **Sparse MoE** (128 experts, 8 active, 48L, GQA 32Q/4KV) | **`30.5B` / `3.3B`** | 32K (131K YaRN) | `~18.6 GB` | **`~15–20`** | **`~70–105`** | **Flagship sweet spot on `beelink-amd`: 14B–32B quality at 4B-model speed!** |

> **Why `Qwen3-30B-A3B` wins decisively on `beelink-amd`:** Notice its GQA ratio is **32Q : 4KV** (half the KV heads of `Qwen3-8B` or `Qwen3-14B`!), keeping its KV cache remarkably compact even at 32K context (~`1.5 GiB` at `q8_0` for 32K tokens across 48 layers). Total footprint for `Qwen3-30B-A3B` Q4_K_M + 16K–32K `q8_0` KV cache + compute scratchpad is **`~20–21 GiB`**—fitting comfortably inside your existing `39.48 GiB` Vulkan pool with ~18 GiB to spare.

### 4.2 Embedding Models (For RAG, Semantic Search & Agent Memory)

Embedding models run a **single prefill pass** (no autoregressive decode loop) and are tiny enough to stay resident permanently alongside a chat model:

| Model (Primary Source) | Parameters | Max Context | Output Dimensions | GGUF Footprint (`Q8_0` / `F16`) | Highlights |
| :--- | :---: | :---: | :---: | :---: | :--- |
| **[`Qwen3-Embedding-0.6B`](https://huggingface.co/Qwen/Qwen3-Embedding-0.6B)** ([arXiv:2506.05176](https://arxiv.org/abs/2506.05176)) | `596M` | **32K** | Up to `1024` (MRL flexible) | `~640 MB` / `~1.2 GB` | Top-tier MTEB multilingual + code retrieval; long 32K context |
| **[`nomic-embed-text-v1.5`](https://huggingface.co/nomic-ai/nomic-embed-text-v1.5)** | `137M` | `8K` | `768` (MRL down to 64) | `~146 MB` / `~274 MB` | Ultra-fast, tiny footprint, great English technical docs |
| **[`BAAI/bge-m3`](https://huggingface.co/BAAI/bge-m3)** | `568M` | `8K` | `1024` (+ sparse & ColBERT) | `~635 MB` / `~1.14 GB` | Battle-tested 100+ language hybrid retrieval |

---

## 5. Actionable Recommendations for `beelink-amd`

### 5.1 Immediate Zero-BIOS-Change `llama-server` Flags
You can deploy `Qwen3-30B-A3B` (or `Qwen3-4B` / `Qwen3-8B` / `Gemma-3-4B-it`) **today** on your existing `39.48 GiB` Vulkan pool:

```bash
/app/llama-server \
  -m /models/Qwen3-30B-A3B-Q4_K_M.gguf \
  -ngl 99 \
  -c 16384 \
  -fa on \
  -ctk q8_0 -ctv q8_0 \
  --load-mode auto \
  --host 0.0.0.0 --port 8080
```

- **Verify zero `mmap` double-allocation:** Confirm in startup logs that `use_mmap` resolves to `false` under `--load-mode auto` (as coded in `ggml_backend_vk_device_get_props()` for iGPUs).
- **Skip `--n-cpu-moe`:** Keep all experts on `Vulkan0` (`-ngl 99`).
- **Keep `GGML_VK_PREFER_HOST_MEMORY` unset initially:** Benchmark first; only test `GGML_VK_PREFER_HOST_MEMORY=1` if you observe `ErrorDeviceLost` or `amdgpu_vm_validate` errors when crossing the 16 GiB UMA heap boundary.
- **Mind `ubatch` / long prompts:** On Vega 8's 8 CUs, a 4,000-token prompt on `Qwen3-30B-A3B` takes `~40–55 seconds` to prefill. Enable **prompt caching** (`--cache-reuse` / slot reuse in `llama-server`) so system prompts and conversation history are never re-prefilled turn after turn!

### 5.2 Recommended Host Tuning (Codify in Ansible `node-base` + One BIOS Visit)
When you next have physical/console access to `beelink-amd` and want to reclaim the `15 GiB` statically hidden from Kubernetes:

1. **BIOS / UEFI:** Lower **UMA Frame Buffer Size** from `16 GiB` to **`512 MiB` or `1 GiB`** (the minimum needed for display/framebuffer and basic DRM init). Linux/K3s immediately gains `~15 GiB` of visible RAM (`~62.5 GiB` total).
2. **Kernel Boot Parameters (via `kernelstub` on Pop!_OS, codified in Ansible):**  
   Set TTM limits to **`44–48 GiB`** (leaving `14–18 GiB` guaranteed headroom for K3s control-plane, `etcd`, and Longhorn):
   ```text
   ttm.pages_limit=11534336 ttm.page_pool_size=11534336
   ```
   *(Calculation: `44 GiB = 44 × 1024 × 1024 / 4 = 11,534,336` 4 KiB pages; for `48 GiB`, use `12582912`. Do **not** set the deprecated `amdgpu.gttsize`.)*
3. **Verify after reboot:**
   - `cat /sys/module/ttm/parameters/pages_limit` → `11534336`
   - `cat /sys/class/drm/card*/device/mem_info_gtt_total` → `47244640256` (`44.00 GiB`)
   - `/app/llama-server --list-devices` → `Vulkan0: ... (~46080 MiB)` in a clean single-dominant-heap layout.
4. **Kubernetes Guardrails:** Set `resources.limits.memory` on the `llama.cpp` pod (e.g., `28Gi` for `Qwen3-30B-A3B`) and pin it to `beelink-amd` via `nodeSelector` + GPU device plugin / `/dev/dri` access so a misconfigured model cannot exhaust node memory.

---

## 6. Verified Primary-Source Reading List

All links below were verified live (HTTP 200) against primary documentation, source repositories, specifications, and technical reports.

### Linux Kernel (`drm/amdgpu` & `TTM`)
- [Linux Kernel Docs — `amdgpu` Core Driver Infrastructure (Memory Domains: VRAM, GTT, CPU)](https://docs.kernel.org/gpu/amdgpu/driver-core.html)
- [Linux Kernel Docs — `amdgpu` Module Parameters (`gttsize` deprecation)](https://docs.kernel.org/gpu/amdgpu/module-parameters.html)
- [Linux Kernel Docs — `amdgpu` sysfs Memory Accounting (`mem_info_vram_total`, `mem_info_gtt_total`)](https://docs.kernel.org/gpu/amdgpu/driver-misc.html)
- [Linux Kernel Docs — DRM Memory Management (TTM & GEM)](https://docs.kernel.org/gpu/drm-mm.html)
- [Linux Kernel Source — `drivers/gpu/drm/ttm/ttm_device.c` (`ttm_global_init` 50% default)](https://github.com/torvalds/linux/blob/master/drivers/gpu/drm/ttm/ttm_device.c)
- [Linux Kernel Source — `drivers/gpu/drm/ttm/ttm_tt.c` (`ttm.pages_limit`)](https://github.com/torvalds/linux/blob/master/drivers/gpu/drm/ttm/ttm_tt.c)
- [Linux Kernel Source — `drivers/gpu/drm/ttm/ttm_pool.c` (`ttm.page_pool_size`)](https://github.com/torvalds/linux/blob/master/drivers/gpu/drm/ttm/ttm_pool.c)
- [Linux Kernel Source — `drivers/gpu/drm/amd/amdgpu/amdgpu_ttm.c` (`gtt_size`, `apu_prefer_gtt`)](https://github.com/torvalds/linux/blob/master/drivers/gpu/drm/amd/amdgpu/amdgpu_ttm.c)
- [Linux Kernel Source — `drivers/gpu/drm/amd/amdgpu/amdgpu_gtt_mgr.c`](https://github.com/torvalds/linux/blob/master/drivers/gpu/drm/amd/amdgpu/amdgpu_gtt_mgr.c)

### AMD Hardware ISA, ROCm Support & Mesa RADV / Vulkan Specs
- [AMD ROCm Documentation — Linux System Requirements & GPU Support Matrix](https://rocm.docs.amd.com/projects/install-on-linux/en/latest/reference/system-requirements.html)
- [LLVM Documentation — User Guide for AMDGPU Backend (`gfx90c` Target & ISA Capabilities)](https://llvm.org/docs/AMDGPUUsage.html)
- [Mesa 3D Documentation — RADV Vulkan Driver](https://docs.mesa3d.org/drivers/radv.html)
- [Khronos Vulkan Spec — `VkMemoryPropertyFlagBits`](https://registry.khronos.org/vulkan/specs/latest/man/html/VkMemoryPropertyFlagBits.html)
- [Khronos Vulkan Spec — `VkPhysicalDeviceMemoryProperties`](https://registry.khronos.org/vulkan/specs/latest/man/html/VkPhysicalDeviceMemoryProperties.html)
- [Khronos Vulkan Spec — `VK_EXT_memory_budget`](https://registry.khronos.org/vulkan/specs/latest/man/html/VK_EXT_memory_budget.html)
- [Khronos Vulkan Spec — `VK_KHR_cooperative_matrix`](https://registry.khronos.org/vulkan/specs/latest/man/html/VK_KHR_cooperative_matrix.html)

### `llama.cpp` Vulkan Backend & Server Source
- [`ggml-org/llama.cpp` — Build Guide (Vulkan Section)](https://github.com/ggml-org/llama.cpp/blob/master/docs/build.md)
- [`ggml-org/llama.cpp` — `ggml-vulkan.cpp` (iGPU heap summation, `1 GiB` suballocation, `mmap_support = !is_integrated_gpu`)](https://github.com/ggml-org/llama.cpp/blob/master/ggml/src/ggml-vulkan/ggml-vulkan.cpp)
- [`ggml-org/llama.cpp` — `ggml-vulkan-buffers.cpp` (`ggml_vk_create_buffer_device` UMA fallback & `GGML_VK_PREFER_HOST_MEMORY`)](https://github.com/ggml-org/llama.cpp/blob/master/ggml/src/ggml-vulkan/ggml-vulkan-buffers.cpp)
- [`ggml-org/llama.cpp` — `common/arg.cpp` (`--load-mode`, `-fa`, `-ctk`/`-ctv`, `--n-cpu-moe`)](https://github.com/ggml-org/llama.cpp/blob/master/common/arg.cpp)
- [`ggml-org/llama.cpp` — `src/llama-model.cpp` (`LLAMA_LOAD_MODE_AUTO` mmap negotiation)](https://github.com/ggml-org/llama.cpp/blob/master/src/llama-model.cpp)
- [`ggml-org/llama.cpp` — `tools/server/README.md`](https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md)

### Foundational Architecture Papers & Official Model Technical Reports
- [GQA: Training Generalized Multi-Query Transformer Models from Multi-Head Checkpoints (arXiv:2305.13245)](https://arxiv.org/abs/2305.13245)
- [FlashAttention-2: Faster Attention with Better Parallelism and Work Partitioning (arXiv:2307.08691)](https://arxiv.org/abs/2307.08691)
- [Mixtral of Experts (arXiv:2401.04088)](https://arxiv.org/abs/2401.04088)
- [Qwen3 Technical Report (arXiv:2505.09388)](https://arxiv.org/abs/2505.09388)
- [Qwen3 Embedding: Advancing Text Embedding and Reranking Through Foundation Models (arXiv:2506.05176)](https://arxiv.org/abs/2506.05176)
- [Gemma 3 Technical Report (arXiv:2503.19786)](https://arxiv.org/abs/2503.19786)
- [Phi-4-Mini Technical Report (arXiv:2503.01743)](https://arxiv.org/abs/2503.01743)
- [Phi-4-reasoning Technical Report (arXiv:2504.21318)](https://arxiv.org/abs/2504.21318)

### Official Hugging Face Model Cards
- Qwen3: [`Qwen/Qwen3-30B-A3B`](https://huggingface.co/Qwen/Qwen3-30B-A3B) · [`Qwen/Qwen3-4B`](https://huggingface.co/Qwen/Qwen3-4B) · [`Qwen/Qwen3-8B`](https://huggingface.co/Qwen/Qwen3-8B) · [`Qwen/Qwen3-14B`](https://huggingface.co/Qwen/Qwen3-14B) · [`Qwen/Qwen3-Embedding-0.6B`](https://huggingface.co/Qwen/Qwen3-Embedding-0.6B)
- Gemma 3: [`google/gemma-3-4b-it`](https://huggingface.co/google/gemma-3-4b-it) · [`google/gemma-3-12b-it`](https://huggingface.co/google/gemma-3-12b-it) · [`google/gemma-3-27b-it`](https://huggingface.co/google/gemma-3-27b-it)
- Phi-4: [`microsoft/Phi-4-mini-instruct`](https://huggingface.co/microsoft/Phi-4-mini-instruct) · [`microsoft/Phi-4-mini-reasoning`](https://huggingface.co/microsoft/Phi-4-mini-reasoning) · [`microsoft/Phi-4-reasoning`](https://huggingface.co/microsoft/Phi-4-reasoning)
- Llama & Mistral: [`meta-llama/Llama-3.2-3B-Instruct`](https://huggingface.co/meta-llama/Llama-3.2-3B-Instruct) · [`mistralai/Ministral-8B-Instruct-2410`](https://huggingface.co/mistralai/Ministral-8B-Instruct-2410)
- Embeddings: [`nomic-ai/nomic-embed-text-v1.5`](https://huggingface.co/nomic-ai/nomic-embed-text-v1.5) · [`BAAI/bge-m3`](https://huggingface.co/BAAI/bge-m3)
