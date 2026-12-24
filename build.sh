#!/usr/bin/env bash
set -eo pipefail

SECONDS=0 # builtin bash timer

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

export DEVICE="${DEVICE:-r8q}"

PREBUILT_MODE=0

for arg in "$@"; do
    case "$arg" in
        -p|--prebuilt)
            PREBUILT_MODE=1
            ;;
        -h|--help)
            echo "Uso: ./build.sh [-p|--prebuilt]"
            echo "  -p, --prebuilt   Compila o kernel e exporta os arquivos prebuilt (Image, dtb, dtbo.img, headers) em out/prebuilt-kernel"
            echo "  (sem argumentos) Compila o kernel e gera o zip flashavel AnyKernel3"
            exit 0
            ;;
        *)
            ;;
    esac
done

# ===== AnyKernel3 & KernelSU =====
AK3_REPO="https://github.com/doubledashdot/AnyKernel3"
AK3_BRANCH="$DEVICE-ksu"
KSU_REPO="https://github.com/doubledashdot/sKernelSU"
KSU_BRANCH="master"

ZIPNAME="NightKernel-${DEVICE}-$(date '+%Y%m%d').zip"
TC_DIR="$(pwd)/tc/clang"
if [ "$PREBUILT_MODE" -eq 1 ]; then
    DEFCONFIG="vendor/kona-vanadium_defconfig vendor/samsung/$DEVICE.config vendor/extra/no-ksu.config"
else
    DEFCONFIG="vendor/kona-vanadium_defconfig vendor/samsung/$DEVICE.config vendor/extra/ksu.config"
fi

OUT_DIR="$(pwd)/out"
BOOT_DIR="$OUT_DIR/arch/arm64/boot"
DTS_DIR="$BOOT_DIR/dts/vendor/qcom"
PREBUILT_DIR="$OUT_DIR/prebuilt-kernel"

if test -z "$(git rev-parse --show-cdup 2>/dev/null)" &&
   head=$(git rev-parse --verify HEAD 2>/dev/null); then
    ZIPNAME="${ZIPNAME::-4}-$(echo "$head" | cut -c1-8).zip"
fi

cleanup_ksu_files() {
    git restore drivers/Kconfig drivers/Makefile 2>/dev/null || true
    rm -f drivers/kernelsu
}
trap cleanup_ksu_files EXIT

rm -rf KernelSU drivers/kernelsu
if [ "$PREBUILT_MODE" -eq 0 ]; then
    echo -e "${YELLOW}Cloning upstream sKernelSU ($KSU_REPO @ $KSU_BRANCH)...${NC}"
    git clone --depth=1 -b "$KSU_BRANCH" "$KSU_REPO" KernelSU
    ln -sf "../KernelSU/kernel" "drivers/kernelsu"
    grep -q "kernelsu" drivers/Makefile || printf "\nobj-\$(CONFIG_KSU) += kernelsu/\n" >> drivers/Makefile
    grep -q 'source "drivers/kernelsu/Kconfig"' drivers/Kconfig || sed -i '/endmenu/i\source "drivers/kernelsu/Kconfig"' drivers/Kconfig
fi

export PATH="$TC_DIR/bin:$PATH"

if ! [ -d "$TC_DIR" ]; then
    echo -e "${YELLOW}Clang not found! Cloning...${NC}"

    if ! git clone --depth=1 \
        https://gitlab.com/crdroidandroid/android_prebuilts_clang_host_linux-x86_clang-r596125.git \
        "$TC_DIR"; then
        echo -e "${RED}Clang clone failed!${NC}"
        exit 1
    fi

    echo -e "${GREEN}Clang ready!${NC}"
fi

mkdir -p out
echo -e "${YELLOW}Building with: $DEFCONFIG${NC}"

make O=out ARCH=arm64 $DEFCONFIG
make O=out ARCH=arm64 olddefconfig

echo -e "${BLUE}=== Verified effective .config flags ===${NC}"
grep -E '^(CONFIG_LOCALVERSION=|CONFIG_KSU=|CONFIG_IRQ_SBALANCE|CONFIG_SBALANCE_EXCLUDE_CPUS=|CONFIG_WQ_POWER_EFFICIENT_DEFAULT=|CONFIG_IP_NF_TARGET_TTL=|CONFIG_IP6_NF_TARGET_HL=|CONFIG_TCP_CONG_BBR|CONFIG_DEFAULT_TCP_CONG=|CONFIG_NET_SCH_FQ=|CONFIG_NET_SCH_CAKE=|CONFIG_DEFAULT_CAKE=|CONFIG_DEFAULT_NET_SCH=|CONFIG_CFG80211_DEFAULT_PS|CONFIG_DEFAULT_IOSCHED=|CONFIG_LRU_GEN|CONFIG_PROCESS_RECLAIM|CONFIG_SEC_DEBUG_SCHED_LOG|CONFIG_SCHED_STACK_END_CHECK|CONFIG_TRANSPARENT_HUGEPAGE_|CONFIG_DEBUG_INFO|CONFIG_LTO|CONFIG_THINLTO|CONFIG_CFI_CLANG)' out/.config || true

echo -e "\n${YELLOW}Starting compilation...${NC}\n"

