#!/system/bin/sh
# ==============================================================================
# HiFi SRC Bypass - deep verification (sampling rate + bit depth)
#                                        probe192.sh           v2.0.3
#
#   usage A (module installed):
#     su -c "sh /data/adb/modules/hifi_src_bypass/bin/probe192.sh"
#     su -c "/data/adb/modules/hifi_src_bypass/bin/hifi doctor"
#
#   usage B (adb push):
#     adb push probe192.sh /data/local/tmp/
#     adb shell su -c "sh /data/local/tmp/probe192.sh"
#
#   section filter (used by the WebUI to show the two halves in separate panes):
#     HIFI_PROBE_SECTION=core   -> sections [1]..[7]   (is it really running?)
#     HIFI_PROBE_SECTION=adapt  -> sections [8] + [9]  (device adaptation info)
#     (unset)                   -> everything, as before
#
#   It reports, not guesses:
#     * the factory policy files THIS ROM uses, and whether they are patched
#     * the ports the patcher recognised, per file
#     * four layers of evidence, from "what the config says" down to
#       "what the kernel really negotiated"
#
#   What people usually mis-read (this is the whole point of the script):
#     stream0  Rates / Altset      = what the DAC ADVERTISES   (only "supports")
#     hw_params rate / format      = what is really negotiated right now
#     hw_params owner_pid          = who is playing
#          audioserver             -> Android audio stack, the module is on the path
#          a third-party app       -> the app's own USB driver, the module is irrelevant
#
#   Nothing here is device specific: the port names are read out of this phone's
#   own policy files, so QTI/AIDL (usb_headset) and AOSP/HIDL (USB Headset Out)
#   both work, and so does any ROM that invents its own names.
# ==============================================================================

set -u

# Offline self-test can point these at a fake tree (Windows needs forward slashes)
CARD_ROOT="${HIFI_FAKE_ASOUND:-/proc/asound}"
POLICY_ROOT="${HIFI_FAKE_POLICY_ROOT:-}"
PROOT="${HIFI_FAKE_ROOT:-}"
MOUNTS="${HIFI_FAKE_MOUNTS:-/proc/mounts}"

# core | adapt | "" (both).  See "section filter" above.
SEC_FILTER="${HIFI_PROBE_SECTION:-}"
want_core()  { [ -z "$SEC_FILTER" ] || [ "$SEC_FILTER" = core ]; }
want_adapt() { [ -z "$SEC_FILTER" ] || [ "$SEC_FILTER" = adapt ]; }

MOD_ID=hifi_src_bypass
STATE="${HIFI_STATE_DIR:-/data/adb/$MOD_ID}"
CONFIG="$STATE/config.conf"
TGT="$STATE/targets.lst"
MARKER=HIFI_SRC_BYPASS_UNIV
PROBE_TMP="/data/local/tmp"
if [ ! -d "$PROBE_TMP" ] || [ ! -w "$PROBE_TMP" ]; then
  PROBE_TMP="${TMPDIR:-$STATE}"
  [ -d "$PROBE_TMP" ] && [ -w "$PROBE_TMP" ] || PROBE_TMP="/tmp"
fi

# Section [8] is a standalone pane (HIFI_PROBE_SECTION=adapt), so it cannot
# rely on section [1]/[1b]/[7] having run -- and `set -u` would make a bare
# reference fatal.  Seed everything the two halves share, right here.
# MODDIR resolves the same way section [7] used to: the controller exports it,
# and a bare `sh probe192.sh` falls back to the script's own parent directory.
if [ -z "${MODDIR:-}" ]; then
  MODDIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." 2>/dev/null && pwd)"
fi
[ -n "${MODDIR:-}" ] || MODDIR="/data/adb/modules/$MOD_ID"

# Read persisted language preference from config.conf BEFORE sourcing i18n.sh
# so `hifi doctor` / standalone probe192.sh honours the WebUI language toggle
# (defaulting to Chinese when unset).
if [ -z "${HIFI_LANG:-}" ] && [ -r "$CONFIG" ]; then
  LANG_SETTING="$(sed -n 's/^LANG_SETTING=//p' "$CONFIG" 2>/dev/null | head -n1 | tr -d '\r')"
fi

# i18n.  Sourced, never executed: it shares this script's language state, and
# MODDIR is resolved above so the catalogs are found in the module.  It has to
# come before ANY printf that calls t(), which is why it sits here and not next
# to the report body.
if [ -r "$MODDIR/lib/i18n.sh" ]; then
  . "$MODDIR/lib/i18n.sh"
else
  t() { printf '%s\n' "$2"; }
fi
IS_EN=0
[ "$(t_lang 2>/dev/null)" = "en" ] && IS_EN=1
msg2() { if [ "$IS_EN" = 1 ]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }
POLICY_FILES=""
POLICY=""

hr()  { printf '%s\n' "------------------------------------------------------------"; }
sec() { printf '\n'; hr; printf '[%s] %s\n' "$1" "$2"; hr; }
show(){ printf '%s\n' "$*"; }

# =============================================================== port resolver
# Classify the ports of one policy file.  Emits lines "CLASS|NAME".
#   USB   -> the dongle (devicePort)
#   WIRED -> 3.5 mm / analog (devicePort)
#   SPK   -> speaker / earpiece (devicePort)
#   DIR   -> DIRECT mixPort (app-exclusive passthrough)
#   MIX   -> mixer mixPort (low_latency / deep_buffer / primary)
port_scan() {
  awk '
  function attr(s,k,   p,i,j){p=k"=\"";i=index(s,p);if(i==0)return "";i+=length(p);j=i;while(j<=length(s)&&substr(s,j,1)!="\"")j++;return substr(s,i,j-i)}
  BEGIN{inc=0}
  {
    line=$0; live=""
    while(line!=""){
      if(inc){i=index(line,"-->"); if(i==0){line=""} else {line=substr(line,i+3);inc=0}}
      else {i=index(line,"<!--"); if(i==0){live=live line;line=""} else {live=live substr(line,1,i-1);line=substr(line,i+4);inc=1}}
    }
    if(live ~ /^[ \t]*<mixPort[ \t>]/){
      nm=attr(live,"name"); fl=attr(live,"flags"); rl=attr(live,"role")
      if(rl=="source"){
        if(fl ~ /DIRECT/ && fl !~ /COMPRESS_OFFLOAD|MMAP_NOIRQ|SPATIALIZER|OFFLOAD|RAW/) print "DIR|" nm
        else if((fl ~ /PRIMARY/ && fl !~ /RAW/) || nm ~ /^(low_latency|deep_buffer)/) print "MIX|" nm
      }
      next
    }
    if(live ~ /^[ \t]*<devicePort[ \t>]/){
      rl=attr(live,"role"); tg=attr(live,"tagName"); tp=attr(live,"type"); cn=attr(live,"connection")
      if(rl!="" && rl!="sink") next
      if(tp ~ /_IN_/) next
      tl=tolower(tg)
      if(tl ~ /(^|[ _-])mic($|[ _-])/ || tl ~ /input/) next
      if(tg=="") next
      if(tp!=""){
        if(tp !~ /_OUT_/) next
        if(tp ~ /BLUETOOTH|BLE|HEARING_AID|REMOTE_SUBMIX|BUS|HDMI|AUX_DIGITAL/) next
        if(tp ~ /USB_ACCESSORY/) next
        if(tp ~ /USB/) { print "USB|" tg; next }
        if(tp ~ /WIRED_HEADSET|WIRED_HEADPHONE/) { print "WIRED|" tg; next }
        if(tp ~ /SPEAKER|EARPIECE/) { print "SPK|" tg; next }
        next
      }
      if(cn ~ /^(bt|ble|a2dp|hdmi|ip|virtual|proxy|telephony|remote|aux|spdif)/) next
      if(tl ~ /(^|[ _-])(bt|ble|a2dp|sco|le_audio|lc3|hearing_aid|broadcast)($|[ _-])/) next
      if(cn=="usb" || tl ~ /usb/) { print "USB|" tg; next }
      if(tl ~ /speaker|earpiece/) { print "SPK|" tg; next }
      if(tl ~ /wired|headset|headphone/) { print "WIRED|" tg; next }
    }
  }' "$1" 2>/dev/null
}

# One port name per line -- deliberately NOT space separated.  AOSP / HIDL
# policy files name their ports "USB Device Out", "USB Headset Out", "Wired
# Headset" ... so a space-joined list cannot be split back into port names:
# `for p in $USB_PORTS` broke one port into three words, and the reporting
# re-glued the pieces into the unreadable "USBDeviceOutUSBHeadsetOut".  Every
# consumer below therefore iterates with `while IFS= read -r p ... done <<EOF`
# (which runs in THIS shell, so accumulators like USB_DIRECT survive), or reads
# the names from a file inside awk.  Display goes through ports_disp.
names_of() {  # names_of <class> ; uses PORT_MAP
  awk -F'|' -v c="$1" '$1==c { print $2 }' "$PORT_MAP" 2>/dev/null
}

# Render such a list as one human-readable line, for printf/output only.
# Never feed the result back into a loop: that re-introduces the very
# space splitting this representation exists to avoid.
ports_disp() {  # ports_disp <newline-list> [fallback-when-empty]
  _pd="$(printf '%s\n' "${1:-}" | tr '\n' ' ' | sed 's/  */ /g; s/^ *//; s/ *$//')"
  if [ -n "$_pd" ]; then printf '%s' "$_pd"; else printf '%s' "${2:-}"; fi
}

# strip XML comments (including multi-line ones -- the vendor files hide a
# whole second, disabled copy of the profiles inside <!-- #ifdef -->)
stripc() {
  awk 'BEGIN{inc=0}
  {
    line=$0; out=""
    while (line != "") {
      if (inc) {
        i = index(line, "-->")
        if (i == 0) { line = "" } else { line = substr(line, i+3); inc = 0 }
      } else {
        i = index(line, "<!--")
        if (i == 0) { out = out line; line = "" } else { out = out substr(line, 1, i-1); line = substr(line, i+4); inc = 1 }
      }
    }
    print out
  }'
}

rates_of()  { sed -n 's/.*samplingRates="\([^"]*\)".*/\1/p' | tr ' ,' '\n' | grep -E '^[0-9]+$'; }
live_pcms() { grep -o 'pcmType="[^"]*"' | sed 's/pcmType="//; s/"//' | sort -u | tr '\n' ' ' | sed 's/ *$//'; }
live_fmts() { grep -o 'format="[^"]*"' | sed 's/format="//; s/"//' | grep -v '^$' | sort -u | tr '\n' ' ' | sed 's/ *$//'; }

mix_at() {   # mix_at <file> <name> -> live profile lines of that mixPort
  sed -n "/<mixPort name=\"$2\"/,/<\/mixPort>/p" "$1" 2>/dev/null | stripc
}
dev_at() {
  sed -n "/<devicePort tagName=\"$2\"/,/<\/devicePort>/p" "$1" 2>/dev/null | stripc
}
max_rate_of() { rates_of | sort -n | tail -n1; }
has_rate() { rates_of | grep -qx "$2" && echo yes || echo no; }
bits_of_port() {
  L="$(live_pcms)"
  if [ -z "$L" ]; then L="$(live_fmts | tr ' ' '\n' | grep 'AUDIO_FORMAT_' | tr '\n' ' ')"; fi
  case "$L" in
    *INT_32_BIT*|*PCM_32_BIT*) printf '%s' 32 ;;
    *INT_24_BIT*|*PCM_24_BIT_PACKED*|*PCM_8_24_BIT*|*FIXED_Q_8_24*) printf '%s' 24 ;;
    *INT_16_BIT*|*PCM_16_BIT*) printf '%s' 16 ;;
    *) printf '%s' 0 ;;
  esac
}

proc_of() {
  [ -n "${1:-}" ] || return 0
  c=""
  [ -r "/proc/$1/cmdline" ] && c="$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null)"
  [ -n "$c" ] || c="$(cat "/proc/$1/comm" 2>/dev/null)"
  printf '%s' "${c:-unknown}"
}

# ==================================================================== header
if want_core; then
printf 'HiFi SRC Bypass - deep verification (sampling rate + bit depth)\n'
else
printf 'HiFi SRC Bypass - device adaptation info (send this to the maintainer)\n'
fi
printf "$(t probe.l5254)" "$(date '+%Y-%m-%d %H:%M:%S')"
printf "$(t probe.l5255)" "$(getprop ro.product.device)" \
       "$(getprop ro.product.model)" "$(getprop ro.build.version.sdk)"
printf 'ROM  : %s\n' "$(getprop ro.build.display.id)"
printf "$(t probe.l5256)" "$(uname -r 2>/dev/null)"

# ------------------------------------------------ expectations, from the module
# Every "did it reach the target" verdict compares against config.conf.  Never
# against a hard-coded 192k: the user may legitimately have chosen 96k.
CONFIG_MIX="$(sed -n 's/^MIXER_RATE=//p'  "$CONFIG" 2>/dev/null | head -n1)"
CONFIG_MAX="$(sed -n 's/^MAX_RATE=//p'    "$CONFIG" 2>/dev/null | head -n1)"
CONFIG_BITS="$(sed -n 's/^BIT_DEPTH=//p' "$CONFIG" 2>/dev/null | head -n1)"
CONFIG_HIFI="$(sed -n 's/^HIFI_RATE=//p'  "$CONFIG" 2>/dev/null | head -n1)"
CONFIG_SPK="$(sed -n 's/^SPK_RATE=//p'    "$CONFIG" 2>/dev/null | head -n1)"
CONFIG_SPKBITS="$(sed -n 's/^SPK_BITS=//p' "$CONFIG" 2>/dev/null | head -n1)"
CONFIG_DSPBITS="$(getprop persist.vendor.audio_hal.dsp_bit_width_enforce_mode 2>/dev/null)"
CONFIG_SPKDSP="$(sed -n 's/^SPK_DSP_BITS=//p' "$CONFIG" 2>/dev/null | head -n1)"
[ -n "$CONFIG_SPKDSP" ] || CONFIG_SPKDSP=16
# Defensive: missing keys fall back to the same defaults the controller ships
[ -n "$CONFIG_SPK" ]     || CONFIG_SPK=auto
[ -n "$CONFIG_SPKBITS" ] || CONFIG_SPKBITS=16
case "${CONFIG_BITS:-32}" in
  16) WANT_N=1 ;;
  24) WANT_N=2 ;;
  *)  WANT_N=3 ;;
esac

# ==================================== 0. v2.0.0 knobs: spkdsp + boot safety net
# Two features shipped in v2.0.0 had NO deep check in this report:
#   * SPK_DSP_BITS (WP1) only ever showed up as one bare line in the summary.
#   * the P0 boot safety net (P0-1 timeout / P0-2 circuit breaker / P0-3 first
#     boot / P0-4 unhealthy unmount) was completely invisible.
# Both are pure READS of $STATE and of one system property -- nothing here
# touches the audio stack, and nothing here writes.
#
# Fail-safe inputs, so the offline self-test can drive every branch:
#   * the state files are read through HIFI_STATE_DIR (boot_degraded /
#     bootfail.count / firstboot_done / config.conf / last.log)
#   * the live property comes from `getprop` on PATH
#   * HIFI_FAKE_BOOTLOG points the boot-verify history at any file instead of
#     $STATE/last.log, so a user's pulled
#     log can be replayed here without root.
if want_core; then
P0_BOOTLOG="${HIFI_FAKE_BOOTLOG:-$STATE/last.log}"

