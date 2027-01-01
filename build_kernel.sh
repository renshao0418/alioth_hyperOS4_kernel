#!/bin/bash

set -eo pipefail

# KernelSU flavour shipped by this build.  Used in the packaged zip filename
# so an archive can be traced back to the KSU variant that produced it.
#   Override with KSU_FLAVOR / KSU_REPO / KSU_BRANCH if needed.
#   Defaults:
#     KSU_FLAVOR  = derived from repo/branch
#     KSU_REPO    = "SukiSU-Nova/SukiSU-Nova"
#     KSU_BRANCH  = "builtin-new"
KSU_REPO="${KSU_REPO:-SukiSU-Nova/SukiSU-Nova}"
KSU_BRANCH="${KSU_BRANCH:-builtin-new}"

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
DEFCONFIG="${DEVICE_NAME}_defconfig"
DEFCONFIG_PATH="arch/arm64/configs/${DEFCONFIG}"

if [ ! -f "$DEFCONFIG_PATH" ]; then
    echo "[!] Error: Defconfig not found at $DEFCONFIG_PATH"
    echo "[!] Please verify the device name and try again."
    exit 1
fi

ENABLE_KSU=0
ENABLE_REKERNEL=0
TARGET_OS="both"

shift
for arg in "$@"; do
    case "$arg" in
        ksu) ENABLE_KSU=1 ;;
        rekernel) ENABLE_REKERNEL=1 ;;
        miui) TARGET_OS="miui" ;;
        aosp) TARGET_OS="aosp" ;;
    esac
done

KERNEL_DIR="$(pwd)"
TOOLCHAIN_BIN="$HOME/zyc-clang/bin"

export PATH="${TOOLCHAIN_BIN}:${PATH}"
export ARCH="arm64"
export SUBARCH="arm64"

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

DROIDSPACES_VERSION="${DROIDSPACES_VERSION:-v6.4.5}"
DROIDSPACES_PATCH_BASE="https://raw.githubusercontent.com/ravindu644/Droidspaces-OSS/${DROIDSPACES_VERSION}/Documentation/resources/kernel-patches/non-GKI"
DROIDSPACES_XT_QTAGUID_SHA256="f71898942e0f872c5cf28ebaef0dcd9b9efe7e02f0dfc8310441efa8772fed7d"
DROIDSPACES_CGROUP_SHA256="6d2c9dbe5aa394328c35845e416ac274bade7dce36994b945de75769448219cc"

apply_droidspaces_patch() {
    local description="$1"
    local url="$2"
    local expected_sha256="$3"
    local patch_file="$4"

    echo "Download Droidspaces patch: ${description}"
    curl -fLSs --retry 3 --connect-timeout 20 -o "$patch_file" "$url"
    printf '%s  %s\n' "$expected_sha256" "$patch_file" | sha256sum -c -

    if git apply --check --whitespace=nowarn "$patch_file" 2>/dev/null; then
        git apply --whitespace=nowarn "$patch_file"
        echo "Applied Droidspaces patch: ${description}"
    elif git apply --reverse --check --whitespace=nowarn "$patch_file" 2>/dev/null; then
        echo "Droidspaces patch already applied: ${description}"
    else
        git apply --check --whitespace=nowarn "$patch_file" || true
        echo "ERROR: Droidspaces patch is incompatible with this kernel tree: ${description}"
        echo "Do not continue building a kernel that only passes config checks; this patch prevents a runtime kernel panic."
        exit 1
    fi
}

