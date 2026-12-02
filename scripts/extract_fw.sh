#!/usr/bin/env bash
# Copyright (c) 2025 Salvo Giangreco
# SPDX-License-Identifier: GPL-3.0-or-later

# [
source "$SRC_DIR/scripts/utils/firmware_utils.sh" || exit 1

FORCE=false

FIRMWARES=()
FIRMWARE_VERSIONS=()
MODEL=""
CSC=""
LATEST_FIRMWARE=""
SELECTED_FIRMWARE=""
DOWNLOADED_FIRMWARE=""
BL_TAR=""
AP_TAR=""

SOURCE_FIRMWARE_PATH="$(cut -d "/" -f 1 -s <<< "$SOURCE_FIRMWARE")_$(cut -d "/" -f 2 -s <<< "$SOURCE_FIRMWARE")"

TMP_DIR="$(mktemp -d)"
trap 'fusermount3 -u "$TMP_DIR" &> /dev/null || true; rm -rf "$TMP_DIR"' EXIT

EXTRACT_AVB_BINARIES()
{
    if FILE_EXISTS_IN_TAR "$BL_TAR" "vbmeta.img" || FILE_EXISTS_IN_TAR "$BL_TAR" "vbmeta.img.lz4"; then
        LOG_STEP_IN "- Extracting AVB binaries"

        mkdir -p "$FW_DIR/${MODEL}_${CSC}/avb"

        EXTRACT_FILE_FROM_TAR "$BL_TAR" "vbmeta.img" || exit 1
        mv -f "$FW_DIR/${MODEL}_${CSC}/vbmeta.img" "$FW_DIR/${MODEL}_${CSC}/avb/vbmeta.img"

        [ -f "$FW_DIR/${MODEL}_${CSC}/avb/vbmeta_patched.img" ] && rm -rf "$FW_DIR/${MODEL}_${CSC}/avb/vbmeta_patched.img"
        LOG "- Creating vbmeta_patched.img..."
        EVAL "cp -a \"$FW_DIR/${MODEL}_${CSC}/avb/vbmeta.img\" \"$FW_DIR/${MODEL}_${CSC}/avb/vbmeta_patched.img\"" || exit 1
        # https://android.googlesource.com/platform/system/core/+/refs/tags/android-15.0.0_r1/fastboot/fastboot.cpp#1129
        EVAL "printf \"\x03\" | dd of=\"$FW_DIR/${MODEL}_${CSC}/avb/vbmeta_patched.img\" bs=1 seek=123 count=1 conv=notrunc" || exit 1

        LOG_STEP_OUT
    fi
}

EXTRACT_KERNEL_BINARIES()
{
    local FILES="boot.img dt.img dtbo.img init_boot.img vendor_boot.img recovery.img"

    LOG_STEP_IN "- Extracting kernel binaries"

    mkdir -p "$FW_DIR/${MODEL}_${CSC}/kernel"
    for f in $FILES; do
        [ -f "$FW_DIR/${MODEL}_${CSC}/${f}_metadata.txt" ] && rm -f "$FW_DIR/${MODEL}_${CSC}/${f}_metadata.txt"

        EXTRACT_FILE_FROM_TAR "$AP_TAR" "$f" || exit 1
        [ -f "$FW_DIR/${MODEL}_${CSC}/$f" ] || continue
        mv -f "$FW_DIR/${MODEL}_${CSC}/$f" "$FW_DIR/${MODEL}_${CSC}/kernel/$f"

        STORE_KERNEL_IMAGE_METADATA "$FW_DIR/${MODEL}_${CSC}/kernel/$f"
    done

    LOG_STEP_OUT
}