# ---- SPK_DSP_BITS : config vs. the live persist.* property ------------------
# 16 = off  -> `hifi apply` injects nothing (a value left on the system is only
#              cleared by `hifi restore`)
# 24/32     -> apply does `setprop persist.vendor.audio_hal.dsp_bit_width_
#              enforce_mode <n>`; service.sh re-asserts it once per healthy boot
SPK_DSP_WANT="$CONFIG_SPKDSP"
case "$SPK_DSP_WANT" in 16|24|32) ;; *) SPK_DSP_WANT=16 ;; esac
SPK_DSP_LIVE="${CONFIG_DSPBITS:-}"
case "$SPK_DSP_LIVE" in ''|*[!0-9]*) SPK_DSP_LIVE="" ;; esac
SPK_DSP_VERDICT=""
SPK_DSP_HINT=""
if [ "$SPK_DSP_WANT" = 16 ]; then
  if [ -n "$SPK_DSP_LIVE" ]; then
    SPK_DSP_VERDICT="$(t probe.l5257)"
    SPK_DSP_HINT="但系统上仍残留 ${SPK_DSP_LIVE} —— 只有 hifi restore 会清除它，音频 HAL 重启前它依然生效"
  else
    SPK_DSP_VERDICT="$(t probe.l5258)"
    SPK_DSP_HINT="$(t probe.l5259)"
  fi
elif [ -z "$SPK_DSP_LIVE" ]; then
  SPK_DSP_VERDICT="⚠️ 未注入 —— 期望 ${SPK_DSP_WANT}，live 属性为空"
  SPK_DSP_HINT="$(t probe.l5260)"
elif [ "$SPK_DSP_LIVE" = "$SPK_DSP_WANT" ]; then
  SPK_DSP_VERDICT="✅ 已注入 —— live=${SPK_DSP_LIVE} = 期望 ${SPK_DSP_WANT}"
  SPK_DSP_HINT="$(t probe.l5261)"
else
  SPK_DSP_VERDICT="⚠️ 不符 —— live=${SPK_DSP_LIVE} ≠ 期望 ${SPK_DSP_WANT}"
  SPK_DSP_HINT="$(t probe.l5262)"
fi

# ---- P0 boot safety net ----------------------------------------------------
# Same three states `hifi bootmode` prints, computed here without exec'ing the
# controller: the probe must stay a standalone, read-only tool.
P0_MODE=normal
P0_MODE_SHORT="$(t probe.l5263)"
if [ -e "$STATE/boot_degraded" ]; then
  P0_MODE=degraded
  P0_MODE_SHORT="$(t probe.l5264)"
elif [ ! -e "$STATE/firstboot_done" ]; then
  P0_MODE=discover-only
  P0_MODE_SHORT="$(t probe.l5265)"
fi

P0_BF_N=""
[ -r "$STATE/bootfail.count" ] && P0_BF_N="$(head -n1 "$STATE/bootfail.count" 2>/dev/null | tr -d '[:space:]')"
case "$P0_BF_N" in ''|*[!0-9]*) P0_BF_N=0 ;; esac
P0_EN="$(sed -n 's/^ENABLED=//p' "$CONFIG" 2>/dev/null | head -n1)"

if [ -e "$STATE/firstboot_done" ]; then
  P0_FB_TXT="$(t probe.l5266)"
else
  P0_FB_TXT="$(t probe.l5267)"
fi
if [ -e "$STATE/boot_degraded" ]; then
  P0_DG_TXT="$(t probe.l5268)"
else
  P0_DG_TXT="$(t probe.l5269)"
fi
if [ "$P0_BF_N" = 0 ]; then
  P0_BF_TXT="$(t probe.l5270)"
elif [ "$P0_BF_N" -ge 2 ] 2>/dev/null; then
  P0_BF_TXT="${P0_BF_N} —— ⚠️ 已达熔断线：计数达标时 service.sh 会关闭自启（ENABLED=0，P0-2）"
else
  P0_BF_TXT="${P0_BF_N} —— 未熔断（连续 2 次才会关闭自启）"
fi

# Is the late_start safety net actually running?  service.sh appends one
# "boot verify: ..." line to $STATE/last.log on every path it takes, so the
# newest such line is the direct evidence.
P0_BV_LAST=""
P0_BV_N=0
if [ -r "$P0_BOOTLOG" ]; then
  P0_BV_LAST="$(grep 'boot verify:' "$P0_BOOTLOG" 2>/dev/null | tail -n1)"
  P0_BV_N="$(grep -c 'boot verify:' "$P0_BOOTLOG" 2>/dev/null)"
fi
case "$P0_BV_N" in ''|*[!0-9]*) P0_BV_N=0 ;; esac
if [ -z "$P0_BV_LAST" ]; then
  if [ -r "$P0_BOOTLOG" ]; then
    P0_SA_TXT="$(t probe.l5271)"
  else
    P0_SA_TXT="⚪ 读不到 $P0_BOOTLOG（尚未生成或不可读）—— 无法确认 late_start 是否跑过"
  fi
else
  P0_SA_TXT="✅ 已记录 ${P0_BV_N} 次 boot verify，最后一次：${P0_BV_LAST}"
fi
P0_BREAK_N="$(grep -c 'BOOTFAIL-CIRCUIT-BREAK' "$P0_BOOTLOG" 2>/dev/null)"
case "$P0_BREAK_N" in ''|*[!0-9]*) P0_BREAK_N=0 ;; esac
if [ "$P0_BF_N" -ge 2 ] 2>/dev/null || [ "$P0_EN" = 0 ]; then
  P0_RECOVER="需要：hifi set enabled 1 && hifi apply（重新开启并立即重挂；计数在成功 apply 后清零）"
else
  P0_RECOVER="$(t probe.l5272)"
fi
fi   # want_core ->  section-7 helpers (spkdsp verdict + P0 state)

# ==================================================== 1. module and policy files
if want_core; then
sec 1 "$(t probe.l5273)"
POLICY_FILES=""
POLICY=""
if [ -s "$TGT" ]; then
  while IFS='|' read -r live patched stk; do
    [ -n "$live" ] || continue
    POLICY_FILES="$POLICY_FILES $live"
    [ -z "$POLICY" ] && POLICY="$live"
  done < "$TGT"
fi
if [ -z "$POLICY_FILES" ]; then
  for f in \
    /odm/etc/audio/audio_module_config_primary.xml \
    /odm/etc/audio/audio_policy_configuration.xml \
    /vendor/etc/audio/audio_policy_configuration.xml \
    /vendor/etc/audio/audio_module_config_primary.xml \
    /system/vendor/etc/audio/audio_policy_configuration.xml \
    /system/etc/audio_policy_configuration.xml
  do
    [ -e "${POLICY_ROOT}$f" ] && { POLICY_FILES="$POLICY_FILES ${POLICY_ROOT}$f"; [ -z "$POLICY" ] && POLICY="${POLICY_ROOT}$f"; }
  done
fi

APPLIED=no
MOUNTED_N=0
if [ -n "$POLICY_FILES" ]; then
  for f in $POLICY_FILES; do
    m="否"
    grep -q "$MARKER" "$f" 2>/dev/null && { m="是"; APPLIED=yes; MOUNTED_N=$((MOUNTED_N + 1)); }
    if awk -v t="$f" '$2==t{f=1}END{exit !f}' "$MOUNTS" 2>/dev/null; then bm="绑定挂载"; else bm="-"; fi
    printf "$(t probe.l5274)" "$f" "$m" "$bm"
  done
  printf "$(t probe.l5275)" "$MOUNTED_N" "$(printf '%s' "$POLICY_FILES" | wc -w)"
  grep -h -o "dialect=[a-z]* | stock=[^ ]*" $POLICY_FILES 2>/dev/null | head -n1 | sed 's/^/生成标记     : /'
else
  printf "$(t probe.l5276)"
fi
printf 'audioserver  : %s\n' "$(getprop init.svc.audioserver)"
printf "$(t probe.l5277)"
for m in "${PROOT}/data/adb/modules/$MOD_ID" "${PROOT}/data/adb/modules_update/$MOD_ID"; do
  [ -d "$m" ] && printf '%s ' "$m"
done
printf '\n'
if [ -d "${PROOT}/data/adb/modules/op13_hifi_src_bypass" ]; then
  printf "$(t probe.l5278)"
  printf "$(t probe.l5279)"
fi

# ============================================ 1b. which ports this ROM exposes
sec 1b "$(t probe.l5280)"
PORT_MAP="$STATE/portmap.txt"
: > "$PORT_MAP"
if [ -n "$POLICY_FILES" ]; then
  for f in $POLICY_FILES; do
    port_scan "${POLICY_ROOT:-}${f}" >> "$PORT_MAP"
  done
  # $POLICY_FILES is space separated on purpose (the paths themselves never
  # contain spaces); the port NAMES are not, hence ports_disp.
  for c in USB WIRED DIR MIX SPK; do
    n="$(ports_disp "$(names_of "$c")" '（无）')"
    printf '  %-6s : %s\n' "$c" "$n"
  done
else
  printf "$(t probe.l5281)"
fi
USB_PORTS="$(names_of USB)"
WIRED_PORTS="$(names_of WIRED)"
DIR_PORTS="$(names_of DIR)"
MIX_PORTS="$(names_of MIX)"
SPK_PORTS="$(names_of SPK)"
printf "$(t probe.l5282)"
printf "$(t probe.l5283)"

# -------------------------------------------------------------- SPK port scan
# Did the speaker / earpiece device port get pinned to CONFIG_SPK and topped
# out at CONFIG_SPKBITS?  We re-read the live XML (which is the bind-mounted
# patch file) and pick out the samplingRates + format attributes of every
# tag whose tagName / name carries "Speaker" or "Earpiece" -- the SPK class
# from the patcher's view covers all of those, including the empty-profile
# `Speaker Safe` variant that some ROMs ship; empty ports are silently dropped
# (a port with zero profiles has no rate set and no formats, so the verdict
# is meaningless for it).
SPK_PORT_SCAN="no"
SPK_VERDICT=""
if [ -n "$POLICY" ] && [ "$APPLIED" = yes ] 2>/dev/null; then
  SPK_PORT_SCAN="yes"
  # pull every tagName-bearing devicePort whose name looks like SPK; preserve
  # the order they appear in the file.  We scan in *devicePort block* units
  # because the opening tag may sit on its own line and start after a few
  # nested <profile> lines, and we want every profile's rate+bit attributed
  # to the right port.
  spk_lines="$(awk '
    BEGIN { in_dp = 0 }
    {
      if (!in_dp) {
        if ($0 ~ /<devicePort/) {
          tn = ""
          # tagName is the AOSP / OP13 QTI name; name is a generic QTI AIDL
          # fallback; type is the older AOSP HIDL fallback.  The first one
          # that matches wins, in that order.
          if (match($0, /tagName="[^"]*"/)) tn = substr($0, RSTART+9, RLENGTH-10)
          else if (match($0, /name="[^"]*"/)) tn = substr($0, RSTART+6, RLENGTH-7)
          else if (match($0, /type="AUDIO_DEVICE_OUT_[^"]*"/)) tn = substr($0, RSTART+21, RLENGTH-22)
          if (tn ~ /^[Ss]peaker$|^[Ee]arpiece$/) {
            in_dp = 1; print "PORT|" tn
          }
          # non-SPK devicePort: do NOT enter the block.  We rely on the next
          # <devicePort or </devicePort pattern in another file to bound it,
          # but since most ROMs only ever nest <profile> inside <devicePort>,
          # the boundary is the *closing* </devicePort -- so we stay out of
          # the block entirely.  This means a non-SPK devicePort can stretch
          # over many lines and we will simply not process its body, which
          # is exactly what we want.
        }
      } else {
        # inside a Speaker/Earpiece block -- collect profile attributes
        if (match($0, /samplingRates="[^"]*"/)) {
          s = substr($0, RSTART+15, RLENGTH-16); gsub(/,|;/, " ", s)
          print "RATE|" s
        }
        if ($0 ~ /format="AUDIO_FORMAT_PCM_16_BIT"/ || $0 ~ /pcmType="INT_16_BIT"/) print "BIT|16"
        if ($0 ~ /format="AUDIO_FORMAT_PCM_24_BIT_PACKED"/ || $0 ~ /pcmType="INT_24_BIT"/ || $0 ~ /pcmType="FIXED_Q_8_24"/) print "BIT|24"
        if ($0 ~ /format="AUDIO_FORMAT_PCM_32_BIT"/ || $0 ~ /pcmType="INT_32_BIT"/) print "BIT|32"
        if ($0 ~ /<\/devicePort>/) { print "ENDPORT"; in_dp = 0; cur = "" }
      }
    }
  ' "$POLICY" 2>/dev/null)"
  # per-port accumulators derived directly from the raw scan.  We do not
  # bother with a shell-side accumulator any more -- awk below gives us the
  # final per-port verdict in a single pass.
  SPK_INFO="$(printf '%s\n' "$spk_lines" | awk '
    BEGIN { cur=""; nm=0; nr=0; }
    /^PORT\|/ {
      if (cur != "" && nm > 0) {
        # collapse rates: only single-rate ports count
        if (nr == 1) {
          print cur "|" rates "|" has24 "|" has32
        } else {
          print cur "|MULTI|" has24 "|" has32
        }
      }
      cur = substr($0, index($0, "|") + 1)
      rates = ""; nm = 0; nr = 0; has24 = 0; has32 = 0
    }
    /^RATE\|/ {
      r = substr($0, index($0, "|") + 1)
      gsub(/^[ \t]+|[ \t]+$/, "", r)
      rates = rates " " r
      nf = split(r, _ff)
      nm = nf
      nr = nf
    }
    /^BIT\|/ {
      b = substr($0, index($0, "|") + 1)
      if (b == "24") has24 = 1
      if (b == "32") has32 = 1
    }
    END {
      if (cur != "" && nm > 0) {
        if (nr == 1) {
          print cur "|" rates "|" has24 "|" has32
        } else {
          print cur "|MULTI|" has24 "|" has32
        }
      }
    }
  ')"
  # accumulate the verdict from SPK_INFO: pick the LARGEST single-rate port
  # (a port whose module pinned is the speaker port we care about; ports
  # left multi-rate get ignored as the module did not touch them)
  SPK_INFO_VERDICT="$(printf '%s\n' "$SPK_INFO" | awk -F'|' '
    $2 != "MULTI" && $2 != "" {
      if ($2 + 0 > max) {
        max = $2 + 0
        h24 = ($3 == 1) ? "yes" : "no"
        h32 = ($4 == 1) ? "yes" : "no"
        thePort = $1
      }
    }
    END {
      if (thePort == "") print "0|no|no"
      else printf "%d|%s|%s|%s\n", max, h24, h32, thePort
    }
  ')"
  SPK_MAX_RATE="$(printf '%s\n' "$SPK_INFO_VERDICT" | cut -d'|' -f1)"
  SPK_HAS24="$(printf '%s\n' "$SPK_INFO_VERDICT" | cut -d'|' -f2)"
  SPK_HAS32="$(printf '%s\n' "$SPK_INFO_VERDICT" | cut -d'|' -f3)"
  SPK_BIGGEST_PORT="$(printf '%s\n' "$SPK_INFO_VERDICT" | cut -d'|' -f4)"
  case "$CONFIG_SPKBITS" in
    16) want_24=no;  want_32=no  ;;
    24) want_24=yes; want_32=no  ;;
    32) want_24=yes; want_32=yes ;;
    *)  want_24=no;  want_32=no  ;;
  esac
  SPK_RATE_OK="no"; SPK_BITS_OK="no"
  if [ "$CONFIG_SPK" = auto ]; then
    SPK_RATE_OK="yes"
  else
    # numeric SPK_RATE: every pinned port must equal CONFIG_SPK; we already
    # filtered to single-rate ports above, so SPK_MAX_RATE is one rate only
    [ -n "$SPK_MAX_RATE" ] && [ "$SPK_MAX_RATE" = "$CONFIG_SPK" ] && SPK_RATE_OK="yes"
  fi
  if [ "$want_24" = "$SPK_HAS24" ] && [ "$want_32" = "$SPK_HAS32" ]; then
    SPK_BITS_OK="yes"
  fi
  case "$SPK_RATE_OK:$SPK_BITS_OK" in
    yes:yes) SPK_VERDICT="✅ 扬声器档位生效（采样率=${CONFIG_SPK} 位深上限=${CONFIG_SPKBITS}bit，最高活动端口=${SPK_BIGGEST_PORT:-?} @ ${SPK_MAX_RATE}Hz）" ;;
    yes:no)  SPK_VERDICT="⚠️ 扬声器采样率已钉到 ${CONFIG_SPK} Hz（最高活动端口 ${SPK_BIGGEST_PORT:-?}），但位深档未生效（实测 INT_24_BIT=${SPK_HAS24} INT_32_BIT=${SPK_HAS32}，期望 ${want_24}/${want_32}）" ;;
    no:yes)  SPK_VERDICT="⚠️ 扬声器位深档（${CONFIG_SPKBITS}bit）已生效，但采样率未钉到 ${CONFIG_SPK} Hz（实测端口最高采样率=${SPK_MAX_RATE:-?} Hz，最高活动端口=${SPK_BIGGEST_PORT:-?}）" ;;
    no:no)   SPK_VERDICT="❌ 扬声器档位未生效 —— 采样率钉到 ${CONFIG_SPK:-?} 失败（实测最高 ${SPK_MAX_RATE:-?} Hz），位深档也未对齐（实测 INT_24_BIT=${SPK_HAS24} INT_32_BIT=${SPK_HAS32}，期望 ${want_24}/${want_32}）" ;;
  esac
