#!/bin/bash
# Build TF-A BL31 (open source) + mainline U-Boot for Orange Pi 5 (RK3588S)
set -euo pipefail
. "$(dirname "$0")/env.sh"
# SRC/OUT can point at another tree (e.g. worktrees of tf-a and u-boot plus
# an rkbin link) to build test firmware without touching src/ and out/
SRC=${SRC:-$OPI5_SRC} OUT=${OUT:-$TOP/out}
for s in u-boot tf-a rkbin optee_os optee_ftpm ms-tpm-20-ref; do
  [ -e "$SRC/$s/.git" ] || "$TOP/scripts/fetch-sources.sh" "$s"
done
export CROSS_COMPILE=aarch64-linux-gnu-
J=$(nproc)
DDR_BLOB_ORIG=$SRC/rkbin/bin/rk35/rk3588_ddr_lp4_2112MHz_lp5_2400MHz_v1.24.bin

# The DDR init blob prints at 1500000 baud; patch a copy (rkbin's ddrbin_tool,
# only "uart baudrate" set, everything else kept) to match the 115200 console
DDR_WORK=${DDR_WORK:-$TOP/build/ddr}
DDR_BLOB=$DDR_WORK/$(basename "$DDR_BLOB_ORIG" .bin)_uart115200.bin
mkdir -p "$DDR_WORK"
cp "$DDR_BLOB_ORIG" "$DDR_BLOB"
sed 's/^uart baudrate=.*/uart baudrate=115200/' "$SRC/rkbin/tools/ddrbin_param.txt" > "$DDR_WORK/param.txt"
(cd "$DDR_WORK" && python3 -I "$SRC/rkbin/tools/ddrbin_tool.py" rk3588 param.txt "$DDR_BLOB" >/dev/null)
(cd "$DDR_WORK" && python3 -I "$SRC/rkbin/tools/ddrbin_tool.py" rk3588 -g check.txt "$DDR_BLOB" >/dev/null)
grep -qx 'uart baudrate=115200' "$DDR_WORK/check.txt" || { echo "DDR blob baud patch failed"; exit 1; }