integrate_droidspaces_non_gki() {
    local kernel_version kernel_patchlevel kernel_series patch_dir

    kernel_version=$(awk '$1 == "VERSION" { print $3; exit }' Makefile)
    kernel_patchlevel=$(awk '$1 == "PATCHLEVEL" { print $3; exit }' Makefile)
    kernel_series="${kernel_version}.${kernel_patchlevel}"

    case "$kernel_series" in
        3.18|4.4|4.9|4.14|4.19)
            ;;
        *)
            echo "ERROR: Detected Linux ${kernel_series}. This script carries Droidspaces non-GKI patches only."
            echo "For a GKI kernel, use the version-specific kABI patches from the official Droidspaces guide."
            exit 1
            ;;
    esac

    if [ ! -f kernel/cgroup/cgroup.c ]; then
        echo "ERROR: This legacy kernel tree lacks kernel/cgroup/cgroup.c."
        exit 1
    fi

    patch_dir=$(mktemp -d /tmp/droidspaces-kernel-patches.XXXXXX)

    if [ -f net/netfilter/xt_qtaguid.c ]; then
        apply_droidspaces_patch \
            "avoid xt_qtaguid kernel panic when container interfaces change" \
            "${DROIDSPACES_PATCH_BASE}/01.fix_kernel_panic_in_xt_qtaguid.patch" \
            "$DROIDSPACES_XT_QTAGUID_SHA256" \
            "${patch_dir}/01-xt_qtaguid-panic.patch"
    else
        echo "xt_qtaguid is not present in this kernel tree; its panic path is absent, so patch 01 is not applicable."
    fi

    apply_droidspaces_patch \
        "restore cgroup file prefixes for Droidspaces/LXC" \
        "${DROIDSPACES_PATCH_BASE}/02.fix_restore%20cgroup%20file%20prefix%20handling%20.patch" \
        "$DROIDSPACES_CGROUP_SHA256" \
        "${patch_dir}/02-cgroup-prefix.patch"

    rm -r -- "$patch_dir"
    echo "Droidspaces ${DROIDSPACES_VERSION} non-GKI runtime patches are ready."
}

configure_droidspaces_non_gki() {
    local out_dir="$1"
    local missing=0 symbol
    local critical_configs=(
        SYSCTL SYSVIPC POSIX_MQUEUE
        NAMESPACES PID_NS UTS_NS IPC_NS
        SECCOMP SECCOMP_FILTER
        CGROUPS CGROUP_DEVICE CGROUP_PIDS MEMCG CGROUP_SCHED
        FAIR_GROUP_SCHED CFS_BANDWIDTH
        CGROUP_FREEZER
        DEVTMPFS OVERLAY_FS
        NET_NS VETH BRIDGE MACVLAN NETFILTER BRIDGE_NETFILTER
        NF_CONNTRACK IP_NF_IPTABLES IP_NF_FILTER NF_NAT NF_TABLES
        IP_NF_TARGET_MASQUERADE
        NETFILTER_XT_TARGET_TCPMSS NETFILTER_XT_MATCH_ADDRTYPE
        NF_CT_NETLINK NF_NAT_REDIRECT
        NF_NAT_IPV6 IP6_NF_NAT IP6_NF_TARGET_MASQUERADE
        IP_ADVANCED_ROUTER IP_MULTIPLE_TABLES
    )

    echo "Enable official Droidspaces non-GKI kernel configuration..."
    scripts/config --file "${out_dir}/.config" \
        -e SYSCTL \
        -e SYSVIPC \
        -e POSIX_MQUEUE \
        -e NAMESPACES \
        -e PID_NS \
        -e UTS_NS \
        -e IPC_NS \
        -e SECCOMP \
        -e SECCOMP_FILTER \
        -e CGROUPS \
        -e CGROUP_DEVICE \
        -e CGROUP_PIDS \
        -e MEMCG \
        -e CGROUP_SCHED \
        -e FAIR_GROUP_SCHED \
        -e CFS_BANDWIDTH \
        -e CGROUP_FREEZER \
        -e CGROUP_NET_PRIO \
        -e DEVTMPFS \
        -e OVERLAY_FS \
        -e TMPFS_POSIX_ACL \
        -e TMPFS_XATTR \
        -e FW_LOADER \
        -e FW_LOADER_USER_HELPER \
        -e FW_LOADER_COMPRESS \
        -e NET_NS \
        -e VETH \
        -e BRIDGE \
        -e MACVLAN \
        -e NETFILTER \
        -e BRIDGE_NETFILTER \
        -e NETFILTER_ADVANCED \
        -e NF_CONNTRACK \
        -e NF_CONNTRACK_IPV6 \
        -e IP_NF_IPTABLES \
        -e IP_NF_FILTER \
        -e NF_NAT \
        -e NF_TABLES \
        -e IP_NF_TARGET_MASQUERADE \
        -e NETFILTER_XT_TARGET_MASQUERADE \
        -e NETFILTER_XT_TARGET_TCPMSS \
        -e NETFILTER_XT_MATCH_ADDRTYPE \
        -e NF_CT_NETLINK \
        -e NF_CONNTRACK_NETLINK \
        -e NF_NAT_REDIRECT \
        -e NF_NAT_IPV6 \
        -e IP6_NF_IPTABLES \
        -e IP6_NF_FILTER \
        -e IP6_NF_NAT \
        -e IP6_NF_TARGET_MASQUERADE \
        -e IP_ADVANCED_ROUTER \
        -e IP_MULTIPLE_TABLES \
        -e NF_CONNTRACK_IPV4 \
        -e NF_NAT_IPV4 \
        -e IP_NF_NAT \
        -e USER_NS \
        -d ANDROID_PARANOID_NETWORK

    make "${MAKE_OPTS[@]}" olddefconfig 2>/dev/null || true

    if grep -Eq '^CONFIG_PERF_HUMANTASK=(y|m)$' "${out_dir}/.config"; then
        echo "ERROR: CONFIG_PERF_HUMANTASK was re-enabled by Kconfig."
        echo "Droidspaces container startup is unsafe; aborting before compilation."
        exit 1
    fi
    echo "CONFIG_PERF_HUMANTASK is disabled for Droidspaces compatibility."

    for symbol in "${critical_configs[@]}"; do
        if ! grep -qx "CONFIG_${symbol}=y" "${out_dir}/.config"; then
            echo "ERROR: CONFIG_${symbol}=y did not survive olddefconfig."
            missing=1
        fi
    done

    if [ "$missing" -ne 0 ]; then
        echo "ERROR: Required Droidspaces configuration is incomplete; aborting before compilation."
        exit 1
    fi

    echo "Droidspaces critical configuration verified after olddefconfig."
}

