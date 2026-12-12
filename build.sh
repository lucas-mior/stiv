#!/bin/sh -e

# shellcheck disable=SC2086

dir=$(dirname "$(readlink -f "$0")")
cd "$dir" || exit

# shellcheck source=./cbase/common.sh
. "./cbase/common.sh"

script=$(basename "$0")
common_build_parse_args "$@"

case "$mode" in
build|check|debug|debug-fast|fast_feedback|install|perf|test|uninstall)
    ;;
*)
    common_build_unknown_mode
    ;;
esac

common_build_print_invocation "$script"

if [ "$mode" = perf ]; then
    if [ "$(uname -s)" != Linux ]; then
        error "perf mode requires Linux.\n"
        exit 1
    fi
    if ! common_command_exists perf; then
        error "perf is required for perf mode.\n"
        exit 1
    fi
    case "$target" in
    fifo_write_nonblock|stiv_clear|stiv_draw)
        perf_exe="bin/$target"
        ;;
    *)
        error "perf mode requires fifo_write_nonblock, stiv_clear, or stiv_draw as target.\n"
        exit 1
        ;;
    esac
fi

PREFIX="${PREFIX:-/usr/local}"
DESTDIR="${DESTDIR:-/}"

main1="fifo_write_nonblock.c"
main2="stiv_clear.c"
main3="stiv_draw.c"
common="stiv_fifo.c"
program1="fifo_write_nonblock"
program2="stiv_clear"
program3="stiv_draw"
mkdir -p bin

CC=$(common_get_compiler "$mode")

CPPFLAGS="$CPPFLAGS -Icbase"

CFLAGS="$CFLAGS -std=c11"
CFLAGS="$CFLAGS -Wfatal-errors"

PKG_CONFIG="${PKG_CONFIG:-pkg-config}"
build_deps="imlib2 libmagic libexif"

case "$mode" in
build|check|debug|debug-fast|fast_feedback|perf|test)
    CPPFLAGS="$CPPFLAGS $($PKG_CONFIG --cflags $build_deps)"
    LDFLAGS="$LDFLAGS -lm $($PKG_CONFIG --libs $build_deps)"
    ;;
install|uninstall)
    ;;
esac

case "$mode" in
debug)
    CFLAGS="$CFLAGS -g3 -Og"
    CPPFLAGS="$CPPFLAGS -DDEBUGGING=1"
    ;;
debug-fast)
    CFLAGS="$CFLAGS -g2 -O2 -flto -march=native -ftree-vectorize"
    CFLAGS="$CFLAGS -fsanitize-trap=undefined"
    CPPFLAGS="$CPPFLAGS -DDEBUGGING=1"
    ;;
build|perf)
    CFLAGS="$CFLAGS -O2 -flto -march=native -ftree-vectorize"
    if [ "$mode" = perf ]; then
        CFLAGS="$CFLAGS -fno-omit-frame-pointer -g"
    fi
    ;;
fast_feedback)
    ;;
test|install|uninstall)
    ;;
build|check|debug|debug-fast|fast_feedback|install|perf|test|uninstall)
    ;;
*)
    common_build_unknown_mode
    ;;
esac

case "$mode" in
test)
    TEST_EXCLUDE_PATTERN='(^|/)cbase/' common_test "$target"
    exit
    ;;
uninstall)
    trace_on
    rm -f "${DESTDIR}${PREFIX}/bin/${program1}"
    rm -f "${DESTDIR}${PREFIX}/bin/${program2}"
    rm -f "${DESTDIR}${PREFIX}/bin/${program3}"
    trace_off
    ;;
install)
    if [ ! -f "bin/$program1" ] || [ ! -f "bin/$program2" ] || [ ! -f "bin/$program3" ]; then
        "$0" build
    fi
    trace_on
    install -Dm755 "bin/${program1}" "${DESTDIR}${PREFIX}/bin/${program1}"
    install -Dm755 "bin/${program2}" "${DESTDIR}${PREFIX}/bin/${program2}"
    install -Dm755 "bin/${program3}" "${DESTDIR}${PREFIX}/bin/${program3}"
    trace_off
    ;;
check)
    (
        common_build_run_analyzers build
    )
    echo "static analysis finished."
    exit
    ;;
build|debug|debug-fast|fast_feedback|perf)
    common_build_tags
    trace_on
    $CC $CPPFLAGS $CFLAGS -o "bin/${program1}" "$main1" $LDFLAGS
    $CC $CPPFLAGS $CFLAGS -o "bin/${program2}" "$main2" "$common" $LDFLAGS
    $CC $CPPFLAGS $CFLAGS -o "bin/${program3}" "$main3" "$common" $LDFLAGS
    trace_off
    ;;
esac

if [ "$mode" = perf ]; then
    perf_base=${perf_exe##*/}
    shift 2
    perf_out=${PERF_OUT:-${perf_base}.perf}
    perf_flags=${PERF_FLAGS:--F 999 -e cycles:u --call-graph fp}
    perf_stat_flags=${PERF_STAT_FLAGS:--r 2 -d -d}
    mkdir -p "$(dirname "$perf_out")"
    rm -f "$perf_out.data" "$perf_out.flat.txt" \
        "$perf_out.inclusive.txt" "$perf_out.callgraph.txt"

    trace_on
    perf record $perf_flags -o "$perf_out.data" \
        -- "$perf_exe" $PERF_ARGS "$@"
    perf report --stdio -i "$perf_out.data" --no-children \
        --sort=dso,symbol --percent-limit=0.1 -g none \
        > "$perf_out.flat.txt"
    perf report --stdio -i "$perf_out.data" --children \
        --sort=dso,symbol --percent-limit=0.5 -g none \
        > "$perf_out.inclusive.txt"
    perf report --stdio -i "$perf_out.data" --children \
        --percent-limit=1 -g graph,0.5,caller \
        > "$perf_out.callgraph.txt"
    trace_off
    printf '%s\n' "$perf_out.data" "$perf_out.flat.txt" \
        "$perf_out.inclusive.txt" "$perf_out.callgraph.txt"
    symbols=$(awk -v dso="$perf_base" '
        $1 ~ /^[0-9]+(\.[0-9]+)?%$/ && $2 == dso && \
                $3 == "[.]" && \
                $4 ~ /^[[:alpha:]_][[:alnum:]_.]*$/ {
            print $4
            if (++count == 10) exit
        }
    ' "$perf_out.flat.txt")
    for symbol in $symbols; do
        annotation="$perf_out.$symbol.annotate.txt"
        perf annotate --stdio --source -i "$perf_out.data" \
            "$symbol" > "$annotation"
        printf '%s\n' "$annotation"
    done

    if [ "${PERF_STAT:-1}" != 0 ]; then
        rm -f "$perf_out.stat.txt"
        trace_on
        perf stat $perf_stat_flags -o "$perf_out.stat.txt" \
            -- "$perf_exe" $PERF_ARGS "$@"
        trace_off
        echo "$perf_out.stat.txt"
    fi
fi
