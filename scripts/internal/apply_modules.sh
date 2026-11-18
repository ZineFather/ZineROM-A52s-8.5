#!/usr/bin/env bash
# Copyright (c) 2023 Salvo Giangreco
# SPDX-License-Identifier: GPL-3.0-or-later

set -e

#[
source "$SRC_DIR/scripts/utils/module_utils.sh" || exit 1

# Modules locate the extracted source/target firmwares as "$FW_DIR/$SOURCE_FIRMWARE_PATH" (make_rom.sh computes these but
# does not export them; only the config.sh values are exported)
[ "$SOURCE_FIRMWARE_PATH" ] || SOURCE_FIRMWARE_PATH="$(cut -d "/" -f 1 -s <<< "$SOURCE_FIRMWARE")_$(cut -d "/" -f 2 -s <<< "$SOURCE_FIRMWARE")"
[ "$TARGET_FIRMWARE_PATH" ] || TARGET_FIRMWARE_PATH="$(cut -d "/" -f 1 -s <<< "$TARGET_FIRMWARE")_$(cut -d "/" -f 2 -s <<< "$TARGET_FIRMWARE")"

APPLY_MODULE()
{
    local MODPATH="$1"
    local MODNAME
    local MODAUTH
    local MOD_MIN_SOURCE_SDK

    # ABORT() sets this; see scripts/utils/module_utils.sh
    MODULE_ABORTED=0

    if [ ! -d "$MODPATH" ]; then
        LOGE "Folder not found: ${MODPATH//$SRC_DIR\//}"
        return 1
    fi

    if [ -d "$MODPATH/$TARGET_OS_SINGLE_SYSTEM_IMAGE" ]; then
        MODPATH="$MODPATH/$TARGET_OS_SINGLE_SYSTEM_IMAGE"
    fi

    if [ ! -f "$MODPATH/module.prop" ]; then
        LOGE "File not found: ${MODPATH//$SRC_DIR\//}/module.prop"
        return 1
    elif [ -f "$MODPATH/disable" ]; then
        return 0
    else
        MODNAME="$(grep "^name" "$MODPATH/module.prop" | sed "s/name=//")"
        MODAUTH="$(grep "^author" "$MODPATH/module.prop" | sed "s/author=//" | sed "s/, /, @/g")"
    fi

    LOG_STEP_IN "- Processing \"$MODNAME\" by @$MODAUTH"

    MOD_MIN_SOURCE_SDK="$(sed -n 's/^min_source_sdk=//p' "$MODPATH/module.prop")"
    if [ "$MOD_MIN_SOURCE_SDK" ]; then
        if [[ ! "$MOD_MIN_SOURCE_SDK" =~ ^[0-9]+$ ]] || [[ ! "$SOURCE_PLATFORM_SDK_VERSION" =~ ^[0-9]+$ ]]; then
            LOGE "Invalid min_source_sdk metadata in ${MODPATH//$SRC_DIR\//}/module.prop"
            LOG_STEP_OUT
            return 1
        fi
        if [ "$SOURCE_PLATFORM_SDK_VERSION" -lt "$MOD_MIN_SOURCE_SDK" ]; then
            LOG "- Skipping this module; it requires source SDK $MOD_MIN_SOURCE_SDK or newer"
            LOG_STEP_OUT
            return 0
        fi
    fi

    if ! grep -q "^SKIPUNZIP=1$" "$MODPATH/customize.sh" 2> /dev/null; then
        if [ -d "$MODPATH/odm" ]; then
            ADD_TO_WORK_DIR "$MODPATH" "odm" "." 0 0 755 "u:object_r:vendor_file:s0"
        fi
        if [ -d "$MODPATH/product" ]; then
            ADD_TO_WORK_DIR "$MODPATH" "product" "." 0 0 755 "u:object_r:system_file:s0"
        fi
        if [ -d "$MODPATH/system" ]; then
            ADD_TO_WORK_DIR "$MODPATH" "system" "." 0 0 755 "u:object_r:system_file:s0"
        fi
        if [ -d "$MODPATH/system_ext" ]; then
            ADD_TO_WORK_DIR "$MODPATH" "system_ext" "." 0 0 755 "u:object_r:system_file:s0"
        fi
        if [ -d "$MODPATH/vendor" ]; then
            ADD_TO_WORK_DIR "$MODPATH" "vendor" "." 0 2000 755 "u:object_r:vendor_file:s0"
        fi
    fi

    READ_AND_APPLY_PROPS "$MODPATH" || return 1

    if [ -f "$MODPATH/customize.sh" ]; then
        . "$MODPATH/customize.sh" || return 1
    fi

    # A customize.sh step that failed with "|| ABORT ..." keeps going when errexit is off; the module must
    # still count as failed (and its later smali patch steps must not run).
    if [ "$MODULE_ABORTED" = 1 ]; then
        LOGE "${MODPATH//$SRC_DIR\//}: aborted, the rest of the module was skipped"
        return 1
    fi

    if [ -d "$MODPATH/smali" ]; then
        while IFS= read -r f; do
            APPLY_SMALI_PATCHES "$MODPATH/smali" "$f" || return 1
        done < <(find "$MODPATH/smali" -type d \( -name "*.apk" -o -name "*.jar" \) | sed "s|$MODPATH/smali/||")
    fi

    LOG_STEP_OUT

    return 0
}

