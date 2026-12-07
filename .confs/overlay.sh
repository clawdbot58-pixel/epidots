#!/bin/sh
# epidots overlay engine — the part that makes the rice *yours*.
#
#   ~/afs/.confs/local/    YOUR settings. Never touched by `rice update`,
#                          never committed, survives every seat.
#   ~/afs/.confs/shared/   Settings pushed to everyone (by whoever maintains
#                          the rice). Updated by `rice update` / autoupdate.
#
# Both are applied ON TOP of the rice config, in this order:
#   local/  wins over  shared/  wins over  the rice's own file.
#
# What you can drop in (all optional, all validated before use):
#
#   shell/zsh.zsh      sourced at the END of .zshrc   (aliases, keys, prompt)
#   shell/bash.bash    sourced at the END of .bashrc
#   shell/profile      sourced at the END of .profile
#   bin/<name>         put on PATH (made executable), AFTER the rice bins,
#                      so you can override e.g. `menu` or `shot`
#   packages.txt       extra nix packages (installed like manifest.txt)
#   i3/config          appended to the i3 config (binds, bars, fonts, ...)
#   picom.conf         replaces picom.conf
#   tmux.conf          sourced after tmux.conf, and re-sourced on `tmux source-file`
#   vimrc              sourced after vimrc
#   autostart/*.sh     run once per i3 launch (keyboard, xrandr, daemons, ...)
#
# NEVER-BRICKED: every file is checked before it can do damage —
#   shell files  -> sh -n / zsh -n   (a broken file is skipped, not sourced)
#   i3 config    -> base+overlay must pass `i3 -C`, else the base is kept
#   packages     -> a failed install degrades to "no extra packages"
# A broken overlay can never block a login, a session, or `rice off`.
# Undo one change: delete the file. Undo all of it: `rm -rf ~/afs/.confs/local`.

# This file is sourced from several places (lib.sh, the rc files,
# bin/overlay, bin/overlay-autostart) — it must work no matter who sources
# it, so it never assumes $CONF / $PROFILE are already set.
AFS_DIR="${AFS_DIR:-$HOME/afs}"
CONF="${CONF:-$AFS_DIR/.confs}"
PROFILE="${PROFILE:-$CONF/nix-profile}"

# ---- helpers -------------------------------------------------------------

# source a shell overlay, but only if it parses for its own shell
overlay_shell() { # overlay_shell <sh|zsh> <file>
  [ -f "$1" ] || return 0
  if [ "$2" = zsh ]; then
    command -v zsh >/dev/null 2>&1 || return 0
    zsh -n "$1" 2>/dev/null || {
      echo "epidots: $1 has a zsh syntax error — NOT sourced" >&2
      return 0
    }
  else
    sh -n "$1" 2>/dev/null || {
      echo "epidots: $1 has a syntax error — NOT sourced" >&2
      return 0
    }
  fi
  . "$1"
  return 0
}

# pick the winning file for a name: local/ beats shared/
overlay_pick() { # overlay_pick <relative-name> -> prints path or nothing
  for d in "$CONF/local" "$CONF/shared"; do
    [ -f "$d/$1" ] && { printf '%s\n' "$d/$1"; return 0; }
  done
  return 0
}

# PATH: rice bins first, then shared/bin, then local/bin — so your own
# script can shadow a rice one on purpose (delete it to get the rice back)
overlay_path() {
  p="$HOME/afs/.confs/bin"
  [ -d "$CONF/shared/bin" ] && p="$p:$CONF/shared/bin"
  [ -d "$CONF/local/bin" ]  && p="$p:$CONF/local/bin"
  PATH="$p:$PATH"
  export PATH
  for d in "$CONF/shared/bin" "$CONF/local/bin"; do
    [ -d "$d" ] && chmod +x "$d"/* 2>/dev/null
  done
  return 0
}

# extra nix packages (local/packages.txt beats shared/packages.txt)
overlay_packages() {
  f=$(overlay_pick packages.txt)
  [ -n "$f" ] || return 0
  # shellcheck disable=SC2046
  set -- $(sed -e 's/#.*//' -e 's/[[:space:]]//g' "$f" |
    grep -v '^$' | sed 's|^|nixpkgs#|')
  [ $# -eq 0 ] && return 0
  mkdir -p "$(dirname "$PROFILE")"
  if nix profile install --profile "$PROFILE" "$@" ||
     nix profile add --profile "$PROFILE" "$@"; then
    :
  else
    echo "epidots: $(basename "$(dirname "$f")")/packages.txt install failed — the rest of the rice still works" >&2
  fi
  return 0
}

# i3: rice config + overlay, validated as ONE file before it is linked.
# Result lands in .confs/.i3-effective, which apply() links into ~/.config.
# A config that doesn't parse keeps the previous good one (never bricks).
overlay_i3() {
  base="$CONF/config/i3/config"
  [ -f "$base" ] || return 0
  ov=$(overlay_pick i3/config)
  eff="$CONF/.i3-effective"
  {
    cat "$base"
    if [ -n "$ov" ]; then
      echo "# ---- overlay: $ov ----"
      cat "$ov"
    fi
  } > "$eff.tmp" 2>/dev/null || { rm -f "$eff.tmp"; return 0; }
  if command -v i3 >/dev/null 2>&1 && ! i3 -C -c "$eff.tmp" >/dev/null 2>&1; then
    echo "epidots: WARNING: your i3 overlay does not parse — keeping the rice config (current session stays up)" >&2
    echo "epidots: fix it: nano $ov   then: ~/afs/rice sync" >&2
    rm -f "$eff.tmp"
    [ -f "$eff" ] || cp -f "$base" "$eff" 2>/dev/null
    return 0
  fi
  mv -f "$eff.tmp" "$eff"
  return 0
}