fi

# =============================================== 2. per-port ceilings (layer A)
sec 2 "$(t probe.l5284)"
if [ -n "$POLICY" ]; then
  printf "$(t probe.l5285)" \
    "${CONFIG_MIX:-?}" "${CONFIG_MAX:-?}" "${CONFIG_BITS:-?}"
  printf '\n%-30s %-12s %-14s\n' "$(t probe.l5286)" "$(t probe.l5287)" "$(t probe.l5288)"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    b="$(mix_at "$POLICY" "$p")"
    printf '%-30s %-12s %-14s\n' "mixPort:$p" "$(printf '%s\n' "$b" | max_rate_of)" \
      "$(printf '%s\n' "$b" | has_rate x "${CONFIG_MAX:-0}")"
  done <<EOF
$DIR_PORTS
EOF
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    b="$(mix_at "$POLICY" "$p")"
    printf '%-30s %-12s %-14s\n' "mixPort:$p(混音)" "$(printf '%s\n' "$b" | max_rate_of)" \
      "$(printf '%s\n' "$b" | has_rate x "${CONFIG_MAX:-0}")"
  done <<EOF
$MIX_PORTS
EOF
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    b="$(dev_at "$POLICY" "$p")"
    printf '%-30s %-12s %-14s\n' "dev:$p" "$(printf '%s\n' "$b" | max_rate_of)" \
      "$(printf '%s\n' "$b" | has_rate x "${CONFIG_MAX:-0}")"
  done <<EOF
$USB_PORTS
$WIRED_PORTS
EOF

  printf "$(t probe.l5289)"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    b="$(dev_at "$POLICY" "$p")"
    live="$(printf '%s\n' "$b" | live_pcms)"
    [ -n "$live" ] || live="$(printf '%s\n' "$b" | live_fmts)"
    nb="$(printf '%s\n' "$b" | bits_of_port)"
    printf "$(t probe.l5290)" "$p" "$live" "$nb"
    if [ -z "${CONFIG_BITS:-}" ]; then
      printf "$(t probe.l5291)" "$p"
    else
      case "$nb" in
        ''|0) printf "$(t probe.l5292)" "$p" ;;
        *)    if [ "$nb" -ge "${CONFIG_BITS:-0}" ] 2>/dev/null; then
                printf "$(t probe.l5293)" "$p" "$CONFIG_BITS"
              else
                printf "$(t probe.l5294)" \
                       "$p" "$nb" "$CONFIG_BITS"
              fi ;;
      esac
    fi
  done <<EOF
$USB_PORTS
$WIRED_PORTS
EOF
  # the highest live bit depth on the USB path is the reference the HAL will
  # pack a FLOAT / higher-bit stream into
  USB_POLICY_BITS=0
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    n="$(dev_at "$POLICY" "$p" | bits_of_port)"
    [ "${n:-0}" -gt "$USB_POLICY_BITS" ] 2>/dev/null && USB_POLICY_BITS="$n"
  done <<EOF
$USB_PORTS
EOF
else
  printf "$(t probe.l5295)"
fi

# ====================== 3. audioserver's view (layer B: did it read the patch?)
sec 3 "$(t probe.l5296)"
# NEVER put a dumpsys dump in a shell variable and printf it: the dump easily
# exceeds Linux's 128 KB MAX_ARG_STRLEN, the error goes to stderr only, and the
# symptom is "this whole section is blank" which looks like a permission
# problem.  Redirect to a file and analyse the file.
DUMPF="$PROBE_TMP/.hifi_probe_dump.txt"
dumpsys media.audio_policy > "$DUMPF" 2>/dev/null
if [ ! -s "$DUMPF" ]; then
  printf "$(t probe.l5297)"
else
  printf "$(t probe.l5298)" \
    "$(wc -l < "$DUMPF" 2>/dev/null)" "$DUMPF"
  printf 'Config source : %s\n' "$(cat "$DUMPF" | sed -n 's/^ *Config source: *//p' | head -n1)"

  # DIR + MIX + the first USB port.  The "first USB port" used to be
  # `printf '%s' $USB_PORTS | cut -d' ' -f1`, which split on a SPACE and then
  # glued the words back together ("USBDeviceOutUSBHeadsetOut").  Take the
  # first LINE of the newline-separated list instead.
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    dmax="$(cat "$DUMPF" \
      | awk -v nm="\"$p\"" '$0 ~ nm {f=1} f && /";[[:space:]]*0x/ && $0 !~ nm {exit} f' \
      | sed -n 's/.*sampling rates: *//p' | tr ',' '\n' | tr -d ' ' | grep -E '^[0-9]+$' | sort -n | tail -n1)"
    printf '%-28s 运行时上限 : %s\n' "$p" "${dmax:-未取到}"
    if [ -n "${dmax:-}" ] && [ -n "${CONFIG_MAX:-}" ]; then
      if [ "$dmax" -eq "$CONFIG_MAX" ] 2>/dev/null; then
        printf '  -> 与配置的 %s Hz 一致：audioserver 已读到补丁，B 层生效\n' "$CONFIG_MAX"
      else
        hi="$(mix_at "$POLICY" "$p" | max_rate_of)"
        if [ -n "$hi" ] && [ "$dmax" -eq "$hi" ] 2>/dev/null; then
          printf '  -> 与生效文件里的上限(%s)一致，但它和配置的 %s Hz 不同\n' "$hi" "$CONFIG_MAX"
        else
          printf '  -> %s 与配置的 %s Hz 不符 —— 可能没生效，或被 ROM 重挂顶掉了\n' "$dmax" "$CONFIG_MAX"
        fi
      fi
    fi
  done <<EOF
$DIR_PORTS
$MIX_PORTS
$(printf '%s\n' "$USB_PORTS" | sed -n '1p')
EOF

  printf '\nUSB 输出端口的运行时能力（位深真正生效的地方）：\n'
  # The port names go to awk through a FILE, not through `-v names="..."`.
  # Android's /system/bin/awk rejects a newline inside a -v assignment
  # ("awk: newline in string"), and the names must stay one-per-line to survive
  # names like "USB Device Out".
  printf '%s\n' "$USB_PORTS" | grep -v '^$' > "$PORT_MAP.usb" 2>/dev/null
  awk -v nf="$PORT_MAP.usb" '
    BEGIN { while ((getline ln < nf) > 0) if (ln != "") want["\"" ln "\""] = 1 }
    # Scope the scan to the "Available output devices" section.  A wanted name
    # ("USB Headset Out") also appears later, inside the per-mixPort profile
    # dumps, so without this bound the block ran on and reprinted those under a
    # heading that promises output-device capabilities.
    /^[[:space:]]*Available output devices/ { av = 1; next }
    /^[[:space:]]*Available input devices/  { av = 0; u = 0; next }
    av && /Port ID: *[0-9]+; "/ { u = 0; for (k in want) if (index($0, k) > 0) u = 1 }
    av && u && /^[[:space:]]*[0-9]+\.[[:space:]]*Port ID:/ && !/Port ID: *[0-9]+; "/ { u = 0 }
    av && u && (n2 = 1) { print "      " $0 }
  ' "$DUMPF" 2>/dev/null | head -n 28

  printf '\n"$(t probe.l5299)"里的 USB 声卡（有它才说明小尾巴被系统认到）：\n'
  awk -v nf="$PORT_MAP.usb" '
    BEGIN { while ((getline ln < nf) > 0) if (ln != "") want["\"" ln "\";"] = 1 }
    /Available output devices/ { av = 1 }
    av && /Available input devices/ { av = 0 }
    av {
      hit = 0
      for (k in want) if (index($0, k) > 0) hit = 1
      if (hit) { u = 1; print "  ---- 找到 USB 输出 ----"; print "  " $0; next }
      if (u && /^[[:space:]]*[0-9]+\.[[:space:]]*Port ID:/) u = 0
      if (u) print "  " $0
    }
  ' "$DUMPF" 2>/dev/null
  rm -f "$PORT_MAP.usb" 2>/dev/null
fi
D_DUMP_OK=no; [ -s "$DUMPF" ] && D_DUMP_OK=yes
rm -f "$DUMPF" 2>/dev/null

# ============================== 4. DAC advertised capability (layer C)
sec 4 "$(msg2 '能力层：解码器硬件能力（外接小尾巴）' 'Capability Layer: DAC Hardware Ceiling')"
FOUND_USB_CARD=""
DAC_MAX_HZ=0
DAC_MODEL=""
if [ ! -d "$CARD_ROOT" ]; then
  printf '! %s %s\n' "$CARD_ROOT" "$(msg2 '不存在（内核未开 SND_PROC_FS），无法读取' 'not present (SND_PROC_FS disabled)')"
else
  if [ -r "$CARD_ROOT/cards" ]; then
    printf '%s\n' "--- /proc/asound/cards ---"
    sed 's/^/  /' "$CARD_ROOT/cards"
  fi
  for c in "$CARD_ROOT"/card[0-9]*; do
    [ -d "$c" ] || continue
    n="${c##*card}"
    st="$c/stream0"
    [ -r "$st" ] || continue
    head1="$(head -n1 "$st")"
    case "$head1" in
      *' at usb-'*) kind="USB" ;;
      *)            kind="$(msg2 '内置/其它' 'Built-in/Other')" ;;
    esac
    printf '\n  card%s  [%s]  %s\n' "$n" "$kind" "$head1"
    if [ "$kind" = "USB" ]; then
      FOUND_USB_CARD="$n"
      _dm="$(printf '%s' "$head1" | sed 's/^Card [0-9]*: //; s/ at usb.*//')"
      [ -n "$_dm" ] && DAC_MODEL="$_dm"
      pb="$(sed -n '/Playback:/,/Capture:/p' "$st" 2>/dev/null)"
      _rmax="$(printf '%s\n' "$pb" | sed -n 's/^ *Rates: *//p' | tr ', ' '\n' | grep -E '^[0-9]+$' | sort -n | tail -n1)"
      case "$_rmax" in
        [0-9]*) [ "$_rmax" -gt "$DAC_MAX_HZ" ] 2>/dev/null && DAC_MAX_HZ="$_rmax" ;;
      esac
      printf '    Playback Status : %s\n' "$(printf '%s\n' "$pb" | sed -n 's/^ *Status: *//p' | head -n1)"
      printf '%s\n' "$pb" | awk '
        /Altset/  { a=$0; sub(/^[ \t]+/,"",a) }
        /Format:/ { f=$0; sub(/^[ \t]+/,"",f) }
        /Rates:/  { r=$0; sub(/^[ \t]+/,"",r); printf "    %-10s %-16s %s\n", a, f, r }
      '
      printf '    ↑ %s\n' "$(msg2 '以上为解码器硬件支持的上限，不代表当前播放采样率' 'Advertised hardware capability ceiling (not the active playback rate)')"
    fi
  done
fi
if [ -z "$FOUND_USB_CARD" ]; then
  printf '\n! %s 里没有 USB 音频声卡。可能原因（按可能性排序）：\n' "$CARD_ROOT"
  printf '  1) 小尾巴被某个 App 用自带 USB 驱动抢走了（"$(t probe.l5300)"的另一种实现）。\n'
  printf '     内核 snd-usb-audio 不绑定该设备、也就不会建 ALSA 声卡，\n'
  printf '     但 dumpsys 里仍可能残留它的描述符 —— 下面 4b 段的绑定情况可判定。\n'
  printf '  2) USB-C 接触不良 / 没插到底 / 转接头不合规，设备没枚举成功。\n'
  printf '  3) 该耳机是【模拟】Type-C 或 3.5mm（吃手机自带 codec，走 WIRED 通道），\n'
  printf '     本来就不会出现在这里。本机 WIRED 端口：%s\n' "$(ports_disp "$WIRED_PORTS" 无)"
fi

