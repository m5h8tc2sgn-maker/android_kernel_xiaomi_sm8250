#!/bin/bash

# Exit on any error
set -e

# ==========================================
# Argument Parsing
# ==========================================
if [ -z "$1" ]; then
    echo "[!] Error: No device specified."
    echo "Usage: $0 <device_name> [ksu] [miui|aosp]"
    echo "Example: $0 lmi"
    echo "         $0 lmi ksu"
    echo "         $0 lmi ksu miui"
    echo "         $0 lmi aosp"
    exit 1
fi

DEVICE_NAME="$1"

# Config layout (Dec 2026+): base kona-perf_defconfig + xiaomi common/device fragments
BASE_DEFCONFIG="vendor/kona-perf_defconfig"
BASE_DEFCONFIG_PATH="arch/arm64/configs/${BASE_DEFCONFIG}"
XIAOMI_COMMON_CONFIG="arch/arm64/configs/vendor/xiaomi/sm8250-common.config"
DEVICE_FRAGMENT="arch/arm64/configs/vendor/xiaomi/${DEVICE_NAME}.config"

if [ ! -f "$BASE_DEFCONFIG_PATH" ] || [ ! -f "$XIAOMI_COMMON_CONFIG" ] || [ ! -f "$DEVICE_FRAGMENT" ]; then
    echo "[!] Error: Config files not found:"
    echo "    base:   $BASE_DEFCONFIG_PATH"
    echo "    common: $XIAOMI_COMMON_CONFIG"
    echo "    device: $DEVICE_FRAGMENT"
    exit 1
fi

ENABLE_KSU=0
ENABLE_BBG=0
TARGET_OS="both"

shift
# Parse remaining arguments loosely
for arg in "$@"; do
    case "$arg" in
        ksu) ENABLE_KSU=1 ;;
        miui) TARGET_OS="miui" ;;
        aosp) TARGET_OS="aosp" ;;
    esac
done

# ==========================================
# Optional: revert kernel source to pre-Dec6 baseline 6f6ba6e62
# ==========================================
REVERT_OLD_SRC=${REVERT_OLD_SRC:-1}
if [ "$REVERT_OLD_SRC" -eq 1 ]; then
    echo "[*] Reverting kernel source to 6f6ba6e62 (pre-Dec6)..."
    git cat-file -e '6f6ba6e62^{commit}' 2>/dev/null || { echo "[!] baseline commit not available"; exit 1; }
    git diff 6f6ba6e62 HEAD -- . ':(exclude).github' ':(exclude)build_kernel.sh' ':(exclude)susfs_bakasu_419.patch' | git apply -R || { echo "[!] source revert failed"; exit 1; }
    if [ -f techpack/audio/config/konaauto.conf ] && ! grep -q "CONFIG_SND_SOC_WSA883X" techpack/audio/config/konaauto.conf; then
        sed -i '/export CONFIG_SND_SOC_WSA881X=y/a export CONFIG_SND_SOC_WSA883X=y' techpack/audio/config/konaauto.conf
        echo "[+] Enabled WSA883X build for reverted source."
    fi
    echo "[+] Source reverted to 6f6ba6e62."
fi

# ==========================================
# Configuration & Environment
# ==========================================
KERNEL_DIR="$(pwd)"
TOOLCHAIN_BIN="$HOME/zyc-clang/bin"

export PATH="${TOOLCHAIN_BIN}:${PATH}"
export ARCH="arm64"
export SUBARCH="arm64"

# ccache Setup
export CCACHE_DIR="$HOME/.cache/ccache_mikernel"
export CCACHE_EXEC=$(command -v ccache)

if [ -z "$CCACHE_EXEC" ]; then
    echo "[!] ccache not found! Please install ccache first."
    exit 1
fi

export USE_CCACHE=1
export CROSS_COMPILE="aarch64-linux-gnu-"
export CROSS_COMPILE_ARM32="arm-linux-gnueabi-"

echo "[*] Checking Clang version..."
clang --version || { echo "[!] Clang not found at ${TOOLCHAIN_BIN}. Please check the path."; exit 1; }

echo "[*] Setting up ccache in $CCACHE_DIR..."
mkdir -p "$CCACHE_DIR"