EXTRACT_OS_PARTITIONS()
{
    local FILES="$1"
    # Partitions listed here are only needed for a single property file. Their file tree is
    # multi-gigabyte and the build never reads it, so mount the image read-only, copy the
    # property file and drop the image instead of unpacking it onto the runner's small disk.
    local PROP_ONLY="$2"
    local SUPER_IMAGE="$FW_DIR/${MODEL}_${CSC}/super.img"
    local METADATA="$FW_DIR/${MODEL}_${CSC}/os_partitions_metadata.txt"
    local PARTITION_LIST=""
    local PARTITION
    local LP_PART
    local IMAGE

    LOG_STEP_IN "- Extracting OS partitions"

    [ -f "$METADATA" ] && rm -f "$METADATA"

    if FILE_EXISTS_IN_TAR "$AP_TAR" "super.img" || FILE_EXISTS_IN_TAR "$AP_TAR" "super.img.lz4"; then
        # Stream super.img out of the tar, then delete the AP tar before unsparsing. Keeping the
        # ~15 GB tar next to both the sparse and the unsparse image exceeds the runner's disk.
        EXTRACT_FILE_FROM_TAR "$AP_TAR" "super.img" || exit 1
        rm -f "$AP_TAR"
        UNSPARSE_IMAGE "$SUPER_IMAGE" || exit 1

        LOG "- Unpacking super.img..."
        STORE_OS_PARTITION_METADATA "$SUPER_IMAGE"

        PARTITION_LIST="$(grep "partition_list" "$METADATA" | cut -d "=" -f 2 -s)"

        for PARTITION in $FILES; do
            if ! grep -qw "$PARTITION" <<< "$PARTITION_LIST"; then
                LOGW "Partition $PARTITION is not present in super.img; skipping"
                continue
            fi

            if grep -q "virtual_ab" "$METADATA"; then
                # In Virtual A/B devices only the A slot is filled
                LP_PART="${PARTITION}_a"
            else
                LP_PART="$PARTITION"
            fi

            LOG "- Extracting $LP_PART.img from super.img..."
            EVAL "lpunpack -p \"$LP_PART\" \"$SUPER_IMAGE\" \"$FW_DIR/${MODEL}_${CSC}\"" || exit 1

            IMAGE="$FW_DIR/${MODEL}_${CSC}/${LP_PART}.img"
            if [[ "$LP_PART" != "$PARTITION" ]]; then
                mv -f "$IMAGE" "$FW_DIR/${MODEL}_${CSC}/${PARTITION}.img" || exit 1
                IMAGE="$FW_DIR/${MODEL}_${CSC}/${PARTITION}.img"
            fi

            if [[ " $PROP_ONLY " == *" $PARTITION "* ]]; then
                EXTRACT_PARTITION_PROP "$IMAGE" "$PARTITION" || exit 1
            else
                UNPACK_PARTITION "$IMAGE" "$PARTITION"
            fi
        done

        rm -f "$SUPER_IMAGE"
    else
        for PARTITION in $FILES; do
            EXTRACT_FILE_FROM_TAR "$AP_TAR" "${PARTITION}.img" || exit 1

            IMAGE="$FW_DIR/${MODEL}_${CSC}/${PARTITION}.img"
            [ -f "$IMAGE" ] || continue
            UNSPARSE_IMAGE "$IMAGE" || exit 1
            STORE_OS_PARTITION_METADATA "$IMAGE"
            UNPACK_PARTITION "$IMAGE" "$PARTITION"
        done
    fi

    LOG_STEP_OUT
}

EXTRACT_PARTITION_PROP()
{
    local IMAGE="$1"
    local PARTITION="$2"
    local REL
    local COPIED=false

    [ -f "$IMAGE" ] || return 0

    LOG "- Extracting build.prop from $(basename "$IMAGE")..."

    mkdir -p "$FW_DIR/${MODEL}_${CSC}/$PARTITION"
    fusermount3 -u "$TMP_DIR" &> /dev/null
    if [[ "$(GET_IMAGE_FILE_SYSTEM "$IMAGE")" == "erofs" ]]; then
        EVAL "fuse.erofs \"$IMAGE\" \"$TMP_DIR\"" || exit 1
    else
        EVAL "fuse2fs -o ro,fakeroot \"$IMAGE\" \"$TMP_DIR\"" || exit 1
    fi

    # The build reads /system/system/build.prop for the target system image and
    # /product/etc/build.prop for product, so normalise the location regardless of
    # whether the image is system-as-root.
    local DEST_REL
    local CANDIDATES
    case "$PARTITION" in
        system)
            DEST_REL="system/build.prop"
            CANDIDATES="system/build.prop build.prop"
            ;;
        *)
            DEST_REL="etc/build.prop"
            CANDIDATES="etc/build.prop build.prop system/build.prop"
            ;;
    esac

    for REL in $CANDIDATES; do
        if [ -f "$TMP_DIR/$REL" ]; then
            mkdir -p "$(dirname "$FW_DIR/${MODEL}_${CSC}/$PARTITION/$DEST_REL")"
            EVAL "cp -a \"$TMP_DIR/$REL\" \"$FW_DIR/${MODEL}_${CSC}/$PARTITION/$DEST_REL\"" || exit 1
            COPIED=true
            break
        fi
    done

    EVAL "fusermount3 -u \"$TMP_DIR\"" || exit 1
    rm -f "$IMAGE"

    if ! $COPIED; then
        LOGW "No build.prop found in $PARTITION; property reads from it will be empty"
    fi
}

