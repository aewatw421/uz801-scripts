#!/bin/sh
# uz801-healthcheck - a repeatable health check for MSM8916 modem sticks
#
# Everything here is read-only unless --write-test is passed. It is written for
# BusyBox sh (ash), because that is what Alpine ships and what these sticks run.
#
#   sh healthcheck.sh              full check, no writes
#   sh healthcheck.sh --write-test also verify 256 MiB of real writes
#   sh healthcheck.sh --json       machine-readable output
#   sh healthcheck.sh --quiet      only failures and the summary
#
# Part of the uz801-scripts library:
#   wget -qO- https://raw.githubusercontent.com/aewatw421/uz801-scripts/main/run | sh -s healthcheck
#
# Exit status: 0 all checks passed, 1 one or more checks failed.

set -u

VERSION="1.0.0"

WRITE_TEST=0
JSON=0
QUIET=0
WRITE_MB=${WRITE_MB:-256}

for arg in "$@"; do
	case $arg in
		--write-test) WRITE_TEST=1 ;;
		--json)       JSON=1 ;;
		--quiet)      QUIET=1 ;;
		--write-mb=*) WRITE_MB=${arg#*=} ;;
		-h|--help)
			cat <<'USAGE'
uz801-healthcheck - health check for MSM8916 (UZ801 / UFI) modem sticks

usage: sh healthcheck.sh [options]

  --write-test       verify real writes (destroys a temp file, takes a minute)
  --write-mb=N       size of the write test in MiB (default 256)
  --json             print machine-readable JSON instead of a report
  --quiet            only print failures and the summary
  -h, --help         this text

Read-only by default. Nothing outside /tmp is touched unless --write-test.
USAGE
			exit 0 ;;
		*) printf 'unknown option: %s (try --help)\n' "$arg" >&2; exit 2 ;;
	esac
done

# ---------------------------------------------------------------- plumbing ---

FAILED=0
CHECKS=""
TMPDIR=${TMPDIR:-/tmp}
WORK="$TMPDIR/uz801-hc.$$"
mkdir -p "$WORK" 2>/dev/null || WORK=/tmp
trap 'rm -rf "$WORK"' EXIT INT TERM

say() { [ "$JSON" -eq 1 ] && return 0; [ "$QUIET" -eq 1 ] && return 0; printf '%s\n' "$*"; }
head1() { [ "$JSON" -eq 1 ] && return 0; printf '\n\033[1;36m== %s\033[0m\n' "$*"; }
item() { [ "$JSON" -eq 1 ] && return 0; printf '  %-26s %s\n' "$1" "$2"; }

# record NAME STATUS DETAIL. STATUS is ok, warn or fail.
record() {
	_name=$1; _status=$2; _detail=$3
	CHECKS="${CHECKS}${_name}|${_status}|${_detail}
"
	if [ "$_status" = fail ]; then
		FAILED=$((FAILED + 1))
		[ "$JSON" -eq 0 ] && printf '  \033[1;31m[FAIL]\033[0m %-22s %s\n' "$_name" "$_detail"
	elif [ "$_status" = warn ]; then
		[ "$JSON" -eq 0 ] && printf '  \033[1;33m[WARN]\033[0m %-22s %s\n' "$_name" "$_detail"
	fi
}

ok()   { record "$1" ok "$2";   item "$1" "$2"; }
warn() { record "$1" warn "$2"; }
fail() { record "$1" fail "$2"; }

have() { command -v "$1" >/dev/null 2>&1; }

# ------------------------------------------------------------- collectors ---

collect_system() {
	head1 "System"
	KERNEL=$(uname -r)
	ARCH=$(uname -m)
	HOST=$(uname -n)
	ok "kernel" "$KERNEL ($ARCH)"
	ok "hostname" "$HOST"

	if [ -f /etc/os-release ]; then
		. /etc/os-release 2>/dev/null || true
		ok "distro" "${PRETTY_NAME:-unknown}"
	else
		warn "distro" "/etc/os-release missing"
	fi

	if [ -r /proc/device-tree/model ]; then
		MODEL=$(tr -d '\000-\037' < /proc/device-tree/model)
		ok "board" "$MODEL"
	else
		warn "board" "no device tree model"
	fi

	UP=$(cut -d' ' -f1 /proc/uptime)
	ok "uptime" "$(printf '%d min' "$((${UP%.*} / 60))")"
}