# -------------------------------- 4b. kernel side: who owns the USB audio ifaces
# Count interfaces, never `ls -l ... | grep -c ' -> '` -- that also matches the
# `module -> ...` symlink, so it is always >= 1 and has already produced a
# wrong "driver binding is fine" conclusion once.
printf '\n--- 4b. 内核侧：USB 音频接口归谁 ---\n'
printf '  snd-usb-audio = 内核 ALSA 接管（正常，声音走 Android 音频栈）\n'
printf '  usbfs         = 被某个进程独占直连（App 自带 USB 驱动，绕过整个音频栈）\n'
printf '  （无 driver）  = 没有驱动，谁都放不出声，拔插一次即可恢复\n\n'
USB_USBFS=""
for drv in /sys/bus/usb/drivers/*; do
  dn="$(basename "$drv")"
  ifaces="$(ls "$drv" 2>/dev/null | grep ':' | tr '\n' ' ' | sed 's/ *$//')"
  [ -n "$ifaces" ] || continue
  n="$(printf '%s' "$ifaces" | wc -w)"
  printf '  %-14s 绑定 %s 个接口: %s\n' "$dn" "$n" "$ifaces"
  [ "$dn" = "usbfs" ] && USB_USBFS="$ifaces"
done
SND_N="$(ls /sys/bus/usb/drivers/snd-usb-audio/ 2>/dev/null | grep -c ':')"
# Only count USB Audio Class (bInterfaceClass == 01) interfaces on usbfs so
# unrelated USB devices (hubs, HID, OTG storage) never falsely report that a
# music player took over the DAC with an exclusive USB driver.
USBFS_N=0
for _uif in /sys/bus/usb/drivers/usbfs/*:*; do
  [ -d "$_uif" ] || continue
  _ic="$(cat "$_uif/bInterfaceClass" 2>/dev/null)"
  [ "$_ic" = "01" ] && USBFS_N=$((USBFS_N + 1))
done
printf '\n  snd-usb-audio 绑定接口数 : %s\n' "${SND_N:-0}"
printf '  usbfs         绑定接口数 : %s\n' "${USBFS_N:-0}"
printf '  ALSA 声卡（/sys/class/sound 的 card*）: %s 张\n' \
  "$(ls /sys/class/sound/ 2>/dev/null | grep -c '^card')"
if [ "${USBFS_N:-0}" -gt 0 ] 2>/dev/null; then
  printf '  >>> 结论：小尾巴的音频接口被 usbfs 接管了 —— 音频【绕开了 Android 音频栈】，\n'
  printf '      本模块（改的是 audio_policy 配置）在这条路径上完全不起作用。\n'
  printf '      关掉播放器的"$(t probe.l5301)"，然后【拔插一次】小尾巴，让内核把驱动抢回来。\n'
elif [ "${SND_N:-0}" -gt 0 ] 2>/dev/null; then
  printf '  >>> 结论：内核 ALSA 已接管，声音走 Android 音频栈，本模块在链路上。\n'
else
  printf '  >>> 结论：音频接口当前【没有驱动】—— 通常是刚被"$(t probe.l5302)"释放过。\n'
  printf '      拔插一次小尾巴即可让 snd-usb-audio 重新绑定。\n'
fi

# ============================ 5. what was actually negotiated (layer D)
sec 5 "链路层：此刻真的在跑什么"
printf '请在【正在播放高解析音乐】的时候看这一段。\n\n'
ANY_OPEN=no
PCM_DIRS=0
PCM_OPEN_N=0
NOTE_RUN=no
for pcm in "$CARD_ROOT"/card[0-9]*/pcm*c "$CARD_ROOT"/card[0-9]*/pcm*p; do
  [ -d "$pcm" ] || continue
  PCM_DIRS=$((PCM_DIRS + 1))
  for sub in "$pcm"/sub*; do
    [ -d "$sub" ] || continue
    hp="$(cat "$sub/hw_params" 2>/dev/null)"
    stt="$(cat "$sub/status" 2>/dev/null)"
    case "$hp" in
      *closed*) continue ;;
      "") continue ;;
    esac
    ANY_OPEN=yes
    PCM_OPEN_N=$((PCM_OPEN_N + 1))
    printf '  ● /proc/asound/%s  ——  正在使用\n' "${pcm#$CARD_ROOT/}"
    printf '%s\n' "$hp" | sed -n 's/^ *\(access\|format\|subformat\|channels\|rate\) *: *\(.*\)/      \1 : \2/p'
    opid="$(printf '%s\n' "$stt" | sed -n 's/^ *owner_pid *: *//p' | head -n1)"
    printf '      state       : %s\n' "$(printf '%s\n' "$stt" | sed -n 's/^ *state: *//p' | head -n1)"
    printf '      owner_pid   : %s  (%s)\n' "${opid:-?}" "$(proc_of "${opid:-}")"
    rate="$(printf '%s\n' "$hp" | sed -n 's/^ *rate: *\([0-9]*\).*/\1/p' | head -n1)"
    case "$rate" in
      "")            : ;;
      *)             printf '      >>> 当前协商频率：%s Hz%s\n' "$rate" \
                       "$([ -n "${CONFIG_MAX:-}" ] && [ "$rate" -ge "${CONFIG_MAX:-0}" ] 2>/dev/null && echo '（已达配置上限）' || echo '')" ;;
    esac
    fmtv="$(printf '%s\n' "$hp" | sed -n 's/^ *format *: *//p' | head -n1)"
    sbits="$(printf '%s' "$fmtv" | sed -n 's/^S\([0-9]*\)_.*/\1/p')"
    if [ -n "$sbits" ]; then
      want_b="${CONFIG_BITS:-32}"
      printf '      >>> 真正协商出的位深：%s  (%s bit)\n' "$fmtv" "$sbits"
      if [ "$sbits" -ge "$want_b" ] 2>/dev/null; then
        printf '      >>> 已达到配置的 %sbit 位深上限：模块的位深档位生效\n' "$want_b"
      else
        printf '      >>> 只有 %sbit，低于配置的 %sbit 上限\n' "$sbits" "$want_b"
        printf '          （可能是音源位深本来更低、App 没申请高解析、或档位没生效）\n'
      fi
    fi
    case "$(proc_of "${opid:-}")" in
      *audioserver*) NOTE_MODE="android" ;;
      *) [ -n "${opid:-}" ] && NOTE_MODE="app" ;;
    esac
    NOTE_RUN=yes
    printf '\n'
  done
done

# --- three-state verdict: "detection impossible" is not "not running" --------
if [ "$PCM_DIRS" = 0 ]; then
  D_VERDICT="D1"
  if [ "${D_DUMP_OK:-}" = yes ]; then
    printf '  【D1】/proc/asound 观察通道本机不可用（0 个 pcm 目录，内核未导出）。\n'
    printf '  → 这只是观察通道缺失，与模块是否生效无关；链路证据已由下方 5b/5c\n'
    printf '    完整捕获 —— 直接看那两段的结论即可，此条可忽略。\n'
  else
    printf '  【D1 判定】在 %s 下找到 0 个 pcm 目录 —— 本机内核没有导出\n' "$CARD_ROOT"
    printf '  /proc/asound/.../pcm*/sub* 这棵树。这是【内核没开这条观察通道】，\n'
    printf '  不是模块没生效，也不是检测脚本的问题 —— 改多少版结果都一样。\n'
    printf '  → 本机 D 层请以下面 5b 段（dumpsys，不依赖 /proc）为准。\n'
  fi
elif [ "$ANY_OPEN" = no ]; then
  D_VERDICT="D2"
  printf '  【D2 判定】找到 %s 个 pcm 目录，此刻全部 closed —— ALSA 上没有任何流。\n' "$PCM_DIRS"
  printf '  两种可能：\n'
  printf '    a) 跑检测的时候音乐是【暂停/停止】状态 → 开始播放并保持，再跑一次；\n'
  printf '    b) 正在播放，但音频被播放器自带 USB 驱动（独占）接管 —— 没经过 ALSA，\n'
  printf '       结合第 4b 段（usbfs 绑定数）和 5c 段的 App 判定确认。\n'
else
  D_VERDICT="D3"
  printf '  【D3 判定】有 %s 条 PCM 流处于打开状态，明细如上。\n' "$PCM_OPEN_N"
fi

# --- 5b. what dumpsys says the audio is routed to right now ------------------
printf '\n--- 5b. 当前音频路由（从 dumpsys 读，不需要 root；D1/D2 状态下以这段为准）---\n'
D2="$PROBE_TMP/.hifi_probe_dump2.txt"
USBF="$PROBE_TMP/.hifi_probe_usb.txt"
USBF_ACTIVE="$PROBE_TMP/.hifi_probe_usb_active.txt"
dumpsys media.audio_policy > "$D2" 2>/dev/null
USB_REC_N=0
USB_ACTIVE_N=0
USB_DIRECT=no
USB_MIXED=no
USB_HIFI=no
TGT_SEEN=no
ACT_UID=""; ACT_FMT=""; ACT_RATE=""; ACT_NAME=""
OUT_CHAN=""; OUT_FMT=""; OUT_RATE=""; OUT_BITS=""

uid2pkg() {
  u="$1"
  [ -n "$u" ] || return 0
  p="$(awk -v u="$u" '$2==u{print $1; exit}' /data/system/packages.list 2>/dev/null)"
  if [ -n "$p" ]; then printf '%s' "$p"; else printf 'uid:%s' "$u"; fi
}
app_name_of() {
  case "$1" in
    com.netease.cloudmusic*)  printf '网易云音乐' ;;
    com.tencent.qqmusic*)     printf 'QQ音乐' ;;
    com.hiby.music*|com.hiby*) printf '海贝音乐' ;;
    com.maxmpz.audioplayer*)  printf 'Poweramp' ;;
    com.lonelycatgames*)      printf 'UAPP' ;;
    com.apple.android.music)  printf 'Apple Music' ;;
    *)                        printf '' ;;
  esac
}
# FLOAT is the *app-side container*; what actually goes out on the wire is
# bounded by the highest bit depth the policy leaves enabled on the USB port.
bits_of_fmt() {
  case "$1" in
    *FLOAT*)
      case "${USB_POLICY_BITS:-0}" in
        32) printf 'float(32bit)' ;;
        24) printf '24bit (float 容器)' ;;
        16) printf '16bit (float 容器)' ;;
        *)  printf 'float 容器' ;;
      esac ;;
    *32_BIT*)      printf '32bit' ;;
    *8_24_BIT*|*24_BIT*) printf '24bit' ;;
    *16_BIT*)      printf '16bit' ;;
    *)             printf '未知位深' ;;
  esac
}
# channel name -- resolved against THIS phone's port names, not a fixed list
chan_of() {
  p="$1"
  while IFS= read -r d; do [ "$d" = "$p" ] && { printf "$(t probe.l5303)" "$p"; return; }; done <<EOF
$DIR_PORTS
EOF
  while IFS= read -r d; do [ "$d" = "$p" ] && { printf "$(t probe.l5304)" "$p"; return; }; done <<EOF
$MIX_PORTS
EOF
  case "$p" in
    *hifi*|*HiFi*) printf "$(t probe.l5305)" "$p"; return ;;
  esac
  printf "$(t probe.l5306)" "$p"
}
if [ ! -s "$D2" ]; then
  printf "$(t probe.l5307)"
else
  printf "$(t probe.l5308)" \
    "$(grep -c 'Global active count: [1-9]' "$D2" 2>/dev/null)"

  printf "$(t probe.l5309)"
  awk '/I\/O handle:/{c=0} /AudioTrack clients/{c=1} c && /uid [0-9]+; State:/{print "T|"$0} c && /AUDIO_FORMAT/{print "F|"$0}' "$D2" 2>/dev/null \
    | sed -n '1,40p' \
    | while IFS='|' read -r k line; do
        case "$k" in
          T) uid="$(printf '%s' "$line" | sed -n 's/.*uid \([0-9]*\).*/\1/p')"
             printf '    %s\n' "$line"
             [ -n "$uid" ] && printf '        └ uid %s = %s\n' "$uid" "$(uid2pkg "$uid")" ;;
          F) printf '        %s\n' "$line" ;;
        esac
      done

  # route records that go to USB: split into "N. Port ID:" blocks and keep the
  # ones mentioning AUDIO_DEVICE_OUT_USB.  The *active* ones are written to a
  # separate file, because a standby hifi/direct record also names a USB device
  # and would otherwise be mis-read as "playing through the passthrough".
  awk -v act="$USBF_ACTIVE" '
    /^[[:space:]]*Outputs \([0-9]+\)/ { o=1; next }
    o && /^[[:space:]]*Inputs \([0-9]+\)/ { o=0 }
    o && /^[[:space:]]*[0-9]+\.[[:space:]]*Port ID:/ {
      if (rec != "" && rec ~ /AUDIO_DEVICE_OUT_USB/) {
        print rec "\n==END=="
        if (rec ~ /Global active count: [1-9]/) print rec > act
      }
      rec=$0; next }
    o && rec != "" { rec = rec "\n" $0 }
    END {
      if (rec != "" && rec ~ /AUDIO_DEVICE_OUT_USB/) {
        print rec "\n==END=="
        if (rec ~ /Global active count: [1-9]/) print rec > act
      }
    }
  ' "$D2" > "$USBF" 2>/dev/null

  USB_REC_N="$(grep -c '^==END==$' "$USBF" 2>/dev/null)"
  case "$USB_REC_N" in ''|*[!0-9]*) USB_REC_N=0 ;; esac
  USB_ACTIVE_N="$(awk '/Global active count: [1-9]/{n++} END{print n+0}' "$USBF" 2>/dev/null)"
  case "$USB_ACTIVE_N" in ''|*[!0-9]*) USB_ACTIVE_N=0 ;; esac

  while IFS= read -r d; do
    [ -n "$d" ] || continue
    grep -qE "\"$d\"|name: *$d([ ;]|$)" "$USBF_ACTIVE" 2>/dev/null && USB_DIRECT=yes
  done <<EOF
$DIR_PORTS
EOF
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    grep -qE "\"$m\"|name: *$m([ ;]|$)" "$USBF_ACTIVE" 2>/dev/null && USB_MIXED=yes
  done <<EOF
