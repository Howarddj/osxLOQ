# nullarc plugin features not in NullMoth 3.1

The combined package uses NullMoth **v3.1**'s Metal plugin for both GPUs. nullarc's own plugin is NullMoth 2.4.1 with about 560 changed lines.

Compared line by line against 3.1, 41 of nullarc's added code lines are already in 3.1 and 285 are not. Most of the 285 are features 3.1 reimplemented differently. These four appear **only** in nullarc:

| Feature (nullarc file) | What it does | Symptom if it is needed |
|---|---|---|
| Extended dynamic state 1 enabled on RADV (`nvmtl_vk.c`, `VkPhysicalDeviceExtendedDynamicStateFeaturesEXT eds1` chained into device creation) | turns on the feature behind `vkCmdSetPrimitiveTopology` and friends, which 3.1 also calls | Vulkan errors or wrong primitives on the 780M; RADV may refuse dynamic topology if the device is not created as Vulkan 1.3 |
| Buffer-texture hash (`NVMTLObjects.m/.h`, `_bufCopy`, `_bufHashed`, `_bufHash`) | detects changed contents of textures made from buffers | stale or flickering textures in apps that update buffer-backed textures |
| Private image ↔ IOSurface pages copy (`nvmtl_vk_image_host_xfer`, `_hostCopy`, `_hostRow`) | when an IOSurface can't be imported directly, a private GPU image is copied to and from the surface's pages | black or stale windows for surfaces with unusual alignment or pitch on the 780M |
| WindowServer GPU-time log (`NVMTLEventSync.m`, `NVMTL_WS_GPUTIME=1`) | diagnostic: average queued / running / finished-to-seen time of WindowServer's command buffers | none (diagnostic only) |

**How to port one:**

```sh
tools/plugin_merge.sh <nullarc source at v0.4.0-alpha> <work/nullmoth> merged/
```

This writes a three-way merge (base 2.4.1, nullarc, 3.1) of the 8 files into `merged/`. On the pinned versions it has 31 conflict regions, most of them one to five lines where both projects changed the same line. Port the hunks for the feature in question into `work/nullmoth/plugin`, then rebuild with `build-combined.sh`.

Test on the laptop first. Port only what the symptoms point to.