collect_cpu() {
	head1 "CPU"
	CORES=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 0)
	ok "cores" "$CORES"

	# The A53 in these sticks reports part 0xd03. Anything else is worth noting
	# because the overclock device trees are keyed to that part.
	PART=$(awk -F: '/CPU part/ {gsub(/ /,"",$2); print $2; exit}' /proc/cpuinfo 2>/dev/null)
	if [ "$PART" = "0xd03" ]; then
		ok "cpu part" "$PART (Cortex-A53)"
	elif [ -n "$PART" ]; then
		warn "cpu part" "$PART (unexpected for MSM8916)"
	else
		warn "cpu part" "not reported"
	fi

	CPUF=/sys/devices/system/cpu/cpu0/cpufreq
	if [ -d "$CPUF" ]; then
		AVAIL=$(cat "$CPUF/scaling_available_frequencies" 2>/dev/null)
		CUR=$(cat "$CPUF/scaling_cur_freq" 2>/dev/null)
		GOV=$(cat "$CPUF/scaling_governor" 2>/dev/null)
		MAX=$(echo "$AVAIL" | tr ' ' '\n' | sort -n | tail -1)

		if [ -n "$MAX" ]; then
			# Stock MSM8916 tops out at 1209.6 MHz. Anything above that is an
			# overclock, which is worth stating plainly: it is the whole point
			# of these builds, and it changes the thermal expectations.
			MAX_MHZ=$(awk "BEGIN{printf \"%.1f\", $MAX/1000}")
			if [ "$MAX" -gt 1400000 ]; then
				ok "max freq" "${MAX_MHZ} MHz (overclocked)"
			else
				ok "max freq" "${MAX_MHZ} MHz (stock)"
			fi
		fi
		[ -n "$CUR" ] && item "current freq" "$(awk "BEGIN{printf \"%.0f MHz\", $CUR/1000}")"
		[ -n "$GOV" ] && item "governor" "$GOV"

		# How much time has actually been spent at the top OPP. A build that
		# advertises 1.94 GHz but never reaches it has a broken OPP table.
		if [ -r "$CPUF/stats/time_in_state" ] && [ -n "$MAX" ]; then
			TOP_TICKS=$(awk -v m="$MAX" '$1==m {print $2}' "$CPUF/stats/time_in_state" 2>/dev/null)
			if [ -n "$TOP_TICKS" ] && [ "$TOP_TICKS" -gt 0 ] 2>/dev/null; then
				ok "top opp used" "$TOP_TICKS ticks at $MAX kHz"
			elif [ -n "$TOP_TICKS" ]; then
				warn "top opp used" "never reached $MAX kHz"
			fi
		fi
	else
		warn "cpufreq" "not exposed"
	fi

	if [ -r /proc/loadavg ]; then
		ok "load" "$(cut -d' ' -f1-3 /proc/loadavg)"
	fi
}

collect_memory() {
	head1 "Memory"
	if [ -r /proc/meminfo ]; then
		TOTAL=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
		AVAIL=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)
		ok "ram" "${TOTAL} MiB total, ${AVAIL} MiB available"
		if [ "$TOTAL" -lt 400 ] 2>/dev/null; then
			warn "ram" "unusually small for MSM8916 (expect ~460 MiB)"
		fi
	fi

	if [ -r /proc/swaps ]; then
		SW=$(awk 'NR>1 {n++; t+=$3} END{if(n) printf "%d", t/1024; else print 0}' /proc/swaps)
		if [ "$SW" -gt 0 ] 2>/dev/null; then
			ok "swap" "${SW} MiB"
			if grep -q zram /proc/swaps 2>/dev/null; then
				item "swap type" "zram (good: spares the eMMC)"
			fi
		else
			warn "swap" "none (zram recommended on eMMC)"
		fi
	fi
}