UNPACK_PARTITION()
{
    local IMAGE="$1"
    local PARTITION="$2"

    [ -f "$IMAGE" ] || return 0

    LOG "- Unpacking $(basename "$IMAGE")..."

    mkdir -p "$FW_DIR/${MODEL}_${CSC}/$PARTITION"
    fusermount3 -u "$TMP_DIR" &> /dev/null
    if [[ "$(GET_IMAGE_FILE_SYSTEM "$IMAGE")" == "erofs" ]]; then
        EVAL "fuse.erofs \"$IMAGE\" \"$TMP_DIR\"" || exit 1
    else
        EVAL "fuse2fs -o ro,fakeroot \"$IMAGE\" \"$TMP_DIR\"" || exit 1
    fi
    EVAL "cp -a -T \"$TMP_DIR\" \"$FW_DIR/${MODEL}_${CSC}/$PARTITION\"" || exit 1
    [ -d "$FW_DIR/${MODEL}_${CSC}/$PARTITION/lost+found" ] && rm -rf "$FW_DIR/${MODEL}_${CSC}/$PARTITION/lost+found"

    LOG "- Generating fs_config/file_context for $(basename "$IMAGE")..."

    EVAL "find \"$TMP_DIR\" | xargs -I \"{}\" -P \"$(nproc)\" stat -c \"%n %u %g %a capabilities=0x0\" \"{}\" > \"$FW_DIR/${MODEL}_${CSC}/fs_config-$PARTITION\"" || exit 1
    EVAL "find \"$TMP_DIR\" | xargs -I \"{}\" -P \"$(nproc)\" sh -c 'echo \"\$1 \$(getfattr -n security.selinux --only-values -h --absolute-names \"\$1\")\"' \"sh\" \"{}\" > \"$FW_DIR/${MODEL}_${CSC}/file_context-$PARTITION\"" || exit 1
    sort -o "$FW_DIR/${MODEL}_${CSC}/fs_config-$PARTITION" "$FW_DIR/${MODEL}_${CSC}/fs_config-$PARTITION"
    sort -o "$FW_DIR/${MODEL}_${CSC}/file_context-$PARTITION" "$FW_DIR/${MODEL}_${CSC}/file_context-$PARTITION"
    # https://source.android.com/docs/core/architecture/partitions/system-as-root
    if [[ "$PARTITION" == "system" ]] && [ -d "$FW_DIR/${MODEL}_${CSC}/system/system" ]; then
        sed -i -e "s|$TMP_DIR |/ |g" -e "s|$TMP_DIR||g" "$FW_DIR/${MODEL}_${CSC}/file_context-$PARTITION"
        sed -i -e "s|$TMP_DIR | |g" -e "s|$TMP_DIR/||g" "$FW_DIR/${MODEL}_${CSC}/fs_config-$PARTITION"
    else
        sed -i "s|$TMP_DIR|/$PARTITION|g" "$FW_DIR/${MODEL}_${CSC}/file_context-$PARTITION"
        sed -i -e "s|$TMP_DIR | |g" -e "s|$TMP_DIR|$PARTITION|g" "$FW_DIR/${MODEL}_${CSC}/fs_config-$PARTITION"
    fi
    sed -i -e "s|\.|\\\.|g" -e "s|\+|\\\+|g" -e "s|\[|\\\[|g" \
        -e "s|\]|\\\]|g" -e "s|\*|\\\*|g" "$FW_DIR/${MODEL}_${CSC}/file_context-$PARTITION"

    # TODO a way to determine file capabilities has yet to be found, for now let's set it for the only known files
    if [ -f "$FW_DIR/${MODEL}_${CSC}/fs_config-system" ]; then
        grep -q "run-as" "$FW_DIR/${MODEL}_${CSC}/fs_config-system" && \
            sed -i "$(sed -n "/run-as/=" "$FW_DIR/${MODEL}_${CSC}/fs_config-system") s/0x0/0xc0/g" "$FW_DIR/${MODEL}_${CSC}/fs_config-system"
        grep -q "simpleperf_app_runner" "$FW_DIR/${MODEL}_${CSC}/fs_config-system" && \
            sed -i "$(sed -n "/simpleperf_app_runner/=" "$FW_DIR/${MODEL}_${CSC}/fs_config-system") s/0x0/0xc0/g" "$FW_DIR/${MODEL}_${CSC}/fs_config-system"
    fi

    EVAL "fusermount3 -u \"$TMP_DIR\"" || exit 1
    rm -f "$IMAGE"
}

