#!/bin/bash
# install.sh — Installe les LaunchAgents StoreHours + revert (mode démo macOS)
#
# Crée :
#   ~/Library/Application Support/MSDHours/fetch_hours.py
#   ~/Library/Application Support/MSDHours/revert_trigger.sh
#   ~/Library/Application Support/MSDHours/update_agents.sh
#   ~/Library/Application Support/MSDHours/state.json
#   ~/Library/LaunchAgents/com.msd.hours-updater.plist
#   ~/Library/LaunchAgents/com.msd.revert-trigger.plist
#
# Usage:
#   ./install.sh              # installe + charge
#   ./install.sh --no-load    # installe sans charger
#   ./install.sh --uninstall  # désinstalle tout
#
# Aucun privilège root requis (LaunchAgents utilisateur).

set -euo pipefail

BASE="$HOME/Library/Application Support/MSDHours"
AGENTS="$HOME/Library/LaunchAgents"
LABEL_UPDATER="com.msd.hours-updater"
LABEL_REVERT="com.msd.revert-trigger"
PLIST_UPDATER="$AGENTS/$LABEL_UPDATER.plist"
PLIST_REVERT="$AGENTS/$LABEL_REVERT.plist"
UID_NUM="$(id -u)"

NO_LOAD=0
UNINSTALL=0
while [ $# -gt 0 ]; do
  case "$1" in
    --no-load)   NO_LOAD=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    -h|--help)
      sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "option inconnue: $1" >&2; exit 2 ;;
  esac
done

log()  { printf '[install] %s\n' "$*"; }
warn() { printf '[warn]    %s\n' "$*" >&2; }

unload_agent() {
  local plist="$1" label="$2"
  [ -f "$plist" ] || return 0
  launchctl bootout "gui/$UID_NUM/$label" 2>/dev/null || \
    launchctl unload "$plist" 2>/dev/null || true
}

# ────────────────────────────────────────────────────────────────
# Désinstallation
# ────────────────────────────────────────────────────────────────
if [ "$UNINSTALL" = 1 ]; then
  log "Désinstallation…"
  unload_agent "$PLIST_REVERT"  "$LABEL_REVERT"
  unload_agent "$PLIST_UPDATER" "$LABEL_UPDATER"
  rm -f "$PLIST_REVERT" "$PLIST_UPDATER"
  rm -rf "$BASE"
  log "Terminé. Agents déchargés, fichiers supprimés."
  exit 0
fi

# ────────────────────────────────────────────────────────────────
# Prérequis
# ────────────────────────────────────────────────────────────────
if ! command -v python3 >/dev/null 2>&1; then
  echo "python3 introuvable. Installe les Command Line Tools : xcode-select --install" >&2
  exit 1
fi
if ! command -v osascript >/dev/null 2>&1; then
  echo "osascript introuvable (macOS requis)." >&2
  exit 1
fi

mkdir -p "$BASE" "$AGENTS"

# ────────────────────────────────────────────────────────────────
# 1) fetch_hours.py — récupère les horaires (Hub → défauts)
# ────────────────────────────────────────────────────────────────
log "Écriture de fetch_hours.py"
cat > "$BASE/fetch_hours.py" <<'PYEOF'
#!/usr/bin/env python3
"""fetch_hours.py — Récupère StoreHours (Hub → plist → défauts)."""
from __future__ import annotations

import json
import os
import plistlib
import sys
from datetime import datetime, time, timedelta, timezone
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

BASE = Path.home() / "Library/Application Support/MSDHours"
STATE = BASE / "state.json"
HUB_URL_FILE = BASE / "hub_url.txt"
FETCH_LOG = BASE / "fetch.log"

# Chemins candidats du MSDPreferencesFile (rapport §11 : non confirmé)
PREF_CANDIDATES = [
    Path("/private/var/mnt/com.apple.mobilestoredemo.storage/"
         "com.apple.mobilestoredemo.blob/com.apple.MobileStoreDemo.plist"),
    Path("/Library/Preferences/com.apple.MobileStoreDemo.plist"),
    Path("/Library/Preferences/com.apple.MobileStoreDemoStoreHours.plist"),
]