$MIX_PORTS
EOF
  grep -qiE 'direct_pcm|AUDIO_OUTPUT_FLAG_DIRECT' "$USBF_ACTIVE" 2>/dev/null && USB_DIRECT=yes
  grep -qiE 'deep_buffer|low_latency|primary output|primary_out' "$USBF_ACTIVE" 2>/dev/null && USB_MIXED=yes
  grep -qi 'hifi' "$USBF_ACTIVE" 2>/dev/null && USB_HIFI=yes

  # ----------------------------------------------------------------- 5b+
  # ALSO scan every active output (regardless of USB) and bucket its device
  # type so we can answer "is anything at all playing?" when no DAC is plugged
  # in.  v1.9 [7] segment used to incorrectly warn "no audio in playback"
  # while music apps were playing through the loudspeaker (no DAC connected).
  # Two passes:
  #   (a) dumpsys media.audio_policy (when it has the classic Outputs section)
  #   (b) dumpsys audio -- AudioPlaybackConfiguration.state:started counts, plus
  #       the AudioSystemAdapter device cache which lists every routable device
  # Buckets we care about:
  #   SPK_ACTIVE_N    -> SPEAKER (any flag combo, excluding SAFE)
  #   EARPIECE_ACTIVE_N -> EARPIECE
  #   WIRED_ACTIVE_N  -> WIRED_*
  SPK_ACTIVE_N=0; EARPIECE_ACTIVE_N=0; WIRED_ACTIVE_N=0
  PHONE_ACTIVE_N=0  # loudspeaker + earpiece combined (the user's phone output)
  MEDIA_PLAYING_N=0  # count of started USAGE_MEDIA AudioPlaybackConfigurations
  DUMP_B="$PROBE_TMP/.hifi_probe_dump_audio.txt"
  BUCKETS_F="$PROBE_TMP/.hifi_probe_audio_buckets.txt"
  dumpsys audio 2>/dev/null > "$DUMP_B"
  # (a) dumpsys media.audio_policy -- still useful on QTI/AIDL where it's not empty
  awk -v d2="$D2" '
    /^[[:space:]]*Outputs \([0-9]+\)/ { o=1; next }
    o && /^[[:space:]]*Inputs \([0-9]+\)/ { o=0 }
    o && /^[[:space:]]*[0-9]+\.[[:space:]]*Port ID:/ {
      if (rec != "") {
        if (rec ~ /Global active count: [1-9]/) print rec "\n==END=="
      }
      rec=$0; next
    }
    o && rec != "" { rec = rec "\n" $0 }
    END { if (rec != "" && rec ~ /Global active count: [1-9]/) print rec "\n==END==" }
  ' "$D2" 2>/dev/null | awk '
    /^==END==$/ { if (rec != "") process(); rec=""; next }
    { rec = rec (rec != "" ? "\n" : "") $0 }
    END { if (rec != "") process() }
    function process() {
      ty = ""
      if (match(rec, /type:[A-Za-z_]+/)) ty = substr(rec, RSTART+5, RLENGTH-5)
      if (ty == "") return
      if (ty ~ /SPEAKER/ && ty !~ /SAFE/) spk_n++
      else if (ty ~ /EARPIECE/) epc_n++
      else if (ty ~ /WIRED_/) wired_n++
    }
    END {
      print "SPK=" spk_n + 0
      print "EARPIECE=" epc_n + 0
      print "WIRED=" wired_n + 0
    }
  ' > "$BUCKETS_F" 2>/dev/null
  # (b) dumpsys audio -- scan all places that hint at the routing target:
  #     * AudioPlaybackConfiguration.state:started + usage=USAGE_MEDIA      -> app
  #       is playing media right now (regardless of output device)
  #     * AudioSystemAdapter.mDevicesForAttrCache entries with type:speaker /
  #       earpiece -> these are the device caches the system will route USAGE_MEDIA
  #       to when no DAC is connected; if they say "speaker" we know the
  #       loudspeaker is the live target even if media.audio_policy is empty.
  MEDIA_PLAYING_N="$(awk '
    /AudioPlaybackConfiguration .*state:started/ {
      block = $0
      next_line = 1
      while (next_line && getline nxt > 0) {
        if (nxt ~ /state:paused/) { next_line = 0; break }
        if (nxt ~ /usage=USAGE_MEDIA/) { media_n++; next_line = 0; break }
      }
    }
    END { print media_n + 0 }
  ' "$DUMP_B" 2>/dev/null)"
  case "$MEDIA_PLAYING_N" in ''|*[!0-9]*) MEDIA_PLAYING_N=0 ;; esac
  # also count any active speaker/earpiece/wired device routed by the system
  AUDIO_ROUTE_ACTIVE="$(awk '
    /AudioDeviceAttributes:/ {
      # the next line(s) describe the routing: type:speaker / earpiece / wired_*
      t = ""
      if (getline ln > 0) {
        if (match(ln, /type:[A-Za-z_]+/)) t = substr(ln, RSTART+5, RLENGTH-5)
        else t = ""
      }
      if (t == "") next
      if (t ~ /SPEAKER/ && t !~ /SAFE/) spk_n++
      else if (t ~ /EARPIECE/) epc_n++
      else if (t ~ /WIRED_/) wired_n++
    }
    END { print spk_n+0, epc_n+0, wired_n+0 }
  ' "$DUMP_B" 2>/dev/null)"
  AUDIO_SPK=$(echo "$AUDIO_ROUTE_ACTIVE" | awk '{print $1}')
  AUDIO_EPC=$(echo "$AUDIO_ROUTE_ACTIVE" | awk '{print $2}')
  AUDIO_WIRED=$(echo "$AUDIO_ROUTE_ACTIVE" | awk '{print $3}')
  case "$AUDIO_SPK" in ''|*[!0-9]*) AUDIO_SPK=0 ;; esac
  case "$AUDIO_EPC" in ''|*[!0-9]*) AUDIO_EPC=0 ;; esac
  case "$AUDIO_WIRED" in ''|*[!0-9]*) AUDIO_WIRED=0 ;; esac
  if [ -r "$BUCKETS_F" ]; then
    A_SPK="$(sed -n 's/^SPK=//p' "$BUCKETS_F" | head -1)"
    A_EPC="$(sed -n 's/^EARPIECE=//p' "$BUCKETS_F" | head -1)"
    A_WIRED="$(sed -n 's/^WIRED=//p' "$BUCKETS_F" | head -1)"
    case "$A_SPK" in ''|*[!0-9]*) A_SPK=0 ;; esac
    case "$A_EPC" in ''|*[!0-9]*) A_EPC=0 ;; esac
    case "$A_WIRED" in ''|*[!0-9]*) A_WIRED=0 ;; esac
    SPK_ACTIVE_N=$(( ${A_SPK:-0} > ${AUDIO_SPK:-0} ? ${A_SPK:-0} : ${AUDIO_SPK:-0} ))
    EARPIECE_ACTIVE_N=$(( ${A_EPC:-0} > ${AUDIO_EPC:-0} ? ${A_EPC:-0} : ${AUDIO_EPC:-0} ))
    WIRED_ACTIVE_N=$(( ${A_WIRED:-0} > ${AUDIO_WIRED:-0} ? ${A_WIRED:-0} : ${AUDIO_WIRED:-0} ))
  fi
  PHONE_ACTIVE_N=$((SPK_ACTIVE_N + EARPIECE_ACTIVE_N))
  printf "$(t probe.l5310)" \
    "$PHONE_ACTIVE_N" "$SPK_ACTIVE_N" "$EARPIECE_ACTIVE_N" "$WIRED_ACTIVE_N" "$MEDIA_PLAYING_N"
  rm -f "$BUCKETS_F" 2>/dev/null
  rm -f "$DUMP_B" 2>/dev/null

  printf "$(t probe.l5311)" "$USB_REC_N" "$USB_ACTIVE_N"
  grep -v '^==END==$' "$USBF" 2>/dev/null | sed 's/^/    /' | head -40
  if [ "${USBFS_N:-0}" -gt 0 ] 2>/dev/null; then
    printf "$(t probe.l5312)"
    printf '      上面这些"活动输出"是 HAL 缓存的幽灵路由 / App 伴生流 —— 不代表真实路径。\n'
  fi
  printf "$(t probe.l5313)"
  printf "$(t probe.l5314)"

  # ================================================== 5c. channel verdict
  printf "$(t probe.l5315)"
  for u in $(awk '/AudioTrack clients/{c=1} c && /uid [0-9]+; State:/{print}' "$D2" 2>/dev/null \
             | sed -n 's/.*uid \([0-9]*\).*/\1/p' | sort -u); do
    p="$(uid2pkg "$u")"
    nm="$(app_name_of "$p")"
    [ -n "$nm" ] || continue
    TGT_SEEN=yes
    printf "$(t probe.l5316)" "$nm" "$p"
  done
  [ "$TGT_SEEN" = yes ] || printf "$(t probe.l5317)"

  printf "$(t probe.l5318)"
  if [ "${USBFS_N:-0}" -gt 0 ] 2>/dev/null; then
    # the usbfs evidence outranks the dumpsys active outputs
    printf "$(t probe.l5319)" "${USBFS_N:-0}"
    printf "$(t probe.l5320)"
    printf "$(t probe.l5321)"
    printf "$(t probe.l5322)"
    printf "$(t probe.l5323)"
    printf "$(t probe.l5324)"
  elif [ "$USB_ACTIVE_N" -gt 0 ] 2>/dev/null; then
    if [ "$USB_DIRECT" = yes ]; then
      printf "$(t probe.l5325)" "$(ports_disp "$DIR_PORTS" direct)"
      printf "$(t probe.l5326)"
    elif [ "$USB_HIFI" = yes ]; then
      printf "$(t probe.l5327)"
      printf "$(t probe.l5328)"
      printf "$(t probe.l5329)"
    elif [ "$USB_MIXED" = yes ]; then
      printf "$(t probe.l5330)" "$(ports_disp "$MIX_PORTS" deep_buffer/low_latency)"
      printf "$(t probe.l5331)"
      printf "$(t probe.l5332)"
      printf '      模块对混音路径的作用只是"混音率对齐免重采样"，给不了 24bit。\n'
    else
      printf "$(t probe.l5333)"
    fi
  else
    printf "$(t probe.l5334)"
    if [ "$TGT_SEEN" = yes ]; then
      printf "$(t probe.l5335)"
      printf "$(t probe.l5336)"
    else
      printf "$(t probe.l5337)"
    fi
  fi

  printf '\n  "感觉不到提升"的常见机制原因（不是模块坏了）：\n'
  printf "$(t probe.l5338)"
  printf "$(t probe.l5339)"
  printf "$(t probe.l5340)"
  printf "$(t probe.l5341)"
  printf "$(t probe.l5342)"
  printf "$(t probe.l5343)"
  printf "$(t probe.l5344)"

  # ------------------------------------------------- 速览数据采集（第 7 段用）
  act_lines="$(awk '/AudioTrack clients/{c=1} c && /uid [0-9]+; State: Active/{f=1; print; next} f && /AUDIO_FORMAT/{print; exit}' "$D2" 2>/dev/null)"
  ACT_UID="$(printf '%s\n' "$act_lines" | sed -n 's/.*uid \([0-9]*\).*/\1/p' | head -n1)"
  ACT_FMT="$(printf '%s\n' "$act_lines" | sed -n 's/.*\(AUDIO_FORMAT_[A-Z0-9_]*\).*/\1/p' | tail -n1)"
  ACT_RATE="$(printf '%s\n' "$act_lines" | sed -n 's/.*AUDIO_FORMAT_[A-Z0-9_]*; *\([0-9]*\).*/\1/p' | tail -n1)"
  if [ -n "$ACT_UID" ]; then
    act_pkg="$(uid2pkg "$ACT_UID")"
    act_nm="$(app_name_of "$act_pkg")"
    if [ -n "$act_nm" ]; then ACT_NAME="$act_nm(${act_pkg})"; else ACT_NAME="$act_pkg"; fi
  fi
  if [ "$USB_ACTIVE_N" -gt 0 ] 2>/dev/null; then
    out_lines="$(awk '
      /^[[:space:]]*[0-9]+\.[[:space:]]*Port ID:/ { inrec=1; iop=""; fmt="" }
      inrec && /IOProfile/ && iop == "" { iop=$0 }
      inrec && /AUDIO_FORMAT_[A-Z0-9_]*; *[0-9]+/ && fmt == "" { fmt=$0 }
      inrec && /Global active count: [1-9]/ { print iop; print fmt; exit }
    ' "$USBF" 2>/dev/null)"
    OUT_CHAN="$(printf '%s\n' "$out_lines" | sed -n 's/.*IOProfile *name: *\([^;]*\).*/\1/p' | head -n1)"
    OUT_FMT="$(printf '%s\n' "$out_lines" | sed -n 's/.*\(AUDIO_FORMAT_[A-Z0-9_]*\).*/\1/p' | tail -n1)"
    OUT_RATE="$(printf '%s\n' "$out_lines" | sed -n 's/.*AUDIO_FORMAT_[A-Z0-9_]*; *\([0-9]*\).*/\1/p' | tail -n1)"
    OUT_BITS="$(bits_of_fmt "$OUT_FMT")"
    [ -n "$OUT_CHAN" ] && OUT_CHAN="$(chan_of "$OUT_CHAN")"
  else
    # 无 USB 小尾巴或未激活 USB 时：从 dumpsys 抓取扬声器 / 3.5mm 耳机活跃通道的真实格式与采样率
    # 无 USB 小尾巴时：从 dumpsys 抓取扬声器 / 3.5mm 耳机活跃通道的真实格式与采样率
    built_lines="$(awk '
      /^[[:space:]]*Outputs \([0-9]+\)/ { o=1; next }
      o && /^[[:space:]]*Inputs \([0-9]+\)/ { o=0 }
      o && /^[[:space:]]*[0-9]+\.[[:space:]]*Port ID:/ {
        if (rec != "" && rec ~ /AUDIO_DEVICE_OUT_(SPEAKER|EARPIECE|WIRED)/) {
          if (rec ~ /Global active count: [1-9]/) { print rec; exit }
        }
        rec=$0; next
      }
      o && rec != "" { rec = rec "\n" $0 }
      END {
        if (rec != "" && rec ~ /AUDIO_DEVICE_OUT_(SPEAKER|EARPIECE|WIRED)/ && rec ~ /Global active count: [1-9]/) {
          print rec
        }
      }
    ' "$D2" 2>/dev/null)"
    if [ -z "$built_lines" ]; then
      built_lines="$(awk '
        /^[[:space:]]*Outputs \([0-9]+\)/ { o=1; next }
        o && /^[[:space:]]*Inputs \([0-9]+\)/ { o=0 }
        o && /^[[:space:]]*[0-9]+\.[[:space:]]*Port ID:/ {
          if (rec != "" && rec ~ /AUDIO_DEVICE_OUT_(SPEAKER|EARPIECE|WIRED)/ && rec ~ /IOProfile name:(primary output|deep_buffer)/) {
            print rec; exit
          }
          rec=$0; next
        }
        o && rec != "" { rec = rec "\n" $0 }
        END {
          if (rec != "" && rec ~ /AUDIO_DEVICE_OUT_(SPEAKER|EARPIECE|WIRED)/ && rec ~ /IOProfile name:(primary output|deep_buffer)/) {
            print rec
          }
        }
      ' "$D2" 2>/dev/null)"
    fi
    if [ -n "$built_lines" ]; then
      BUILT_CHAN="$(printf '%s\n' "$built_lines" | sed -n 's/.*IOProfile *name: *\([^;]*\).*/\1/p' | head -n1)"
      BUILT_FMT="$(printf '%s\n' "$built_lines" | sed -n 's/.*\(AUDIO_FORMAT_[A-Z0-9_]*\).*/\1/p' | head -n1)"
      BUILT_RATE="$(printf '%s\n' "$built_lines" | sed -n 's/.*AUDIO_FORMAT_[A-Z0-9_]*; *\([0-9]*\).*/\1/p' | head -n1)"
      BUILT_DEV="$(printf '%s\n' "$built_lines" | sed -n 's/.*Devices: *{\(AUDIO_DEVICE_OUT_[A-Z0-9_]*\).*/\1/p' | head -n1)"
      BUILT_BITS="$(bits_of_fmt "$BUILT_FMT")"
      case "$BUILT_DEV" in
        *SPEAKER*) BUILT_DEV_NAME="$(t probe.l5345)" ;;
        *WIRED_HEADSET*|*WIRED_HEADPHONE*) BUILT_DEV_NAME="$(t probe.l5346)" ;;
        *EARPIECE*) BUILT_DEV_NAME="$(t probe.l5347)" ;;
        *) BUILT_DEV_NAME="$(t probe.l5348)" ;;
      esac
    fi
  fi
fi
rm -f "$D2" "$USBF" "$USBF_ACTIVE" 2>/dev/null

# ================== 6. who holds the dongle
sec 6 "$(t probe.l5349)"
USB_LS="$(ls -l /proc/[0-9]*/fd 2>/dev/null | grep '/dev/bus/usb' || true)"
if [ -z "$USB_LS" ]; then
  printf "$(t probe.l5350)"
  printf '  注意：/proc/PID/fd 可能被 hidepid 限制，这里"空"不一定代表真的没人占。\n'
  printf "$(t probe.l5351)"
else
  printf "$(t probe.l5352)"
  printf '%s\n' "$USB_LS" \
    | sed -n 's#.*/proc/\([0-9]*\)/fd/.*-> */dev/bus/usb/.*#\1#p' \
    | sort -u | while read -r p; do
      [ -n "$p" ] || continue
      n="$(proc_of "$p")"
      case "$n" in
        *usbd*|*vold*|*init*|*zygote*) tag="$(t probe.l5353)" ;;
        *audioserver*)                 tag="$(t probe.l5354)" ;;
        *)                             tag="$(t probe.l5355)" ;;
      esac
      printf '    pid %-7s %s %s\n' "$p" "$n" "$tag"
    done
fi

printf "$(t probe.l5356)"
printf "$(t probe.l5357)"
printf "$(t probe.l5358)"
printf "$(t probe.l5359)"
printf "$(t probe.l5360)"

# ==================================================================== 结论
sec 7 "$(t probe.l5361)"