if [ "$ENABLE_KSU" -eq 1 ]; then
    echo "==========================================="
    echo " [*] Initializing KernelSU Setup"
    echo "==========================================="
    echo "[*] Using KernelSU: ${KSU_REPO} (branch: ${KSU_BRANCH})"
    # Derive flavor from repo name + branch: "HyperSU-Team/HyperSU"+main -> "HyperSU",
    # "SukiSU-Nova/SukiSU-Nova"+main -> "SukiSU-Nova", other branches use branch name.
    repo_short="${KSU_REPO##*/}"
    if [ "$KSU_BRANCH" = "main" ] || [ "$KSU_BRANCH" = "master" ]; then
        KSU_FLAVOR="$repo_short"
    else
        KSU_FLAVOR="$KSU_BRANCH"
    fi
    echo "[+] Zip flavor will be: ${KSU_FLAVOR}"
    echo "[*] Downloading and running KernelSU remote setup script..."
    # SukiSU builtin/builtin-new branches use manual hooks; official setup.sh on
    # those branches clones without a target dir ("SukiSU-Nova/") then cd's into
    # "KernelSU/" and fails, so integrate manually instead.
    case "$KSU_BRANCH" in
        builtin|builtin-new)
            KSU_SRC_URL="https://github.com/${KSU_REPO}.git"
            rm -rf KernelSU
            git clone "$KSU_SRC_URL" KernelSU
            git -C KernelSU checkout "$KSU_BRANCH"
            ln -sfn "$(realpath --relative-to=drivers "$(pwd)/KernelSU/kernel")" drivers/kernelsu
            grep -q "kernelsu" drivers/Makefile || printf "\nobj-\$(CONFIG_KSU) += kernelsu/\n" >> drivers/Makefile
            grep -q 'source "drivers/kernelsu/Kconfig"' drivers/Kconfig || sed -i '/endmenu/i\source "drivers/kernelsu/Kconfig"' drivers/Kconfig
            echo "[+] KernelSU (${KSU_BRANCH}) integrated manually."
            ;;
        *)
            curl -LSs "https://raw.githubusercontent.com/${KSU_REPO}/${KSU_BRANCH}/kernel/setup.sh" | bash
            ;;
    esac
    # Some KSU variants (e.g. SukiSU-Nova) call MODULE_IMPORT_NS(), which only
    # exists in kernel >= 5.4.  Older trees like this 4.19 lack the macro, so
    # provide a no-op fallback or the KSU sources fail to compile.
    if ! grep -q "define MODULE_IMPORT_NS" include/linux/module.h; then
        echo "[*] Kernel lacks MODULE_IMPORT_NS (pre-5.4 tree); injecting no-op macro..."
        printf '\n/* KernelSU compat: MODULE_IMPORT_NS added in 5.4; no-op on older trees */\n#ifndef MODULE_IMPORT_NS\n#define MODULE_IMPORT_NS(ns)\n#endif\n' >> include/linux/module.h
    fi
    echo "[+] KernelSU setup finished."
    echo "==========================================="
