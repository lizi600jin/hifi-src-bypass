#!/system/bin/sh
# ==============================================================================
# HiFi SRC Bypass - i18n helper
#
#   Sourced by bin/hifi and bin/probe192.sh.  Sourced, never executed: it has to
#   share the caller's variables, and a subshell would lose them.
#
# WHY A CATALOG AND NOT TWO FILES
#   The module prints around 600 user-facing strings.  Keeping an English copy of
#   bin/hifi and bin/probe192.sh would mean every future fix has to be made twice,
#   and the second copy is the one that rots.  Instead there is one source file
#   per language: a flat "key<TAB>text" catalog, loaded once, keyed by a stable
#   id.  The scripts call t <key> and never contain English.
#
# WHY KEYS AND NOT THE CHINESE STRING AS THE KEY
#   Editing the Chinese wording would silently break every lookup.  A key stays
#   tied to the message, not to its current spelling.
#
# FORMAT
#   lang/en.cat  and  lang/zh.cat, one line each:
#       key<TAB>text
#   Lines starting with # are comments.  An empty text is legal and means
#   "this key is deliberately empty in this language".
#
# FALLBACK
#   A missing key in the active language falls back to Chinese, then to the key
#   itself.  That ordering matters: a half-translated release still works and
#   shows a readable Chinese line rather than "i18n.missing.key".
# ==============================================================================

HIFI_LANG_DIR="${MODDIR:-.}/lang"

# Active language.  Order of precedence:
#   1. HIFI_LANG in the environment (tests, and a user who wants to override)
#   2. the value in config.conf, written by `hifi set lang en` / WebUI button
#   3. default to Chinese (zh); English is toggled explicitly via UI or CLI
i18n_detect() {
  if [ -n "${HIFI_LANG:-}" ]; then
    _il="$HIFI_LANG"
  elif [ -n "${LANG_SETTING:-}" ]; then
    _il="$LANG_SETTING"
  else
    _il=zh
  fi
  case "$_il" in
    zh|en) : ;;
    *)     _il=zh ;;
  esac
  printf '%s' "$_il"
}

# Resolved lazily, not at source time.  load_conf() runs AFTER this file is
# sourced and is what fills LANG_SETTING from config.conf, so resolving here
# would always miss a persisted choice.  i18n_ready runs on the first t() call,
# by which point the config has been read.
HIFI_LANG_ACTIVE=""
_i18n_file=""
_i18n_fb_file=""
i18n_ready() {
  [ -n "$HIFI_LANG_ACTIVE" ] && return 0
  HIFI_LANG_ACTIVE="$(i18n_detect)"
  _i18n_load "$HIFI_LANG_ACTIVE"
}

# Record catalog file paths once.  Passing file paths directly to a single awk
# pass avoids copying a ~95 KB shell variable through a pipe on every t() call
# and cuts per-message fork count from 3 awks down to 1.
_i18n_load() {
  _i18n_lang="$1"
  _i18n_file=""
  _i18n_fb_file=""
  [ -r "$HIFI_LANG_DIR/$_i18n_lang.cat" ] && _i18n_file="$HIFI_LANG_DIR/$_i18n_lang.cat"
  if [ "$_i18n_lang" != zh ] && [ -r "$HIFI_LANG_DIR/zh.cat" ]; then
    _i18n_fb_file="$HIFI_LANG_DIR/zh.cat"
  fi
}

# t <key> [arg...]
#   Prints the text for <key>, expanding literal \n and substituting %1..%9 in
#   one single awk pass over the active catalog (falling back to zh.cat).
t() {
  _t_key="$1"
  shift 2>/dev/null || true
  i18n_ready

  if [ -z "$_i18n_file" ] && [ -z "$_i18n_fb_file" ]; then
    printf '%s\n' "$_t_key"
    return 0
  fi

  awk -F'\t' -v k="$_t_key" \
      -v a1="${1-}" -v a2="${2-}" -v a3="${3-}" \
      -v a4="${4-}" -v a5="${5-}" -v a6="${6-}" \
      -v a7="${7-}" -v a8="${8-}" -v a9="${9-}" \
      -v nargs="$#" '
    function emit(s) {
      gsub(/\\\\n/, "\n", s)
      if (nargs > 0) {
        gsub(/%1/, a1, s); gsub(/%2/, a2, s); gsub(/%3/, a3, s)
        gsub(/%4/, a4, s); gsub(/%5/, a5, s); gsub(/%6/, a6, s)
        gsub(/%7/, a7, s); gsub(/%8/, a8, s); gsub(/%9/, a9, s)
      }
      print s
    }
    $1 == k {
      sub(/^[^\t]*\t/, "")
      if ($0 != "") {
        emit($0)
        found = 1
        exit 0
      }
    }
    END {
      if (!found) print k
    }
  ' ${_i18n_file:+"$_i18n_file"} ${_i18n_fb_file:+"$_i18n_fb_file"}
}

# Force a language at runtime (`hifi set lang en` re-execs with this exported).
t_lang() { i18n_ready; printf '%s\n' "$HIFI_LANG_ACTIVE"; }

# Re-resolve after a `hifi set lang`, so the REST of this same process prints in
# the newly chosen language instead of waiting for the next invocation.
t_lang_reload() {
  HIFI_LANG_ACTIVE=""
  _i18n_file=""
  _i18n_fb_file=""
  i18n_ready
}
