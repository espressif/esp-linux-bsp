#!/bin/bash
# SPDX-FileCopyrightText: 2026 Espressif Systems (Shanghai) CO LTD
#
# SPDX-License-Identifier: Apache-2.0

# Generate a chip-specific NOR flash image
# Portable script for both Buildroot and OpenWrt

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

usage() {
    echo "Usage: $0 -O <output> -s <spl.bin> -b <fit_boot0.itb> -d <dtb> -k <kernel_payload> [options]"
    echo ""
    echo "Options:"
    echo "  -O <output>         Output NOR flash image path"
    echo "  -s <spl.bin>        Path to SPL binary"
    echo "  -b <fit_boot0.itb>  Path to FIT boot0 image"
    echo "  -d <dtb>            Path to device tree blob"
    echo "  -k <kernel_payload> Path to kernel payload stored in the NOR kernel slot"
    echo "  -r <rootfs>         Path to rootfs image - optional"
    echo "  -c <layout.cfg>     Chip layout (default: configs/storage_layout.sh)"
    echo ""
    exit 1
}

OUTPUT=
SPL=
FIT_BOOT0=
DTB=
KERNEL=
ROOTFS=
CONFIG=

# Parse arguments
while getopts "O:s:b:d:k:r:c:h" opt; do
    case $opt in
        O) OUTPUT="$OPTARG" ;;
        s) SPL="$OPTARG" ;;
        b) FIT_BOOT0="$OPTARG" ;;
        d) DTB="$OPTARG" ;;
        k) KERNEL="$OPTARG" ;;
        r) ROOTFS="$OPTARG" ;;
        c) CONFIG="$OPTARG" ;;
        h) usage ;;
        *) usage ;;
    esac
done

# Omitting -c preserves the existing ESP64-X5/P5 layout and raw assembly path.
if [ -z "$CONFIG" ]; then
    CONFIG="${SCRIPT_DIR}/../configs/storage_layout.sh"
fi
if [ -f "$CONFIG" ]; then
    # shellcheck disable=SC1090
    source "$CONFIG"
elif [ "$CONFIG" != "${SCRIPT_DIR}/../configs/storage_layout.sh" ]; then
    echo "Error: config not found: $CONFIG" >&2
    exit 1
fi

NOR_IMAGE_FORMAT=${NOR_IMAGE_FORMAT:-raw}
NOR_FLASH_SIZE=${NOR_FLASH_SIZE:-$((16 * 1024 * 1024))}
NOR_SPL_OFFSET=${NOR_SPL_OFFSET:-0x0}
NOR_BOOT0_OFFSET=${NOR_BOOT0_OFFSET:-0x20000}
NOR_DTB_OFFSET=${NOR_DTB_OFFSET:-0x1F0000}
NOR_KERNEL_OFFSET=${NOR_KERNEL_OFFSET:-0x200000}
NOR_ROOTFS_OFFSET=${NOR_ROOTFS_OFFSET:-0xA00000}

# Validate required arguments
[ -n "$OUTPUT" ] || { echo "Error: Output path not specified"; usage; }
[ -n "$SPL" ] || { echo "Error: SPL binary not specified"; usage; }
[ -n "$FIT_BOOT0" ] || { echo "Error: FIT boot0 image not specified"; usage; }
[ -n "$DTB" ] || { echo "Error: DTB not specified"; usage; }
[ -n "$KERNEL" ] || { echo "Error: Kernel not specified"; usage; }

# Validate input files exist
[ -f "$SPL" ] || { echo "Error: SPL file not found: $SPL"; exit 1; }
[ -f "$FIT_BOOT0" ] || { echo "Error: FIT boot0 file not found: $FIT_BOOT0"; exit 1; }
[ -f "$DTB" ] || { echo "Error: DTB file not found: $DTB"; exit 1; }
[ -f "$KERNEL" ] || { echo "Error: Kernel file not found: $KERNEL"; exit 1; }

# Create output directory if needed
mkdir -p "$(dirname "$OUTPUT")"

echo "Generating NOR flash image..."
echo "  SPL:        $SPL (offset: $NOR_SPL_OFFSET)"
echo "  FIT boot0:  $FIT_BOOT0 (offset: $NOR_BOOT0_OFFSET)"
echo "  DTB:        $DTB (offset: $NOR_DTB_OFFSET)"
echo "  Kernel:     $KERNEL (offset: $NOR_KERNEL_OFFSET)"
[ -n "$ROOTFS" ] && echo "  Rootfs:     $ROOTFS (offset: $NOR_ROOTFS_OFFSET)"
echo "  Output:     $OUTPUT"