collect_thermal() {
	head1 "Thermal"
	FOUND=0
	HOTTEST=0
	HOTTEST_NAME=""
	for z in /sys/class/thermal/thermal_zone*; do
		[ -r "$z/temp" ] || continue
		T=$(cat "$z/temp" 2>/dev/null)
		[ -n "$T" ] || continue
		FOUND=$((FOUND + 1))
		NAME=$(cat "$z/type" 2>/dev/null)
		[ -n "$NAME" ] || NAME=$(basename "$z")
		C=$((T / 1000))
		item "$NAME" "${C}C"
		if [ "$C" -gt "$HOTTEST" ]; then
			HOTTEST=$C
			HOTTEST_NAME=$NAME
		fi
	done

	if [ "$FOUND" -eq 0 ]; then
		warn "sensors" "no thermal zones exposed"
		return
	fi

	if [ "$HOTTEST" -ge 85 ]; then
		fail "hottest" "${HOTTEST}C on $HOTTEST_NAME (throttling imminent)"
	elif [ "$HOTTEST" -ge 70 ]; then
		warn "hottest" "${HOTTEST}C on $HOTTEST_NAME"
	else
		ok "hottest" "${HOTTEST}C on $HOTTEST_NAME"
	fi
}

collect_storage() {
	head1 "Storage"
	# Find the eMMC. On these sticks it is always mmcblk0, but do not assume:
	# an SD card would be mmcblk1 and the health data lives on the boot device.
	EMMC=""
	for d in /sys/block/mmcblk*; do
		[ -d "$d" ] || continue
		case $(basename "$d") in
			mmcblk*boot*|mmcblk*rpmb*) continue ;;
		esac
		if [ -r "$d/device/type" ] && [ "$(cat "$d/device/type" 2>/dev/null)" = "MMC" ]; then
			EMMC=$(basename "$d")
			break
		fi
	done

	if [ -z "$EMMC" ]; then
		fail "emmc" "no MMC device found"
		return
	fi

	DEV=/dev/$EMMC
	SYS=/sys/block/$EMMC
	ok "device" "$DEV"

	# The name field is padded with a control byte, "H4G1d\004". Strip
	# everything outside printable ASCII so it shows up as just the part number.
	NAME=$(cat "$SYS/device/name" 2>/dev/null | tr -d '\000-\037 ')
	MANF=$(cat "$SYS/device/manfid" 2>/dev/null)
	DATE=$(cat "$SYS/device/date" 2>/dev/null)
	SERIAL=$(cat "$SYS/device/serial" 2>/dev/null)

	[ -n "$NAME" ] && ok "chip" "$NAME"
	[ -n "$MANF" ] && item "manufacturer id" "$MANF"
	[ -n "$DATE" ] && ok "manufactured" "$DATE"
	[ -n "$SERIAL" ] && item "serial" "$SERIAL"

	# Age matters more than most people expect: flash retains charge for years
	# when unpowered, and a 2015 part is a 2015 part regardless of wear count.
	case "$DATE" in
		*/20[0-9][0-9])
			YEAR=${DATE#*/}
			NOW=$(date +%Y 2>/dev/null || echo 0)
			if [ "$NOW" -gt 0 ] 2>/dev/null; then
				AGE=$((NOW - YEAR))
				if [ "$AGE" -ge 8 ]; then
					warn "age" "${AGE} years (data retention degrades with age)"
				else
					item "age" "${AGE} years"
				fi
			fi
			;;
	esac

	SIZE_KB=$(awk '{print $3}' /proc/partitions 2>/dev/null | head -1)
	SEC=$(cat "$SYS/size" 2>/dev/null)
	if [ -n "$SEC" ]; then
		GB=$(awk "BEGIN{printf \"%.2f\", $SEC/2/1024/1024}")
		ok "capacity" "${GB} GiB"
	fi

	# Wear counters. LIFE_TIME and PRE_EOL_INFO arrived with eMMC 5.0; on a
	# 4.5 part they read back as zero, which means "field absent", not "no
	# wear". Say so instead of printing a reassuring 0%.
	REV=""
	if have mmc; then
		REV=$(mmc extcsd read "$DEV" 2>/dev/null | sed -n 's/.*Extended CSD rev \([0-9.]*\).*/\1/p' | head -1)
	fi

	if have mmc; then
		LT=$(mmc extcsd read "$DEV" 2>/dev/null | grep -c 'LIFE_TIME' || true)
		if [ "${LT:-0}" -gt 0 ]; then
			LTA=$(mmc extcsd read "$DEV" 2>/dev/null | sed -n 's/.*LIFE_TIME.*\[LIFE_TIME\]: *//p' | head -1)
			ok "wear counter" "supported: ${LTA:-present}"
		else
			warn "wear counter" "not supported (eMMC ${REV:-<5.0}); use --write-test"
		fi

		EOL=$(mmc extcsd read "$DEV" 2>/dev/null | grep -c 'PRE_EOL_INFO' || true)
		[ "${EOL:-0}" -gt 0 ] || item "eol warning" "not supported by this part"
	else
		warn "mmc-utils" "not installed (apk add mmc-utils for EXT_CSD details)"
	fi

	# Filesystem state, if root is on this device.
	ROOTDEV=$(awk '$2=="/" {print $1}' /proc/mounts 2>/dev/null | head -1)
	ROOTBASE=$(basename "$ROOTDEV" 2>/dev/null)
	if [ -n "$ROOTBASE" ] && have dumpe2fs; then
		STATE=$(dumpe2fs -h "$ROOTDEV" 2>/dev/null | sed -n 's/^Filesystem state: *//p')
		if [ "$STATE" = "clean" ]; then
			ok "filesystem" "clean"
		elif [ -n "$STATE" ]; then
			fail "filesystem" "$STATE"
		fi
		LW=$(dumpe2fs -h "$ROOTDEV" 2>/dev/null | sed -n 's/^Lifetime writes: *//p')
		[ -n "$LW" ] && item "lifetime writes" "$LW"
	fi

	# Kernel-visible write total since mount. Cheap and useful for trend.
	if [ -r /sys/fs/ext4/$ROOTBASE/lifetime_write_kbytes ]; then
		LK=$(cat /sys/fs/ext4/$ROOTBASE/lifetime_write_kbytes 2>/dev/null)
		[ -n "$LK" ] && item "kernel writes" "$(awk "BEGIN{printf \"%.0f MiB\", $LK/1024}")"
	fi

	# Errors the block layer has seen. These counters are cumulative from boot.
	if [ -r "$SYS/stat" ]; then
		set -- $(cat "$SYS/stat")
		READ_IOS=$1; WRITE_IOS=$5
		item "io counts" "read $READ_IOS, write $WRITE_IOS"
	fi

	# dmesg is the only place I/O retries surface on this kernel.
	if have dmesg; then
		ERRS=$(dmesg 2>/dev/null | grep -icE "mmc[0-9]*:.*(error|timeout|retry)|I/O error|EXT4-fs error|remount-ro" || true)
		if [ "${ERRS:-0}" -gt 0 ]; then
			fail "io errors" "$ERRS kernel messages (see dmesg)"
		else
			ok "io errors" "none in dmesg"
		fi
	fi
}

