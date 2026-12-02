# =============================================================================
# patch_policy.awk -- generic Android audio policy XML patcher
# -----------------------------------------------------------------------------
#   awk -v MARKER=... -v MIXER=48000 -v CEIL=384000 -v BITS=32 -v VER=1.1 \
#       -v HIFI=192000 \
#       -v STOCKPATH=/odm/etc/audio/audio_module_config_primary.xml \
#       -f patch_policy.awk  <stock.xml>  >  <patched.xml>
#
#   exit 0 = patched output written, at least one port was modified
#   exit 3 = not an audio policy file (no profile line with a known format)
#   exit 4 = recognised, but nothing here needed changing
#
#   HIFI   : rate for a *dynamic* vendor HiFi mixPort (e.g. "hifi_playback").
#            "auto" / unset = leave it alone (stock: the port is [dynamic], the
#            HAL reports the DAC's own maximum and APM pins the port there).
#            A number = give the port a *static* profile with that single rate,
#            which overrides the dynamic query.  Verified on a Redmi K20 Pro
#            (Android 16): the live port went 384000 -> 192000 Hz, so a 192k
#            source plays with zero resampling instead of an upsampling 2x.
#
# WHY THIS EXISTS
#   The previous generation of this module shipped a *device* template: a full
#   copy of the OnePlus 13 factory policy with @TOKEN@ placeholders, expanded
#   with sed.  That can never work on another phone -- different file paths,
#   different port names, a completely different XML dialect.
#
#   This patcher is rule based and runs on the phone, against the phone's own
#   factory file.  It works the dialect out by itself:
#
#     QTI / Qualcomm AIDL (ColorOS 13+, HyperOS, ...)
#        <profile samplingRates="..." channelLayouts="..." formatType="PCM"
#                 pcmType="INT_16_BIT" />
#        <devicePort tagName="usb_headset" deviceType="OUT_HEADSET"
#                    connection="usb" role="sink">
#
#     AOSP / HIDL (Android 8 - 12, MIUI, Pixel, most MediaTek)
#        <profile name="" format="AUDIO_FORMAT_PCM_16_BIT"
#                 samplingRates="..." channelMasks="..."/>
#        <devicePort tagName="USB Headset Out"
#                    type="AUDIO_DEVICE_OUT_USB_HEADSET" role="sink">
#
# WHAT IT CHANGES  (nothing else -- the file skeleton stays byte-identical)
#   * every PCM <profile> inside a USB / wired / DIRECT port gets its
#     samplingRates re-capped to the configured ceiling
#   * missing 24 / 32-bit profiles are APPENDED by cloning an existing PCM
#     profile line of the same port, so attribute order, channel masks and
#     indentation are always the phone's own
#   * speaker / earpiece (and the primary mixer ports) are aligned to the
#     configured mixer rate, and only when that differs from the factory value
#
# WHAT IT NEVER DOES
#   * never adds, removes or renames a mixPort / devicePort / route
#   * never touches compress offload (hardware FLAC/APE), mmap_no_irq, raw,
#     haptics, spatializer, telephony / voip, bluetooth, hdmi, or any mic port
#   * never removes a bit depth or a rate the vendor already declared
#     (except rates above the requested ceiling, which is the whole point)
# =============================================================================

BEGIN {
  DIRECT_POOL = "8000 11025 12000 16000 22050 24000 32000 44100 48000 64000 88200 96000 128000 176400 192000 352800 384000"
  DEV_POOL    = "44100 48000 64000 88200 96000 128000 176400 192000 352800 384000"
  N   = 0
  ON  = 0
  AN  = 0
  ADDN = 0
  PORTS = ""
  NPORT = 0
  CHANGED = 0
  BREF = 1
  # MIX_KEEP_ALL is 0 by default: a mixer port is collapsed to the single
  # configured rate, because AudioPolicyManager takes the MAX of the list.
  # The caller may set -v MIX_KEEP_ALL=1 to additionally retain the factory
  # rates, which keeps e.g. 48 kHz sources reachable at 48 kHz.
  if (MIX_KEEP_ALL == "") MIX_KEEP_ALL = 0
  # FAULTMSG: set by a generator that refuses to emit -- END CONSUMES it before
  # a single output line is written: the message goes to stderr, the exit code
  # is 1 and stdout stays empty, so no partial / empty file is left behind for
  # anyone to mount.  An unconsumed FAULTMSG (the 2026-10-17 defect) silently
  # returned exit 0 while dropping a whole devicePort block from the product.
  FAULTMSG = ""
  # DYN_STRICT: 0 (default) = a clone source declaring channelMasks="dynamic"
  # is ACCEPTED, because "dynamic" is the AOSP sentinel AUDIO_CHANNEL_OUT_DYNAMIC
  # -- a value the vendor HAL is expected to resolve, and the one the K20 Pro's
  # own factory 16-bit USB profile carries.  On-device evidence (K20 Pro,
  # 2026-10-17): the shipped live policy IS that 24/32-bit dynamic clone and
  # audioserver ran 14.5 h on it with zero crashes, while every audioserver
  # tombstone on that device traces to the OLDER system build (:16), not to this
  # file -- so refusing "dynamic" would delete the module's whole USB tier for
  # no evidence-backed reason.  1 = the conservative reading (treat "dynamic" as
  # unfit for a depth the factory never declared) and refuse the whole file; it
  # exists so the stricter contract can be reproduced on demand.
  if (DYN_STRICT == "") DYN_STRICT = 0
  RSEP = " "         # replaced once the dialect is known (see END)
  # HIFI defaults to "auto": leave dynamic vendor HiFi mixPorts untouched.
  # A numeric value turns them into statically profiled ports (see the header
  # comment) -- the only lever that reaches the port USB audio actually plays
  # through on Qualcomm/OnePlus style ROMs.
  if (HIFI == "") HIFI = "auto"
  # SPK defaults to "auto": speaker / earpiece device ports just get the mixer
  # rate appended (the historical behaviour).  A numeric value pins them to
  # that single rate instead, so speaker playback is not resampled when the
  # source matches.  Mixer mixPorts are NOT affected -- they belong to MIXER.
  if (SPK == "") SPK = "auto"
  # SPKBITS defaults to 16: keep the factory bit depths on mixer-class ports.
  # 24 / 32 lifts the historical "no bit-depth fill on mixer class" exclusion
  # for the speaker / earpiece *device* ports (mixer mixPorts stay untouched).
  if (SPKBITS == "") SPKBITS = 16
}