# ==========================================
# Fix techpack audio Kbuild paths (Android-tree assumptions)
# ==========================================
if [ -d techpack/audio ]; then
    echo "[*] Fixing techpack audio Kbuild AUDIO_ROOT paths..."
    find techpack/audio -name Kbuild -exec sed -i 's#$(shell pwd)/kernel/msm-4.19#$(shell pwd)#g; s#$(ANDROID_BUILD_TOP)/kernel/msm-4.19#$(shell pwd)#g' {} +
    if [ -f arch/arm64/boot/Makefile ] && ! grep -q '^$(obj)/dtb:' arch/arm64/boot/Makefile; then
        sed -i 's/^targets := \(.*dtbo.img\)$/targets := \1 dtb/' arch/arm64/boot/Makefile
        printf '\n$(obj)/dtb: $(DTB_OBJS) FORCE\n\t$(call if_changed,cat)\n' >> arch/arm64/boot/Makefile
        echo "[+] arch/arm64/boot/Makefile: added combined dtb target."
    fi
    if [ -f arch/arm64/Makefile ] && ! grep -q "KBUILD_DTB_IMG" arch/arm64/Makefile; then
        python3 - <<'PYEOF_ARMDTB'
p = 'arch/arm64/Makefile'
s = open(p).read()
s = s.replace('KBUILD_DTBO_IMG := dtbo.img\n', 'KBUILD_DTBO_IMG := dtbo.img\n\nKBUILD_DTB_IMG := dtb\n', 1)
old = 'all: $(KBUILD_DTBO_IMG)\n'
new = '$(KBUILD_DTB_IMG): dtbs\n\t$(Q)$(MAKE) $(build)=$(boot) $(boot)/$@\n\nall: $(KBUILD_DTBO_IMG)\n\nall: $(KBUILD_DTB_IMG)\n'
assert s.count(old) == 1
s = s.replace(old, new, 1)
open(p, 'w').write(s)
print('[+] arch/arm64/Makefile: added dtb target + all dependency.')
PYEOF_ARMDTB
    fi
    if [ -f techpack/display/msm/sde/sde_encoder.c ] && grep -q "static void _sde_encoder_input_handler_unregister(" techpack/display/msm/sde/sde_encoder.c; then
        sed -i 's/static void _sde_encoder_input_handler_unregister(/static void __maybe_unused _sde_encoder_input_handler_unregister(/' techpack/display/msm/sde/sde_encoder.c
        echo "[+] sde_encoder.c: marked unused unregister handler __maybe_unused."
    fi
    if [ -f techpack/audio/asoc/codecs/tfa98xx/Kbuild ] && ! grep -q "tfa98xx/inc" techpack/audio/asoc/codecs/tfa98xx/Kbuild; then
        printf '\nccflags-y += -I$(srctree)/techpack/audio/asoc/codecs/tfa98xx/inc\n' >> techpack/audio/asoc/codecs/tfa98xx/Kbuild
    fi
    echo "[+] techpack Kbuild paths fixed."
    if [ -f techpack/audio/asoc/kona.c ] && ! grep -q "get_hw_version_platform(void)" techpack/audio/asoc/kona.c; then
        python3 - <<'PYEOF_KONA'
p = 'techpack/audio/asoc/kona.c'
s = open(p).read()
anchor = '#include <soc/qcom/socinfo.h>'
stub = anchor + """
#ifdef AUDIO_SM8250_FLAG
#ifndef HARDWARE_PLATFORM_LMI
enum {
	HARDWARE_PLATFORM_UMI = 0,
	HARDWARE_PLATFORM_CMI,
	HARDWARE_PLATFORM_APOLLO,
	HARDWARE_PLATFORM_ALIOTH,
	HARDWARE_PLATFORM_ENUMA,
	HARDWARE_PLATFORM_ELISH,
	HARDWARE_PLATFORM_PSYCHE,
	HARDWARE_PLATFORM_DAGU,
	HARDWARE_PLATFORM_CAS,
	HARDWARE_PLATFORM_LMI,
	HARDWARE_PLATFORM_MUNCH,
	HARDWARE_PLATFORM_PIPA,
};
static inline int get_hw_version_platform(void) { return HARDWARE_PLATFORM_LMI; }
#endif
#endif
"""
if anchor in s:
    s = s.replace(anchor, stub, 1)
    open(p, 'w').write(s)
    print('[+] kona.c: added lmi platform stub')
PYEOF_KONA
    fi
fi