# OP-TEE (BL32) with the firmware TPM as an early TA: OPTEE=on (default) or off.
# src/optee_os is 4.11.0 plus patches/optee_os/*.patch (re-applied only when the
# patch set changes); fTPM = optee_ftpm 4.11.0 + ms-tpm-20-ref. Never writes OTP;
# the hardware unique key comes from the factory OTP key through the key ladder.
OPTEE=${OPTEE:-on}
case "$OPTEE" in on|off) ;; *) echo "OPTEE must be on or off"; exit 1 ;; esac
if [ "$OPTEE" = on ]; then
  OB=$TOP/build/optee
  OPTEE_BASE=4.11.0
  want=$(cd "$TOP/patches/optee_os" && sha256sum ./*.patch)
  if [ "$(cat "$TOP/build/.optee_os-patches-applied" 2>/dev/null)" != "$want" ]; then
    git -C "$SRC/optee_os" diff --binary HEAD > "$TOP/build/src-optee_os-before-patches.diff"
    git -C "$SRC/optee_os" checkout -q -f --detach "$OPTEE_BASE"
    for p in "$TOP"/patches/optee_os/*.patch; do
      git -C "$SRC/optee_os" apply --index "$p" || { echo "patch failed: $p"; exit 1; }
    done
    echo "$want" > "$TOP/build/.optee_os-patches-applied"
  fi
  OPTEE_FLAGS=(
    PLATFORM=rockchip-rk3588 CROSS_COMPILE64=$CROSS_COMPILE CROSS_COMPILE32=$CROSS_COMPILE
    CFG_ARM64_core=y CFG_USER_TA_TARGETS=ta_arm64
    CFG_RK_SECURE_BOOT=n CFG_RK3588_HUK_PROGRAM_OTP=n
    CFG_RK3588_HUK_KEYLADDER=y CFG_RK3588_HUK_KEYLADDER_DIAG=n
    CFG_RK3588_HUK_KEYLADDER_DEFERRED=n CFG_RK3588_HUK_INSECURE_TEST_KEY=n
    # no eMMC, so no RPMB: secure storage in the root filesystem via tee-supplicant
    CFG_REE_FS=y CFG_RPMB_FS=n
    CFG_TEE_CORE_LOG_LEVEL=2 CFG_TEE_TA_LOG_LEVEL=1
  )
  FTPM_TA=$OB/ftpm/bc50d971-d4c9-42c4-82cb-343fb7f37896.stripped.elf
  rm -rf "$OB"
  make -C "$SRC/optee_os" -j"$J" O="$OB/dk" "${OPTEE_FLAGS[@]}" ta_dev_kit
  make -C "$SRC/optee_ftpm" -j"$J" CROSS_COMPILE=$CROSS_COMPILE O="$OB/ftpm" \
    TA_DEV_KIT_DIR="$OB/dk/export-ta_arm64" CFG_MS_TPM_20_REF="$SRC/ms-tpm-20-ref" \
    CFG_TEE_TA_LOG_LEVEL=1 CFG_TA_MEASURED_BOOT=n
  make -C "$SRC/optee_os" -j"$J" O="$OB/os" "${OPTEE_FLAGS[@]}" EARLY_TA_PATHS="$FTPM_TA" all
  for c in CFG_RK3588_HUK_PROGRAM_OTP CFG_RK3588_HUK_KEYLADDER_DIAG CFG_RK3588_HUK_KEYLADDER_DEFERRED \
           CFG_RK3588_HUK_INSECURE_TEST_KEY CFG_RK_SECURE_BOOT; do
    if grep -q "^$c=y" "$OB/os/conf.mk"; then echo "$c=y in OP-TEE conf.mk"; exit 1; fi
  done
  # The FIT must carry tee.bin (v1 header + core + boot_embdata), never tee.elf:
  # binman would keep only the ELF's LOAD segments, which end before the
  # boot_embdata OP-TEE reads at entry (it hangs when booted from SPI).
  OPTEE_TEE=$OB/os/core/tee.bin
  [ "$(head -c 5 "$OPTEE_TEE" | od -An -tx1 | tr -d ' ')" = 4f50544501 ] || { echo "$OPTEE_TEE is not an OP-TEE v1 tee.bin"; exit 1; }
fi

# BL31 (EL3 runtime firmware): "tfa" = mainline TF-A built from source,
# "rkbin" = Rockchip's prebuilt one from rkbin
BL31_SRC=${BL31_SRC:-tfa}
case "$BL31_SRC" in
  tfa)
    # src/tf-a is v2.15.0 plus patches/tf-a/*.patch, re-applied only when the
    # patch set changes (the previous source diff is saved first).
    # TFA_PATCHES=none builds $SRC/tf-a as it is (e.g. a topic branch).
    TFA_BASE=v2.15.0
    mkdir -p "$TOP/build"
    want=$(cd "$TOP/patches/tf-a" && sha256sum ./*.patch)
    if [ "${TFA_PATCHES:-}" != none ] &&
       [ "$(cat "$TOP/build/.tf-a-patches-applied" 2>/dev/null)" != "$want" ]; then
      git -C "$SRC/tf-a" diff --binary HEAD > "$TOP/build/src-tf-a-before-patches.diff"
      git -C "$SRC/tf-a" reset -q --hard "$TFA_BASE"
      for p in "$TOP"/patches/tf-a/*.patch; do
        git -C "$SRC/tf-a" apply --index "$p" || { echo "patch failed: $p"; exit 1; }
      done
      echo "$want" > "$TOP/build/.tf-a-patches-applied"
    fi
    if [ "$OPTEE" = on ]; then
      # BL31 dispatches to OP-TEE; own build dir, TF-A does not rebuild on SPD changes
      make -C "$SRC/tf-a" -j"$J" PLAT=rk3588 SPD=opteed BUILD_BASE="$TOP/build/tf-a-opteed" bl31
      BL31=$TOP/build/tf-a-opteed/rk3588/release/bl31/bl31.elf
    else
      make -C "$SRC/tf-a" -j"$J" PLAT=rk3588 bl31
      BL31=$SRC/tf-a/build/rk3588/release/bl31/bl31.elf
    fi ;;
  rkbin)
    [ "$OPTEE" = off ] || { echo "OPTEE=on needs BL31_SRC=tfa"; exit 1; }
    BL31=$SRC/rkbin/bin/rk35/rk3588_bl31_v1.56.elf ;;
  *) echo "BL31_SRC must be tfa or rkbin"; exit 1 ;;
esac

# M.2 slot mode (one lane, shared by PCIe and SATA):
#   auto - try PCIe/NVMe first, then SATA, and pass Linux the matching DTB
#   sata - SATA only;  nvme - PCIe only (stock upstream)
M2_MODE=${M2_MODE:-auto}
BOARD_DTSI=arch/arm/dts/rk3588s-orangepi-5-u-boot.dtsi
EXTRA_DTSIS=(rk3588s-orangepi-5-sata-u-boot.dtsi rk3588s-orangepi-5-auto-u-boot.dtsi
             rk3588s-orangepi-5-cpuclk-u-boot.dtsi rk3588s-orangepi-5-console-u-boot.dtsi)
# Runs before the boot scan; with "fdtdir" in extlinux.conf, U-Boot loads
# $fdtdir/$fdtfile, so this picks the Linux DTB for the drive in the slot
M2_DETECT='if pci enum && nvme scan && nvme dev 0; then setenv opi5_m2 nvme; elif scsi scan && scsi dev 0; then setenv opi5_m2 sata; setenv fdtfile rockchip/rk3588s-orangepi-5-sata.dtb; else setenv opi5_m2 none; fi; echo M.2 slot: ${opi5_m2}'

cd "$SRC/u-boot"
# src/u-boot is v2026.10 (detached) plus patches/u-boot/*.patch, re-applied only
# when the patch set changes (the previous source diff is saved first).
# UBOOT_PATCHES=none builds $SRC/u-boot as it is (e.g. a topic branch).
UBOOT_BASE=v2026.10
want=$(cd "$TOP/patches/u-boot" && sha256sum ./*.patch)
if [ "${UBOOT_PATCHES:-}" != none ] &&
   [ "$(cat "$TOP/build/.u-boot-patches-applied" 2>/dev/null)" != "$want" ]; then
  git diff --binary HEAD > "$TOP/build/src-u-boot-before-patches.diff"
  git checkout -q -f --detach "$UBOOT_BASE"
  for p in "$TOP"/patches/u-boot/*.patch; do
    git apply --index "$p" || { echo "patch failed: $p"; exit 1; }
  done
  echo "$want" > "$TOP/build/.u-boot-patches-applied"
fi
git checkout -q -- "$BOARD_DTSI"
for f in "${EXTRA_DTSIS[@]}"; do rm -f "arch/arm/dts/$f"; done
case "$M2_MODE" in
  auto|sata)
    f=rk3588s-orangepi-5-$M2_MODE-u-boot.dtsi
    cp "$TOP/patches/u-boot/$f" arch/arm/dts/
    printf '\n#include "%s"\n' "$f" >> "$BOARD_DTSI" ;;
  nvme) ;;
  *) echo "M2_MODE must be auto, sata or nvme"; exit 1 ;;
esac
# Big-core clocks up before Linux (always)
cp "$TOP/patches/u-boot/rk3588s-orangepi-5-cpuclk-u-boot.dtsi" arch/arm/dts/
printf '\n#include "%s"\n' rk3588s-orangepi-5-cpuclk-u-boot.dtsi >> "$BOARD_DTSI"
# With OP-TEE, SPL passes the FDT to BL31 and OP-TEE, which take the console rate from it
if [ "$OPTEE" = on ]; then
  cp "$TOP/patches/u-boot/rk3588s-orangepi-5-console-u-boot.dtsi" arch/arm/dts/
  printf '\n#include "%s"\n' rk3588s-orangepi-5-console-u-boot.dtsi >> "$BOARD_DTSI"
fi

make orangepi-5-rk3588s_defconfig
# OpenSSL 4 (Ubuntu 26.10 host) dropped the ENGINE API used by the FIT-signing
# host tools; we don't sign images, so build the tools without libcrypto
# (kwbimage, a Marvell-only image format, force-selects libcrypto).
scripts/config --disable TOOLS_KWBIMAGE --disable TOOLS_LIBCRYPTO
# Lets the SATA dtsi hold the M.2 slot's power enable pin high
scripts/config --enable GPIO_HOG
# Console at 115200 (upstream default is 1500000, which many USB-serial
# adapters, e.g. the original CP2102, can't do). The DDR init blob still
# prints its first few lines at 1500000.
scripts/config --set-val BAUDRATE 115200
# PHP SMMU (patches/u-boot/0004): U-Boot assigns the StreamIDs and enables
# the SMMU in the Linux DT. Default on once the stock kernel has SMMUv3
# system sleep support (Pranjal Shrivastava's series): deep suspend loses
# the SMMU state.
PHP_SMMU=${PHP_SMMU:-off}
case "$PHP_SMMU" in
  on) scripts/config --enable ROCKCHIP_RK3588_PHP_SMMU ;;
  off) ;;
  *) echo "PHP_SMMU must be on or off"; exit 1 ;;
esac
if [ "$M2_MODE" = auto ]; then
  scripts/config --enable USE_PREBOOT --set-str PREBOOT "$M2_DETECT"
fi
TEE_ARG=()
if [ "$OPTEE" = on ]; then
  # OP-TEE adds /firmware/optee and its reserved memory to the FDT SPL passes;
  # U-Boot copies them into the kernel DT
  scripts/config --disable SPL_ATF_NO_PLATFORM_PARAM
  TEE_ARG=(TEE="$OPTEE_TEE")
fi
make olddefconfig
make -j"$J" BL31="$BL31" ROCKCHIP_TPL="$DDR_BLOB" "${TEE_ARG[@]}"
if [ "$OPTEE" = on ]; then
  # exactly one tee image in the FIT, holding all of tee.bin's payload
  tees=$(fdtget u-boot.itb /configurations/config-1 loadables | tr ' ' '\n' | grep '^tee-' | tr '\n' ' ')
  [ "$tees" = "tee-1 " ] && [ "$(fdtget -t u u-boot.itb /images/tee-1 data-size)" = $(( $(stat -c %s "$OPTEE_TEE") - 28 )) ] ||
    { echo "FIT tee images '$tees' do not match $OPTEE_TEE"; exit 1; }
fi

mkdir -p "$OUT"
cp u-boot-rockchip.bin u-boot-rockchip-spi.bin "$OUT/"
printf 'M.2 mode: %s\nBL31: %s\nPHP SMMU: %s\nOP-TEE: %s\n' "$M2_MODE" "$BL31_SRC" "$PHP_SMMU" "$OPTEE" > "$OUT/u-boot-m2-mode.txt"
ls -l "$OUT"/u-boot-rockchip*.bin