{ N++; L[N] = $0 }

# ============================================================ value helpers
function attr(s, key,   pat, i, j) {
  pat = key "=\""
  i = index(s, pat)
  if (i == 0) return ""
  i = i + length(pat)
  j = i
  while (j <= length(s) && substr(s, j, 1) != "\"") j++
  if (j > length(s)) return ""
  return substr(s, i, j - i)
}

function setattr(s, key, val,   pat, i, j) {
  pat = key "=\""
  i = index(s, pat)
  if (i == 0) return s
  i = i + length(pat)
  j = i
  while (j <= length(s) && substr(s, j, 1) != "\"") j++
  if (j > length(s)) return s
  return substr(s, 1, i - 1) val substr(s, j)
}

function out(s) { ON++; O[ON] = s }

# --------------------------------------------------------------------------
# rate set helpers.  RC / RSET are the workspace; every user of them must be
# sequenced so no helper is called while a set is still needed.
function rs_add(r,   k) {
  if (r == "" || r !~ /^[0-9]+$/) return
  for (k = 1; k <= RC; k++) if (RSET[k] == r) return
  RC++
  RSET[RC] = r
}

# Which separator does THIS file use for a rate list?  The QTI/AIDL dialect
# writes spaces ("32000 44100 48000") while the AOSP/HIDL dialect writes
# commas ("8000,11025,...").  Re-emitting an AOSP list with spaces makes
# AudioPolicyManager parse the whole thing as ONE bogus rate and reject the
# config -- audioserver then never brings AudioPolicyService up and the phone
# goes silent.  Verified the hard way on a Redmi K20 Pro (Android 16).
# Derived from the list we were handed, so a file that mixes styles stays
# internally consistent.
function rs_sort_join(   i, j, key, s) {
  for (i = 2; i <= RC; i++) {
    key = RSET[i] + 0
    j = i - 1
    while (j >= 1 && (RSET[j] + 0) > key) { RSET[j + 1] = RSET[j]; j-- }
    RSET[j + 1] = key
  }
  s = ""
  for (i = 1; i <= RC; i++) s = s (i > 1 ? RSEP : "") RSET[i]
  return s
}

# union(factory list, pool), drop everything above `cap`, ascending
function make_rates(orig, pool, cap,   a, n, i) {
  RC = 0
  n = split(orig, a, /[ \t,]+/)
  for (i = 1; i <= n; i++) if (a[i] ~ /^[0-9]+$/ && (a[i] + 0) <= cap) rs_add(a[i])
  n = split(pool, a, /[ \t,]+/)
  for (i = 1; i <= n; i++) if (a[i] ~ /^[0-9]+$/ && (a[i] + 0) <= cap) rs_add(a[i])
  if (RC == 0) return ""
  return rs_sort_join()
}

# union(factory list, {r}), ascending -- used for speaker / earpiece, where the
# position inside the list carries no meaning
function add_rate(orig, r,   a, n, i) {
  RC = 0
  n = split(orig, a, /[ \t,]+/)
  for (i = 1; i <= n; i++) rs_add(a[i])
  rs_add(r)
  if (RC == 0) return ""
  return rs_sort_join()
}

