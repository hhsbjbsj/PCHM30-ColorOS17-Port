#!/usr/bin/env bash
# Patch PCHM30 Android 17 kernel boot.img (Run #10 with sys_epoll_pwait2) into boot-cos17.img:
# 1. Switch /system first_stage_mount entry in ramdisk fstab from ext4 -> erofs (strip barrier=1/avb)
# 2. Remove /vendor/euclid/my_* mounts so merged ColorOS 17 /my_* dirs in EROFS root are preserved
# 3. Keep /vendor and /vendor/euclid/odm.img -> /odm intact
# 4. Optionally set androidboot.selinux=permissive and printk.devkmsg=on for bring-up
set -Eeuo pipefail

BOOT_IN="${1:?usage: patch_boot_cos17.sh <boot-in.img> <boot-out.img> [permissive|enforcing] [debug_kmsg:0|1] [kernel_image]}"
BOOT_OUT="${2:?usage: patch_boot_cos17.sh <boot-in.img> <boot-out.img> [permissive|enforcing] [debug_kmsg:0|1] [kernel_image]}"
SELINUX_MODE="${3:-permissive}"
DEBUG_KMSG="${4:-1}"
KERNEL_IMG="${5:-}"
MAGISKBOOT="${MAGISKBOOT:-magiskboot}"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/boot-cos17.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

cp -f "$BOOT_IN" "$WORK/boot.img"
if [ -n "$KERNEL_IMG" ]; then
  KERNEL_IMG="$(realpath "$KERNEL_IMG")"
fi
cd "$WORK"

echo "===== UNPACKING BOOT IMAGE ====="
"$MAGISKBOOT" unpack -h boot.img
ls -la "$WORK"

if [ -n "$KERNEL_IMG" ]; then
  echo "===== SWAPPING KERNEL WITH ANDROID 17 (epoll_pwait2) IMAGE ====="
  [ -f "$KERNEL_IMG" ] || { echo "[FATAL] Missing kernel image: $KERNEL_IMG"; exit 1; }
  echo "  Old kernel: $(ls -lh kernel 2>/dev/null || echo none)"
  cp -f "$KERNEL_IMG" "$WORK/kernel"
  echo "  New kernel: $(ls -lh kernel) [$(file -b kernel || true)]"
  # Verify ARM64 Image magic ("ARMd" at offset 0x38)
  python3 -c 'import pathlib; b=pathlib.Path("kernel").read_bytes(); assert b[0x38:0x3c]==b"ARMd", f"Bad ARM64 Image magic: {b[0x38:0x3c]!r}"; print("  [PASS] Verified ARM64 Image magic (ARMd)")'
  # Fix Linux 4.14 bpf_sk_storage UAF/RCU-stall deadlock in sk_clone_lock():
  # Android 17 netd BPF attaches sk_bpf_storage (+752) on sockets; sk_clone_lock() copied
  # sk->sk_bpf_storage via memcpy without clearing newsk->sk_bpf_storage = NULL, causing
  # double-free -> _raw_spin_lock_bh() infinite spinlock on CPU1 -> system-wide RCU stall freeze.
  # Merge [x21,#92]+[x21,#88] 32-bit zero stores into 64-bit str xzr,[x21,#88] and insert str xzr,[x19,#752].
  python3 - <<'PY_SK'
import pathlib, struct
p = pathlib.Path("kernel")
buf = bytearray(p.read_bytes())
anchor = struct.pack("<6I",
    0xa9067ebf, # stp xzr, xzr, [x21, #96]
    0x9107c2a0, # add x0, x21, #0x1f0
    0xb9005ebf, # str wzr, [x21, #92]
    0xb9005abf, # str wzr, [x21, #88]
    0xb900bea8, # str w8, [x21, #188]
    0x910102a8, # add x8, x21, #0x40
)
cnt = buf.count(anchor)
assert cnt == 1, f"[FATAL] Expected 1 sk_clone_lock anchor in kernel Image, found {cnt}"
off = buf.find(anchor)
struct.pack_into("<2I", buf, off + 8, 0xf9002ebf, 0xf9017a7f)
p.write_bytes(buf)
print(f"  [PASS] Patched sk_clone_lock() @ +0x{off:x}: str xzr,[x21,#88]; str xzr,[x19,#752] (clears newsk->sk_bpf_storage)")
PY_SK
fi

echo "=== Original boot header ==="
cat header

python3 - "$SELINUX_MODE" "$DEBUG_KMSG" <<'PY'
import sys, re
from pathlib import Path
mode = sys.argv[1]
dbg = sys.argv[2] == "1"
p = Path("header")
s = p.read_text(encoding="utf-8")
lines = []
for line in s.splitlines():
    if line.startswith("cmdline="):
        line = re.sub(r"\s*androidboot\.selinux=\S+", "", line)
        if mode == "permissive":
            line = line + " androidboot.selinux=permissive"
        if dbg or mode == "permissive":
            if "printk.devkmsg=" not in line:
                line = line + " printk.devkmsg=on"
    lines.append(line)
