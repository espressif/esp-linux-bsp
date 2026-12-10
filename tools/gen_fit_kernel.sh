#!/bin/bash
# SPDX-FileCopyrightText: 2026 Espressif Systems (Shanghai) CO LTD
#
# SPDX-License-Identifier: Apache-2.0

# Generate a chip-specific FIT image for kernel boot
# Portable script for both Buildroot and OpenWrt

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

usage() {
    echo "Usage: $0 -k <kernel> -d <dtb> -O <output.itb> [options]"
    echo ""
    echo "Required:"
    echo "  -k <kernel>      Path to kernel image (Image, Image.gz, etc.)"
    echo "  -d <dtb>         Path to device tree blob"
    echo "  -O <output.itb>  Output FIT image path"
    echo ""
    echo "Optional:"
    echo "  -s               Enable signature (generates keys if missing)"
    echo "  -K <key_dir>     Directory for RSA keys (default: output directory)"
    echo "  -p <private.pem> Path to existing private key"
    echo "  -t <tmp_its>     Temporary ITS file path"
    echo "  -c <layout.cfg>  Chip layout (default: configs/esp64xx-layout.cfg)"
    echo "  -m <MiB>         PSRAM size for dynamic layouts (default: 16)"
    echo "  -h               Show this help"
    exit 1
}

ENABLE_SIGNATURE=0
KEY_DIR=""
PRIVATE_KEY=""
DEFAULT_CONFIG="${SCRIPT_DIR}/../configs/esp64xx-layout.cfg"
CONFIG="$DEFAULT_CONFIG"
PSRAM_SIZE_MB=""

# Parse arguments
while getopts "k:d:O:sK:p:t:c:m:h" opt; do
    case $opt in
        k) KERNEL="$OPTARG" ;;
        d) FDT="$OPTARG" ;;
        O) OUTPUT="$OPTARG" ;;
        s) ENABLE_SIGNATURE=1 ;;
        K) KEY_DIR="$OPTARG" ;;
        p) PRIVATE_KEY="$OPTARG" ;;
        t) ITS_FILE="$OPTARG" ;;
        c) CONFIG="$OPTARG" ;;
        m) PSRAM_SIZE_MB="$OPTARG" ;;
        h) usage ;;
        *) usage ;;
    esac
done

# Source the selected chip's kernel load addresses.
if [ -f "$CONFIG" ]; then
    # shellcheck disable=SC1090
    source "$CONFIG"
elif [ "$CONFIG" = "$DEFAULT_CONFIG" ]; then
    # Preserve the ESP64-X5/P5 defaults when the shared layout is unavailable.
    KERNEL_LOAD_ADDR=0x80200000
    KERNEL_FDT_LOAD_ADDR=0x83000000
else
    echo "Error: config not found: $CONFIG"
    exit 1
fi

if [ -n "${KERNEL_FDT_LOAD_FROM_RAM_END_MB:-}" ]; then
    PSRAM_SIZE_MB="${PSRAM_SIZE_MB:-${PSRAM_SIZE_MB_DEFAULT:-16}}"
    case "$PSRAM_SIZE_MB" in
        16|32) ;;
        *)
            echo "Error: unsupported PSRAM size: $PSRAM_SIZE_MB MiB (expected 16 or 32)"
            exit 1
            ;;
    esac
    : "${PSRAM_BASE_ADDR:?PSRAM_BASE_ADDR not set in $CONFIG}"
    KERNEL_FDT_LOAD_ADDR=$(printf '0x%08X' \
        "$((PSRAM_BASE_ADDR + (PSRAM_SIZE_MB - KERNEL_FDT_LOAD_FROM_RAM_END_MB) * 1024 * 1024))")
elif [ -n "$PSRAM_SIZE_MB" ]; then
    echo "Error: -m is not supported by layout: $CONFIG"
    exit 1
fi

: "${KERNEL_LOAD_ADDR:?KERNEL_LOAD_ADDR not set in $CONFIG}"
: "${KERNEL_FDT_LOAD_ADDR:?KERNEL_FDT_LOAD_ADDR not set in $CONFIG}"
KERNEL_ENTRY_ADDR="${KERNEL_ENTRY_ADDR:-$KERNEL_LOAD_ADDR}"

# Validate required arguments
[ -z "$KERNEL" ] && { echo "Error: Kernel image not specified"; usage; }
[ -z "$FDT" ] && { echo "Error: DTB not specified"; usage; }
[ -z "$OUTPUT" ] && { echo "Error: Output path not specified"; usage; }

# Validate input files exist
[ ! -f "$KERNEL" ] && { echo "Error: Kernel file not found: $KERNEL"; exit 1; }
[ ! -f "$FDT" ] && { echo "Error: DTB file not found: $FDT"; exit 1; }

# FIT compression must match payload (U-Boot decompresses before boot)
KERNEL_COMPRESSION="none"
case "$KERNEL" in
	*.gz) KERNEL_COMPRESSION="gzip" ;;
	*.lzma) KERNEL_COMPRESSION="lzma" ;;
	*.lzo) KERNEL_COMPRESSION="lzo" ;;
	*.lz4) KERNEL_COMPRESSION="lz4" ;;
	*.xz) KERNEL_COMPRESSION="xz" ;;
	*.zst) KERNEL_COMPRESSION="zstd" ;;