# THE mixer-rate fix.  AudioPolicyManager::pickAudioProfile() picks the
# *maximum* sampling rate for a mixed output (only Direct / Offload take the
# minimum), so merely prepending the wanted rate to the list does nothing --
# 48000 is still the max and still wins.  The wanted rate therefore has to
# become the ONLY rate in the list.  Verified on a OnePlus 13 (Android 16):
# `44100 48000` -> the live DEEP_BUFFER MixerThread stayed at 48000 Hz;
# `44100`      -> it dropped to 44100 Hz.
#
# MIX_KEEP_ALL=1 keeps the factory rates alongside the wanted one.  That is
# only meaningful for a *device* port (a sink), which never picks by max; on a
# mixer mixPort it would silently undo the whole fix, so the caller leaves it
# at 0 for mixPorts.
function mixer_only(orig, m,   a, n, i) {
  RC = 0
  rs_add(m)
  if (MIX_KEEP_ALL) {
    n = split(orig, a, /[ \t,]+/)
    for (i = 1; i <= n; i++) rs_add(a[i])
    if (RC == 0) return ""
    return rs_sort_join()
  }
  return m
}

# --------------------------------------------------------------------------
# what bit depth does this format token represent?  0 = not a PCM depth.
# FLOAT deliberately does NOT count as a 32-bit slot: a USB Audio Class device
# that wants S32_LE needs AUDIO_FORMAT_PCM_32_BIT / INT_32_BIT, and a float
# profile alone does not give it that.  That keeps the 32-bit tier honest.
function fmt_bits(tok) {
  if (tok == "") return 0
  if (tok ~ /PCM_16_BIT/ || tok == "INT_16_BIT") return 16
  if (tok == "INT_24_BIT" || tok == "FIXED_Q_8_24") return 24
  if (tok ~ /PCM_24_BIT_PACKED/ || tok ~ /PCM_8_24_BIT/) return 24
  if (tok == "INT_32_BIT" || tok ~ /PCM_32_BIT/) return 32
  return 0
}

function fmt_name(bits) {
  if (DIA == "qti") {
    if (bits == 16) return "INT_16_BIT"
    if (bits == 24) return "INT_24_BIT"
    if (bits == 248) return "FIXED_Q_8_24"
    return "INT_32_BIT"
  }
  if (bits == 16) return "AUDIO_FORMAT_PCM_16_BIT"
  if (bits == 24) return "AUDIO_FORMAT_PCM_24_BIT_PACKED"
  if (bits == 248) return "AUDIO_FORMAT_PCM_8_24_BIT"
  return "AUDIO_FORMAT_PCM_32_BIT"
}

# Set or append an integer attribute on the opening tag of T[1..bn] if absent
# or below minval.  Inserts right before '>' on the line that closes the
# opening tag so multi-line <mixPort ...> tags stay well-formed and minimal.
function ensure_open_attr_min(T, bn, key, minval,   i, cl, cur, ln, pos, ins) {
  cur = ""
  for (i = 1; i <= bn; i++) {
    cl = CLIVE[BREF + i - 1]
    if (cur == "") cur = attr(cl, key)
    if (cur != "") {
      if ((cur + 0) >= minval) return 0
      T[i] = setattr(T[i], key, minval)
      return 1
    }
    if (index(cl, ">") > 0) {
      ln = T[i]
      pos = index(ln, ">")
      if (pos <= 0) return 0
      # handle self-closing '/>' just in case
      if (pos > 1 && substr(ln, pos - 1, 1) == "/") pos--
      ins = " " key "=\"" minval "\""
      T[i] = substr(ln, 1, pos - 1) ins substr(ln, pos)
      return 1
    }
  }
  return 0
}

function is_profile(i) { return CLIVE[i] ~ /^[ \t]*<profile[ \t>]/ }

# The same test for an index *inside the currently buffered block*.  BREF is
# the absolute line number the block starts at.  Mixing the two up silently
# makes every block look profile-free, which would only ever surface as "the
# module installed fine but does nothing".
function is_pblk(i) { return CLIVE[BREF + i - 1] ~ /^[ \t]*<profile[ \t>]/ }

# ============================================================ pre-processing
# Mark every line with the part that is real markup, comments removed.
# The factory files ship <!-- ... --> blocks that hold a *second*, disabled
# copy of the profiles (vendor pseudo #ifdef/#else).  Rewriting or counting
# those would be wrong, so they have to be invisible to everything below.
function mark_comments(   i, inc, ln, pos, live, p, rest) {
  inc = 0
  for (i = 1; i <= N; i++) {
    ln = L[i]
    pos = 1
    live = ""
    while (pos <= length(ln)) {
      if (inc) {
        rest = substr(ln, pos)
        p = index(rest, "-->")
        if (p == 0) { pos = length(ln) + 1 }
        else { pos = pos + p + 2; inc = 0 }
      } else {
        rest = substr(ln, pos)
        p = index(rest, "<!--")
        if (p == 0) { live = live rest; pos = length(ln) + 1 }
        else { live = live substr(rest, 1, p - 1); pos = pos + p + 3; inc = 1 }
      }
    }
    CLIVE[i] = live
  }
}