p.write_text("\n".join(lines) + "\n", encoding="utf-8")
PY
echo "=== Updated cmdline (selinux=${SELINUX_MODE}, debug_kmsg=${DEBUG_KMSG}) ==="
grep '^cmdline=' header

if [ ! -f ramdisk.cpio ]; then
  echo "[FATAL] ramdisk.cpio not found in boot.img!"
  ls -la
  exit 1
fi

echo "===== INSPECTING RAMDISK CPIO ====="
mkdir -p rd
(cd rd && cpio -idmu --no-absolute-filenames < ../ramdisk.cpio)

echo "=== All fstab / init files in ramdisk ==="
find rd -maxdepth 4 \( -name '*fstab*' -o -name '*.rc' \) -ls

python3 - <<'PY'
from pathlib import Path

rd = Path("rd")
fstabs = sorted(rd.rglob("*fstab*"))
if not fstabs:
    raise SystemExit("[FATAL] No fstab files found in boot ramdisk!")

patched_any_system = False
removed_manifest_count = 0

for fp in fstabs:
    if not fp.is_file():
        continue
    orig = fp.read_text(encoding="utf-8", errors="replace")
    print(f"\n--- ORIGINAL {fp} ---")
    print(orig)
    new_lines = []
    for line in orig.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            new_lines.append(line)
            continue
        parts = stripped.split()
        # Drop ALL euclid /my_* loop & bind mounts so merged ColorOS 17 /my_* dirs in EROFS root stay visible
        if len(parts) >= 2 and (
            parts[1].startswith("/my_")
            or parts[1].startswith("/mnt/product/my_")
            or "/euclid/my_" in parts[0]
            or parts[0].startswith("/mnt/product/my_")
        ):
            print(f"  [DROP my_* mount] {line}")
            new_lines.append(f"# [COS17-PORT-REMOVED] {line}")
            removed_manifest_count += 1
            continue
        # Convert /system (or /) mount entry from ext4 -> erofs and remove ext4-only mount options
        if len(parts) >= 5 and parts[1] in ("/system", "/"):
            dev, mnt, fstype, mnt_opts, fs_mgr = parts[0], parts[1], parts[2], parts[3], parts[4]
            if fstype == "ext4":
                fstype = "erofs"
                opts = [o for o in mnt_opts.split(",") if o not in ("barrier=1", "barrier=0", "discard", "data=ordered", "errors=panic", "noauto_da_alloc")]
                if "ro" not in opts:
                    opts.insert(0, "ro")
                mnt_opts = ",".join(opts)
                mgr_opts = [o for o in fs_mgr.split(",") if not o.startswith("avb") and not o.startswith("verify")]
                fs_mgr = ",".join(mgr_opts)
                new_line = f"{dev}  {mnt}  {fstype}  {mnt_opts}  {fs_mgr}"
                print(f"  [PATCH system->erofs] {new_line}")
                new_lines.append(new_line)
                patched_any_system = True
                continue
        new_lines.append(line)

    updated = "\n".join(new_lines) + "\n"
    fp.write_text(updated, encoding="utf-8")
    print(f"--- PATCHED {fp} ---")
    print(updated)

for rc in sorted(rd.rglob("*.rc")):
    if not rc.is_file():
        continue
    s = rc.read_text(encoding="utf-8", errors="replace")
    if "my_manifest" in s:
        print(f"[INFO] Found my_manifest reference in {rc}:")
        out_lines = []
        for l in s.splitlines():
            if "my_manifest" in l and ("mount" in l or "euclid" in l):
                print(f"  [COMMENT RC] {l}")
                out_lines.append("# [COS17-PORT-REMOVED] " + l)
            else:
                out_lines.append(l)
        rc.write_text("\n".join(out_lines) + "\n", encoding="utf-8")

if not patched_any_system:
    print("[WARN] No ext4 /system line found in ramdisk fstab (kernel may auto-probe erofs)")
print(f"[INFO] removed_manifest_count={removed_manifest_count}")
PY

echo "===== REPACKING RAMDISK & BOOT IMAGE ====="
(cd rd && find . | LC_ALL=C sort | cpio -o -H newc > ../ramdisk.cpio)
"$MAGISKBOOT" repack boot.img "$BOOT_OUT"

BOOT_SIZE="$(stat -c%s "$BOOT_OUT")"
MAX_BOOT_SIZE=100663296
echo "boot-cos17.img size: $BOOT_SIZE bytes (max: $MAX_BOOT_SIZE)"
if [ "$BOOT_SIZE" -gt "$MAX_BOOT_SIZE" ]; then
  echo "[FATAL] boot-cos17.img exceeds 96 MiB partition!"
  exit 1
fi
echo "[PASS] boot-cos17.img built cleanly: $BOOT_OUT"