# ---- ⑧ 混音率健康：QTI AIDL 方言探测（供速览 ⑧ 使用，纯读）-------------------
# QTI AIDL 方言的 DSP 混音通路把硬件时钟粒度锁在 48k（5ms = 240 帧 @48k）。
# 混音率声明成 44100 后 AudioFlinger 会以 192 帧周期切流，与 DSP 的 5ms 窗口
# 每周期错位 0.65ms → 周期性滑码补偿 = 扬声器"噗噗"杂音（一加13 真机验证）。
# MTK / HIDL 方言下内核 mixer 声明什么跑什么，44.1k 全链干净（xaga 验证）。
# 方言判定与控制器 bin/hifi 的 is_qti_aidl() 同源，两个证据任一命中即算 AIDL：
#   1. dumpsys media.audio_policy 的 Config source 提到 AIDL；
#   2. 本机策略 XML 使用 pcmType=" 属性（QTI AIDL 方言）。
AIDL_EVID=""
AIDL_DUMP_FLINGER=""
_cs8="$(dumpsys media.audio_policy 2>/dev/null | sed -n 's/.*Config source: *//p' | head -n1 | tr -d '\r')"
case "$_cs8" in
  *[Aa][Ii][Dd][Ll]*) AIDL_EVID="Config source: $_cs8" ;;
esac
if [ -z "$AIDL_EVID" ]; then
  for _f8 in $POLICY_FILES; do
    [ -f "$_f8" ] || continue
    grep -q 'pcmType="' "$_f8" 2>/dev/null && { AIDL_EVID="策略 XML 使用 pcmType 方言: $_f8"; break; }
  done
  [ -z "$AIDL_EVID" ] && for _f8 in /odm/etc/audio/audio_module_config_primary.xml \
                                  /vendor/etc/audio/audio_policy_configuration.xml \
                                  /vendor/etc/audio/audio_module_config_primary.xml; do
    [ -f "${POLICY_ROOT:-}$_f8" ] || continue
    grep -q 'pcmType="' "${POLICY_ROOT:-}$_f8" 2>/dev/null && { AIDL_EVID="策略 XML 使用 pcmType 方言: $_f8"; break; }
  done
fi
# HAL frame count 只在真机播放时可读；抓一次全文，速览 ⑧ 按需解析。
# 读不到（无 root / 未播放）不算失败，只降级为"读不到"提示。
[ -n "$AIDL_EVID" ] && AIDL_DUMP_FLINGER="$(dumpsys media.audio_flinger 2>/dev/null | tr -d '\r')"
unset _cs8 _f8

if [ -z "${MODDIR:-}" ]; then
  MODDIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." 2>/dev/null && pwd)"
fi
mod_ver="$(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null | head -n1)"
if [ -z "$mod_ver" ] && [ -n "$POLICY_FILES" ]; then
  mod_ver="$(grep -h -o "$MARKER v[0-9.]*" $POLICY_FILES 2>/dev/null | head -n1 | sed "s/^$MARKER //")"
fi
fmt_khz() {
  case "${1:-}" in
    ''|*[!0-9]*) printf '%s' "${1:-?}" ;;
    *) awk -v r="$1" 'BEGIN { if (r % 1000 == 0) printf "%d kHz", r/1000; else printf "%.1f kHz", r/1000 }' ;;
  esac
}

if [ "$APPLIED" = yes ]; then
  if [ "$IS_EN" = 1 ]; then
    MOUNT_LINE="✅ Active ($MOUNTED_N policy file(s) · Direct $(fmt_khz "${CONFIG_MAX:-?}") / ${CONFIG_BITS:-?}bit · Mixer $(fmt_khz "${CONFIG_MIX:-?}"))"
  else
    MOUNT_LINE="✅ 已生效（已挂载 $MOUNTED_N 个策略文件 · 直通上限 $(fmt_khz "${CONFIG_MAX:-?}") / ${CONFIG_BITS:-?}bit · 混音 $(fmt_khz "${CONFIG_MIX:-?}")）"
  fi
elif [ -n "$POLICY_FILES" ]; then
  MOUNT_LINE="$(msg2 '❌ 未生效（策略文件未挂载，请点击「应用并生效」）' '❌ Inactive (policy not mounted — tap Apply to activate)')"
else
  MOUNT_LINE="$(msg2 '❌ 未发现可修改的音频策略文件' '❌ No patchable audio policy file found')"
fi

if [ -n "$ACT_UID" ]; then
  if [ "$IS_EN" = 1 ]; then
    CLIENT_LINE="${ACT_NAME:-uid:$ACT_UID} requesting $(fmt_khz "${ACT_RATE:-?}") (${ACT_FMT:-?})"
  else
    CLIENT_LINE="${ACT_NAME:-uid:$ACT_UID} 请求 $(fmt_khz "${ACT_RATE:-?}")（${ACT_FMT:-?}）"
  fi
else
  CLIENT_LINE="$(msg2 '当前未检测到正在播放的音频流（请边放歌边校验）' 'No active playback detected (play music while checking)')"
fi

DAC_BRIEF=""
if [ -n "${DAC_MODEL:-}" ] && [ "${DAC_MAX_HZ:-0}" -gt 0 ] 2>/dev/null; then
  DAC_BRIEF="${DAC_MODEL} ($(msg2 '最高支持 ' 'max ')$(fmt_khz "$DAC_MAX_HZ"))"
elif [ -n "${DAC_MODEL:-}" ]; then
  DAC_BRIEF="${DAC_MODEL}"
fi

if [ "${USBFS_N:-0}" -gt 0 ] 2>/dev/null; then
  OUTPUT_LINE="$(msg2 "播放器独占 USB 驱动直连 DAC（usbfs ×${USBFS_N}）" "App exclusive USB driver direct to DAC (usbfs ×${USBFS_N})")"
  VERDICT_LINE="$(msg2 'ℹ️ 当前由播放器自带 USB 驱动直连解码器，已绕开安卓音频栈（本模块不介入，以解码器显示为准）' 'ℹ️ Player USB exclusive driver is bypassing the Android audio stack directly to your DAC (module not in path)')"
elif [ -n "$OUT_FMT" ]; then
  if [ "$IS_EN" = 1 ]; then
    OUTPUT_LINE="${OUT_CHAN:-USB Output} → ${OUT_BITS:-?} @ $(fmt_khz "${OUT_RATE:-?}")${DAC_BRIEF:+ · $DAC_BRIEF}"
  else
    OUTPUT_LINE="${OUT_CHAN:-USB 输出} → ${OUT_BITS:-?} @ $(fmt_khz "${OUT_RATE:-?}")${DAC_BRIEF:+ · $DAC_BRIEF}"
  fi
  if [ "$APPLIED" != yes ]; then
    VERDICT_LINE="$(msg2 '❌ 模块未挂载：当前走系统原厂策略，请先点击「应用并生效」' '❌ Module not mounted: running stock policy — tap Apply first')"
  elif [ -n "$ACT_RATE" ] && [ -n "$OUT_RATE" ] && [ "$ACT_RATE" -gt "$OUT_RATE" ] 2>/dev/null; then
    if [ "${USB_MIXED:-no}" = yes ]; then
      if [ "$IS_EN" = 1 ]; then
        VERDICT_LINE="⚠️ Downsampled via mixer: App requested $(fmt_khz "$ACT_RATE"), but output fell back to mixer $(fmt_khz "$OUT_RATE") (${OUT_CHAN:-mixer}). Re-apply the module or enable Hi-Res/Direct output in your player."
      else
        VERDICT_LINE="⚠️ 走混音通道被降采样：App 请求 $(fmt_khz "$ACT_RATE")，实际回落到混音通道 $(fmt_khz "$OUT_RATE")（${OUT_CHAN:-混音}）。请重新点击「应用并生效」，或在播放器内开启高解析/直通输出。"
      fi
    elif [ "${DAC_MAX_HZ:-0}" -gt 0 ] && [ "$OUT_RATE" -lt "$DAC_MAX_HZ" ] && [ "$ACT_RATE" -le "$DAC_MAX_HZ" ] 2>/dev/null; then
      if [ "$IS_EN" = 1 ]; then
        VERDICT_LINE="⚠️ Output capped below DAC limit: App requested $(fmt_khz "$ACT_RATE"), DAC supports $(fmt_khz "$DAC_MAX_HZ"), but output is $(fmt_khz "$OUT_RATE"). Check your Direct Ceiling / HiFi Rate setting and re-apply."
      else
        VERDICT_LINE="⚠️ 未达到解码器能力上限：App 请求 $(fmt_khz "$ACT_RATE")，解码器支持 $(fmt_khz "$DAC_MAX_HZ")，但实际仅输出 $(fmt_khz "$OUT_RATE")（并非硬件上限）。请检查直通上限 / HiFi 通道率设置并重新应用。"
      fi
    else
      if [ "$IS_EN" = 1 ]; then
        VERDICT_LINE="✅ Working (DAC hardware ceiling): App requested $(fmt_khz "$ACT_RATE"), output at ${OUT_BITS:-?} / $(fmt_khz "$OUT_RATE") (max supported by this DAC)."
      else
        VERDICT_LINE="✅ 模块已生效（受解码器硬件上限限制）：App 请求 $(fmt_khz "$ACT_RATE")，已按解码器最高能力 ${OUT_BITS:-?} / $(fmt_khz "$OUT_RATE") 输出。"
      fi
    fi
  elif [ -n "$ACT_RATE" ] && [ -n "$OUT_RATE" ] && [ "$ACT_RATE" = "$OUT_RATE" ] 2>/dev/null; then
    if [ "$IS_EN" = 1 ]; then
      VERDICT_LINE="✅ Working · Bit-rate aligned: App and USB output both at ${OUT_BITS:-?} @ $(fmt_khz "$OUT_RATE") (zero resampling)."
    else
      VERDICT_LINE="✅ 模块已生效 · 零重采样：音源与 USB 实际输出一致（${OUT_BITS:-?} @ $(fmt_khz "$OUT_RATE")），无降采样也无升采样。"
    fi
  elif [ -n "$ACT_RATE" ] && [ -n "$OUT_RATE" ] && [ "$ACT_RATE" -lt "$OUT_RATE" ] 2>/dev/null; then
    if [ -n "${CONFIG_HIFI:-}" ] && [ "${CONFIG_HIFI}" != "auto" ] && [ "${CONFIG_HIFI}" = "$OUT_RATE" ]; then
      if [ "$IS_EN" = 1 ]; then
        VERDICT_LINE="✅ Working (HiFi port pinned to $(fmt_khz "$OUT_RATE")): $(fmt_khz "$ACT_RATE") track is upsampled to $(fmt_khz "$OUT_RATE"). Set HiFi Rate to auto if you want rate switching per track."
      else
        VERDICT_LINE="✅ 模块已生效（HiFi 通道已锁定 $(fmt_khz "$OUT_RATE")）：当前 $(fmt_khz "$ACT_RATE") 音源无损升采样至 $(fmt_khz "$OUT_RATE") 输出；如需随曲目自动切换请将 HiFi 通道率设为 auto。"
      fi
    else
      if [ "$IS_EN" = 1 ]; then
        VERDICT_LINE="✅ Working (upsampled): App $(fmt_khz "$ACT_RATE") → USB ${OUT_BITS:-?} @ $(fmt_khz "$OUT_RATE"). For zero resampling on $(fmt_khz "$ACT_RATE") tracks, align Mixer Rate to $(fmt_khz "$ACT_RATE")."
      else
        VERDICT_LINE="✅ 模块已生效（无损升采样）：音源 $(fmt_khz "$ACT_RATE") → USB ${OUT_BITS:-?} @ $(fmt_khz "$OUT_RATE")。若希望此类曲目零重采样，可将混音率对齐到 $(fmt_khz "$ACT_RATE")。"
      fi
    fi
  else
    if [ "$IS_EN" = 1 ]; then
      VERDICT_LINE="✅ Active USB output: ${OUT_CHAN:-USB} ${OUT_BITS:-?} @ $(fmt_khz "${OUT_RATE:-?}")"
    else
      VERDICT_LINE="✅ 模块已生效：正在通过 ${OUT_CHAN:-USB} 以 ${OUT_BITS:-?} @ $(fmt_khz "${OUT_RATE:-?}") 输出。"
    fi
  fi
elif [ -n "${BUILT_RATE:-}" ] && [ -n "${BUILT_BITS:-}" ]; then
  spk_brief=""
  [ "${SPK_ACTIVE_N:-0}" -gt 0 ] && spk_brief="$spk_brief $(msg2 '扬声器' 'Speaker')"
  [ "${EARPIECE_ACTIVE_N:-0}" -gt 0 ] && spk_brief="$spk_brief $(msg2 '听筒' 'Earpiece')"
  [ "${WIRED_ACTIVE_N:-0}" -gt 0 ] && spk_brief="$spk_brief $(msg2 '3.5mm 耳机' '3.5mm Wired')"
  [ -z "$spk_brief" ] && spk_brief="$(msg2 '内置声卡' 'Built-in Audio')"
  OUTPUT_LINE="${BUILT_DEV_NAME:-$spk_brief} (${BUILT_CHAN:-mix}) → ${BUILT_BITS} @ $(fmt_khz "${BUILT_RATE}")"
  if [ "$IS_EN" = 1 ]; then
    VERDICT_LINE="✅ Module ready (no USB DAC plugged in): ${BUILT_DEV_NAME:-$spk_brief} playing at ${BUILT_BITS} @ $(fmt_khz "${BUILT_RATE}")."
  else
    VERDICT_LINE="✅ 模块已就绪（未插小尾巴）：当前由 ${BUILT_DEV_NAME:-$spk_brief} 以 ${BUILT_BITS} @ $(fmt_khz "${BUILT_RATE}") 输出。"
  fi
elif [ "${NOTE_RUN:-no}" = yes ]; then
  OUTPUT_LINE="$(msg2 '已检测到 ALSA 活动流（明细见「实时通路」折叠段）' 'Active ALSA stream detected (expand Live Path for details)')"
  VERDICT_LINE="$(msg2 '✅ 检测到实时音频输出，详情见下方「实时通路」' '✅ Live audio output detected — expand Live Path below for details')"
elif [ "${PHONE_ACTIVE_N:-0}" -gt 0 ] || [ "${MEDIA_PLAYING_N:-0}" -gt 0 ] 2>/dev/null; then
  spk_brief=""
  [ "${SPK_ACTIVE_N:-0}" -gt 0 ] && spk_brief="$spk_brief $(msg2 '扬声器' 'Speaker')"
  [ "${EARPIECE_ACTIVE_N:-0}" -gt 0 ] && spk_brief="$spk_brief $(msg2 '听筒' 'Earpiece')"
  [ "${WIRED_ACTIVE_N:-0}" -gt 0 ] && spk_brief="$spk_brief $(msg2 '3.5mm 耳机' '3.5mm Wired')"
  [ -z "$spk_brief" ] && spk_brief="$(msg2 '手机内置扬声器' 'Phone Speaker')"
  OUTPUT_LINE="$(msg2 "正在通过 ${spk_brief} 播放（未插 USB 小尾巴）" "Playing via ${spk_brief} (no USB DAC connected)")"
  VERDICT_LINE="$(msg2 "ℹ️ 未连接小尾巴：当前通过 ${spk_brief} 播放，插上小尾巴播放音乐后再校验即可查看直通状态。" "ℹ️ No USB DAC connected: playing via ${spk_brief}. Plug in your USB DAC while playing music to verify passthrough.")"
else
  OUTPUT_LINE="$(msg2 '当前无正在播放的音频流' 'No active audio stream')"
  VERDICT_LINE="$(msg2 'ℹ️ 请先开始播放一首音乐（保持播放状态），再点击「开始校验」即可看到实际输出采样率与位深。' 'ℹ️ Start playing a track first (keep it playing), then tap Run Check to see the live output rate and bit depth.')"