# the factory mixer rate: first sampling rate of the primary mixer mixPort
function factory_mix(   i, k, head, name, flags, v, a) {
  for (i = 1; i <= N; i++) {
    if (CLIVE[i] !~ /^[ \t]*<mixPort[ \t>]/) continue
    head = L[i]
    if (attr(head, "role") != "source") continue
    name  = attr(head, "name")
    flags = attr(head, "flags")
    if (!((flags ~ /PRIMARY/ && flags !~ /RAW/) || name ~ /^(low_latency|deep_buffer)/)) continue
    for (k = i + 1; k <= N; k++) {
      if (CLIVE[k] ~ /<\/mixPort>/) break
      if (!is_profile(k)) continue
      v = attr(L[k], "samplingRates")
      split(v, a, /[ \t,]+/)
      if (a[1] ~ /^[0-9]+$/) return a[1]
    }
  }
  return 48000
}

# Collect all lines belonging to the opening tag of a buffered block B[1..bn]
# (from B[1] through the first line containing '>'), so multi-line <devicePort>
# and <mixPort> tags are classified identically to single-line ones.
function open_tag_text(B, bn,   i, s, cl) {
  s = ""
  for (i = 1; i <= bn; i++) {
    cl = CLIVE[BREF + i - 1]
    s = s (i > 1 ? " " : "") cl
    if (index(cl, ">") > 0) break
  }
  return s
}

# Is the enclosing <module name="..."> a non-USB / Bluetooth / submix module
# that this patcher must never touch?  Touching a2dp / bluetooth / ble /
# le_audio / hearing_aid / r_submix modules causes LE Audio (LC3) gaming
# regressions and pollutes targets.lst with Bluetooth policy files.
function is_excluded_module(m,   ml) {
  ml = tolower(m)
  if (ml == "") return 0
  return (ml ~ /^(a2dp|bluetooth|bt|ble|le_audio|hearing_aid|r_submix|msd|stub)/)
}

# ============================================================ classification
# devicePort (role="sink") classifier
#   "usb"   -> the dongle: the port this module exists for
#   "wired" -> 3.5 mm / analog: best effort, same treatment
#   "mixer" -> speaker / earpiece: only the mixer rate gets aligned
#   ""      -> leave alone
function dev_class(head,   typ, tag, conn, role, dtyp, tl) {
  if (is_excluded_module(CUR_MOD)) return ""
  typ  = attr(head, "type")
  tag  = attr(head, "tagName")
  conn = attr(head, "connection")
  role = attr(head, "role")
  dtyp = attr(head, "deviceType")
  tl   = tolower(tag)

  # Never touch a capture port.  Raising a microphone port's sampling rates
  # cannot help playback, and a capture profile the HAL never declared can make
  # recording fail.  `role="source"` is the AIDL spelling; `AUDIO_DEVICE_IN_*`
  # is the HIDL spelling.  The name test is a belt-and-braces fallback for the
  # rare policy that omits `role`.
  if (role == "source") return ""
  if (typ ~ /_IN_/ || dtyp ~ /^IN_/) return ""
  if (tl ~ /(^|[ _-])mic($|[ _-])/ || tl ~ /input/) return ""
  # Never touch Bluetooth / LE Audio / LC3 / Hearing Aid / Broadcast sinks
  if (tolower(conn) ~ /^(bt|ble|a2dp|hdmi|ip|virtual|proxy|telephony|remote|aux|spdif)/) return ""
  if (tl ~ /(^|[ _-])(bt|ble|a2dp|sco|le_audio|lc3|hearing_aid|broadcast)($|[ _-])/) return ""
  if (typ ~ /BLUETOOTH|BLE|HEARING_AID|REMOTE_SUBMIX|BUS|HDMI|AUX_DIGITAL/) return ""

  if (typ != "") {                              # AOSP / HIDL style
    if (typ !~ /_OUT_/) return ""               # outputs only
    if (typ ~ /USB_ACCESSORY/) return ""
    if (typ ~ /USB/) return "usb"
    if (typ ~ /WIRED_HEADSET/ || typ ~ /WIRED_HEADPHONE/) return "wired"
    if (typ ~ /SPEAKER/ || typ ~ /EARPIECE/) return "mixer"
    return ""
  }

  # QTI / AIDL style: no `type`, but there is `connection`
  if (conn == "usb" || tl ~ /usb/) return "usb"
  if (tl ~ /speaker/ || tl ~ /earpiece/) return "mixer"
  if (tl ~ /wired|headset|headphone/) return "wired"
  return ""
}