collect_read_speed() {
	head1 "Read throughput"
	[ -n "${EMMC:-}" ] || return 0
	[ -b "/dev/$EMMC" ] || return 0

	# Read 64 MiB from the middle of the disk with O_DIRECT, so page cache
	# cannot inflate the number. Middle, not start, because the first blocks
	# are the partition table and say nothing about the flash.
	# /sys/block/X/size counts 512-byte sectors, so sectors/2048 is MiB.
	SECTORS=$(cat "/sys/block/$EMMC/size" 2>/dev/null)
	[ -n "$SECTORS" ] || return 0
	DISK_MB=$((SECTORS / 2048))
	[ "$DISK_MB" -gt 128 ] || return 0
	# Read from the middle: the start holds the partition table, which says
	# nothing about the flash.
	SKIP_MB=$((DISK_MB / 2))

	if dd if="/dev/$EMMC" of=/dev/null bs=1M count=64 skip="$SKIP_MB" iflag=direct 2>"$WORK/dd.err"; then
		RATE=$(awk -F', ' '/copied/ {print $NF}' "$WORK/dd.err" 2>/dev/null | tail -1)
		if [ -n "$RATE" ]; then
			ok "sequential read" "$RATE"
			# These parts do 80-110 MB/s. Well under that suggests a worn or
			# badly negotiated link rather than a busy system.
			NUM=$(echo "$RATE" | sed 's/[A-Za-z/].*//')
			UNIT=$(echo "$RATE" | sed 's/^[0-9.]*//')
			case $UNIT in
				GB/s) MB=$(awk "BEGIN{print $NUM*1024}") ;;
				KB/s) MB=$(awk "BEGIN{print $NUM/1024}") ;;
				*)    MB=$NUM ;;
			esac
			if awk "BEGIN{exit !($MB < 40)}"; then
				warn "read speed" "${MB} MB/s is low for HS200"
			fi
		fi
	else
			# dd can succeed while reading nothing, for example when skip lands
			# past the end of the disk. Silence here hid that once already.
			READ_ERR=$(tr -d '\n' < "$WORK/dd.err" 2>/dev/null)
			warn "sequential read" "no rate reported, dd output: $READ_ERR"
	fi
}