GET_IMAGE_FILE_SYSTEM()
{
    # https://android.googlesource.com/platform/external/e2fsprogs/+/refs/tags/android-15.0.0_r1/lib/ext2fs/ext2_fs.h#83
    if [[ "$(READ_BYTES_AT "$1" "1080" "2")" == "ef53" ]]; then
        echo "ext4"
    # https://android.googlesource.com/platform/external/f2fs-tools/+/refs/tags/android-15.0.0_r1/include/f2fs_fs.h#395
    elif [[ "$(READ_BYTES_AT "$1" "1024" "4")" == "f2f52010" ]]; then
        echo "f2fs"
    # https://android.googlesource.com/platform/external/erofs-utils/+/refs/tags/android-15.0.0_r1/include/erofs_fs.h#12
    elif [[ "$(READ_BYTES_AT "$1" "1024" "4")" == "e0f5e1e2" ]]; then
        echo "erofs"
    fi
}

PREPARE_SCRIPT()
{
    local EXTRA_FIRMWARES=()
    local IGNORE_SOURCE=false
    local IGNORE_TARGET=false

    while [ "$#" != 0 ]; do
        if [[ "$1" == "--force" ]] || [[ "$1" == "-f" ]]; then
            FORCE=true
        elif [[ "$1" == "--ignore-source" ]]; then
            IGNORE_SOURCE=true
        elif [[ "$1" == "--ignore-target" ]]; then
            IGNORE_TARGET=true
        elif [[ "$1" == "-"* ]]; then
            LOGE "Unknown option: $1"
            PRINT_USAGE
            exit 1
        else
            EXTRA_FIRMWARES+=("$1")
        fi

        shift
    done

    if ! $IGNORE_SOURCE; then
        _CHECK_NON_EMPTY_PARAM "SOURCE_FIRMWARE" "$SOURCE_FIRMWARE" || exit 1
        FIRMWARES+=("$SOURCE_FIRMWARE")
        FIRMWARE_VERSIONS+=("${SOURCE_FIRMWARE_VERSION:-}")
        IFS=':' read -r -a SOURCE_EXTRA_FIRMWARES <<< "$SOURCE_EXTRA_FIRMWARES"
        if [ "${#SOURCE_EXTRA_FIRMWARES[@]}" -ge 1 ]; then
            FIRMWARES+=("${SOURCE_EXTRA_FIRMWARES[@]}")
            for _ in "${SOURCE_EXTRA_FIRMWARES[@]}"; do FIRMWARE_VERSIONS+=(""); done
        fi
    fi

    if ! $IGNORE_TARGET; then
        _CHECK_NON_EMPTY_PARAM "TARGET_FIRMWARE" "$TARGET_FIRMWARE" || exit 1
        FIRMWARES+=("$TARGET_FIRMWARE")
        FIRMWARE_VERSIONS+=("${TARGET_FIRMWARE_VERSION:-}")
        IFS=':' read -r -a TARGET_EXTRA_FIRMWARES <<< "$TARGET_EXTRA_FIRMWARES"
        if [ "${#TARGET_EXTRA_FIRMWARES[@]}" -ge 1 ]; then
            FIRMWARES+=("${TARGET_EXTRA_FIRMWARES[@]}")
            for _ in "${TARGET_EXTRA_FIRMWARES[@]}"; do FIRMWARE_VERSIONS+=(""); done
        fi
    fi

    if [ "${#EXTRA_FIRMWARES[@]}" -ge 1 ]; then
        FIRMWARES+=("${EXTRA_FIRMWARES[@]}")
        for _ in "${EXTRA_FIRMWARES[@]}"; do FIRMWARE_VERSIONS+=(""); done
    fi
}