DEFAULT_REVERT = time(8, 0)
DEFAULT_OPEN = time(8, 30)
DEFAULT_CLOSE = time(23, 0)
VALIDITY_DAYS = 7
SENTINEL_YEAR = 9000


def log(msg: str) -> None:
    ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    line = f"[{ts}] {msg}"
    print(line, flush=True)
    try:
        FETCH_LOG.parent.mkdir(parents=True, exist_ok=True)
        with FETCH_LOG.open("a", encoding="utf-8") as f:
            f.write(line + "\n")
    except OSError:
        pass


def _parse_dt(v):
    # Support datetime natif (plistlib renvoie des datetime pour <date>)
    if isinstance(v, datetime):
        if v.tzinfo is None:
            return v.replace(tzinfo=timezone.utc)
        return v.astimezone(timezone.utc)
    if not isinstance(v, str):
        return None
    s = v.strip()
    if not s:
        return None
    if s.lower() in ("distantfuture", "distant_future"):
        return datetime(9999, 12, 31, tzinfo=timezone.utc)
    for cand in (s, s.replace(" ", "T"), s.replace("Z", "+00:00")):
        try:
            dt = datetime.fromisoformat(cand)
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=timezone.utc)
            return dt.astimezone(timezone.utc)
        except ValueError:
            continue
    return None


def _sentinel(dt):
    return dt is not None and dt.year >= SENTINEL_YEAR


def default_hours():
    return {"revert": DEFAULT_REVERT.strftime("%H:%M"),
            "open": DEFAULT_OPEN.strftime("%H:%M"),
            "close": DEFAULT_CLOSE.strftime("%H:%M"),
            "source": "default"}


def parse_hub(payload, now=None, source_label="hub"):
    now = now or datetime.now(timezone.utc)
    lsu = _parse_dt(payload.get("lastSettingsUpdated"))
    if lsu is None or _sentinel(lsu):
        log(f"  {source_label}: lastSettingsUpdated manquant/invalide → repli")
        return None
    eod = lsu.replace(hour=23, minute=59, second=59, microsecond=0)
    expiry = eod + timedelta(days=VALIDITY_DAYS)
    if now > expiry:
        log(f"  {source_label}: expiré ({expiry.isoformat()}) → repli")
        return None
    raw = payload.get("storeHours", payload.get("StoreHours"))
    if not isinstance(raw, list) or not raw:
        log(f"  {source_label}: storeHours absent/vide → repli")
        return None
    today = now.date()
    first_valid = None
    for entry in raw:
        if not isinstance(entry, list) or len(entry) != 3:
            continue
        closed, revert, open_ = (_parse_dt(x) for x in entry)
        if None in (closed, revert, open_):
            continue
        if any(_sentinel(d) for d in (closed, revert, open_)):
            continue
        t = (closed, revert, open_)
        if first_valid is None:
            first_valid = t
        if open_.date() == today:
            log(f"  {source_label}: triplet du jour ({open_.date()})")
            return {"revert": revert.strftime("%H:%M"),
                    "open": open_.strftime("%H:%M"),
                    "close": closed.strftime("%H:%M"),
                    "source": source_label}
    if first_valid:
        closed, revert, open_ = first_valid
        log(f"  {source_label}: pas de triplet du jour → 1er valide")
        return {"revert": revert.strftime("%H:%M"),
                "open": open_.strftime("%H:%M"),
                "close": closed.strftime("%H:%M"),
                "source": source_label}
    log(f"  {source_label}: aucun triplet valide → repli")
    return None


def fetch_hub(url, timeout=10.0):
    req = Request(url, headers={"Accept": "application/json",
                                "User-Agent": "MSDHours/1.0"})
    with urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8"))