function mix_class(B, bn,   head, name, role, flags, nl, i, hasp) {
  if (is_excluded_module(CUR_MOD)) return ""
  head  = open_tag_text(B, bn)
  name  = attr(head, "name")
  role  = attr(head, "role")
  nl    = tolower(name)
  # `flags` is usually on the opening tag, but several ROMs -- the Redmi K20
  # Pro's factory file among them -- wrap it onto the next line.  Classifying
  # from the head line alone silently skipped every such port (direct_pcm and
  # voip_rx included), so scan the whole opening tag / block for it.
  flags = attr(head, "flags")
  for (i = 1; i <= bn && flags == ""; i++) flags = attr(B[i], "flags")
  if (role != "source") return ""
  # Never touch Bluetooth / LE Audio / A2DP / Hearing Aid / Submix / Call ports
  if (nl ~ /(^|[ _-])(bt|a2dp|ble|le_audio|lc3|hearing_aid|r_submix|sco|voice|voip|incall|haptic|spatial)/) return ""
  if (flags ~ /DIRECT/ && flags !~ /COMPRESS_OFFLOAD|MMAP_NOIRQ|SPATIALIZER|OFFLOAD|RAW|VOIP/) return "direct"
  if ((flags ~ /PRIMARY/ && flags !~ /RAW/) || name ~ /^(low_latency|deep_buffer)/) return "mixer"
  # A dynamic vendor HiFi port ("hifi_playback"): no flags at all, and the name
  # carries "hifi".  Only touched when the caller asked for a static rate --
  # this is the port USB audio actually plays through on Qualcomm/OnePlus-style
  # ROMs, and it is the one port neither MIXER nor the HAL rate table can reach.
  if (HIFI ~ /^[0-9]+$/ && flags == "" && name ~ /[Hh]ifi/) return "hifi"
  # Static-profile USB output mixPort (e.g. "usb device output" in
  # usb_audio_policy_configuration.xml when the vendor declared static profiles):
  # lift its rate ceiling and bit depths just like the USB devicePort.
  # Profile-less (dynamic) usb_device output mixPorts MUST stay untouched so
  # HAL capability negotiation is never defeated (MTK xaga verified).
  if (nl ~ /usb/ && nl !~ /accessory|input|mic|capture|surround/) {
    hasp = 0
    for (i = 1; i <= bn; i++) if (is_pblk(i)) { hasp = 1; break }
    if (hasp) return "usb"
  }
  return ""
}

# ============================================================ block rewriting
#
# Fill in a *dynamic* vendor HiFi mixPort (e.g. Qualcomm/OnePlus "hifi_playback")
# with a static profile, so AudioPolicyManager stops pinning it to whatever the
# DAC advertises as its maximum.  The stock port is self-closing and profile
# free, which is exactly why the policy asks the HAL at run time and then takes
# the maximum; with a static profile in the file it takes ours instead
# (verified on a Redmi K20 Pro, Android 16: the live port went 384000 -> 192000
# Hz, so a 192k source plays with zero resampling instead of an upsampling 2x).
#
# A port the vendor already gave profiles to is NOT dynamic -- leave it alone,
# we would only be guessing at capabilities the HAL knows better than we do.
function emit_hifi(bn, name,   i, k, ind, head, op, b, prof, np, PLN) {
  # dynamic means: not a single <profile> anywhere inside the block
  for (i = 1; i <= bn; i++) if (is_pblk(i)) { for (i = 1; i <= bn; i++) out(B[i]); return }

  head = B[1]
  ind = head
  sub(/[^ \t].*$/, "", ind)          # the port's own indentation
  if (ind == "") ind = "                "

  np = 0
  for (b = 16; b <= 32; b += 8) {
    if ((BITS + 0) < b) continue     # respect the user's bit-depth tier
    if (DIA == "qti")
      prof = ind "    <profile samplingRates=\"" HIFI "\" channelLayouts=\"LAYOUT_STEREO\" formatType=\"PCM\" pcmType=\"" fmt_name(b) "\" />"
    else
      prof = ind "    <profile name=\"\" format=\"" fmt_name(b) "\" samplingRates=\"" HIFI "\" channelMasks=\"AUDIO_CHANNEL_OUT_STEREO\"/>"
    np++; PLN[np] = prof
  }
  if (np == 0) { for (i = 1; i <= bn; i++) out(B[i]); return }

  if (bn == 1 && head ~ /\/>[ \t]*$/) {
    # self-closing:  <mixPort ... />  ->  <mixPort ...> profiles </mixPort>
    op = head
    sub(/[ \t]*\/>[ \t]*$/, ">", op)
    out(op)
    for (k = 1; k <= np; k++) out(PLN[k])
    out(ind "</mixPort>")
  } else {
    # already has a closer: insert the profiles just before </mixPort>
    for (i = 1; i <= bn; i++) {
      if (i == bn && CLIVE[BREF + i - 1] ~ /<\/mixPort>/) for (k = 1; k <= np; k++) out(PLN[k])
      out(B[i])
    }
  }

  CHANGED = 1
  NPORT++
  PORTS = PORTS (PORTS == "" ? "" : ",") "mix:" name "=HIFI"
}

