#!/bin/sh

winmac_arm64_runtime_wine() {
    runtime="${WINMAC_WINE_ARM64_RUNTIME:-}"
    if [ -z "$runtime" ]; then
        echo "WINMAC_WINE_ARM64_RUNTIME must name an ARM64 Wine executable or app bundle" >&2
        return 1
    fi

    case "$runtime" in
        *.app)
            for candidate in \
                "$runtime/Contents/bin/wine" \
                "$runtime/Contents/MacOS/wine" \
                "$runtime/Contents/Resources/wine/bin/wine" \
                "$runtime/Contents/SharedSupport/wine/bin/wine"; do
                if [ -x "$candidate" ]; then
                    printf '%s\n' "$candidate"
                    return 0
                fi
            done
            echo "no executable Wine found in $runtime; set WINMAC_WINE_ARM64_RUNTIME to its Wine executable" >&2
            return 1
            ;;
        *)
            if [ -x "$runtime" ]; then
                printf '%s\n' "$runtime"
                return 0
            fi
            echo "Wine executable not found or not executable: $runtime" >&2
            return 1
            ;;
    esac
}