PRINT_USAGE()
{
    echo "Usage: extract_fw [options] <firmware>" >&2
    echo " --ignore-source : Skip parsing source firmware flags" >&2
    echo " --ignore-target : Skip parsing target firmware flags" >&2
    echo " -f, --force : Force firmware extract" >&2
}

STORE_KERNEL_IMAGE_METADATA()
{
    local FILE="$1"

    if [ ! -f "$FILE" ]; then
        LOGE "File not found: ${FILE//$SRC_DIR\//}"
        exit 1
    fi

    if avbtool info_image --image "$FILE" &> /dev/null; then
        echo "partition_size=$(wc -c "$FILE" | cut -d " " -f 1)" >> "$FW_DIR/${MODEL}_${CSC}/${f}_metadata.txt"
    fi

    if [[ "$f" == *"boot.img" ]] || [[ "$f" == "recovery.img" ]]; then
        local INFO
        INFO="$(unpack_bootimg --boot_img "$FW_DIR/${MODEL}_${CSC}/kernel/$f" --out "$TMP_DIR" 2>&1)"
        # shellcheck disable=SC2181
        if [ $? -ne 0 ]; then
            EVAL "unpack_bootimg --boot_img \"$FW_DIR/${MODEL}_${CSC}/kernel/$f\" --out \"$TMP_DIR\""
            exit 1
        fi
        rm -rf "${TMP_DIR:?}/"*

        while IFS= read -r l; do
            if [[ "$l" == *"command line args"* ]]; then
                {
                    echo -n "cmdline="
                    cut -d ":" -f 2- <<< "$l" | awk '{$1=$1;print}'
                } >> "$FW_DIR/${MODEL}_${CSC}/${f}_metadata.txt"
            elif [[ "$l" == *"dtb address"* ]]; then
                {
                    echo -n "dtb_offset="
                    tr -d " " <<< "$l" | cut -d ":" -f 2-
                } >> "$FW_DIR/${MODEL}_${CSC}/${f}_metadata.txt"
            elif [[ "$l" == *"header version"* ]]; then
                {
                    echo -n "header_version="
                    tr -d " " <<< "$l" | cut -d ":" -f 2-
                } >> "$FW_DIR/${MODEL}_${CSC}/${f}_metadata.txt"
            elif [[ "$l" == *"kernel load address"* ]]; then
                {
                    echo -n "kernel_offset="
                    tr -d " " <<< "$l" | cut -d ":" -f 2-
                } >> "$FW_DIR/${MODEL}_${CSC}/${f}_metadata.txt"
            elif [[ "$l" == *"kernel tags load address"* ]]; then
                {
                    echo -n "tags_offset="
                    tr -d " " <<< "$l" | cut -d ":" -f 2-
                } >> "$FW_DIR/${MODEL}_${CSC}/${f}_metadata.txt"
            elif [[ "$l" == *"os patch level"* ]]; then
                {
                    echo -n "os_patch_level="
                    tr -d " " <<< "$l" | cut -d ":" -f 2-
                } >> "$FW_DIR/${MODEL}_${CSC}/${f}_metadata.txt"
            elif [[ "$l" == *"os version"* ]]; then
                {
                    echo -n "os_version="
                    tr -d " " <<< "$l" | cut -d ":" -f 2-
                } >> "$FW_DIR/${MODEL}_${CSC}/${f}_metadata.txt"
            elif [[ "$l" == *"page size"* ]]; then
                {
                    echo -n "pagesize="
                    tr -d " " <<< "$l" | cut -d ":" -f 2-
                } >> "$FW_DIR/${MODEL}_${CSC}/${f}_metadata.txt"
            elif [[ "$l" == *"product name"* ]]; then
                {
                    echo -n "board="
                    tr -d " " <<< "$l" | cut -d ":" -f 2-
                } >> "$FW_DIR/${MODEL}_${CSC}/${f}_metadata.txt"
            elif [[ "$l" == *"ramdisk load address"* ]]; then
                {
                    echo -n "ramdisk_offset="
                    tr -d " " <<< "$l" | cut -d ":" -f 2-
                } >> "$FW_DIR/${MODEL}_${CSC}/${f}_metadata.txt"
            fi
        done <<< "$INFO"
    fi
}