# Work in *element* units, never in physical-line units: Qualcomm's AOSP-style
# files wrap a single <profile> over four lines, so a line-oriented rewriter
# would never even see the samplingRates attribute.  The original line breaks
# and indentation are preserved, so the diff stays minimal.
function emit_block(bn, cls, kind, name,
                    i, k, e, ne, ln, ft, tok, ispcm, fpcm,
                    rates, rline, pb16, pb24, pb32, old, nw, tag, v, b,
                    bs, be, cn, lastend, chm, chl, chd, why) {
  if (cls == "") { for (i = 1; i <= bn; i++) out(B[i]); return }
  if (cls == "hifi") { emit_hifi(bn, name); return }

  for (i = 1; i <= bn; i++) T[i] = B[i]

  ne = 0; fpcm = 0; lastend = 0
  pb16 = 0; pb24 = 0; pb24p = 0; pb24f = 0; pb32 = 0

  # ---- 0. DIRECT concurrency guard (HyperOS 4 seek/skip mixer fallback &
  #         ColorOS 17 gapless 96->48 transition fix).
  #         When maxOpenCount/maxActiveCount are omitted on direct_pcm(_out),
  #         AudioPolicyManager defaults both to 1: opening the next track or
  #         seeking while the previous direct stream is still draining/closing
  #         (e.g. recommendedMuteDurationMs="160") hits curOpenCount>=1 and
  #         either forces fallback to deep_buffer/low_latency (mixer) or refuses
  #         to switch sample rates until manually paused.  Lifting to 4/2 lets
  #         gapless and seek transitions open the new direct stream cleanly.
  if (kind == "mix" && cls == "direct") {
    if (ensure_open_attr_min(T, bn, "maxOpenCount", 4)) CHANGED = 1
    if (ensure_open_attr_min(T, bn, "maxActiveCount", 2)) CHANGED = 1
  }

  # ---- 1. locate the profile elements and rewrite their rate lists --------
  i = 1
  while (i <= bn) {
    if (!is_pblk(i)) { i++; continue }
    bs = i
    be = i
    while (be < bn && CLIVE[BREF + be - 1] !~ /\/>/) be++
    ne++
    ESTART[ne] = bs
    EEND[ne] = be
    lastend = be

    ft = ""; tok = ""; rates = ""; rline = 0; EFL[ne] = 0
    for (k = bs; k <= be; k++) {
      ln = B[k]
      if (ft == "")    { v = attr(ln, "formatType");    if (v != "") ft = v }
      if (tok == "")   { v = attr(ln, FKEY);            if (v != "") { tok = v; EFL[ne] = k } }
      if (rates == "") { v = attr(ln, "samplingRates"); if (v != "") { rates = v; rline = k } }
    }
    ispcm = (ft == "" || ft ~ /PCM/) && tok != "" && tok !~ /NON_PCM/
    if (ispcm) {
      if (fpcm == 0) fpcm = ne
      b = fmt_bits(tok)
      if (b == 16) pb16 = 1
      else if (b == 24) {
        pb24 = 1
        if (tok == "FIXED_Q_8_24" || tok ~ /PCM_8_24_BIT/) pb24f = 1
        else pb24p = 1
      }
      else if (b == 32) pb32 = 1
    }

    if (rates != "" && rline > 0) {
      nw = ""
      if (cls == "direct" || cls == "usb" || cls == "wired") {
        nw = make_rates(rates, (cls == "direct" ? DIRECT_POOL : DEV_POOL), CEIL)
      } else if (cls == "mixer" && ispcm) {
        if (kind == "mix") {
          # mixer mixPorts belong to the MIXER knob only -- SPK never touches them
          if ((MIXER + 0) != (FMIX + 0)) nw = mixer_only(rates, MIXER)
        } else if (SPK ~ /^[0-9]+$/) {
          # SPK pins the speaker / earpiece device port to one single rate:
          # a sink never picks by max, so the pinned rate is what plays.
          if (rates != SPK) nw = mixer_only(rates, SPK)
        } else if ((MIXER + 0) != (FMIX + 0)) {
          nw = add_rate(rates, MIXER)
        }
      }
      if (nw != "" && nw != rates) {
        T[rline] = setattr(T[rline], "samplingRates", nw)
        if (T[rline] != B[rline]) CHANGED = 1
      }
    }
    i = be + 1
  }

  # ---- 2. append the bit depths the factory did not declare.  The clone is
  #         a copy of the port's own first PCM profile, so attribute order,
  #         channel masks, indentation and line breaks are the phone's, not
  #         something we invented.
  cn = 0
  # tag is the port identity used by the guard's message and by the ports=
  # provenance line at the end of this function.  Set it ONCE here, before the
  # guard, so a refusal names the port it refused.
  tag = kind ":" name
  if (cls == "direct") tag = tag "=DIRECT"
  else if (cls == "mixer") tag = tag "=MIXER"
  # Mixer-class device ports (speaker / earpiece) join the fill only when the
  # caller raised SPKBITS above 16, and they use SPKBITS as their ceiling;
  # every other class keeps the global BITS ceiling.  Mixer *mixPorts* never
  # take part -- their depth belongs to the system mixer, not to us.
  if (fpcm > 0 && (cls != "mixer" || kind == "dev")) {
    bitcap = ((cls == "mixer") ? SPKBITS : BITS) + 0
    if (bitcap < 16 || bitcap > 32) bitcap = 16
    # the fill only happens for a depth the factory did not declare.
    # For usb/wired/direct ports at >=24-bit, emit BOTH packed 24-bit
    # (INT_24_BIT / PCM_24_BIT_PACKED) and 8.24 fixed-point (FIXED_Q_8_24 /
    # PCM_8_24_BIT) so 24-bit-in-32-bit USB streams match directly without
    # falling back to the mixer.
    need_fill = 0
    if (bitcap >= 24) {
      if (cls == "mixer") {
        if (pb24 == 0) need_fill = 1
      } else {
        if (pb24p == 0 || pb24f == 0) need_fill = 1
      }
    }
    if (bitcap >= 32 && pb32 == 0) need_fill = 1
    # ---- frame-size guard (2026-10-17, K20 Pro evidence) ------------------
    # AudioFlinger derives the frame size of an output stream from the profile
    # it opened: bytes-per-sample(format) x channel count.  A profile with NO
    # channel declaration at all yields a frame size of 0 there, and
    # AudioStreamOut::open() then hits
    #     LOG_ALWAYS_FATAL("frame size was 0 but must be greater than zero")
    # -> audioserver SIGABRT -> crash loop -> the phone never paints the boot
    # animation (10 identical tombstones on the Redmi K20 Pro).
    #
    # EMPTY is the fault this guard exists for: we clone the port's own first
    # PCM element, so an element with no channelMasks / channelLayouts at all
    # would be cloned into 24- and 32-bit siblings with nothing for the HAL to
    # resolve -> guaranteed frame size 0.  A hard refusal, because the module is
    # optional and keeping the factory policy costs only the patch.
    #
    # The literal "dynamic" is NOT in that class (DYN_STRICT=1 opts into the
    # stricter reading): it is the AOSP sentinel AUDIO_CHANNEL_OUT_DYNAMIC, the
    # vendor HAL is expected to resolve it, and the K20 Pro's own shipped,
    # 14.5 h-stable live policy contains exactly such a clone.  Refusing it
    # would silently delete the module's whole USB / wired tier.
    #
    # SCOPE -- this is the fix for the 2026-10-17 silent-corruption defect.  The
    # clone SOURCE is T[ESTART[fpcm]..EEND[fpcm]], and the guard used to read
    # channelMasks from T[bs..be] -- bs/be still holding the LAST profile of the
    # block at that point, not the first.  The two ranges differ whenever a
    # factory port declares different depth profiles, so the guard could pass a
    # port whose clone source is unfit (silent corruption) or refuse a port
    # whose clone source is fine (whole devicePort block dropped, exit 0).
    # Reading the clone source itself makes the verdict exact.
    if (need_fill) {
      bs = ESTART[fpcm]; be = EEND[fpcm]
      chm = ""; chl = ""
      for (k = bs; k <= be; k++) {
        if (chm == "") chm = attr(T[k], "channelMasks")
        if (chl == "") chl = attr(T[k], "channelLayouts")
      }
      chd = (chm != "") ? chm : chl
      if (chd == "" || (DYN_STRICT == 1 && chd == "dynamic")) {
        why = (chd == "") ? "no channelMasks / channelLayouts at all" : "channelMasks=\"dynamic\" (DYN_STRICT=1)"
        FAULTMSG = sprintf("port %s: the 24/32-bit clone source has %s, so the cloned profile would carry a frame size of 0, which AudioFlinger treats as fatal; refusing to generate this file", tag, why)
        return
      }
    }
    bs = ESTART[fpcm]; be = EEND[fpcm]
    nadd_list = 0
    if (bitcap >= 24) {
      if (cls == "mixer") {
        if (pb24 == 0) ADD_FMTS[++nadd_list] = 24
      } else {
        if (pb24p == 0) ADD_FMTS[++nadd_list] = 24
        if (pb24f == 0) ADD_FMTS[++nadd_list] = 248
      }
    }
    if (bitcap >= 32 && pb32 == 0) ADD_FMTS[++nadd_list] = 32
    for (fi = 1; fi <= nadd_list; fi++) {
      v = fmt_name(ADD_FMTS[fi])
      cn = 0
      for (k = bs; k <= be; k++) {
        ln = T[k]
        if (k == EFL[fpcm]) ln = setattr(ln, FKEY, v)
        cn++; CLN[cn] = ln
      }
      for (k = 1; k <= cn; k++) ADD[++AN] = CLN[k]
      ADDN = AN
      CHANGED = 1
    }
  }

  for (i = 1; i <= bn; i++) {
    out(T[i])
    if (i == lastend && ADDN > 0) {
      for (k = 1; k <= ADDN; k++) out(ADD[k])
      ADDN = 0; AN = 0
    }
  }

  NPORT++
  PORTS = PORTS (PORTS == "" ? "" : ",") tag
}

