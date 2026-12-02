# PCHM30 ColorOS 17 (Android 17, SDK 37) Single-Partition EROFS Port

Independent porting repository for **ColorOS 17 (Android 17, API 37)** on **OPPO A11x (`PCHM30` / `OP4A54`, Qualcomm SM6125 Snapdragon 665, frozen Android 11 `vendor`/`odm`)**.

## Key Architecture
- **No GPT Repartitioning**: Single-partition EROFS (`-zlz4hc,9`) packed inside stock `/dev/block/sda7` (`<= 5,473,566,720` bytes = `5.10 GiB`).
- **Linux 4.14 Kernel with Android 17 Backports**: `sys_epoll_pwait2` (syscall #441), `BPF_MAP_TYPE_RINGBUF`, `BTF`, `cgroup v2 freezer`, `EROFS+LZ4`, `FUSE_PASSTHROUGH`, `pidfd_open`.
- **Android 17 -> Android 11 Vendor Compatibility**:
  - Native Android 17 `com.android.vndk.v30.apex` (`minSdk=37`, unmodified & 4KB-aligned)
  - Complete 4-partition SELinux `30.0` mapping (`system`, `system_ext`, `product`) + frozen vendor context deduplication
  - VINTF FCM 5 (`compatibility_matrix.5.xml` with `4.14.117`), `<sepolicy-version>30.0</sepolicy-version>`, and `<vendor-ndk><version>30</version></vendor-ndk>`
  - `/system/etc/ueventd.rc` -> `import /vendor/ueventd.rc` + `import /odm/ueventd.rc` bridge
  - `cgroups.json` `cpuset_v2_mode` strip & `ro.bpf.kver_override=5.15.148`
  - Disabled incompatible AIDL `loc_sys_service`
  - Proven PCHM30 hardware stack: rear fingerprint bridge (`F_1511`), QCRIL audio bridge, `GrapheneCamera.apk`, SurfaceFlinger QTI 3.x HWC opcode guard, `oplus-services.jar` charging status fix, 280 DPI + calibrated LCD backlight table (`max=2047`), preserved ColorOS IME.