# ==========================================
# SUSFS 4.19 + BakaSU manual hooks patch
# ==========================================
if [ "$ENABLE_KSU" -eq 1 ]; then
    echo "==========================================="
    echo " [*] Applying SUSFS 4.19 + hook patch"
    echo "==========================================="
    git apply --verbose susfs_bakasu_419.patch || { echo "[!] Failed to apply SUSFS/hook patch"; exit 1; }
    echo "[+] SUSFS patch applied."
fi

# ==========================================
# KernelSU Setup
# ==========================================
if [ "$ENABLE_KSU" -eq 1 ]; then
    echo "==========================================="
    echo " [*] Initializing KernelSU (ReSukiSU) Setup"
    echo "==========================================="
    echo "[*] Downloading and running ReSukiSU remote setup script..."
    curl -LSs "https://raw.githubusercontent.com/ReSukiSU/ReSukiSU/main/kernel/setup.sh" | bash
    if [ -f KernelSU/kernel/Kbuild ] && ! grep -q "KSU_COMPAT_HAS_INSMOD_HOOK" KernelSU/kernel/Kbuild; then
        python3 - <<'PYEOF_KSUFLAG'
p = 'KernelSU/kernel/Kbuild'
lines = open(p).read().splitlines(True)
out = []
for l in lines:
    if l.startswith('ccflags-y += -DKSU_VERSION='):
        out.append('ccflags-y += -DKSU_COMPAT_HAS_INSMOD_HOOK\n')
    out.append(l)
open(p, 'w').writelines(out)
print('[+] KSU_COMPAT_HAS_INSMOD_HOOK enabled for 4.19 module.c')
PYEOF_KSUFLAG
    fi
    echo "[+] KernelSU setup finished."
fi

# ==========================================
# Baseband-guard Setup
# ==========================================
if [ "$ENABLE_BBG" -eq 1 ]; then
echo "==========================================="
echo " [*] Initializing Baseband-guard Setup"
echo "==========================================="
echo "[*] Downloading and running Baseband-guard remote setup script..."
wget -O- https://github.com/vc-teahouse/Baseband-guard/raw/main/setup.sh | bash

echo "[*] Patching security/Kconfig for baseband_guard..."
sed -i '/^config LSM$/,/^help$/{ /^[[:space:]]*default/ { /baseband_guard/! s/selinux/selinux,baseband_guard/ } }' security/Kconfig
echo "[+] Baseband-guard setup finished."
echo "==========================================="
else
echo "[*] Baseband-guard disabled for this build."
fi

# ==========================================
# AnyKernel3 Setup
# ==========================================
echo "==========================================="
echo " [*] Initializing AnyKernel3 Workspace"
echo "==========================================="
rm -rf anykernel
echo "[*] Cloning AnyKernel3..."
git clone https://github.com/w8871227/AnyKernel3 -b kona --single-branch --depth=1 anykernel
echo "[+] AnyKernel3 cloned successfully."
echo "[*] Adjusting AnyKernel3..."
sed -i "s/^device\.name1=.*/device.name1=${DEVICE_NAME}/" anykernel/anykernel.sh
echo "[*] AnyKernel3 adjusted successfully."
echo "==========================================="