fi

echo "==========================================="
echo " [*] Initializing Baseband-guard Setup"
echo "==========================================="
echo "[*] Downloading and running Baseband-guard remote setup script..."
wget -O- https://github.com/vc-teahouse/Baseband-guard/raw/main/setup.sh | bash

echo "[*] Patching security/Kconfig for baseband_guard..."
sed -i '/^config LSM$/,/^help$/{ /^[[:space:]]*default/ { /baseband_guard/! s/selinux/selinux,baseband_guard/ } }' security/Kconfig
echo "[+] Baseband-guard setup finished."
echo "==========================================="

echo "==========================================="
echo " [*] Integrating Droidspaces Non-GKI Patches"
echo "==========================================="
integrate_droidspaces_non_gki
echo "[+] Droidspaces source patches integrated."
echo "==========================================="

echo "==========================================="
echo " [*] Initializing AnyKernel3 Workspace"
echo "==========================================="
rm -rf anykernel
echo "[*] Cloning AnyKernel3..."
# AstideLabs/AnyKernel3 (branch kona), the original source, has been deleted
# and now returns 404, which made git ask for credentials and aborted the
# build.  KirinNova/AnyKernel3- is our own fork of osm0sis/AnyKernel3 whose
# anykernel.sh is configured for Xiaomi SM8250: BLOCK=boot, no device check,
# and it picks kernels/<os>/ written by the packaging step below.
# Override with ANYKERNEL3_REPO / ANYKERNEL3_BRANCH if needed.
AK3_REPO=${ANYKERNEL3_REPO:-https://github.com/KirinNova/AnyKernel3-}
AK3_BRANCH=${ANYKERNEL3_BRANCH:-master}
git clone "$AK3_REPO" -b "$AK3_BRANCH" --single-branch --depth=1 anykernel
echo "[+] AnyKernel3 cloned successfully."
echo "[*] Adjusting AnyKernel3..."
sed -i "s/^device\.name1=.*/device.name1=${DEVICE_NAME}/" anykernel/anykernel.sh
echo "[*] AnyKernel3 adjusted successfully."
echo "==========================================="

build_target() {
    local OS_TYPE=$1
    echo "==========================================="
    echo " Starting Kernel Compilation for ${DEVICE_NAME} (Target: $OS_TYPE)"
    echo "==========================================="

    local OUT_DIR="${KERNEL_DIR}/out_${OS_TYPE}"

    MAKE_OPTS=(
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
    )

    echo "[*] Cleaning ${OUT_DIR}..."
    rm -rf "${OUT_DIR}"
    mkdir -p "${OUT_DIR}"

    local DTS_SOURCE="arch/arm64/boot/dts/vendor/qcom"
    local DTS_BACKUP=".dts.bak.${OS_TYPE}"

    if [ "$OS_TYPE" == "miui" ]; then
        echo "[*] Applying MIUI DTS patches..."
        cp -a "${DTS_SOURCE}" "${DTS_BACKUP}"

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

    echo "[*] Making defconfig: ${DEFCONFIG}..."
    make "${MAKE_OPTS[@]}" "${DEFCONFIG}"

    echo "[*] Injecting Baseband-guard configuration..."
    scripts/config --file "${OUT_DIR}/.config" -e BBG

    echo "[*] Injecting Kernel Security Check configuration..."
    scripts/config --file "${OUT_DIR}/.config" -e KERNEL_SECURITY_CHECK

    if [ "$ENABLE_KSU" -eq 1 ]; then
        echo "[*] Injecting KernelSU & SUSFS configurations..."
        scripts/config --file "${OUT_DIR}/.config" \
            -e KSU \
            -e THREAD_INFO_IN_TASK \
            -e KSU_SUSFS
        # SukiSU manual-hook branches: on 4.19+ ARM64 the branch-link hack
        # replaces every manual hook call (per official integration guide).
        case "$KSU_BRANCH" in
            builtin|builtin-new)
                echo "[*] Enabling KSU_HACK_ARM64_BRANCH_LINK for ${KSU_BRANCH}..."
                scripts/config --file "${OUT_DIR}/.config" \
                    -e KSU_HACK_ARM64_BRANCH_LINK
                # KPM (SukiSU kernel patch modules) only builds on 5.10+; on
                # 4.19 trees the option compiles out, so enable it when present
                # in Kconfig but never fail the build on older kernels.
                if grep -q "^config KPM$" kernel/Kconfig 2>/dev/null; then
                    echo "[*] Requesting CONFIG_KPM (compiled in only on 5.10+)..."
                    scripts/config --file "${OUT_DIR}/.config" -e KPM
                fi
                ;;
            *)
                # kprobes-based branches need these deps per the integration guide
                scripts/config --file "${OUT_DIR}/.config" \
                    -e KPROBES \
                    -e EXT4_FS
                ;;
        esac
    fi

    configure_droidspaces_non_gki "${OUT_DIR}"

    echo "[*] Injecting user-specified custom options (BBG, REKERNEL, NETFILTER, etc.)..."
    scripts/config --file "${OUT_DIR}/.config" \
        -e BBG \
        -e REKERNEL \
        -e REKERNEL_NETWORK \
        -e NETFILTER \
        -e NETFILTER_ADVANCED \
        -e NETFILTER_XTABLES \
        -e NF_CONNTRACK \
        -e NF_CONNTRACK_IPV4 \
        -e NF_NAT \
        -e NF_NAT_IPV4 \
        -e IP_NF_IPTABLES \
        -e IP_NF_FILTER \
        -e IP_NF_MANGLE \
        -e IP_NF_NAT \
        -e IP_NF_TARGET_MASQUERADE \
        -e IP_NF_TARGET_REDIRECT \
        -e NETFILTER_XT_MATCH_ADDRTYPE \
        -e NETFILTER_XT_MATCH_CONNTRACK \
        -e NETFILTER_XT_MATCH_MULTIPORT \
        -e NETFILTER_XT_MATCH_STATE \
        -e NETFILTER_XT_TARGET_MASQUERADE \
        -e NETFILTER_XT_TARGET_TPROXY \
        -e NETFILTER_XT_TARGET_MARK \
        -e NETFILTER_XT_MATCH_MARK \
        -e IP_SET \
        -e NETFILTER_XT_SET \
        -e IP_ADVANCED_ROUTER \
        -e IP_MULTIPLE_TABLES \
        -e NF_TABLES \
        -e NFT_NAT \
        -e NFT_MASQ \
        -e NFT_REDIR \
        -e NFT_CT \
        -e NET_NS \
        -e VETH \
        -e BRIDGE \
        -e BRIDGE_NETFILTER \
        -e MACVLAN \
        -e NF_NAT_IPV6 \
        -e IP6_NF_IPTABLES \
        -e IP6_NF_NAT \
        -e IP6_NF_TARGET_MASQUERADE \
        -e TUN \
        -e PPP \
        -e PPP_MPPE \
        -e CIFS \
        -e NET_SCH_FQ \
        -e NET_SCH_FQ_CODEL \
        -e WIREGUARD \
        -e TCP_CONG_ADVANCED \
        -e TCP_CONG_CUBIC \
        -e TCP_CONG_WESTWOOD \
        -e TCP_CONG_BIC \
        -e TCP_CONG_HTCP \
        -e IOSCHED_DEADLINE \
        -e IOSCHED_CFQ \
        -e MQ_IOSCHED_DEADLINE \
        -e MQ_IOSCHED_KYBER \
        -e IOSCHED_BFQ \
        -e BFQ_GROUP_IOSCHED \
        -e DEFAULT_DEADLINE

    # Loadable kernel module support (insmod/modprobe, e.g. for KSU lkm .ko).
    # Check-then-enable: never downgrade an option already forced elsewhere.
    echo "[*] Ensuring loadable module support..."
    scripts/config --file "${OUT_DIR}/.config" \
        -e MODULES \
        -e MODULE_UNLOAD \
        -e MODULE_UNLOAD_FREE \
        -e KALLSYMS \
        -e KALLSYMS_ALL \
        -e KMOD \
        -e BINFMT_ELF \
        -e BINFMT_SCRIPT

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
            -d PERF_HUMANTASK \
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
            -e BINDER_PRIO
    fi

    if [ "$OS_TYPE" == "aosp" ]; then
        echo "[*] Injecting AOSP specific configurations..."
        scripts/config --file "${OUT_DIR}/.config" \
            -e REKERNEL \
            -e REKERNEL_NETWORK
    fi

    if [ "$ENABLE_REKERNEL" -eq 1 ]; then
        echo "[*] Enabling Re:Kernel (netlink 26) + NetReceive unfreeze support..."
        scripts/config --file "${OUT_DIR}/.config" \
            -e REKERNEL \
            -e REKERNEL_NETWORK
    fi

    echo "[*] Updating config (make olddefconfig)..."
    make "${MAKE_OPTS[@]}" olddefconfig

    if [ "$ENABLE_REKERNEL" -eq 1 ]; then
        for symbol in REKERNEL REKERNEL_NETWORK; do
            if grep -qx "CONFIG_${symbol}=y" "${OUT_DIR}/.config"; then
                echo "[+] CONFIG_${symbol}=y verified."
            else
                echo "ERROR: CONFIG_${symbol} did not survive olddefconfig; aborting before compilation."
                exit 1
            fi
        done
    fi

    echo "[*] Verifying loadable module & KPM support in final config..."
    for symbol in MODULES KALLSYMS KMOD KPM; do
        if grep -qx "CONFIG_${symbol}=y" "${OUT_DIR}/.config"; then
            echo "[+] CONFIG_${symbol}=y"
        else
            echo "[-] CONFIG_${symbol} not active (KPM is 5.10+ only; absence on 4.19 is expected)"
        fi
    done

    if grep -qx "CONFIG_KERNEL_SECURITY_CHECK=y" "${OUT_DIR}/.config"; then
        echo "[+] KERNEL_SECURITY_CHECK=y verified after olddefconfig."
    else
        echo "[!] WARNING: KERNEL_SECURITY_CHECK did not survive olddefconfig!"
        grep "KERNEL_SECURITY_CHECK" "${OUT_DIR}/.config" || true
    fi

    echo "[*] Final Droidspaces feature verification after olddefconfig..."
    local final_missing=0 final_symbol
    local final_check=(
        PID_NS
        FAIR_GROUP_SCHED CFS_BANDWIDTH
        MACVLAN
        NF_NAT_IPV6 IP6_NF_NAT IP6_NF_TARGET_MASQUERADE
    )
    for final_symbol in "${final_check[@]}"; do
        if grep -qx "CONFIG_${final_symbol}=y" "${OUT_DIR}/.config"; then
            echo "[+] CONFIG_${final_symbol}=y verified."
        else
            echo "[-] CONFIG_${final_symbol}=y missing in final .config!"
            final_missing=1
        fi
    done
    if [ "$final_missing" -ne 0 ]; then
        echo "ERROR: Final Droidspaces feature verification failed; aborting before compilation."
        exit 1
    fi

    echo "[*] Building kernel..."
    make "${MAKE_OPTS[@]}"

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
        rm -rf anykernel/kernels/*
        mkdir -p "anykernel/kernels/${OS_TYPE}/"

        cp "${OUT_DIR}/arch/arm64/boot/Image" "anykernel/kernels/${OS_TYPE}/"
        cp "${OUT_DIR}/arch/arm64/boot/dtb" "anykernel/kernels/${OS_TYPE}/"

        if [ -f "${OUT_DIR}/arch/arm64/boot/dtbo.img" ]; then
            cp "${OUT_DIR}/arch/arm64/boot/dtbo.img" "anykernel/kernels/${OS_TYPE}/"
        fi

        # Bundle the matching KernelSU manager APK from the same repo's release.
        # Try the branch name as a release tag first, then fall back to latest.
        if [ "$ENABLE_KSU" -eq 1 ]; then
            echo "[*] Downloading ${KSU_REPO} manager APK..."
            KSU_APK_URL=""
            for tag_path in "tags/${KSU_BRANCH}" "latest"; do
                response=$(curl -fsSL "https://api.github.com/repos/${KSU_REPO}/releases/${tag_path}" 2>/dev/null) || continue
                # grep may find no match and exit non-zero; guard it under set -e -o pipefail
                urls=$(printf '%s' "$response" | grep -o '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]*-release\.apk"' | grep -o 'https://[^"]*' || true)
                # Prefer arm64-v8a APK when the release splits by ABI (SukiSU-Nova style)
                KSU_APK_URL=$(printf '%s\n' "$urls" | grep 'arm64-v8a' | head -1 || true)
                [ -z "$KSU_APK_URL" ] && KSU_APK_URL=$(printf '%s\n' "$urls" | head -1 || true)
                [ -n "$KSU_APK_URL" ] && break
            done
            if [ -n "$KSU_APK_URL" ]; then
                KSU_APK_NAME=$(basename "$KSU_APK_URL")
                if curl -fsSL -o "anykernel/${KSU_APK_NAME}" "$KSU_APK_URL"; then
                    echo "[+] Bundled manager APK: ${KSU_APK_NAME}"
                else
                    echo "[!] Warning: Failed to download manager APK from ${KSU_APK_URL}"
                fi
            else
                echo "[!] Warning: Could not find -release.apk in ${KSU_REPO} releases."
            fi
        fi

        # The archive name carries the branch flavour (KSU_FLAVOR) instead of
        # a fixed prefix, so Bakasu and HyperSU builds are distinguishable.
        local KSU_ZIP_STR="${KSU_FLAVOR}-NoKernelSU"
        if [ "$ENABLE_KSU" -eq 1 ]; then
            KSU_ZIP_STR="${KSU_FLAVOR}-SuSFS"
        fi
        local GIT_COMMIT_ID=$(git rev-parse --short=8 HEAD 2>/dev/null || echo "unknown")
        local OS_UPPER=$(echo "$OS_TYPE" | tr '[:lower:]' '[:upper:]')
        local ZIP_FILENAME="${OS_UPPER}_${DEVICE_NAME}_${KSU_ZIP_STR}_$(date +'%Y%m%d_%H%M%S')_anykernel3_${GIT_COMMIT_ID}.zip"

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
