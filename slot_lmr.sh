#!/usr/bin/env bash
#
# Script to run pcilmr (PCIe lane margining) tests on all NVMe drive slots
#
# Joshua Boudreau 2026 <jboudreau@45drives.com>

shopt -s failglob
set -euo pipefail

run_tests() (
    shopt -s failglob
    set -euo pipefail

    if ! command -v pcilmr >/dev/null 2>&1; then
        echo 'pcilmr command is missing. Try installing pciutils package.'
        echo 'Note: on Rocky 9, pciutils >= 3.11 must be installed'
        echo 'from source: https://github.com/pciutils/pciutils'
        exit 1
    fi

    OUTDIR="./slot_lmr_result_$(date +'%F_%H-%M-%S')"

    SLOTS=()
    PCIADDRS=()

    for dev in $(echo /dev/disk/by-vdev/* | sort --version-sort); do
        if [[ "$dev" =~ ^/dev/disk/by-vdev/[0-9]+-[0-9]+$ ]]; then
            slotname=$(basename "$dev")
            devname=$(basename "$(realpath "$dev")")
            if [[ ! "$devname" =~ ^nvme ]]; then
                echo "$slotname: not an nvme device" >&2
                continue
            fi
            syspath=$(realpath /sys/class/block/"$devname")
            pcipath=$syspath
            while [[ "$pcipath" != "/" && ! "$pcipath" =~ /[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9]$ ]]; do
                pcipath=$(dirname "$pcipath")
            done
            if [[ ! "$pcipath" =~ /[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9]$ ]]; then
                echo "$slotname: could not find pcie address" >&2
                continue
            fi
            pciaddr=$(basename "$pcipath")

            # set device to state D0
            setpci -s "$pciaddr" CAP_PM+4.b=00

            SLOTS+=( "$slotname" )
            PCIADDRS+=( "$pciaddr" )
        fi
    done

    if [[ "${#SLOTS[@]}" -eq 0 ]]; then
        echo "No NVMe drives found in aliased slots!" >&2
        exit 1
    fi

    mkdir -p "$OUTDIR"

    JOBS=()
    trap 'if ((${#JOBS[@]})); then kill "${JOBS[@]}" 2>/dev/null || true; fi' EXIT

    for i in "${!SLOTS[@]}"; do
        slot="${SLOTS[$i]}"
        pciaddr="${PCIADDRS[$i]}"
        mkdir "$OUTDIR/$slot"
        pcilmr -o "$OUTDIR/$slot" "$pciaddr" > "$OUTDIR/$slot/output" 2>&1 &
        JOBS+=( $! )
    done


    print_result() {
        local i=$1
        local slot="${SLOTS[$i]}"
        local pciaddr="${PCIADDRS[$i]}"
        local ds_rx_csv
        local us_rx_csv
        local awk_script
        if grep -q "Couldn't run test" "$OUTDIR/$slot/output"; then
            echo -e "$slot, , , ,margining not supported"
            return
        fi

        # echo -e "Slot,ETA,Port,Lane,Status,Eye Width,Min EW,Rec EW,Eye Height,Min EH,Rec EH"
        # shellcheck disable=SC2016
        awk_script='
        BEGIN {
            OFS = ","
        }
        /^[0-9]+/{
            print slot, "Done", port, $1, $8, $4 " ps", $2 " ps", $3 " ps", $7 " mV", $5 " mV", $6 " mV"
        }'

        if ! ds_rx_csv=$(compgen -G "$OUTDIR/$slot/*$(echo "$pciaddr" | tr ':' '.')*.csv"); then
            printf '%s,Done,,,Missing downstream CSV\n' "$slot"
        else
            awk -F, -v slot="$slot" -v port="Downstream RX" "$awk_script" < "$ds_rx_csv"
        fi
        if ! us_rx_csv=$(compgen -G "$OUTDIR/$slot/*_RxA_*.csv"); then
            printf '%s,Done,,,Missing upstream CSV\n' "$slot"
        else
            awk -F, -v slot="$slot" -v port="Upstream RX" "$awk_script" < "$us_rx_csv"
        fi
    }

    tput civis # hide cursor
    trap 'tput cnorm' EXIT # restore cursor at exit

    still_running=true
    while $still_running; do
        still_running=false
        output=$(echo -e "Slot,ETA,Port,Lane,Status,Eye Width,Min EW,Rec EW,Eye Height,Min EH,Rec EH"; printf x); output=${output%x}
        for i in "${!SLOTS[@]}"; do
            slot="${SLOTS[$i]}"
            if ps -p "${JOBS[$i]}" >/dev/null 2>&1; then
                still_running=true
                eta=$(grep 'Total ETA' "$OUTDIR/$slot/output" | tail -n 1 | awk '{$NF=$NF; print $(NF-1) " " $NF}' || echo "?")
                output+=$(echo -e "$slot,$eta"; printf x); output=${output%x}
            else
                # test finished
                output+=$(print_result "$i"; printf x); output=${output%x}
            fi
        done
        tput rc # restore cursor
        tput sc # save cursor
        tput ed # clear display from cursor down
        column -t -s, <<<"$output" | tee "$OUTDIR/result.txt"
        echo "$output" > "$OUTDIR/result.csv"
    done

    echo | tee --append "$OUTDIR/result.txt"
    lane_count=$(grep -c 'Fail\|Pass\|Perfect' "$OUTDIR/result.csv")
    fail_count=$(grep -c 'Fail' "$OUTDIR/result.csv")
    echo "$fail_count/$lane_count lanes failed" | tee --append "$OUTDIR/result.txt"

    summary=$(awk -F, '
    BEGIN {
        OFS=","
        nslots=0
        nports=0
        nlanes=0
    }
    (NR == 1) {
        next
    }
    /margining not supported/ {next}
    /^[0-9]/{
        slot=$1
        if (!seen[slot]++) {
            slots[++nslots] = slot
        }
        port=$3
        if (!seen[port]++) {
            ports[++nports] = port
        }
        lane=$4
        if (!seen[lane]++) {
            lanes[++nlanes] = lane
        }
        status=$5
        a[slot,port,lane] = status
    }
    END {
        $0 = ""
        $1 = "Slot"
        # print "n ports " length(ports)
        # print "n lanes " length(lanes)
        field=2
        for (i = 1; i <= nports; i++) {
            # print "port " port
            for (j = 1; j <= nlanes; j++) {
                # print "lane " lane
                $(field++) = ports[i] " [" lanes[j] "]"
            }
        }
        print

        for (i = 1; i <= nslots; i++) {
            $0 = ""
            $1 = slots[i]
            field=2
            for (j = 1; j <= nports; j++) {
                # print "port " port
                for (k = 1; k <= nlanes; k++) {
                    # print "lane " lane
                    $(field++) = a[slots[i],ports[j],lanes[k]]
                }
            }
            print
        }
    }
    ' < "$OUTDIR/result.csv")

    echo | tee --append "$OUTDIR/result.txt"
    column -ts, <<<"$summary" | tee --append "$OUTDIR/result.txt"
    echo "$summary" > "$OUTDIR/summary.csv"

    echo
    echo "Results saved to $OUTDIR"
)

compare() (
    shopt -s failglob
    set -euo pipefail

    usage() {
        echo "usage: $0 SLOT_LMR_RESULT SLOT_LMR_RESULT"
        echo
        echo "  SLOT_LMR_RESULT - slot_lmr result output directory"
    }

    if [[ $# != 2 ]]; then
        usage >&2
        exit 2
    fi

    A=$1
    B=$2

    COMBINED=$(paste -d, "$A/result.csv" "$B/result.csv")

    awk -F, '
    BEGIN {
        OFS = ","
        count=0
        ewasum=0
        ewbsum=0
        ehasum=0
        ehbsum=0
    }
    (NR == 1) { print $1, $3, $4, $5 " A", "-> B", $6 " A", "-> B", "Change", $9 " A", "-> B", "Change" }
    /margining not supported/ {next}
    /^[0-9]+/ {
        count++
        ewa=$6
        ewb=$(6 + NF/2)
        ewc=sprintf("%+.2f%%", ((ewb - ewa) / ewa) * 100)
        eha=$9
        ehb=$(9 + NF/2)
        ehc=sprintf("%+.2f%%", ((ehb - eha) / eha) * 100)
        ewasum += ewa
        ewbsum += ewb
        ehasum += eha
        ehbsum += ehb
        print $1, $3, $4, $5, "-> " $(5 + NF/2), ewa, "-> " ewb, ewc, eha, "-> " ehb, ehc
    }
    END {
        ewaavg=ewasum/count
        ewbavg=ewbsum/count
        ewcavg=sprintf("%+.2f%%", ((ewbavg - ewaavg) / ewaavg) * 100)
        ehaavg=ehasum/count
        ehbavg=ehbsum/count
        ehcavg=sprintf("%+.2f%%", ((ehbavg - ehaavg) / ehaavg) * 100)
        print "Avg", "", "", "", "", ewaavg, "-> " ewbavg, ewcavg, ehaavg, "-> " ehbavg, ehcavg
    }
    ' <<<"$COMBINED" | column -t -s,
)

usage() {
    printf 'Usage: %s [ -h ] [ compare A B ]\n' "$0"
    echo
    echo 'By default, run pcilmr tests on all drive slots. Compare results with'
    echo 'compare command.'
    echo
    echo 'Options:'
    echo '  -h       - Print this message'
    echo 'Commands:'
    echo '  compare  - compare two results from previous runs'
}

while getopts 'h' opt; do
    case $opt in
    h)
        usage
        exit 0
        ;;
    *)
        usage >&2 # print to stderr
        exit 2 # exit with usage error (2)
        ;;
    esac
done
shift $((OPTIND - 1)) # after this line, $@ will contain remaining non-option arguments

if [[ $# -gt 0 && "$1" == "compare" ]]; then
    shift
    compare "$@"
else
    run_tests "$@"
fi