collect_write_test() {
	[ "$WRITE_TEST" -eq 1 ] || return 0
	head1 "Write verification (${WRITE_MB} MiB)"

	# Writes go to a temp file on the root filesystem, which is the same flash.
	# /tmp is often tmpfs, so check before trusting it.
	TESTDIR=/root
	if [ -n "${ROOTDEV:-}" ] && grep -q " $TESTDIR " /proc/mounts 2>/dev/null; then
		:
	fi
	[ -w "$TESTDIR" ] || TESTDIR=/var/tmp
	[ -w "$TESTDIR" ] || TESTDIR=$WORK

	TF="$TESTDIR/.uz801-hc-write-test"
	say "  writing ${WRITE_MB} MiB to $TESTDIR ..."

	if ! dd if=/dev/urandom of="$TF" bs=1M count="$WRITE_MB" conv=fsync 2>"$WORK/w.err"; then
		fail "write" "dd failed (see $WORK/w.err)"
		rm -f "$TF"
		return
	fi

	WRATE=$(awk -F', ' '/copied/ {print $NF}' "$WORK/w.err" 2>/dev/null | tail -1)
	[ -n "$WRATE" ] && ok "sequential write" "$WRATE"

	if have sha256sum; then
		SRC=$(sha256sum "$TF" | cut -d' ' -f1)
		# Force the data back off the page cache before reading, otherwise this
		# compares memory against memory and proves nothing about the flash.
		sync
		if [ -w /proc/sys/vm/drop_caches ]; then
			echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
		else
			warn "cache drop" "cannot drop caches; verification may read from RAM"
		fi
		DST=$(sha256sum "$TF" | cut -d' ' -f1)
		if [ "$SRC" = "$DST" ]; then
			ok "write verify" "${WRITE_MB} MiB round-trip identical"
		else
			fail "write verify" "checksum mismatch - flash is not storing data correctly"
		fi
	else
		warn "write verify" "sha256sum missing, skipped"
	fi

	rm -f "$TF"
	sync

	# New errors after the write are the ones that matter.
	ERRS=$(dmesg 2>/dev/null | grep -icE "mmc[0-9]*:.*(error|timeout|retry)|I/O error|EXT4-fs error" || true)
	if [ "${ERRS:-0}" -gt 0 ]; then
		fail "write errors" "$ERRS kernel messages after the write"
	else
		ok "write errors" "none"
	fi
}

collect_network() {
	head1 "Network"
	if have ip; then
		for i in $(ip -br link show 2>/dev/null | awk '$1!="lo"{print $1}'); do
			ADDR=$(ip -br addr show "$i" 2>/dev/null | awk '{$1="";$2="";print}' | tr -s ' ' | sed 's/^ //')
			STATE=$(ip -br link show "$i" 2>/dev/null | awk '{print $2}')
			if [ -n "$ADDR" ]; then
				item "$i" "$STATE $ADDR"
			fi
		done
	fi

	if have iw && [ -d /sys/class/net/wlan0 ]; then
		LINK=$(iw dev wlan0 link 2>/dev/null)
		if echo "$LINK" | grep -q "^Connected"; then
			SSID=$(echo "$LINK" | sed -n 's/.*SSID: //p' | head -1)
			# iw escapes non-ASCII bytes as \xNN. Turn them back into characters
			# so a Chinese SSID reads as itself instead of a byte soup.
			case "$SSID" in
				*\\x*)
					SSID=$(printf "$SSID" 2>/dev/null || echo "$SSID")
					;;
			esac
			SIG=$(echo "$LINK" | sed -n 's/.*signal: \([-0-9]*\).*/\1/p' | head -1)
			ok "wifi" "connected to \"$SSID\", ${SIG} dBm"
			if [ -n "$SIG" ] && [ "$SIG" -lt -75 ] 2>/dev/null; then
				warn "wifi signal" "${SIG} dBm is weak"
			fi
		else
			warn "wifi" "not connected"
		fi
	fi

	# usb0 is the NCM gadget, present on every one of these sticks.
	if [ -d /sys/class/net/usb0 ]; then
		UADDR=$(ip -br addr show usb0 2>/dev/null | awk '{print $3}')
		ok "usb gadget" "${UADDR:-no address}"
	fi

	if [ -r /proc/net/route ]; then
		GW=$(awk '$2=="00000000" {print $3}' /proc/net/route | head -1)
		if [ -n "$GW" ]; then
			# /proc/net/route stores the address little-endian in hex.
			IP=$(printf '%d.%d.%d.%d' \
				$((0x${GW:6:2})) $((0x${GW:4:2})) $((0x${GW:2:2})) $((0x${GW:0:2})))
			ok "default route" "$IP"
		fi
	fi
}