# ==========================================
# Modular Build Function
# ==========================================
build_target() {
    local OS_TYPE=$1
    echo "==========================================="
    echo " Starting Kernel Compilation for ${DEVICE_NAME} (Target: $OS_TYPE)"
    echo "==========================================="
    
    local OUT_DIR="${KERNEL_DIR}/out_${OS_TYPE}"
    
    local MAKE_OPTS=(
        -j"$(nproc)"
        O="${OUT_DIR}"
        ARCH="${ARCH}"
        SUBARCH="${SUBARCH}"
        LLVM=1
        LLVM_IAS=1
        CC="ccache clang"
        HOSTCC="ccache clang"
        CROSS_COMPILE="${CROSS_COMPILE}"
        CROSS_COMPILE_ARM32="${CROSS_COMPILE_ARM32}"
        KCFLAGS="-I${KERNEL_DIR}/techpack/audio/asoc/codecs/tfa98xx/inc"
    )

    echo "[*] Cleaning ${OUT_DIR}..."
    rm -rf "${OUT_DIR}"
    mkdir -p "${OUT_DIR}"

    local DTS_SOURCE="arch/arm64/boot/dts/vendor/qcom"
    local DTS_BACKUP=".dts.bak.${OS_TYPE}"

    if [ "$OS_TYPE" == "miui" ]; then
        echo "[*] Applying MIUI DTS patches..."
        cp -a "${DTS_SOURCE}" "${DTS_BACKUP}"
        
        # Apply MIUI specific sed patches to dts
        sed -i 's/<154>/<1537>/g' ${DTS_SOURCE}/dsi-panel-j1s* || true
        sed -i 's/<154>/<1537>/g' ${DTS_SOURCE}/dsi-panel-j2* || true
        sed -i 's/<155>/<1544>/g' ${DTS_SOURCE}/dsi-panel-j3s-37-02-0a-dsc-video.dtsi || true
        sed -i 's/<155>/<1545>/g' ${DTS_SOURCE}/dsi-panel-j11-38-08-0a-fhd-cmd.dtsi || true
        sed -i 's/<155>/<1546>/g' ${DTS_SOURCE}/dsi-panel-k11a-38-08-0a-dsc-cmd.dtsi || true
        sed -i 's/<155>/<1546>/g' ${DTS_SOURCE}/dsi-panel-l11r-38-08-0a-dsc-cmd.dtsi || true
        sed -i 's/<70>/<695>/g' ${DTS_SOURCE}/dsi-panel-j11-38-08-0a-fhd-cmd.dtsi || true
        sed -i 's/<70>/<695>/g' ${DTS_SOURCE}/dsi-panel-j3s-37-02-0a-dsc-video.dtsi || true
        sed -i 's/<70>/<695>/g' ${DTS_SOURCE}/dsi-panel-k11a-38-08-0a-dsc-cmd.dtsi || true
        sed -i 's/<70>/<695>/g' ${DTS_SOURCE}/dsi-panel-l11r-38-08-0a-dsc-cmd.dtsi || true
        sed -i 's/<71>/<710>/g' ${DTS_SOURCE}/dsi-panel-j1s* || true
        sed -i 's/<71>/<710>/g' ${DTS_SOURCE}/dsi-panel-j2* || true

        sed -i 's/\/\/ mi,mdss-dsi-pan-enable-smart-fps/mi,mdss-dsi-pan-enable-smart-fps/g' ${DTS_SOURCE}/dsi-panel* || true
        sed -i 's/\/\/ mi,mdss-dsi-smart-fps-max_framerate/mi,mdss-dsi-smart-fps-max_framerate/g' ${DTS_SOURCE}/dsi-panel* || true
        sed -i 's/\/\/ qcom,mdss-dsi-pan-enable-smart-fps/qcom,mdss-dsi-pan-enable-smart-fps/g' ${DTS_SOURCE}/dsi-panel* || true
        sed -i 's/qcom,mdss-dsi-qsync-min-refresh-rate/\/\/qcom,mdss-dsi-qsync-min-refresh-rate/g' ${DTS_SOURCE}/dsi-panel* || true

        sed -i 's/120 90 60/120 90 60 50 30/g' ${DTS_SOURCE}/dsi-panel-g7a-36-02-0c-dsc-video.dtsi || true
        sed -i 's/120 90 60/120 90 60 50 30/g' ${DTS_SOURCE}/dsi-panel-g7a-37-02-0a-dsc-video.dtsi || true
        sed -i 's/120 90 60/120 90 60 50 30/g' ${DTS_SOURCE}/dsi-panel-g7a-37-02-0b-dsc-video.dtsi || true
        sed -i 's/144 120 90 60/144 120 90 60 50 48 30/g' ${DTS_SOURCE}/dsi-panel-j3s-37-02-0a-dsc-video.dtsi || true

        sed -i 's/\/\/39 00 00 00 00 00 03 51 03 FF/39 00 00 00 00 00 03 51 03 FF/g' ${DTS_SOURCE}/dsi-panel-j9-38-0a-0a-fhd-video.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 03 51 0D FF/39 00 00 00 00 00 03 51 0D FF/g' ${DTS_SOURCE}/dsi-panel-j2-p2-1-38-0c-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${DTS_SOURCE}/dsi-panel-j1s-42-02-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${DTS_SOURCE}/dsi-panel-j1s-42-02-0a-mp-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${DTS_SOURCE}/dsi-panel-j2-mp-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${DTS_SOURCE}/dsi-panel-j2-p2-1-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${DTS_SOURCE}/dsi-panel-j2s-mp-42-02-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 00 00/39 01 00 00 00 00 03 51 00 00/g' ${DTS_SOURCE}/dsi-panel-j2-38-0c-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 03 FF/39 01 00 00 00 00 03 51 03 FF/g' ${DTS_SOURCE}/dsi-panel-j11-38-08-0a-fhd-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 03 FF/39 01 00 00 00 00 03 51 03 FF/g' ${DTS_SOURCE}/dsi-panel-j9-38-0a-0a-fhd-video.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 07 FF/39 01 00 00 00 00 03 51 07 FF/g' ${DTS_SOURCE}/dsi-panel-j1u-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 07 FF/39 01 00 00 00 00 03 51 07 FF/g' ${DTS_SOURCE}/dsi-panel-j2-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 07 FF/39 01 00 00 00 00 03 51 07 FF/g' ${DTS_SOURCE}/dsi-panel-j2-p1-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 0F FF/39 01 00 00 00 00 03 51 0F FF/g' ${DTS_SOURCE}/dsi-panel-j1u-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 0F FF/39 01 00 00 00 00 03 51 0F FF/g' ${DTS_SOURCE}/dsi-panel-j2-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 0F FF/39 01 00 00 00 00 03 51 0F FF/g' ${DTS_SOURCE}/dsi-panel-j2-p1-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${DTS_SOURCE}/dsi-panel-j1s-42-02-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${DTS_SOURCE}/dsi-panel-j1s-42-02-0a-mp-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${DTS_SOURCE}/dsi-panel-j2-mp-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${DTS_SOURCE}/dsi-panel-j2-p2-1-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${DTS_SOURCE}/dsi-panel-j2s-mp-42-02-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 01 00 03 51 03 FF/39 01 00 00 01 00 03 51 03 FF/g' ${DTS_SOURCE}/dsi-panel-j11-38-08-0a-fhd-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 11 00 03 51 03 FF/39 01 00 00 11 00 03 51 03 FF/g' ${DTS_SOURCE}/dsi-panel-j2-p2-1-38-0c-0a-dsc-cmd.dtsi || true
    fi

    echo "[*] Making base defconfig: ${BASE_DEFCONFIG}..."
    make "${MAKE_OPTS[@]}" "${BASE_DEFCONFIG}"

    echo "[*] Merging Xiaomi config fragments..."
    KCONFIG_CONFIG="${OUT_DIR}/.config" scripts/kconfig/merge_config.sh -m -O "${OUT_DIR}" \
        "${OUT_DIR}/.config" "${XIAOMI_COMMON_CONFIG}" "${DEVICE_FRAGMENT}" || {
        echo "[!] merge_config.sh failed, appending fragments manually..."
        cat "${XIAOMI_COMMON_CONFIG}" "${DEVICE_FRAGMENT}" >> "${OUT_DIR}/.config"
    }

    # ----------------------------------------------------
    # Configuration tweaks
    # ----------------------------------------------------
    
    # 1. Baseband-guard configuration (Always applied)
    if [ "$ENABLE_BBG" -eq 1 ]; then
        echo "[*] Injecting Baseband-guard configuration..."
        scripts/config --file "${OUT_DIR}/.config" -e BBG
    else
        echo "[*] Disabling Baseband-guard configuration..."
        scripts/config --file "${OUT_DIR}/.config" -d BBG
    fi

    # 2. KernelSU configurations
    if [ "$ENABLE_KSU" -eq 1 ]; then
        echo "[*] Injecting KernelSU & SUSFS configurations..."
        scripts/config --file "${OUT_DIR}/.config" \
            -e KSU \
            -e THREAD_INFO_IN_TASK \
            -e KSU_SUSFS \
            -d KSU_MANUAL_HOOK \
            -d KSU_TRACEPOINT_HOOK
    fi

    # 3. MIUI configurations
    if [ "$OS_TYPE" == "miui" ]; then
        echo "[*] Injecting MIUI specific configurations..."
        scripts/config --file "${OUT_DIR}/.config" \
            --set-str STATIC_USERMODEHELPER_PATH /system/bin/micd \
            -e PERF_CRITICAL_RT_TASK \
            -e SF_BINDER \
            -e OVERLAY_FS \
            -e MIGT \
            -e MIGT_ENERGY_MODEL \
            -e MIHW \
            -e PACKAGE_RUNTIME_INFO \
            -e BINDER_OPT \
            -e KPERFEVENTS \
            -e PERF_HUMANTASK \
            -d LTO_CLANG \
            -e LTO_NONE \
            -d SHADOW_CALL_STACK \
            -e XIAOMI_MIUI \
            -d MI_MEMORY_SYSFS \
            -e TASK_DELAY_ACCT \
            -e MIUI_ZRAM_MEMORY_TRACKING \
            -e PERF_HELPER \
            -e BOOTUP_RECLAIM \
            -e MI_RECLAIM \
            -e RTMM \
            -e MILLET_CGROUP \
            -e MILLET_SIG \
            -e MILLET_BINDER \
            -e MILLET_PKG \
            -e MILLET_BINDER_GKI \
            -e MILLET_CORE \
            -e MILLET_HS \
            -e BINDER_PRIO \
            -d REKERNEL \
            -d REKERNEL_NETWORK
    fi

    # 4. AOSP configurations
    if [ "$OS_TYPE" == "aosp" ]; then
        echo "[*] Injecting AOSP specific configurations..."
        scripts/config --file "${OUT_DIR}/.config" \
            -e REKERNEL \
            -e REKERNEL_NETWORK
    fi

    # We always need to re-evaluate dependencies because BBG is injected unconditionally
    echo "[*] Updating config (make olddefconfig)..."
    make "${MAKE_OPTS[@]}" olddefconfig

    # ----------------------------------------------------
    # Compilation
    # ----------------------------------------------------
    echo "[*] Building kernel..."
    make "${MAKE_OPTS[@]}" 

    echo "[*] Building DTBs and combined dtb image..."
    make "${MAKE_OPTS[@]}" dtbs
    make "${MAKE_OPTS[@]}" dtb

    # Restore DTS backup for MIUI
    if [ "$OS_TYPE" == "miui" ]; then
        echo "[*] Restoring DTS backups..."
        rm -rf "${DTS_SOURCE}"
        mv "${DTS_BACKUP}" "${DTS_SOURCE}"
    fi

    echo "==========================================="
    if [ -f "${OUT_DIR}/arch/arm64/boot/Image" ]; then
        echo "[+] $OS_TYPE Build Successful!"
        echo "[+] Kernel Image path: ${OUT_DIR}/arch/arm64/boot/Image"

        echo "[*] Packaging to AnyKernel3 ($OS_TYPE)..."
        # 确保独立打包：清空现有的 kernels 目录
        rm -rf anykernel/kernels/*
        mkdir -p "anykernel/kernels/${OS_TYPE}/"
        
        cp "${OUT_DIR}/arch/arm64/boot/Image" "anykernel/kernels/${OS_TYPE}/"
        cp "${OUT_DIR}/arch/arm64/boot/dtb" "anykernel/kernels/${OS_TYPE}/"
        
        if [ -f "${OUT_DIR}/arch/arm64/boot/dtbo.img" ]; then
            cp "${OUT_DIR}/arch/arm64/boot/dtbo.img" "anykernel/kernels/${OS_TYPE}/"
        fi
        
        # 确定 ZIP 文件名
        local KSU_ZIP_STR="NoKernelSU"
        if [ "$ENABLE_KSU" -eq 1 ]; then
            KSU_ZIP_STR="ReSukiSU-SuSFS"
        fi
        local GIT_COMMIT_ID=$(git rev-parse --short=8 HEAD 2>/dev/null || echo "unknown")
        local OS_UPPER=$(echo "$OS_TYPE" | tr '[:lower:]' '[:upper:]')
        local ZIP_FILENAME="APTKernel_${OS_UPPER}_${DEVICE_NAME}_${KSU_ZIP_STR}_$(date +'%Y%m%d_%H%M%S')_anykernel3_${GIT_COMMIT_ID}.zip"
        
        echo "[*] Zipping $ZIP_FILENAME ..."
        pushd anykernel > /dev/null
        zip -r9 "$ZIP_FILENAME" ./* -x .git .gitignore out/ ./*.zip > /dev/null
        mv "$ZIP_FILENAME" ../
        popd > /dev/null
        
        echo "[+] $OS_TYPE kernel binaries successfully packed into: $ZIP_FILENAME"
    else
        echo "[-] $OS_TYPE Build Failed. Kernel Image not found."
        exit 1
    fi
}

# ==========================================
# Execute builds based on target OS
# ==========================================
if [ "$TARGET_OS" == "aosp" ] || [ "$TARGET_OS" == "both" ]; then
    build_target "aosp"
fi

if [ "$TARGET_OS" == "miui" ] || [ "$TARGET_OS" == "both" ]; then
    build_target "miui"
fi

echo "==========================================="
echo "[*] ccache stats:"
ccache -s
echo "[+] All requested builds completed!"