# reload the running i3 so an overlay change shows up without a logout.
# Never restarts onto a config that doesn't parse (that would brick the
# session); the parse check is overlay_i3's job, this only re-reads it.
overlay_reload_i3() {
  command -v i3-msg >/dev/null 2>&1 || return 0
  if [ -z "${DISPLAY:-}" ]; then
    _penv=$(systemctl --user show-environment 2>/dev/null)
    _d=$(printf '%s\n' "$_penv" | sed -n 's/^DISPLAY=//p' | head -1)
    _xa=$(printf '%s\n' "$_penv" | sed -n 's/^XAUTHORITY=//p' | head -1)
    [ -n "$_d" ] && { DISPLAY="$_d"; export DISPLAY; }
    [ -n "$_xa" ] && { XAUTHORITY="$_xa"; export XAUTHORITY; }
  fi
  [ -n "${DISPLAY:-}" ] || { echo "overlay: no X display here — i3 applies it at next launch"; return 0; }
  _eff="$CONF/.i3-effective"
  if command -v i3 >/dev/null 2>&1 && [ -f "$_eff" ] &&
     ! i3 -C -c "$_eff" >/dev/null 2>&1; then
    echo "overlay: i3 config does not parse — NOT reloading (session stays up)" >&2
    return 0
  fi
  i3-msg reload >/dev/null 2>&1 ||
    echo "overlay: could not reach i3 — it applies at the next launch" >&2
  return 0
}

# ---- apply ---------------------------------------------------------------
apply_overlay() {
  [ -d "$CONF/local" ] || [ -d "$CONF/shared" ] || return 0

  # shell hooks: appended to the linked rc files (see the source lines in
  # .confs/zshrc, bashrc and profile — they call these helpers)
  overlay_path
  overlay_i3

  # config replacements: link the winner over the rice file
  f=$(overlay_pick picom.conf)
  [ -n "$f" ] && link "$f" "$CONF/picom.conf"
  f=$(overlay_pick tmux.conf)
  [ -n "$f" ] && link "$f" "$HOME/.tmux.conf"
  f=$(overlay_pick vimrc)
  [ -n "$f" ] && link "$f" "$HOME/.vimrc"

  overlay_packages
  return 0
}

# shell-hook entry points, called from the rc files (they must never fail)
overlay_zsh_hook()   { overlay_shell "$(overlay_pick shell/zsh.zsh)"; }
overlay_bash_hook()  { overlay_shell "$(overlay_pick shell/bash.bash)"; }
overlay_profile_hook() { overlay_shell "$(overlay_pick shell/profile)" sh; }

# ---- autostart (once per i3 launch, called from the i3 config) ----------
# keyboard layout, xrandr, your own daemons: anything that must run at
# session start. Each script is independent — one failing doesn't stop the
# others, and none of them can keep i3 from starting.
overlay_autostart() {
  [ -d "$CONF/local/autostart" ] || [ -d "$CONF/shared/autostart" ] || return 0
  for d in "$CONF/shared/autostart" "$CONF/local/autostart"; do
    [ -d "$d" ] || continue
    for s in "$d"/*.sh; do
      [ -f "$s" ] || continue
      sh -n "$s" 2>/dev/null || {
        echo "epidots: autostart $s has a syntax error — skipped" >&2
        continue
      }
      chmod +x "$s" 2>/dev/null
      sh "$s" >/dev/null 2>&1 &
    done
  done
  return 0
}

# ---- report (used by `rice diag`) ---------------------------------------
overlay_diag() {
  for d in local shared; do
    if [ -d "$CONF/$d" ]; then
      echo "  $d/: present"
      for f in shell/zsh.zsh shell/bash.bash shell/profile packages.txt \
               i3/config picom.conf tmux.conf vimrc; do
        [ -f "$CONF/$d/$f" ] && echo "    $f"
      done
      [ -d "$CONF/$d/bin" ] &&
        echo "    bin/: $(ls "$CONF/$d/bin" 2>/dev/null | tr '\n' ' ')"
      [ -d "$CONF/$d/autostart" ] &&
        echo "    autostart/: $(ls "$CONF/$d/autostart" 2>/dev/null | tr '\n' ' ')"
      # an overlay that does not parse is the #1 "why is my change ignored?"
      if [ -f "$CONF/$d/i3/config" ]; then
        _b="$CONF/config/i3/config"
        _t=$(mktemp) || continue
        { cat "$_b"; echo "# overlay"; cat "$CONF/$d/i3/config"; } > "$_t" 2>/dev/null
        if command -v i3 >/dev/null 2>&1; then
          if i3 -C -c "$_t" >/dev/null 2>&1; then
            echo "    i3 overlay: parses OK"
          else
            echo "    i3 overlay: DOES NOT PARSE — ignored, rice config is used"
          fi
        fi
        rm -f "$_t"
      fi
      for f in shell/zsh.zsh shell/bash.bash shell/profile; do
        [ -f "$CONF/$d/$f" ] || continue
        case "$f" in
          *.zsh) command -v zsh >/dev/null 2>&1 &&
                 { zsh -n "$CONF/$d/$f" 2>/dev/null ||
                   echo "    $f: ZSH SYNTAX ERROR — not sourced"; } ;;
          *) sh -n "$CONF/$d/$f" 2>/dev/null ||
               echo "    $f: SYNTAX ERROR — not sourced" ;;
        esac
      done
    else
      echo "  $d/: (none)"
    fi
  done
  return 0
}