MAKE_ARGS=(
    -j$(nproc --all)
    O=out
    ARCH=arm64
    CC=clang
    LD=ld.lld
    AS=llvm-as
    AR=llvm-ar
    NM=llvm-nm
    OBJCOPY=llvm-objcopy
    OBJDUMP=llvm-objdump
    STRIP=llvm-strip
    CROSS_COMPILE=aarch64-linux-gnu-
    CROSS_COMPILE_ARM32=arm-linux-gnueabi-
    LLVM=1
    LLVM_IAS=1
)

make "${MAKE_ARGS[@]}" dtbo.img
make "${MAKE_ARGS[@]}" Image 2>&1 | tee out/build-image.log

if [ "$PREBUILT_MODE" -eq 0 ]; then
    if grep -q -- "-DKSU_HAS_ANON_INODE_GETFILE_SECURE" out/drivers/kernelsu/.ksu.o.cmd 2>/dev/null ||
       grep -q "KernelSU/compat: anon_inode_getfile_secure found!" out/build-image.log; then
        echo -e "${GREEN}[OK] Verified: sKernelSU built with KSU_HAS_ANON_INODE_GETFILE_SECURE!${NC}"
    else
        echo -e "${RED}[ERROR] sKernelSU did NOT compile with KSU_HAS_ANON_INODE_GETFILE_SECURE!${NC}"
        exit 1
    fi
fi

if [ -f "$BOOT_DIR/Image" ]; then
    echo -e "${GREEN}Kernel Image found!${NC}"

    if [ -d "$DTS_DIR" ]; then
        echo -e "${BLUE}Generating dtb from $DTS_DIR...${NC}"
        cat $(find "$DTS_DIR" -type f -name "*.dtb" | sort) > "$BOOT_DIR/dtb"

        if [ -f "$BOOT_DIR/dtb" ]; then
            echo -e "${GREEN}dtb generated successfully!${NC}"
        else
            echo -e "${RED}Failed to generate dtb! Check if dtbs were compiled.${NC}"
            exit 1
        fi
    else
        echo -e "${RED}DTS directory not found. Compilation might be incomplete.${NC}"
        exit 1
    fi
else
    echo -e "\n${RED}Compilation failed! Image not found.${NC}"
    exit 1
fi

if [ "$PREBUILT_MODE" -eq 1 ]; then
    echo -e "\n${YELLOW}Modo prebuilt ativado! Preparando arquivos em $PREBUILT_DIR...${NC}\n"
    rm -rf "$PREBUILT_DIR"
    mkdir -p "$PREBUILT_DIR/kernel-headers"

    echo -e "${BLUE}Instalando kernel headers...${NC}"
    make "${MAKE_ARGS[@]}" INSTALL_HDR_PATH="$PREBUILT_DIR/kernel-headers" headers_install

    find "$PREBUILT_DIR/kernel-headers" \( -name "..install.cmd" -o -name ".install" \) -delete 2>/dev/null || true

    if [ -d "$PREBUILT_DIR/kernel-headers/include" ]; then
        cp -rn "$PREBUILT_DIR/kernel-headers/include/"* "$PREBUILT_DIR/kernel-headers/" 2>/dev/null || true
    fi

    echo -e "${BLUE}Copiando Image, dtb e dtbo.img...${NC}"
    cp "$BOOT_DIR/Image" "$PREBUILT_DIR/Image"
    cp "$BOOT_DIR/dtb" "$PREBUILT_DIR/dtb"
    cp "$BOOT_DIR/dtbo.img" "$PREBUILT_DIR/dtbo.img"

    echo -e "\n${GREEN}Arquivos prebuilt gerados com sucesso em $PREBUILT_DIR:${NC}"
    ls -la "$PREBUILT_DIR"
else
    rm -rf AnyKernel3
    echo "[*] Cloning AnyKernel3 for $DEVICE"
    git clone -q -b "$AK3_BRANCH" "$AK3_REPO" --depth=1 AnyKernel3

    sed -i "s/^kernel.string=.*/kernel.string=NightKernel ($DEVICE) by multi-forge/" AnyKernel3/anykernel.sh

    echo -e "Preparing zip...\n"

    rm -f NightKernel-*.zip NightKernel-*.zip.sha256 aospksu-*.zip
    cp "$BOOT_DIR/dtbo.img" AnyKernel3/dtbo.img
    cp "$BOOT_DIR/Image" AnyKernel3/Image
    cp "$BOOT_DIR/dtb" AnyKernel3/dtb

    (cd AnyKernel3 && zip -r9 "../$ZIPNAME" * -x .git README.md '*placeholder')
    sha256sum "$ZIPNAME" > "${ZIPNAME}.sha256"
    cat "${ZIPNAME}.sha256"
fi

echo -e "\n${GREEN}Completed in $((SECONDS / 60)) minute(s) and $((SECONDS % 60)) second(s)!${NC}"
if [ "$PREBUILT_MODE" -eq 1 ]; then
    echo -e "${GREEN}Prebuilt kernel salvo em: $PREBUILT_DIR${NC}"
else
    echo -e "${GREEN}Zip: $ZIPNAME${NC}"
fi