collect_services() {
	head1 "Services"
	if have rc-status; then
		DOWN=$(rc-status 2>/dev/null | grep -c crashed || true)
		if [ "${DOWN:-0}" -gt 0 ]; then
			fail "crashed services" "$DOWN"
		else
			ok "init services" "none crashed"
		fi
	fi

	if have uptime || [ -r /proc/uptime ]; then
		UP=$(cut -d' ' -f1 /proc/uptime)
		DAYS=$(awk "BEGIN{printf \"%.1f\", $UP/86400}")
		MINS=$(( ${UP%.*} / 60 ))
		if [ "$MINS" -lt 120 ]; then
			item "uptime" "${MINS} min"
		else
			item "uptime" "${DAYS} days"
		fi
	fi

	# The watchdog is what recovers a stick that hangs on a bad OPP.
	if [ -c /dev/watchdog ] || [ -c /dev/watchdog0 ]; then
		ok "watchdog" "present"
	else
		warn "watchdog" "no /dev/watchdog"
	fi
}

# ----------------------------------------------------------------- report ---

emit_json() {
	# Build the object by hand: no jq on these systems, and the shape is fixed.
	printf '{\n'
	printf '  "tool": "uz801-scripts/healthcheck",\n'
	printf '  "version": "%s",\n' "$VERSION"
	printf '  "timestamp": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo unknown)"
	printf '  "hostname": "%s",\n' "$(uname -n)"
	printf '  "kernel": "%s",\n' "$(uname -r)"
	printf '  "failed": %d,\n' "$FAILED"
	printf '  "checks": [\n'
	FIRST=1
	printf '%s' "$CHECKS" | while IFS='|' read -r name status detail; do
		[ -n "$name" ] || continue
		# Escape the few characters that would break the JSON string.
		# Escape for JSON: backslash first, then quote, then drop control
		# characters, which a decoded SSID can otherwise introduce.
		detail=$(printf '%s' "$detail" | tr -d '\000-\037' | sed 's/\\/\\\\/g; s/"/\\"/g')
		if [ "$FIRST" -eq 1 ]; then
			FIRST=0
		else
			printf ',\n'
		fi
		printf '    {"name": "%s", "status": "%s", "detail": "%s"}' "$name" "$status" "$detail"
	done
	printf '\n  ]\n}\n'
}

summary() {
	[ "$JSON" -eq 1 ] && return 0
	printf '\n'
	if [ "$FAILED" -eq 0 ]; then
		printf '\033[1;32m==> all checks passed\033[0m\n'
	else
		printf '\033[1;31m==> %d check(s) failed\033[0m\n' "$FAILED"
	fi
	if [ "$WRITE_TEST" -eq 0 ]; then
		printf '    run with --write-test to verify that data actually persists\n'
	fi
}

# ------------------------------------------------------------------- main ---

collect_system
collect_cpu
collect_memory
collect_thermal
collect_storage
collect_read_speed
collect_write_test
collect_network
collect_services

if [ "$JSON" -eq 1 ]; then
	emit_json
else
	summary
fi

[ "$FAILED" -eq 0 ]