# ============================================================ main
END {
  mark_comments()

  qti = 0; aosp = 0
  for (i = 1; i <= N; i++) {
    if (CLIVE[i] ~ /pcmType="/) qti++
    else if (CLIVE[i] ~ /format="AUDIO_FORMAT_/) aosp++
  }
  if (qti == 0 && aosp == 0) {
    printf("patch_policy: no <profile> line with a known format attribute\n") > "/dev/stderr"
    exit 3
  }
  DIA  = (qti >= aosp) ? "qti" : "aosp"
  FKEY = (DIA == "qti") ? "pcmType" : "format"
  # The rate-list separator is a per-FILE style, not a dialect rule: the AOSP
  # documentation writes spaces, yet the Redmi K20 Pro's HIDL file uses commas
  # and its compressed_offload profile mixes spaces into a comma file.  Infer
  # the style from the document itself: if any samplingRates attribute carries
  # a comma, the file's dominant style is commas; otherwise spaces (which is
  # what a [dynamic]-only or space-styled file wants).  Getting this wrong on
  # an AOSP file makes AudioPolicyManager read the whole list as one bogus
  # rate, which takes the phone's audio down with it.
  RSEP = " "
  for (i = 1; i <= N; i++) {
    if (CLIVE[i] ~ /samplingRates="[^"]*,/) { RSEP = ","; break }
  }
  FMIX = factory_mix()
  if (FMIX !~ /^[0-9]+$/) FMIX = 48000

  CUR_MOD = ""
  i = 1
  while (i <= N) {
    # drop a provenance header from a previous run, so patching a patched file
    # is idempotent (defence in depth: the controller always patches the
    # archived factory copy, but a stale -- or hand-edited -- file must not
    # silently accumulate headers)
    if (index(L[i], MARKER) > 0 && CLIVE[i] ~ /^[ \t]*$/) { i++; continue }

    if (CLIVE[i] ~ /^[ \t]*<module[ \t>]/) {
      CUR_MOD = attr(CLIVE[i], "name")
    } else if (CLIVE[i] ~ /<\/module>/) {
      CUR_MOD = ""
    }

    if (CLIVE[i] ~ /^[ \t]*<mixPort[ \t>]/) {
      BREF = i
      bn = 0
      if (CLIVE[i] ~ /\/>[ \t]*$/) {
        # self-closing single-line port (e.g. stock "<mixPort name="hifi_playback"
        # role="source" />").  Without this branch the scanner would run on
        # until the NEXT port's </mixPort> and swallow it, silently skipping
        # every port in between.
        bn = 1; B[1] = L[i]; i++
      } else {
        while (i <= N) {
          bn++; B[bn] = L[i]
          if (CLIVE[i] ~ /<\/mixPort>/) { i++; break }
          i++
        }
      }
      mhead = open_tag_text(B, bn)
      emit_block(bn, mix_class(B, bn), "mix", attr(mhead, "name"))
      continue
    }
    if (CLIVE[i] ~ /^[ \t]*<devicePort[ \t>]/) {
      BREF = i
      bn = 0
      if (CLIVE[i] ~ /\/>[ \t]*$/) {
        bn = 1; B[1] = L[i]; i++          # same self-closing case, same trap
      } else {
        while (i <= N) {
          bn++; B[bn] = L[i]
          if (CLIVE[i] ~ /<\/devicePort>/) { i++; break }
          i++
        }
      }
      dhead = open_tag_text(B, bn)
      role = attr(dhead, "role")
      cls = (role == "" || role == "sink") ? dev_class(dhead) : ""
      tag = attr(dhead, "tagName"); if (tag == "") tag = attr(dhead, "type")
      emit_block(bn, cls, "dev", tag)
      continue
    }
    out(L[i])
    i++
  }

  # ---- FAULT CONSUMPTION -------------------------------------------------
  # The whole structural walk lives inside this END block, so a generator that
  # could not emit a sound product may only discover it part-way down
  # (emit_block sets FAULTMSG and returns).  Until this fix nothing ever read
  # that message: the block it belonged to was silently absent from the
  # product, stdout looked fine, stderr was empty and the exit code was 0 --
  # the caller would archive and mount a policy whose entire USB devicePort
  # block had vanished.  Consume it HERE, after the walk and BEFORE the first
  # output line: exit 1, message on stderr, empty stdout, exit-code-and-stderr
  # visible refusal as the header contract promises.
  if (FAULTMSG != "") {
    printf("patch_policy: %s\n", FAULTMSG) > "/dev/stderr"
    exit 1
  }

  hdr1 = "<!-- " MARKER " v" VER " | dialect=" DIA " | stock=" STOCKPATH " | mixer=" MIXER " ceiling=" CEIL " bits=" BITS " hifi=" HIFI " spk=" SPK " spkbits=" SPKBITS " | generated, do not hand edit -->"
  hdr2 = "<!-- " MARKER " | ports=" PORTS " | repo: android audio src bypass -->"

  start = 1
  if (ON >= 1 && O[1] ~ /^[ \t]*<\?xml/) {
    print O[1]
    start = 2
  }
  print hdr1
  print hdr2
  for (i = start; i <= ON; i++) print O[i]

  if (CHANGED == 0) {
    printf("patch_policy: dialect=%s, nothing to change in this file\n", DIA) > "/dev/stderr"
    exit 4
  }
  exit 0
}