STORE_OS_PARTITION_METADATA()
{
    local FILE="$1"

    if [ ! -f "$FILE" ]; then
        LOGE "File not found: ${FILE//$SRC_DIR\//}"
        exit 1
    fi

    local PARTITION_SIZE
    PARTITION_SIZE="$(wc -c "$FILE" | cut -d " " -f 1)"

    if [[ "$FILE" == *"super.img" ]]; then
        local LPDUMP
        LPDUMP="$(lpdump "$FILE" 2>&1)"
        # shellcheck disable=SC2181
        if [ $? -ne 0 ]; then
            EVAL "lpdump \"$FILE\""
            exit 1
        fi

        local GROUP_NAME
        GROUP_NAME="$(grep -F "Group: " <<< "$LPDUMP" | tr -d " " | cut -d ":" -f 2 | sed -e "s/_a$//" -e "s/_b$//" | sort -u)"

        {
            echo "use_dynamic_partitions=true"
            if grep -q -w "virtual_ab_device" <<< "$LPDUMP"; then
                echo "virtual_ab=true"
            fi
            echo "super_partition_size=$PARTITION_SIZE"
            echo "super_partition_group=$GROUP_NAME"
            echo -n "super_${GROUP_NAME}_group_size="
            grep -F "Maximum size: " <<< "$LPDUMP" | tr -d " " | cut -d ":" -f 2 | sed "s/bytes//" | sort -n -r | head -n 1
            echo -n "super_${GROUP_NAME}_partition_list="
            grep -F "Name: " <<< "$LPDUMP" | tr -d " " | cut -d ":" -f 2 | sed -e "s/_a$//" -e "s/_b$//" -e "/default/d" -e "/$GROUP_NAME/d" | awk '!visited[$0]++' | tr "\n" " " | xargs
        } > "$FW_DIR/${MODEL}_${CSC}/os_partitions_metadata.txt"
    else
        echo "$(basename "${FILE%.img}")_size=$PARTITION_SIZE" >> "$FW_DIR/${MODEL}_${CSC}/os_partitions_metadata.txt"
    fi
}
# ]

PREPARE_SCRIPT "$@"