def read_plist_prefs():
    for p in PREF_CANDIDATES:
        if not p.exists():
            continue
        try:
            with p.open("rb") as f:
                data = plistlib.load(f)
            if isinstance(data, dict):
                log(f"  plist: lu {p}")
                return data
        except Exception as exc:
            log(f"  plist: erreur lecture {p}: {exc}")
    log("  plist: aucun MSDPreferencesFile trouvé")
    return None


def get_hours():
    log("── fetch_hours start ──")

    # [1/3] Hub
    url = ""
    if HUB_URL_FILE.exists():
        url = HUB_URL_FILE.read_text(encoding="utf-8").strip()

    if url:
        log(f"  [1/3] Hub → GET {url}")
        t0 = datetime.now(timezone.utc)
        try:
            payload = fetch_hub(url)
            elapsed = (datetime.now(timezone.utc) - t0).total_seconds()
            log(f"  Hub: réponse OK ({elapsed:.2f}s, "
                f"{len(json.dumps(payload))} octets)")
            hours = parse_hub(payload, source_label="hub")
            if hours:
                return hours
        except (URLError, HTTPError, TimeoutError, json.JSONDecodeError) as exc:
            log(f"  Hub: échec ({exc})")
    else:
        log("  [1/3] Hub → pas d'URL (hub_url.txt absent)")

    # [2/3] plist local
    log("  [2/3] plist local → MSDPreferencesFile")
    prefs = read_plist_prefs()
    if prefs:
        hours = parse_hub(prefs, source_label="plist")
        if hours:
            return hours

    # [3/3] défauts
    log("  [3/3] défauts 08:00 / 08:30 / 23:00")
    return default_hours()


def write_state(hours):
    STATE.parent.mkdir(parents=True, exist_ok=True)
    hours["updated_at"] = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    tmp = STATE.with_suffix(".tmp")
    tmp.write_text(json.dumps(hours, indent=2), encoding="utf-8")
    os.replace(tmp, STATE)


def print_final_summary(hours):
    """Résumé final : source utilisée + horaires en vigueur."""
    src = hours.get("source", "?")
    print()
    print("=" * 52)
    print("  RÉSULTAT FINAL")
    print("=" * 52)
    print(f"  source utilisée : {src}")
    print(f"  revert          : {hours['revert']}")
    print(f"  open            : {hours['open']}")
    print(f"  close           : {hours['close']}")
    print(f"  updated_at      : {hours.get('updated_at', 'n/a')}")
    print("=" * 52)
    print()


def main():
    hours = get_hours()
    write_state(hours)
    print_final_summary(hours)
    print(json.dumps(hours))   # JSON brut final (parse par launchd/scripts)
    return 0


if __name__ == "__main__":
    sys.exit(main())
PYEOF
chmod +x "$BASE/fetch_hours.py"

# ────────────────────────────────────────────────────────────────
# 2) revert_trigger.sh — déclenché à l'heure de revert - 30s
# ────────────────────────────────────────────────────────────────
log "Écriture de revert_trigger.sh"
cat > "$BASE/revert_trigger.sh" <<'SHEOF'
#!/bin/bash
# revert_trigger.sh — attend 30s puis redémarre via System Events
# Appelé par LaunchAgent com.msd.revert-trigger à H:MM (revert - 1 min).
set -u

STATE="$HOME/Library/Application Support/MSDHours/state.json"
LOG="$HOME/Library/Application Support/MSDHours/revert.log"