case "$NOR_IMAGE_FORMAT" in
raw)
    # An Espressif image starts with 0xe9 and must be merged with esptool so
    # its digest is updated for the final flash placement.
    SPL_MAGIC=$(od -An -tx1 -N1 "$SPL" | tr -d '[:space:]')
    if [ "$SPL_MAGIC" = "e9" ]; then
        echo "Error: Espressif SPL image requires an esptool NOR layout; pass -c configs/esp32s31-layout.cfg" >&2
        exit 1
    fi
    if [ $((NOR_FLASH_SIZE % 1048576)) -ne 0 ]; then
        echo "Error: raw NOR_FLASH_SIZE must be a whole number of MiB" >&2
        exit 1
    fi

    # Create an erased flash image, then place each payload at its slot.
    dd if=/dev/zero bs=1M count=$((NOR_FLASH_SIZE / 1048576)) 2>/dev/null |
        tr '\000' '\377' > "$OUTPUT"
    dd if="$SPL" of="$OUTPUT" bs=1 seek=$((NOR_SPL_OFFSET)) conv=notrunc 2>/dev/null
    dd if="$FIT_BOOT0" of="$OUTPUT" bs=1 seek=$((NOR_BOOT0_OFFSET)) conv=notrunc 2>/dev/null
    dd if="$DTB" of="$OUTPUT" bs=1 seek=$((NOR_DTB_OFFSET)) conv=notrunc 2>/dev/null
    dd if="$KERNEL" of="$OUTPUT" bs=1 seek=$((NOR_KERNEL_OFFSET)) conv=notrunc 2>/dev/null
    if [ -n "$ROOTFS" ] && [ -f "$ROOTFS" ]; then
        dd if="$ROOTFS" of="$OUTPUT" bs=1 seek=$((NOR_ROOTFS_OFFSET)) conv=notrunc 2>/dev/null
    else
        echo "Warning: Rootfs not provided or not found, NOR image will not contain rootfs"
    fi
    ;;
esptool)
    : "${CHIP:?CHIP not set in $CONFIG}"
    : "${ESPTOOL_FLASH:?ESPTOOL_FLASH not set in $CONFIG}"

    if [ -n "${ESP_ESPTOOL:-}" ]; then
        ESPTOOL_BIN=$ESP_ESPTOOL
    elif [ -n "${HOST_DIR:-}" ] && [ -x "$HOST_DIR/bin/esptool" ]; then
        ESPTOOL_BIN="${HOST_DIR}/bin/esptool"
    elif [ -n "${HOST_DIR:-}" ] && [ -x "$HOST_DIR/bin/esptool.py" ]; then
        ESPTOOL_BIN="${HOST_DIR}/bin/esptool.py"
    else
        ESPTOOL_BIN=esptool
    fi
    command -v "$ESPTOOL_BIN" >/dev/null 2>&1 || {
        echo "Error: esptool not found (set ESP_ESPTOOL or HOST_DIR)" >&2
        exit 1
    }

    MERGE_ARGS=(
        "$NOR_SPL_OFFSET" "$SPL"
        "$NOR_BOOT0_OFFSET" "$FIT_BOOT0"
        "$NOR_DTB_OFFSET" "$DTB"
        "$NOR_KERNEL_OFFSET" "$KERNEL"
    )
    if [ -n "$ROOTFS" ] && [ -f "$ROOTFS" ]; then
        MERGE_ARGS+=("$NOR_ROOTFS_OFFSET" "$ROOTFS")
    else
        echo "Warning: Rootfs not provided or not found, NOR image will not contain rootfs"
    fi

    read -r -a ESPTOOL_FLASH_ARGS <<< "$ESPTOOL_FLASH"
    "$ESPTOOL_BIN" --chip "$CHIP" merge-bin \
        -o "$OUTPUT" --format raw \
        "${ESPTOOL_FLASH_ARGS[@]}" "${MERGE_ARGS[@]}"

    # Also write the esptool argument file: the flash options first, then
    # the offset and file name of every slot. Flash the slots from the
    # image directory with "esptool write-flash @flash_args".
    FLASH_ARGS="$(dirname "$OUTPUT")/flash_args"
    {
        echo "$ESPTOOL_FLASH"
        for ((i = 0; i < ${#MERGE_ARGS[@]}; i += 2)); do
            echo "${MERGE_ARGS[i]} $(basename "${MERGE_ARGS[i + 1]}")"
        done
    } > "$FLASH_ARGS"
    echo "esptool argument file written: $FLASH_ARGS"
    ;;
*)
    echo "Error: unsupported NOR_IMAGE_FORMAT: $NOR_IMAGE_FORMAT" >&2
    exit 1
    ;;
esac

echo "NOR flash image generated successfully: $OUTPUT"
ls -lh "$OUTPUT"