FIRMWARE_INDEX=0
for i in "${FIRMWARES[@]}"; do
    FIRMWARE_VERSION="${FIRMWARE_VERSIONS[$FIRMWARE_INDEX]:-}"
    FIRMWARE_INDEX=$((FIRMWARE_INDEX + 1))
    [[ "$FIRMWARE_VERSION" == "none" ]] && FIRMWARE_VERSION=""
    PARSE_FIRMWARE_STRING "$i" || exit 1

    if [ "$FIRMWARE_VERSION" ]; then
        if ! VALIDATE_FIRMWARE_VERSION "$MODEL" "$FIRMWARE_VERSION"; then
            LOGE "Pinned firmware version must be an AP/CSC/CP/BL tuple for $MODEL: $FIRMWARE_VERSION"
            exit 1
        fi
        SELECTED_FIRMWARE="$FIRMWARE_VERSION"
        LATEST_FIRMWARE="pinned: $SELECTED_FIRMWARE"
    else
        LATEST_FIRMWARE="$(GET_LATEST_FIRMWARE "$MODEL" "$CSC")"
        if [ ! "$LATEST_FIRMWARE" ]; then
            LOGE "Latest available firmware could not be fetched"
            exit 1
        fi
        SELECTED_FIRMWARE="$LATEST_FIRMWARE"
    fi

    LOG_STEP_IN "- Processing $MODEL firmware with $CSC CSC"
    LOG "- Downloaded firmware: $(cat "$ODIN_DIR/${MODEL}_${CSC}/.downloaded" 2> /dev/null)"
    LOG "- Extracted firmware: $(cat "$FW_DIR/${MODEL}_${CSC}/.extracted" 2> /dev/null)"
    LOG "- Requested firmware: $SELECTED_FIRMWARE"

    LOG_STEP_IN

    if ! $FORCE; then
        # Skip if firmware has been extracted
        if [ -f "$FW_DIR/${MODEL}_${CSC}/.extracted" ]; then
            EXTRACTED_FIRMWARE="$(cat "$FW_DIR/${MODEL}_${CSC}/.extracted")"
            if [ "$FIRMWARE_VERSION" ]; then
                if [[ "$EXTRACTED_FIRMWARE" == "$SELECTED_FIRMWARE" ]]; then
                    LOG "\033[0;33m! The pinned firmware has already been extracted, skipping\033[0m"
                    LOG_STEP_OUT; LOG_STEP_OUT
                    continue
                else
                    LOG "- Extracted firmware differs from the pinned donor; rebuilding the extraction"
                fi
            elif COMPARE_SEC_BUILD_VERSION "$EXTRACTED_FIRMWARE" "$LATEST_FIRMWARE"; then
                LOG "\033[0;33m! This firmware has already been extracted, skipping\033[0m"
                LOG_STEP_OUT; LOG_STEP_OUT
                continue
            else
                LOG "\033[0;33m! A newer firmware is available; use --force to replace the cached extraction\033[0m"
                LOG_STEP_OUT; LOG_STEP_OUT
                continue
            fi
        fi
    fi

    # Abort if firmware has not been downloaded
    if [ ! -f "$ODIN_DIR/${MODEL}_${CSC}/.downloaded" ]; then
        LOG "\033[0;31m! The firmware has not been downloaded\033[0m"
        exit 1
    fi

    DOWNLOADED_FIRMWARE="$(cat "$ODIN_DIR/${MODEL}_${CSC}/.downloaded")"
    if [ "$FIRMWARE_VERSION" ] && [[ "$DOWNLOADED_FIRMWARE" != "$SELECTED_FIRMWARE" ]]; then
        LOGE "Downloaded firmware marker does not match pinned version $SELECTED_FIRMWARE (found $DOWNLOADED_FIRMWARE); run download_fw first"
        exit 1
    fi

    [ -f "$FW_DIR/${MODEL}_${CSC}/.extracted" ] && rm -rf "$FW_DIR/${MODEL}_${CSC}"
    mkdir -p "$FW_DIR/${MODEL}_${CSC}"

    BL_TAR="$(find "$ODIN_DIR/${MODEL}_${CSC}" -name "BL_$(cut -d "/" -f 1 -s <<< "$DOWNLOADED_FIRMWARE")*.md5" | sort -r | head -n 1)"
    AP_TAR="$(find "$ODIN_DIR/${MODEL}_${CSC}" -name "AP_$(cut -d "/" -f 1 -s <<< "$DOWNLOADED_FIRMWARE")*.md5" | sort -r | head -n 1)"

    IS_SOURCE=false
    if [[ "${MODEL}_${CSC}" == "$SOURCE_FIRMWARE_PATH" ]]; then
        IS_SOURCE=true
    fi

    if [ ! "$AP_TAR" ]; then
        LOG "\033[0;31m! No AP tar found\033[0m"
        exit 1
    elif ! $IS_SOURCE && [ ! "$BL_TAR" ]; then
        LOG "\033[0;31m! No BL tar found for the target firmware\033[0m"
        exit 1
    fi

    if $IS_SOURCE; then
        # The donor only contributes system/product/odm/system_ext and a few vendor configs.
        # Its dlkm partitions, kernel and vbmeta are never read by the A52s build. The vendor
        # file tree is not copied either: only /vendor/build.prop is read from it.
        EXTRACT_OS_PARTITIONS "odm product system system_ext vendor" "vendor"
        rm -f "$AP_TAR"
    else
        EXTRACT_KERNEL_BINARIES
        # create_work_dir.sh copies odm_dlkm/system_dlkm/vendor/vendor_dlkm from the target.
        # Target system/product are only read for their build.prop fingerprints.
        EXTRACT_OS_PARTITIONS "odm_dlkm system_dlkm vendor vendor_dlkm system product" "system product"
        EXTRACT_AVB_BINARIES
        rm -f "$AP_TAR" "$BL_TAR"
    fi

    echo -n "$DOWNLOADED_FIRMWARE" > "$FW_DIR/${MODEL}_${CSC}/.extracted"

    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        rm -rf "$ODIN_DIR/${MODEL}_${CSC}"
    fi

    LOG_STEP_OUT; LOG_STEP_OUT
done

rm -rf "$TMP_DIR"

exit 0