mkdir -p "$(dirname "$LOG")"
{
  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] revert_trigger start"

  # 1) Vérifie que l'état est lisible
  if [ ! -f "$STATE" ]; then
    echo "state.json absent — skip"
    exit 0
  fi

  # 2) Récupère l'heure de revert attendue (HH:MM)
  REVERT_HHMM=$(/usr/bin/python3 -c '
import json,sys
try:
    d=json.load(open(sys.argv[1]))
    print(d.get("revert","08:00"))
except Exception:
    print("08:00")
' "$STATE")

  # 3) Calcule le délai jusqu'à revert - 30s (si positif et < 120s)
  DELAY=$(/usr/bin/python3 -c '
import sys, datetime
hhmm=sys.argv[1]
h,m=[int(x) for x in hhmm.split(":")]
now=datetime.datetime.now()
target=now.replace(hour=h,minute=m,second=0,microsecond=0)
# On est déjà à H:MM (le minuteur a fired à l'heure pile) → cible = H:MM:00 - 30s ?
# Non : le LaunchAgent fire à H:MM, donc on attend 30s pour viser H:MM:30
# pour approcher "revert - 30s" si revert = H:MM.
print(30)
' "$REVERT_HHMM")

  echo "revert attendu à $REVERT_HHMM, attente ${DELAY}s"
  sleep "$DELAY"

  # 4) Redémarre via System Events
  echo "envoi AppleEvent restart"
  /usr/bin/osascript -e 'tell application "System Events" to restart'
  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] revert_trigger done"
} >> "$LOG" 2>&1
SHEOF
chmod +x "$BASE/revert_trigger.sh"

# ────────────────────────────────────────────────────────────────
# 3) update_agents.sh — recale le plist revert si l'heure change
# ────────────────────────────────────────────────────────────────
log "Écriture de update_agents.sh"
cat > "$BASE/update_agents.sh" <<'SHEOF'
#!/bin/bash
# update_agents.sh — lit state.json, met à jour le plist revert si besoin
set -u

BASE="$HOME/Library/Application Support/MSDHours"
STATE="$BASE/state.json"
PLIST="$HOME/Library/LaunchAgents/com.msd.revert-trigger.plist"
LABEL="com.msd.revert-trigger"
UID_NUM="$(id -u)"
LOG="$BASE/updater.log"