esac

# Create output directory if needed
OUTPUT_DIR="$(dirname "$OUTPUT")"
mkdir -p "$OUTPUT_DIR"

# Set key directory
KEY_DIR="${KEY_DIR:-$OUTPUT_DIR}"

# Generate temporary ITS file path
ITS_FILE="${ITS_FILE:-${OUTPUT%.itb}.its}"
CLEANUP_ITS=0
if [ "${ITS_FILE}" = "${OUTPUT%.itb}.its" ]; then
    CLEANUP_ITS=1
fi

echo "Generating FIT kernel image..."
echo "  Kernel: $KERNEL (load: $KERNEL_LOAD_ADDR, compression: $KERNEL_COMPRESSION)"
echo "  DTB:    $FDT (load: $KERNEL_FDT_LOAD_ADDR)"
echo "  Output: $OUTPUT"

# Handle signature generation
if [ $ENABLE_SIGNATURE -eq 1 ]; then
    echo "  Signature: enabled"
    PRIVATE_KEY="${PRIVATE_KEY:-$KEY_DIR/private.pem}"
    PUBLIC_KEY="$KEY_DIR/public.pem"
    PUBLIC_DER="$KEY_DIR/public.der"
    SIG_FILE="$KEY_DIR/Image.sig"

    # Generate private key if needed
    if [ ! -f "$PRIVATE_KEY" ]; then
        echo "  Generating RSA private key..."
        openssl genrsa -out "$PRIVATE_KEY" 2048 2>/dev/null
    fi

    # Generate public key PEM if needed
    if [ ! -f "$PUBLIC_KEY" ]; then
        echo "  Generating RSA public key (PEM)..."
        openssl rsa -in "$PRIVATE_KEY" -pubout -out "$PUBLIC_KEY" 2>/dev/null
    fi

    # Generate public key DER if needed
    if [ ! -f "$PUBLIC_DER" ]; then
        echo "  Generating RSA public key (DER)..."
        openssl rsa -in "$PUBLIC_KEY" -pubin -outform DER -out "$PUBLIC_DER" 2>/dev/null
    fi

    # Sign the kernel
    echo "  Signing kernel image..."
    openssl dgst -sha256 -sign "$PRIVATE_KEY" -out "$SIG_FILE" "$KERNEL"

    # Generate ITS with signature
    cat > "$ITS_FILE" <<EOF
/dts-v1/;

/ {
    description = "FIT image: Kernel + dtb with signature";
    #address-cells = <1>;

    images {
        kernel-1 {
            description = "Linux Kernel";
            data = /incbin/("$KERNEL");
            type = "kernel";
            arch = "riscv";
            os = "linux";
            compression = "$KERNEL_COMPRESSION";
            load = <$KERNEL_LOAD_ADDR>;
            entry = <$KERNEL_ENTRY_ADDR>;
            hash {
                algo = "sha256";
            };
            signature-1 {
                algo = "rsa";
                key-name-hint = "dev-key";
                sign-method = "sha256,rsa";
                value = /incbin/("$SIG_FILE");
            };
        };

        fdt-1 {
            description = "Device Tree Blob";
            data = /incbin/("$FDT");
            type = "flat_dt";
            arch = "riscv";
            compression = "none";
            load = <$KERNEL_FDT_LOAD_ADDR>;
        };
    };

    signatures {
        dev-key {
            key-name-hint = "dev-key";
            algo = "rsa";
            key = /incbin/("$PUBLIC_DER");
        };
    };

    configurations {
        default = "conf-1";

        conf-1 {
            description = "Boot kernel with fdt";
            kernel = "kernel-1";
            fdt = "fdt-1";
            signature = "signature-1";
        };
    };
};
EOF

else
    echo "  Signature: disabled"
    # Generate ITS without signature
    cat > "$ITS_FILE" <<EOF
/dts-v1/;

/ {
    description = "FIT image: Kernel + dtb";
    #address-cells = <1>;

    images {
        kernel-1 {
            description = "Linux Kernel";
            data = /incbin/("$KERNEL");
            type = "kernel";
            arch = "riscv";
            os = "linux";
            compression = "$KERNEL_COMPRESSION";
            load = <$KERNEL_LOAD_ADDR>;
            entry = <$KERNEL_ENTRY_ADDR>;
        };

        fdt-1 {
            description = "Device Tree Blob";
            data = /incbin/("$FDT");
            type = "flat_dt";
            arch = "riscv";
            compression = "none";
            load = <$KERNEL_FDT_LOAD_ADDR>;
        };
    };

    configurations {
        default = "conf-1";

        conf-1 {
            description = "Boot kernel with fdt";
            kernel = "kernel-1";
            fdt = "fdt-1";
        };
    };
};
EOF
fi

# Generate FIT image
mkimage -f "$ITS_FILE" -E "$OUTPUT" || {
    echo "Error: mkimage failed"
    exit 1
}

# Cleanup temporary ITS file
if [ "$CLEANUP_ITS" -eq 1 ]; then
    rm -f "$ITS_FILE"
fi

echo "FIT kernel image generated successfully: $OUTPUT"
ls -lh "$OUTPUT"