fi

printf '%s\n' "=============================================="
printf '%s\n' "$(msg2 '① 模块状态 : ' '① Module   : ')$MOUNT_LINE"
printf '%s\n' "$(msg2 '② 当前音源 : ' '② Source   : ')$CLIENT_LINE"
printf '%s\n' "$(msg2 '③ 实际输出 : ' '③ Output   : ')$OUTPUT_LINE"
printf '%s\n' "$(msg2 '④ 最终结论 : ' '④ Verdict  : ')$VERDICT_LINE"

# Only show extra status lines when the user actually enabled those features or
# when an active warning/protection needs attention (keeps normal output clean).
if [ "${CONFIG_SPK:-auto}" != "auto" ] || [ "${CONFIG_SPKBITS:-16}" != "16" ]; then
  printf '%s\n' "$(msg2 '⑤ 扬声器   : ' '⑤ Speaker  : ')${SPK_VERDICT:-$(msg2 '未校验' 'Not checked')}"
fi
if [ "$SPK_DSP_WANT" != "16" ] || [ -n "$SPK_DSP_LIVE" ]; then
  if [ "$IS_EN" = 1 ]; then
    printf '%s\n' "⑥ DSP Bit-Width : live=${CONFIG_DSPBITS:-off} (target ${SPK_DSP_WANT}) — NOTE: may affect Bluetooth LE Audio (LC3) game mode; set 16 (off) if affected"
  else
    printf '%s\n' "⑥ DSP 位宽强制 : ${CONFIG_DSPBITS:-未设置}（期望 ${SPK_DSP_WANT}）—— ${SPK_DSP_VERDICT}（注意：若蓝牙 LC3 游戏音质异常请改回 16 关闭）"
  fi
fi
if [ "$P0_MODE" != "normal" ] || [ "${P0_BF_N:-0}" -gt 0 ] 2>/dev/null; then
  if [ "$IS_EN" = 1 ]; then
    printf '%s\n' "⚠️ Boot Safety Net : mode=${P0_MODE}, bootfail=${P0_BF_N} — re-apply after boot if needed"
  else
    printf '%s\n' "⚠️ 开机保护提示 : 当前处于 ${P0_MODE} 模式（连续异常计数 ${P0_BF_N}），如需重新激活请点「应用并生效」"
  fi
fi
if [ "$CONFIG_MIX" = 44100 ] && [ -n "$AIDL_EVID" ]; then
  if [ "$IS_EN" = 1 ]; then
    printf '%s\n' "⚠️ Mixer 44.1 kHz Warning : Qualcomm AIDL DSP locks speaker clock to 48 kHz; if you hear pops, switch Mixer Rate to 48 kHz."
  else
    printf '%s\n' "⚠️ 混音率提示 : 当前为高通 AIDL 机型 + 44.1 kHz 混音，若外放出现杂音请将全局混音率改回 48 kHz。"
  fi
fi
printf '%s\n' "=============================================="
printf '%s\n' ""
printf '%s\n' "$(t probe.l5376)"

if [ "$APPLIED" = yes ]; then
  printf "$(t probe.l5377)" "$MOUNTED_N"
else
  printf "$(t probe.l5378)"
fi
printf "$(t probe.l5379)" \
       "$(ports_disp "$USB_PORTS" 无)" "$(ports_disp "$WIRED_PORTS" 无)" \
       "$(ports_disp "$DIR_PORTS" 无)" "$(ports_disp "$MIX_PORTS" 无)" \
       "$(ports_disp "$SPK_PORTS" 无)"

# ⑤ 详细展开: 列出扬声器端口在补丁里的 profile, 让上面的 ⑤ 一行可对照
if [ "$SPK_PORT_SCAN" = "yes" ] && [ -n "$SPK_INFO" ]; then
  printf "$(t probe.l5380)"
  printf '%s\n' "$SPK_INFO" | awk -F'|' '
    $2 == "MULTI" { printf "  · %s: (多率保留, 模块未触碰 — 通常是 ROM 自留接口)\n", $1; next }
    $2 != "" { printf "  · %s: 钉死率=%s Hz  /  INT_24_BIT=%s  /  INT_32_BIT=%s\n", $1, $2, ($3==1?"yes":"no"), ($4==1?"yes":"no") }
  '
  printf "$(t probe.l5381)" \
    "${CONFIG_SPK:-auto}" "${CONFIG_SPKBITS:-16}"
fi
case "${D_VERDICT:-}" in
  D1) printf "$(t probe.l5382)" ;;
  D2) printf "$(t probe.l5383)" ;;
  D3) printf "$(t probe.l5384)" ;;
  *)  printf "$(t probe.l5385)" ;;
esac
if [ "${USBFS_N:-0}" -gt 0 ] 2>/dev/null; then
  printf "$(t probe.l5386)"
  printf "$(t probe.l5387)"
elif [ "${USB_ACTIVE_N:-0}" -gt 0 ] 2>/dev/null; then
  if [ "${USB_DIRECT:-no}" = yes ]; then
    printf "$(t probe.l5388)" "$(ports_disp "$DIR_PORTS" direct)"
  elif [ "${USB_HIFI:-no}" = yes ]; then
    printf "$(t probe.l5389)"
  elif [ "${USB_MIXED:-no}" = yes ]; then
    printf "$(t probe.l5390)"
  else
    printf "$(t probe.l5391)"
  fi
elif [ "${NOTE_RUN:-no}" = yes ]; then
  printf "$(t probe.l5392)"
elif [ "${PHONE_ACTIVE_N:-0}" -gt 0 ] || [ "${MEDIA_PLAYING_N:-0}" -gt 0 ] 2>/dev/null; then
  # No DAC connected, but the phone's own speaker / earpiece / wired is
  # carrying audio.  v1.9's [7] segment now distinguishes this from "system
  # silent": the module is correctly IDLE on the USB side and the user is
  # listening through the phone -- no warning needed.
  printf "$(t probe.l5393)" \
    "$PHONE_ACTIVE_N" "$SPK_ACTIVE_N" "$EARPIECE_ACTIVE_N" "$WIRED_ACTIVE_N" "$MEDIA_PLAYING_N"
else
  printf "$(t probe.l5394)"
fi
if [ "${USBFS_N:-0}" -gt 0 ] 2>/dev/null; then
  printf "$(t probe.l5395)" "${USBFS_N}"
elif [ -n "${ACT_NAME:-}" ] && [ -n "${OUT_FMT:-}" ]; then
  printf "$(t probe.l5396)" "${ACT_NAME}" "${OUT_CHAN:-USB}" "${OUT_BITS:-?}" "${OUT_RATE:-?}"
elif [ "${USB_ACTIVE_N:-0}" -gt 0 ] 2>/dev/null; then
  printf "$(t probe.l5397)"
elif [ "${NOTE_MODE:-}" = android ]; then
  printf "$(t probe.l5398)"
elif [ "${NOTE_MODE:-}" = app ]; then
  printf "$(t probe.l5399)"
elif [ "${NOTE_RUN:-no}" = yes ]; then
  printf "$(t probe.l5400)"
elif [ "${PHONE_ACTIVE_N:-0}" -gt 0 ] || [ "${MEDIA_PLAYING_N:-0}" -gt 0 ] 2>/dev/null; then
  printf "$(t probe.l5401)" "$MEDIA_PLAYING_N"
else
  printf "$(t probe.l5402)"
fi
# ---- ⑥ DSP 位宽强制 (SPK_DSP_BITS, v2.0.0 WP1) ------------------------------
# One summary line (⑥) is not a check: it shows the raw property and the wanted
# value, but never says whether they MATCH.  This block does, and it also
# states the limit of what the module can guarantee.
printf "$(t probe.l5403)"
printf "$(t probe.l5404)" "$SPK_DSP_WANT"
case "$SPK_DSP_WANT" in
  16)   printf "$(t probe.l5405)" ;;
  24|32) printf "$(t probe.l5406)" "$SPK_DSP_WANT" ;;
esac
printf "$(t probe.l5407)" "${CONFIG_DSPBITS:-（空 —— 没设过，或已被 restore 清除）}"
printf "$(t probe.l5408)" "$SPK_DSP_VERDICT"
printf "$(t probe.l5409)" "$SPK_DSP_HINT"
printf "$(t probe.l5410)"
printf "$(t probe.l5411)"
printf '  能力边界  : 这个属性是"请求"，不是"保证"。只有 ROM 的 audio HAL 自己去读\n'
printf "$(t probe.l5412)"
printf "$(t probe.l5413)"
printf "$(t probe.l5414)"

# ---- ⑦ P0 开机安全网 (v2.0.0) ----------------------------------------------
# The safety net is what keeps a rejected patch from ending in a stuck boot
# animation, so a doctor run that stays silent about it cannot answer "did the
# safety net do its job?".  Everything below is read-only.
printf "$(t probe.l5415)" "$STATE"
printf 'bootmode    : %s\n' "$P0_MODE_SHORT"
case "$P0_MODE" in
  degraded)      printf "$(t probe.l5416)" ;;
  discover-only) printf "$(t probe.l5417)" ;;
  *)             printf "$(t probe.l5418)" ;;
esac
printf "$(t probe.l5419)" "$P0_DG_TXT"
printf '              firstboot_done %s\n' "$P0_FB_TXT"
printf "$(t probe.l5420)" "$P0_BF_TXT"
if [ "$P0_BREAK_N" -gt 0 ] 2>/dev/null; then
  printf "$(t probe.l5421)" "$P0_BREAK_N"
fi
printf "$(t probe.l5422)" "$P0_RECOVER"
printf 'late_start  : %s\n' "$P0_SA_TXT"
printf "$(t probe.l5423)"
printf "$(t probe.l5424)"
printf "$(t probe.l5425)"
printf "$(t probe.l5426)"

printf "$(t probe.l5427)"
printf "$(t probe.l5428)"
printf "$(t probe.l5429)"
printf "$(t probe.l5430)"
printf "$(t probe.l5431)"
hr
fi   # want_core  ->  sections [1]..[7]

# ==============================================================================
# 8. 机型适配信息
#
# 换机型 / 刷入无效时，这一段就是"病历"。它只做检测、不改任何东西，
# 目的是回答三个问题：
#   ① 这台机器到底有哪些策略文件，模块为什么补了它 / 跳过了它
#   ② 策略基线是什么（模块挂载的东西是从哪份原厂件生成的）
#   ③ 音频输出在系统里的真实路径（逻辑端口所属文件 + 内核设备节点 + 声卡号）
# ==============================================================================
if want_adapt; then
sec 8 "$(t probe.l5432)"

printf "$(t probe.l5433)" "$(getprop ro.product.device 2>/dev/null)" "$(getprop ro.product.model 2>/dev/null)"
printf "$(t probe.l5434)" "$(getprop ro.soc.model 2>/dev/null)" "$(getprop ro.board.platform 2>/dev/null)"
printf "$(t probe.l5435)" "$(getprop ro.build.version.sdk 2>/dev/null)" "$(getprop ro.build.display.id 2>/dev/null)"
printf 'SELinux    : %s\n' "$(getenforce 2>/dev/null || echo unknown)"
printf 'audioserver: %s\n' "$(getprop init.svc.audioserver 2>/dev/null)"
printf '模块       : %s v%s\n' "$MOD_ID" "$(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null)"

printf "$(t probe.l5436)"
cs="$(dumpsys media.audio_policy 2>/dev/null | sed -n 's/.*Config source: *//p' | head -n1 | tr -d '\r')"
if [ -n "$cs" ]; then
  printf '  Config source : %s\n' "$cs"
  case "$cs" in
    /*) printf "$(t probe.l5437)" ;;
    *)  printf "$(t probe.l5438)" ;;
  esac
else
  printf "$(t probe.l5439)"
fi

printf "$(t probe.l5440)"
if [ -r "$STATE/report.txt" ]; then
  sed 's/^/  /' "$STATE/report.txt"
else
  printf "$(t probe.l5441)"
fi

printf "$(t probe.l5442)"
_found=0
for r in /odm /vendor /system/vendor /product /system/etc /system/product/etc; do
  [ -d "$PROOT$r" ] || continue
  find "$PROOT$r" -maxdepth 6 -type f \( -name '*audio_policy_configuration*.xml' -o -name 'audio_module_config_*.xml' \) 2>/dev/null \
    | while IFS= read -r f; do
        printf '  %-64s %s bytes\n' "$f" "$(wc -c <"$f" 2>/dev/null | tr -d ' ')"
      done
done
printf "$(t probe.l5443)"
for r in /odm /vendor /system/vendor /system/etc; do
  [ -d "$PROOT$r" ] || continue
  find "$PROOT$r" -maxdepth 6 -type f -name '*audio_policy_configuration*.xml' 2>/dev/null \
    | while IFS= read -r f; do
        q="$(grep -c 'pcmType="' "$f" 2>/dev/null)"; a="$(grep -c 'format="AUDIO_FORMAT_' "$f" 2>/dev/null)"
        case "$q:$a" in
          0:0) d="?" ;;
          *)   if [ "${q:-0}" -gt "${a:-0}" ] 2>/dev/null; then d=qti; else d=aosp; fi ;;
        esac
        printf '  %-6s %s\n' "$d" "$f"
      done
done

printf "$(t probe.l5444)"
printf "$(t probe.l5445)"
for f in $POLICY_FILES; do
  real="${POLICY_ROOT:-}${f}"
  [ -r "$real" ] || continue
  hits="$(port_scan "$real" | grep -E '^(USB|WIRED|DIR)\|' | sed 's/|/ /' | tr '\n' ';')"
  [ -n "$hits" ] && printf '    %s\n        %s\n' "$f" "$hits"
done
[ -n "$POLICY_FILES" ] || printf "$(t probe.l5446)"
printf "$(t probe.l5447)"
if [ -d "$CARD_ROOT" ]; then
  [ -r "$CARD_ROOT/cards" ] && sed 's/^/    /' "$CARD_ROOT/cards"
  for pcm in "$CARD_ROOT"/card[0-9]*/pcm*c "$CARD_ROOT"/card[0-9]*/pcm*p; do
    [ -e "$pcm" ] && printf '    %s\n' "${pcm#$CARD_ROOT/}"
  done
  for st in "$CARD_ROOT"/card[0-9]*/stream0; do
    [ -e "$st" ] && printf '    %s\n' "${st#$CARD_ROOT/}"
  done
else
  printf "$(t probe.l5448)" "$CARD_ROOT"
fi
printf "$(t probe.l5449)"
dumpsys media.audio_policy 2>/dev/null | grep -o 'card=[0-9]*;device=[0-9]*' | sort -u | sed 's/^/    @:/' | head -8
dumpsys media.audio_policy 2>/dev/null | grep -o '"USB Device Out"\|"USB Headset Out"\|"Wired Headset Out"\|"Wired Headphones Out"' | sort -u | sed 's/^/    端口: /'

printf "$(t probe.l5450)"
_n=0
for d in /odm/lib64 /odm/lib /vendor/lib64 /vendor/lib /system/vendor/lib64 /system/vendor/lib /system/lib64 /system/lib; do
  for l in libalsautils.so libalsautilsv2.so; do
    [ -e "$PROOT$d/$l" ] || continue
    _n=$((_n + 1))
    ls -l "$PROOT$d/$l" 2>/dev/null | sed 's/^/  /'
  done