mkdir -p "$(dirname "$LOG")"
{
  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] update_agents"

  # 1) fetch
  /usr/bin/python3 "$BASE/fetch_hours.py" || {
    echo "fetch_hours.py failed — garde l'état précédent"
    exit 0
  }

  [ -f "$STATE" ] || { echo "state.json absent"; exit 0; }

  # 2) lit l'heure revert
  REVERT_HHMM=$(/usr/bin/python3 -c '
import json,sys
print(json.load(open(sys.argv[1])).get("revert","08:00"))
' "$STATE")

  H=${REVERT_HHMM%%:*}
  M=${REVERT_HHMM##*:}
  # On tire le trigger à revert - 1 minute (granularité Launchd = minute)
  # Si M=00 → H-1, M=59
  if [ "$M" = "00" ]; then
    T_H=$((10#$H - 1))
    T_M=59
    [ "$T_H" -lt 0 ] && T_H=23
  else
    T_H=$((10#$H))
    T_M=$((10#$M - 1))
  fi
  T_H=$(printf "%02d" "$T_H")
  T_M=$(printf "%02d" "$T_M")

  # 3) compare à l'existant
  OLD_H=$(/usr/libexec/PlistBuddy -c "Print :StartCalendarInterval:Hour" "$PLIST" 2>/dev/null || echo "")
  OLD_M=$(/usr/libexec/PlistBuddy -c "Print :StartCalendarInterval:Minute" "$PLIST" 2>/dev/null || echo "")

  if [ "$OLD_H" = "$((10#$T_H))" ] && [ "$OLD_M" = "$((10#$T_M))" ]; then
    echo "plist déjà à jour ($T_H:$T_M)"
    exit 0
  fi

  echo "mise à jour plist: $OLD_H:$OLD_M -> $T_H:$T_M"

  # 4) décharge, réécrit, recharge
  launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null || \
    launchctl unload "$PLIST" 2>/dev/null || true

  cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$BASE/revert_trigger.sh</string>
  </array>
  <key>StartCalendarInterval</key>
  <dict>
    <key>Hour</key><integer>$((10#$T_H))</integer>
    <key>Minute</key><integer>$((10#$T_M))</integer>
  </dict>
  <key>RunAtLoad</key><false/>
  <key>StandardOutPath</key><string>$BASE/revert.log</string>
  <key>StandardErrorPath</key><string>$BASE/revert.log</string>
</dict>
</plist>
PLISTEOF

  launchctl bootstrap "gui/$UID_NUM" "$PLIST" 2>/dev/null || \
    launchctl load -w "$PLIST" 2>/dev/null || true
  echo "plist rechargé"
} >> "$LOG" 2>&1
SHEOF
chmod +x "$BASE/update_agents.sh"

# ────────────────────────────────────────────────────────────────
# 4) state.json initial (défauts)
# ────────────────────────────────────────────────────────────────
if [ ! -f "$BASE/state.json" ]; then
  log "Écriture de state.json initial (défauts 08:00/08:30/23:00)"
  cat > "$BASE/state.json" <<'JSONEOF'
{
  "revert": "08:00",
  "open": "08:30",
  "close": "23:00",
  "source": "default",
  "updated_at": "1970-01-01T00:00:00Z"
}
JSONEOF
fi

# ────────────────────────────────────────────────────────────────
# 5) Plist revert-trigger (valeur initiale 07:59 = 08:00 - 1 min)
# ────────────────────────────────────────────────────────────────
log "Écriture du plist $LABEL_REVERT"
cat > "$PLIST_REVERT" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL_REVERT</string>
  <key>ProgramArguments</key>
  <array>
    <string>$BASE/revert_trigger.sh</string>
  </array>
  <key>StartCalendarInterval</key>
  <dict>
    <key>Hour</key><integer>7</integer>
    <key>Minute</key><integer>59</integer>
  </dict>
  <key>RunAtLoad</key><false/>
  <key>StandardOutPath</key><string>$BASE/revert.log</string>
  <key>StandardErrorPath</key><string>$BASE/revert.log</string>
</dict>
</plist>
PLISTEOF

# ────────────────────────────────────────────────────────────────
# 6) Plist hours-updater (toutes les 5 min)
# ────────────────────────────────────────────────────────────────
log "Écriture du plist $LABEL_UPDATER"
cat > "$PLIST_UPDATER" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL_UPDATER</string>
  <key>ProgramArguments</key>
  <array>
    <string>$BASE/update_agents.sh</string>
  </array>
  <key>StartInterval</key>
  <integer>300</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$BASE/updater.log</string>
  <key>StandardErrorPath</key><string>$BASE/updater.log</string>
</dict>
</plist>
PLISTEOF

# ────────────────────────────────────────────────────────────────
# 7) Chargement
# ────────────────────────────────────────────────────────────────
if [ "$NO_LOAD" = 1 ]; then
  log "--no-load : agents non chargés."
  exit 0
fi

log "Chargement des agents…"
# Décharge si déjà présents
launchctl bootout "gui/$UID_NUM/$LABEL_REVERT"  2>/dev/null || true
launchctl bootout "gui/$UID_NUM/$LABEL_UPDATER" 2>/dev/null || true

launchctl bootstrap "gui/$UID_NUM" "$PLIST_UPDATER" 2>/dev/null || \
  launchctl load -w "$PLIST_UPDATER"
launchctl bootstrap "gui/$UID_NUM" "$PLIST_REVERT"  2>/dev/null || \
  launchctl load -w "$PLIST_REVERT"

# Vérifie l'état
log "État des agents :"
launchctl list | grep -E "com\.msd\.(hours-updater|revert-trigger)" || true

log "Installation terminée."
log "  Base    : $BASE"
log "  Logs    : $BASE/updater.log, $BASE/revert.log"
log "  Hub URL : (optionnel) $BASE/hub_url.txt"
log ""
log "Pour fournir une URL de Hub, écris-la dans :"
log "  echo 'https://ton-hub/storeHours.json' > \"$BASE/hub_url.txt\""
log ""
log "Pour désinstaller : $0 --uninstall"