APPLY_SMALI_PATCHES()
{
    local PATCHES_PATH="$1"
    local TARGET="$2"

    local PARTITION
    PARTITION="$(cut -d "/" -f 1 -s <<< "$TARGET")"

    if ! IS_VALID_PARTITION_NAME "$PARTITION"; then
        LOGE "\"$PARTITION\" is not a valid partition name"
        return 1
    fi

    while IFS= read -r p; do
        local FILE="$TARGET"
        if [[ "$PARTITION" != "system" ]]; then
            FILE="$(cut -d "/" -f 2- -s <<< "$FILE")"
        fi

        APPLY_PATCH "$PARTITION" "$FILE" "$p"
    done < <(find "$PATCHES_PATH/$TARGET" -type f -name "*.patch" | sort -n)

    return 0
}

READ_AND_APPLY_PROPS()
{
    local MODPATH="$1"
    local PARTITION

    while IFS= read -r f; do
        PARTITION=$(basename "$f" | sed "s/.prop//")
        IS_VALID_PARTITION_NAME "$PARTITION" || continue

        while read -r l; do
            if [[ "$l" == "#"* ]] || [ ! "$l" ]; then
                continue
            fi

            if grep -q -F "=" <<< "$l"; then
                if [ ! "$(cut -d "=" -f 2- -s <<< "$l")" ]; then
                    SET_PROP "$PARTITION" "$(cut -d "=" -f 1 -s <<< "$l")" --delete
                else
                    SET_PROP "$PARTITION" "$(cut -d "=" -f 1 -s <<< "$l")" "$(cut -d "=" -f 2- -s <<< "$l")"
                fi
            else
                LOGE "Malformed string in $f: \"$l\""
                return 1
            fi
        done < "$f"
    done < <(find "$MODPATH" -maxdepth 1 -type f -name "*.prop")

    return 0
}
#]

CONTINUE_ON_ERROR=false
if [ "$1" == "--continue-on-error" ]; then
    # Diagnostic mode: a failing module must not stop the run, so one pass reports every failure instead
    # of only the first one. The release build never uses it.
    CONTINUE_ON_ERROR=true
    shift
fi

if [ "$#" != "1" ]; then
    echo "Usage: apply_modules [--continue-on-error] <folder>" >&2
    exit 1
elif [ ! -d "$1" ]; then
    LOGE "Folder not found: ${1//$SRC_DIR\//}"
    exit 1
fi

DRY_RUN_REPORT="${DRY_RUN_REPORT:-$OUT_DIR/dry-run-failures.txt}"
if $CONTINUE_ON_ERROR; then
    printf '== %s\n' "${1//$SRC_DIR\//}" | tee -a "$DRY_RUN_REPORT"
fi

while IFS= read -r f; do
    if $CONTINUE_ON_ERROR; then
        # The module runs in a subshell with errexit disabled, so ABORT and "|| exit 1" end only this
        # module. Whatever the module already applied stays in the work dir, as in a normal build. Its
        # output goes to the report as well, because the run log is truncated for long runs.
        MODULE_LOG="$OUT_DIR/.dry-run-module.log"
        : > "$MODULE_LOG"
        if ( set +e; APPLY_MODULE "$f" ) > "$MODULE_LOG" 2>&1; then
            MODULE_VERDICT="PASS"
        else
            MODULE_VERDICT="FAIL"
        fi
        cat "$MODULE_LOG"
        {
            printf '%s %s\n' "$MODULE_VERDICT" "${f//$SRC_DIR\//}"
            cat "$MODULE_LOG"
            printf '\n'
        } >> "$DRY_RUN_REPORT"
        rm -f "$MODULE_LOG"
    else
        APPLY_MODULE "$f"
    fi
done < <(find "$1" -mindepth 1 -maxdepth 1 -type d | LC_ALL=C sort)

exit 0