done
[ "$_n" = 0 ] && printf "$(t probe.l5451)"

printf "$(t probe.l5452)"
if [ -d "$STATE/stock" ] && [ -n "$(ls -A "$STATE/stock" 2>/dev/null)" ]; then
  for a in "$STATE"/stock/*; do
    [ -f "$a" ] || continue
    printf '  %-52s %8s bytes\n' "$(basename "$a")" "$(wc -c <"$a" 2>/dev/null | tr -d ' ')"
  done
else
  printf "$(t probe.l5453)"
fi

printf "$(t probe.l5454)"
printf "$(t probe.l5455)"
printf '  2) 本段 [7] 的"排查明细"整段\n'
printf "$(t probe.l5456)"
printf "$(t probe.l5457)"
printf '     sh /data/adb/modules/%s/bin/hifi report\n' "$MOD_ID"
printf "$(t probe.l5458)"
hr

# --- 8·A SmartPA 检测（扬声器档位的物理天花板） -----------------------------
#
# WSA881x 类 SmartPA 的内核驱动把 DAI 硬锁在 48000 / S16 / mono
# （上游 wsa881x.c：rates = SNDRV_PCM_RATE_48000, rate_max = 48000），
# 这类机型上 SPK 采样率档位超过 48k 物理无效 —— 调了也只是白耗电。
# WSA883x 及更新型号数字接口支持到 384k，但 ADSP 侧扬声器保护/EQ 的
# 处理率通常仍 ≤48k，更高档位没有可闻收益。
# 探测手段按优先级排列，全部失败时明确说"未识别"，绝不空段、绝不报错。
printf "$(t probe.l5459)"
_SP_MODEL=""
_SP_EVID=""

# 信号 1：内核日志（需 root；dmesg 受限则降级 /proc/kmsg，再不行就跳过。
# kmsg 是阻塞读，必须套 timeout，否则非 root/静默内核下 probe 会挂死）
_dm="$(dmesg 2>/dev/null | grep -ioE 'wsa88[0-9x]+|cs35l[0-9]+|tfa9[0-9]+|smartpa' | sort -u | tr '\n' ' ')"
if [ -z "$_dm" ] && [ ! -r /proc/kmsg ]; then
  :   # dmesg 没给出线索，且 kmsg 也不可读 —— 静默走下一个信号
elif [ -z "$_dm" ] && command -v timeout >/dev/null 2>&1; then
  _dm="$(timeout 2 dd if=/proc/kmsg bs=4096 count=8 2>/dev/null | grep -ioE 'wsa88[0-9x]+|cs35l[0-9]+|tfa9[0-9]+|smartpa' | sort -u | tr '\n' ' ')"
fi
case "$(printf '%s' "$_dm" | tr 'A-Z' 'a-z')" in
  *wsa881*) _SP_MODEL=WSA881x; _SP_EVID="kernel log: $_dm" ;;
  *wsa883*) _SP_MODEL=WSA883x; _SP_EVID="kernel log: $_dm" ;;
  *wsa884*) _SP_MODEL=WSA884x; _SP_EVID="kernel log: $_dm" ;;
  *cs35l4*) _SP_MODEL=CS35L4x; _SP_EVID="kernel log: $_dm" ;;
  *tfa9*)   _SP_MODEL=TFA98xx; _SP_EVID="kernel log: $_dm" ;;
esac

# 信号 2：platform 设备节点（wsa* 出现在 /sys/bus/platform/devices）
if [ -z "$_SP_MODEL" ]; then
  for _d in /sys/bus/platform/devices/*wsa* /sys/bus/soundwire/devices/*wsa*; do
    [ -e "$_d" ] || continue
    case "$(basename "$_d")" in
      *wsa881*) _SP_MODEL=WSA881x ;;
      *wsa883*) _SP_MODEL=WSA883x ;;
      *wsa884*) _SP_MODEL=WSA884x ;;
      *wsa*)    [ -z "$_SP_MODEL" ] && _SP_MODEL=WSA ;;
    esac
    [ -n "$_SP_MODEL" ] && _SP_EVID="sysfs: $(basename "$_d")"
    break
  done
fi

# 信号 3：厂商库指纹（libwpa*.so = WSA 家族伴随库；spkr_prot 也指向 SmartPA 链）
if [ -z "$_SP_MODEL" ]; then
  for _l in "$PROOT"/vendor/lib64/libwpa*.so "$PROOT"/odm/lib64/libwpa*.so \
            "$PROOT"/vendor/lib64/libspkr_prot.so "$PROOT"/odm/lib64/libspkr_prot.so; do
    [ -e "$_l" ] || continue
    case "$(basename "$_l")" in
      *881*) _SP_MODEL=WSA881x ;;
      *883*) _SP_MODEL=WSA883x ;;
      *)     [ -z "$_SP_MODEL" ] && _SP_MODEL=WSA ;;
    esac
    [ -n "$_SP_MODEL" ] && _SP_EVID="vendor lib: $(basename "$_l")"
    break
  done
fi

case "$_SP_MODEL" in
  WSA881x) printf "$(t probe.l5460)" ;;
  WSA883x|WSA884x) printf "$(t probe.l5461)" "$_SP_MODEL" ;;
  CS35L4x|TFA98xx) printf "$(t probe.l5462)" "$_SP_MODEL" ;;
  WSA)     printf "$(t probe.l5463)" "$_SP_EVID" ;;
  *)       printf "$(t probe.l5464)" ;;
esac
[ -n "$_SP_EVID" ] && printf "$(t probe.l5465)" "$_SP_EVID"
[ -z "$_SP_EVID" ] && printf "$(t probe.l5466)"
unset _SP_MODEL _SP_EVID _dm _d _l

# --- 8·A2 PA mixer 控件快照（社区回传 → 新机型映射的数据源） ------------------
#
# `hifi pa scan` 的全量 snapshot + tinymix dump 里所有 PA 相关控件的原始行
# （tfa / wsa / aw_ / cs35 / smartpa，大小写不敏感）。这是纯读操作：
# 用户把 [8] 段整段贴回，维护者就能从控件名直接推新的后端映射。
printf "$(t probe.l5467)"
# tinymix userland: the PATH binary, or the module's static fallback
# (bin/tinymix_min, same legacy 3-field dialect as the real tinymix -- see
# bin/hifi).  `_PA_TMIX` is the command actually invoked; the banner names it
# so a maintainer report says WHICH userland produced the dump.
_PA_TMIX=""
if command -v tinymix >/dev/null 2>&1; then
  _PA_TMIX="tinymix"
elif [ -x "$MODDIR/bin/tinymix_min" ]; then
  _PA_TMIX="$MODDIR/bin/tinymix_min"
fi
if [ -n "$_PA_TMIX" ]; then
  _pa_snap="$STATE/pa.txt"
  if [ -r "$_pa_snap" ]; then
    printf "$(t probe.l5468)" "$_pa_snap"
    sed 's/^/  /' "$_pa_snap"
  else
    printf "$(t probe.l5469)" "$_pa_snap"
  fi
  printf "$(t probe.l5470)" "$(basename "$_PA_TMIX")"
  "$_PA_TMIX" 2>/dev/null | tr -d '\r' | grep -iE 'tfa|wsa|aw_|awinic|cs35|smartpa|speaker boost' | sed 's/^/  /'
  _pa_hits_n="$("$_PA_TMIX" 2>/dev/null | tr -d '\r' | grep -icE 'tfa|wsa|aw_|awinic|cs35|smartpa|speaker boost')"
  [ "$_pa_hits_n" -eq 0 ] && printf "$(t probe.l5471)"
  unset _pa_snap _pa_hits_n _PA_TMIX
else
  printf "$(t probe.l5472)"
fi

# --- 8·B USB offload 检测（本模块 USB 解锁会不会被 ADSP 旁路） ---------------
#
# 高通 USB offload（ADSP 直驱 USB，内核 qc_audio_offload / snd-usb-audio-qcom）
# 路径上采样率由 ADSP 决策，libalsautils 的 52 字节表与策略 XML 都不在链路上
# —— 模块的 USB 解锁会静默失效。这里把这件事在出问题之前就告诉用户。
printf "$(t probe.l5473)"
_UO_N=0
_UO_WHY=""
_gp="$(getprop 2>/dev/null | grep -iE 'usboffload|usb_offload' | tr -d '\r')"
[ -n "$_gp" ] && { _UO_N=$((_UO_N + 1)); _UO_WHY="$_UO_WHY
  getprop: $_gp"; }
for _p in ro.vendor.audio.usboffload.psd.enabled \
          ro.vendor.audio.usboffload.enabled \
          ro.vendor.audio.usb.offload.region \
          vendor.audio.usb.offload \
          persist.vendor.audio.usb.offload; do
  _v="$(getprop "$_p" 2>/dev/null | tr -d '\r')"
  [ -n "$_v" ] || continue
  _UO_N=$((_UO_N + 1)); _UO_WHY="$_UO_WHY
  getprop $_p = $_v"
done
_lm="$(cat /proc/modules 2>/dev/null | grep -iE 'qc_audio_offload|usb_audio_qmi|snd_usb_audio_qmi|usb_f_audio' | tr -d '\r')"
if [ -z "$_lm" ] && [ -d "$PROOT/vendor/lib/modules" ]; then
  _lm="$(ls "$PROOT"/vendor/lib/modules "$PROOT"/odm/lib/modules 2>/dev/null | grep -iE 'qc_audio_offload|usb_audio_qmi|snd_usb_audio_qmi' | head -n 4)"
fi
[ -n "$_lm" ] && { _UO_N=$((_UO_N + 1)); _UO_WHY="$_UO_WHY
  内核模块: $(printf '%s' "$_lm" | head -n 3)"; }
if [ -r "$CARD_ROOT/cards" ]; then
  _oc="$(grep -iE 'offload|fe\.' "$CARD_ROOT/cards" 2>/dev/null | tr -d '\r' | head -n 4)"
  [ -n "$_oc" ] && { _UO_N=$((_UO_N + 1)); _UO_WHY="$_UO_WHY
  声卡表: $_oc"; }
fi

if [ "$_UO_N" -gt 0 ]; then
  printf "$(t probe.l5474)"
  printf "$(t probe.l5475)"
else
  printf "$(t probe.l5476)"
fi
[ -n "$_UO_WHY" ] && printf "$(t probe.l5477)" "$_UO_WHY"
unset _UO_N _UO_WHY _gp _p _v _lm _oc

# ==============================================================================
# 9. 厂商 DSP 状态
#
# 回答"能不能做出类杜比音效"这件事的前半段：本机链路里到底有没有厂商 DSP
# 在动声音。DSP 算法（杜比 / Dirac / DTS）受商业 license + 系统签名锁死，
# 模块做不了也不做 —— 但可以检测它是否存在并提示在哪里手动关掉：
# 链路越干净，本模块"零重采样 + 位深补齐"的收益就越直接。
# 只做检测 + 提示，不碰任何厂商组件。
# ==============================================================================
sec 9 "$(t probe.l5478)"

VDSP_N=0
VDSP_NAMES=""
VDSP_RAW=""

# --- ① 系统特性声明（pm list features）---
_fts="$(pm list features 2>/dev/null | grep -iE 'dolby|dirac|dts|audiofx|soundeffect' | tr -d '\r')"
if [ -n "$_fts" ]; then
  printf "$(t probe.l5479)"
  printf '%s\n' "$_fts" | sed 's/^/  /'
  VDSP_N=$((VDSP_N + 1)); VDSP_NAMES="$VDSP_NAMES features"
  VDSP_RAW="$VDSP_RAW
$_fts"
fi

# --- ② 装了的 DSP 相关包（pm list packages）---
_pkgs="$(pm list packages 2>/dev/null | grep -iE 'dolby|dirac|dts|audiofx|miui\.audio|oplus|audioeffect|soundeffect' | tr -d '\r')"
if [ -n "$_pkgs" ]; then
  printf '\n--- ② DSP 相关包（pm list packages，%s 个）---\n' "$(printf '%s\n' "$_pkgs" | grep -c .)"
  printf '%s\n' "$_pkgs" | sed 's/^/  /'
  VDSP_N=$((VDSP_N + 1)); VDSP_NAMES="$VDSP_NAMES packages"
  VDSP_RAW="$VDSP_RAW
$_pkgs"
fi

# --- ③ Spatializer（系统级空间音效）---
_spat="$(dumpsys media.audio_policy 2>/dev/null | grep -iE 'spatializer|dolby|dirac' | tr -d '\r' | head -n 8)"
if [ -n "$_spat" ]; then
  printf "$(t probe.l5480)"
  printf '%s\n' "$_spat" | sed 's/^/  /'
  VDSP_N=$((VDSP_N + 1)); VDSP_NAMES="$VDSP_NAMES spatializer"
  VDSP_RAW="$VDSP_RAW
$_spat"
fi

# --- ④ 策略 XML 里声明的 effect 库 ---
for f in /vendor/etc/audio_policy_configuration.xml \
         /odm/etc/audio/*.xml /vendor/etc/audio/*.xml; do
  [ -r "$f" ] || continue
  h="$(stripc "$f" | grep -iE '<effectLibraries>|<effects[ >]' | head -n 4)"
  [ -n "$h" ] || continue
  printf "$(t probe.l5481)"
  printf '  %s:\n' "$f"
  printf '%s\n' "$h" | sed 's/^/    /'
  VDSP_N=$((VDSP_N + 1)); VDSP_NAMES="$VDSP_NAMES xml-effects"
  VDSP_RAW="$VDSP_RAW
$h"
done

# 归并命中的厂商名（跨层去重），得到 "N 个厂商 DSP（Dolby、Dirac）" 这种结论
VDSP_HITS="$(printf '%s\n' "$VDSP_RAW" | grep -ioE 'dolby|dirac|dts|audiofx|mi ?sound|magic ?sound|oplus ?audio|soundeffect' | tr 'A-Z' 'a-z' | sort -u | tr '\n' ' ')"
VDSP_HITS="$(printf '%s' "$VDSP_HITS" | sed 's/ *$//')"
[ -z "$VDSP_HITS" ] && VDSP_HITS="$(printf '%s' "$VDSP_NAMES" | sed 's/^ //')"
VDSP_C=0
for _t in $VDSP_HITS; do VDSP_C=$((VDSP_C + 1)); done
VDSP_LIST="$(printf '%s' "$VDSP_HITS" | sed 's/mi sound/Mi Sound/g; s/magic sound/Magic Sound/g; s/oplus audio/Oplus Audio/g; s/\baudiofx\b/AudioFX/g; s/\bdts\b/DTS/g; s/\bdolby\b/Dolby/g; s/\bdirac\b/Dirac/g; s/\bsoundeffect\b/SoundEffect/g; s/ /、/g')"

# --- ⑤ 结论 + 关闭引导 ---
printf "$(t probe.l5482)"
if [ "$VDSP_N" -gt 0 ]; then
  printf "$(t probe.l5483)" "$VDSP_C" "$VDSP_LIST" \
    "$(printf '%s' "$VDSP_NAMES" | sed 's/^ //; s/ /、/g')"
  printf "$(t probe.l5484)"
  printf "$(t probe.l5485)"
  printf "$(t probe.l5486)"
  printf "$(t probe.l5487)"
  printf "$(t probe.l5488)"
else
  printf "$(t probe.l5489)"
fi
printf "$(t probe.l5490)"
printf "$(t probe.l5491)"
printf "$(t probe.l5492)"
printf "$(t probe.l5493)"
hr
fi   # want_adapt  ->  sections [8] + [9]
exit 0
