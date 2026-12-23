#!/bin/bash
# install.sh — Installe les LaunchAgents StoreHours + revert (macOS démo)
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
#   ./install.sh                  # installe, récupère les horaires, charge
#   ./install.sh --no-load        # installe sans charger les agents
#   ./install.sh --no-escalation  # ne tente pas la lecture root du plist demod
#   ./install.sh --uninstall      # désinstalle tout
#
# Les LaunchAgents sont utilisateur. La lecture du plist de demod
# (/private/var/mnt/.../Metadata/com.apple.MobileStoreDemo.plist) est root-only :
# le script tente une escalade via les credentials admin démo (helper XPC signé
# ad-hoc com.apple.SecurityAgent), puis sudo/osascript. Sans état démo, il
# retombe proprement sur le Hub optionnel ou les défauts.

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
NO_ESCALATION=0
while [ $# -gt 0 ]; do
  case "$1" in
    --no-load)       NO_LOAD=1; shift ;;
    --no-escalation) NO_ESCALATION=1; shift ;;
    --uninstall)     UNINSTALL=1; shift ;;
    -h|--help)       sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "option inconnue: $1" >&2; exit 2 ;;
  esac
done

log()  { printf '[install] %s\n' "$*"; }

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
  log "Terminé."
  exit 0
fi

# ────────────────────────────────────────────────────────────────
# Prérequis
# ────────────────────────────────────────────────────────────────
command -v python3 >/dev/null 2>&1 || { echo "python3 introuvable" >&2; exit 1; }
command -v osascript >/dev/null 2>&1 || { echo "osascript introuvable" >&2; exit 1; }

mkdir -p "$BASE" "$AGENTS"

# ────────────────────────────────────────────────────────────────
# 1) fetch_hours.py — Hub → défauts, logs explicites, résumé final
# ────────────────────────────────────────────────────────────────
log "Écriture de fetch_hours.py"
cat > "$BASE/fetch_hours.py" <<'PYEOF'
#!/usr/bin/env python3
"""fetch_hours.py — Récupère StoreHours (Hub → défauts) + résumé final."""
from __future__ import annotations

import base64
import getpass
import json
import os
import plistlib
import stat
import subprocess
import sys
from datetime import datetime, time, timedelta, timezone
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

BASE = Path.home() / "Library/Application Support/MSDHours"
STATE = BASE / "state.json"
HUB_URL_FILE = BASE / "hub_url.txt"
FETCH_LOG = BASE / "fetch.log"
HELPER = BASE / "msd_admin_creds"
NO_ESCALATION_MARKER = BASE / "no_escalation"

# MSDPreferencesFile : chemin construit par demod (MSDPreferencesFile
# preferencesFileUrl) = base /private/var/mnt/.../Metadata + nom + .plist.
# Le fichier est root-only ; MSD_PREFS_PATH permet de tester avec un fixture.
DEFAULT_PREF = ("/private/var/mnt/com.apple.mobilestoredemo.storage/"
                "com.apple.mobilestoredemo.blob/Metadata/"
                "com.apple.MobileStoreDemo.plist")
PREF_PATH = Path(os.environ.get("MSD_PREFS_PATH", DEFAULT_PREF))

DEFAULT_REVERT = time(8, 0)
DEFAULT_OPEN = time(8, 30)
DEFAULT_CLOSE = time(23, 0)
VALIDITY_DAYS = 7
# NSDate.distantFuture vaut 4001-01-01, pas 9999 : un seuil à 9000 laisserait
# passer la sentinelle des StoreHours. Les vraies dates sont proches de now.
SENTINEL_YEAR = 2100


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
    """Parse une date plist / Hub.

    Formats acceptés : datetime plistlib, ISO 8601 (Z ou offset), et le format
    de +[NSDate dateFromString:] utilisé par MobileStoreDemo
    ("yyyy-MM-dd HH:mm:ss +0000"). Les dates naïves sont supposées UTC
    (les plist <date> le sont) ; les offsets explicites sont conservés.
    """
    if isinstance(v, datetime):
        if v.tzinfo is None:
            return v.replace(tzinfo=timezone.utc)
        return v
    if isinstance(v, (int, float)):
        try:
            return datetime.fromtimestamp(float(v), tz=timezone.utc)
        except (OverflowError, OSError, ValueError):
            return None
    if not isinstance(v, str):
        return None
    s = v.strip()
    if not s:
        return None
    low = s.lower()
    if low in ("distantfuture", "distant_future"):
        return datetime(9999, 12, 31, tzinfo=timezone.utc)
    if low in ("distantpast", "distant_past"):
        return datetime(1, 1, 1, tzinfo=timezone.utc)
    for cand in (s, s.replace(" ", "T"), s.replace("Z", "+00:00")):
        try:
            dt = datetime.fromisoformat(cand)
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=timezone.utc)
            return dt
        except ValueError:
            continue
    for fmt in ("%Y-%m-%d %H:%M:%S %z",
                "%Y-%m-%d %H:%M:%S",
                "%Y-%m-%d"):
        try:
            dt = datetime.strptime(s, fmt)
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=timezone.utc)
            return dt
        except ValueError:
            continue
    return None


def _sentinel(dt):
    # Sentinelle future (distantFuture) ou date non initialisée (distantPast /
    # époque Unix) : dans les deux cas, ce n'est pas un horaire exploitable.
    return dt is not None and (dt.year >= SENTINEL_YEAR or dt.year <= 1970)


def default_hours():
    return {"revert": DEFAULT_REVERT.strftime("%H:%M"),
            "open": DEFAULT_OPEN.strftime("%H:%M"),
            "close": DEFAULT_CLOSE.strftime("%H:%M"),
            "source": "default"}


def parse_hub(payload, now=None, source_label="hub"):
    """Parse un dict Hub/plist → StoreHours (heures locales) ou None."""
    now = now or datetime.now(timezone.utc)
    if now.tzinfo is None:
        now = now.replace(tzinfo=timezone.utc)
    lsu = _parse_dt(payload.get("lastSettingsUpdated"))
    if lsu is None or _sentinel(lsu):
        log(f"  {source_label}: lastSettingsUpdated manquant/invalide → repli")
        return None
    # Validité : fin de journée locale de lastSettingsUpdated + 7 jours.
    eod = lsu.astimezone().replace(hour=23, minute=59, second=59,
                                   microsecond=0)
    expiry = eod + timedelta(days=VALIDITY_DAYS)
    if now.astimezone() > expiry:
        log(f"  {source_label}: expiré (expiry={expiry.isoformat()}) → repli")
        return None
    raw = payload.get("storeHours", payload.get("StoreHours"))
    if not isinstance(raw, list) or not raw:
        log(f"  {source_label}: storeHours absent/vide → repli")
        return None
    records = []
    for entry in raw:
        # parseRawStoreHours_ rejette TOUT le tableau si une entrée n'est pas
        # un triplet de 3 dates valides (retour nil → repli sur les défauts).
        # On reproduit cette strictness pour ne pas planifier une heure que
        # demod n'utiliserait pas.
        if not isinstance(entry, list) or len(entry) != 3:
            log(f"  {source_label}: entrée non-triplet → repli")
            return None
        closed, revert, open_ = (_parse_dt(x) for x in entry)
        if None in (closed, revert, open_):
            log(f"  {source_label}: date invalide dans un triplet → repli")
            return None
        # On conserve les sentinelles dans l'ordre : le manager s'arrête
        # dessus (now <= distantFuture) et n'arme alors aucun revert.
        records.append((closed, revert, open_))
    if not records:
        log(f"  {source_label}: aucun triplet valide → repli")
        return None

    # Reproduit populateStoreHourFromHubSuppliedSettingsForDate: parcourt les
    # triplets dans l'ordre et retient le premier où now <= closedDate (magasin
    # ouvert) ou now < openDate (avant ouverture), puis prend le revertDate
    # courant — ou celui du triplet suivant si le revert courant est passé.
    # demod ajoute une sentinelle distantFuture en fin de tableau : on fait
    # pareil pour que le dernier triplet ait un « suivant ».
    future = datetime(4001, 1, 1, tzinfo=timezone.utc)
    records.append((future, future, future))
    chosen_idx = None
    for i in range(len(records)):
        closed, revert, open_ = records[i]
        if now <= closed:
            chosen_idx = i
            break
        if now < open_:
            chosen_idx = i if now <= revert else i + 1
            break
    if chosen_idx is None:
        # La sentinelle devrait toujours matcher (now <= distantFuture) ;
        # garde-fou : on la choisit pour ne pas armer un faux revert.
        chosen_idx = len(records) - 1

    closed, revert, open_ = records[chosen_idx]
    if _sentinel(revert):
        # nextContentRevertDate = distantFuture : demod n'arme pas de revert.
        log(f"  {source_label}: aucun revert futur (distantFuture)")
        return {"revert": None, "open": None, "close": None,
                "source": source_label}

    def _hhmm(dt):
        return dt.astimezone().strftime("%H:%M")

    log(f"  {source_label}: triplet retenu (revert {_hhmm(revert)})")
    return {"revert": _hhmm(revert),
            "open": _hhmm(open_),
            "close": _hhmm(closed),
            "source": source_label}


def fetch_hub(url, timeout=10.0):
    req = Request(url, headers={"Accept": "application/json",
                                "User-Agent": "MSDHours/1.0"})
    with urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8"))


def read_plist_file(path):
    """Lit le plist sans masquer les erreurs de permission."""
    try:
        st = path.stat()
    except FileNotFoundError:
        log(f"  plist: absent ({path})")
        return None, "absent"
    except PermissionError:
        log(f"  plist: accès refusé ({path}) — root requis")
        return None, "denied"
    except OSError as exc:
        log(f"  plist: stat impossible ({path}): {exc}")
        return None, "error"
    if not stat.S_ISREG(st.st_mode):
        log(f"  plist: pas un fichier ({path})")
        return None, "error"
    try:
        with path.open("rb") as f:
            data = plistlib.load(f)
    except PermissionError:
        log(f"  plist: accès refusé à la lecture ({path})")
        return None, "denied"
    except Exception as exc:
        log(f"  plist: lecture/parse impossible ({path}): {exc}")
        return None, "error"
    if not isinstance(data, dict):
        log(f"  plist: racine inattendue ({type(data).__name__})")
        return None, "error"
    log(f"  plist: lu directement ({path})")
    return data, "ok"


def extract_plist_settings(prefs):
    """Extrait HubSuppliedSettings.StoreHours + LastSettingsUpdatedTime."""
    settings = prefs.get("HubSuppliedSettings")
    if not isinstance(settings, dict):
        settings = {}
    lsu = prefs.get("LastSettingsUpdatedTime")
    if lsu is None:
        lsu = settings.get("LastSettingsUpdatedTime")
    if lsu is None:
        lsu = settings.get("LastSettingsUpdated")
    if lsu is None:
        lsu = prefs.get("LastSettingsUpdated")
    raw = settings.get("StoreHours")
    if raw is None:
        raw = settings.get("storeHours")
    if raw is None:
        raw = prefs.get("StoreHours")
    if raw is None:
        raw = prefs.get("storeHours")
    if raw is None:
        return None
    return {"lastSettingsUpdated": lsu, "storeHours": raw}


def _as_quote(s):
    return str(s).replace("\\", "\\\\").replace('"', '\\"')


def _run(cmd, input_bytes=None, timeout=20):
    try:
        return subprocess.run(cmd, input=input_bytes,
                              stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, timeout=timeout)
    except FileNotFoundError:
        log(f"  escalade: commande absente: {cmd[0]}")
    except subprocess.TimeoutExpired:
        log(f"  escalade: délai dépassé ({cmd[0]})")
    except Exception as exc:
        log(f"  escalade: échec {cmd[0]}: {exc}")
    return None


def _sanitize(text, secret):
    if secret:
        text = text.replace(secret, "***")
    return text.strip()


def _current_user_is_admin():
    try:
        out = subprocess.check_output(["/usr/bin/id", "-Gn"],
                                      stderr=subprocess.DEVNULL,
                                      timeout=5)
        return "admin" in out.decode("utf-8", "replace").split()
    except Exception:
        return False


def _get_admin_creds():
    if not HELPER.is_file():
        log("  escalade: helper absent (clang indisponible ?)")
        return None
    p = _run([str(HELPER)], timeout=15)
    if p is None:
        return None
    if p.returncode != 0:
        err = _sanitize(p.stderr.decode("utf-8", "replace"), None)
        log(f"  escalade: helper rc={p.returncode}: {err or 'sans détail'}")
        return None
    try:
        creds = json.loads(p.stdout.decode("utf-8"))
    except Exception as exc:
        log(f"  escalade: sortie JSON invalide: {exc}")
        return None
    user = creds.get("UserName")
    password = creds.get("Password")
    if not isinstance(user, str) or not user or \
       not isinstance(password, str) or not password:
        log("  escalade: credentials incomplets (UserName/Password)")
        return None
    log(f"  escalade: credentials admin démo obtenus (user={user})")
    return creds


def _privileged_read(user, password):
    """Lit le plist en root via sudo (si pertinent) ou osascript."""
    cmd = ["/usr/bin/plutil", "-convert", "xml1", "-o", "-", str(PREF_PATH)]
    if os.geteuid() == 0:
        p = _run(cmd, timeout=10)
        if p is not None and p.returncode == 0 and p.stdout.strip():
            return p.stdout

    # sudo ne peut fonctionner que si l'utilisateur courant est l'admin démo
    # (ou un admin dont le mot de passe est celui fourni).
    try:
        current = getpass.getuser()
    except Exception:
        current = ""
    if current and current == user and _current_user_is_admin():
        p = _run(["/usr/bin/sudo", "-S", "-p", "", "-k"] + cmd,
                 input_bytes=(password + "\n").encode("utf-8"),
                 timeout=20)
        if p is not None and p.returncode == 0 and p.stdout.strip():
            return p.stdout
        if p is not None:
            err = _sanitize(p.stderr.decode("utf-8", "replace"), password)
            log(f"  escalade sudo: échec rc={p.returncode}: {err or 'sans détail'}")

    # osascript : do shell script ... with administrator privileges
    # (le mot de passe est fourni via stdin, pas dans argv). On encode le
    # plist en base64 pour éviter toute conversion de texte AppleScript.
    script = (
        'do shell script "/usr/bin/plutil -convert xml1 -o - " & '
        'quoted form of "%s" & " | /usr/bin/base64" '
        'with administrator privileges user name "%s" password "%s"'
    ) % (_as_quote(str(PREF_PATH)), _as_quote(user), _as_quote(password))
    p = _run(["/usr/bin/osascript", "-"],
             input_bytes=script.encode("utf-8"), timeout=30)
    if p is not None and p.returncode == 0 and p.stdout.strip():
        try:
            return base64.b64decode(p.stdout)
        except Exception as exc:
            log(f"  escalade osascript: base64 invalide: {exc}")
            return None
    if p is not None:
        err = _sanitize(p.stderr.decode("utf-8", "replace"), password)
        log(f"  escalade osascript: échec rc={p.returncode}: {err or 'sans détail'}")
    return None


def read_plist_privileged():
    creds = _get_admin_creds()
    if not creds:
        return None
    data = _privileged_read(creds["UserName"], creds["Password"])
    if data is None:
        return None
    try:
        prefs = plistlib.loads(data)
    except Exception as exc:
        log(f"  escalade: plist root illisible: {exc}")
        return None
    if not isinstance(prefs, dict):
        log("  escalade: racine plist inattendue")
        return None
    log(f"  plist: lu via credentials admin démo ({PREF_PATH})")
    return prefs


def _normalize_hub(payload):
    """Normalise un payload Hub (StoreHours / lastSettingsUpdated)."""
    if not isinstance(payload, dict):
        return None
    settings = payload.get("Settings")
    if not isinstance(settings, dict):
        settings = payload.get("settings")
    if not isinstance(settings, dict):
        settings = payload
    lsu = settings.get("LastSettingsUpdated")
    if lsu is None:
        lsu = settings.get("lastSettingsUpdated")
    if lsu is None:
        lsu = settings.get("LastSettingsUpdatedTime")
    if lsu is None:
        lsu = payload.get("lastSettingsUpdated")
    raw = settings.get("StoreHours")
    if raw is None:
        raw = settings.get("storeHours")
    if raw is None:
        raw = payload.get("storeHours")
    if raw is None:
        raw = payload.get("StoreHours")
    if lsu is None or raw is None:
        return None
    return {"lastSettingsUpdated": lsu, "storeHours": raw}


def get_hours(no_escalation=False):
    log("── fetch_hours start ──")
    now = datetime.now(timezone.utc)

    # [1/3] plist MSDPreferencesFile (source réellement utilisée par demod)
    plist_state = "absent"
    prefs, read_status = read_plist_file(PREF_PATH)
    if prefs is None and read_status in ("denied", "error") and \
       not no_escalation:
        log("  [1/3] plist root (escalade credentials admin démo)…")
        prefs = read_plist_privileged()
        if prefs is not None:
            read_status = "ok"
    if prefs is not None:
        payload = extract_plist_settings(prefs)
        if payload is None:
            log("  plist: HubSuppliedSettings/StoreHours absents")
            plist_state = "invalid"
        else:
            hours = parse_hub(payload, now=now, source_label="plist")
            if hours:
                return hours, "ok"
            plist_state = "invalid"
    else:
        plist_state = read_status
        if plist_state == "denied" and no_escalation:
            log("  escalade désactivée (--no-escalation)")

    # [2/3] Hub optionnel (hub_url.txt)
    url = ""
    if HUB_URL_FILE.exists():
        url = HUB_URL_FILE.read_text(encoding="utf-8").strip()
    hub_state = "absent"
    if url:
        log(f"  [2/3] Hub → GET {url}")
        t0 = datetime.now(timezone.utc)
        try:
            payload = fetch_hub(url)
            elapsed = (datetime.now(timezone.utc) - t0).total_seconds()
            log(f"  Hub: réponse OK ({elapsed:.2f}s, "
                f"{len(json.dumps(payload))} octets)")
            normalized = _normalize_hub(payload)
            if normalized is None:
                log("  Hub: payload sans StoreHours/lastSettingsUpdated")
                hub_state = "invalid"
            else:
                hours = parse_hub(normalized, now=now, source_label="hub")
                if hours:
                    return hours, "ok"
                hub_state = "invalid"
        except (URLError, HTTPError, TimeoutError, json.JSONDecodeError) as exc:
            log(f"  Hub: échec ({exc})")
    else:
        log("  [2/3] Hub → pas d'URL (hub_url.txt absent)")

    # [3/3] défauts. On distingue « réglages lus mais invalides » (demod
    # utiliserait ses défauts) de « source illisible » (on conserve l'état
    # précédent s'il était non-default).
    if plist_state in ("denied", "error"):
        log("  [3/3] défauts (plist illisible, état précédent conservé si possible)")
        return default_hours(), "unavailable"
    if plist_state == "invalid" or hub_state == "invalid":
        log("  [3/3] défauts (réglages invalides/expirés)")
        return default_hours(), "invalid"
    # Plist absent = pas d'état démo (ou volume pas encore monté) : on ne
    # conserve pas un ancien horaire indéfiniment, sinon le trigger resterait
    # armé après la fin du mode démo.
    log("  [3/3] défauts (aucune source disponible)")
    return default_hours(), "absent"


def write_state(hours):
    STATE.parent.mkdir(parents=True, exist_ok=True)
    hours["updated_at"] = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    tmp = STATE.with_suffix(".tmp")
    tmp.write_text(json.dumps(hours, indent=2), encoding="utf-8")
    os.replace(tmp, STATE)


def print_final_summary(hours):
    """Résumé final : source utilisée + horaires en vigueur."""
    src = hours.get("source", "?")
    revert = hours.get("revert") or "aucun"
    open_ = hours.get("open") or "aucun"
    close = hours.get("close") or "aucun"
    print()
    print("=" * 52)
    print("  RÉSULTAT FINAL")
    print("=" * 52)
    print(f"  source utilisée : {src}")
    print(f"  revert          : {revert}")
    print(f"  open            : {open_}")
    print(f"  close           : {close}")
    print(f"  updated_at      : {hours.get('updated_at', 'n/a')}")
    print("=" * 52)
    print()


def main():
    no_escalation = ("--no-escalation" in sys.argv[1:] or
                     NO_ESCALATION_MARKER.exists() or
                     os.environ.get("MSD_NO_ESCALATION") == "1")
    hours, status = get_hours(no_escalation=no_escalation)

    # Ne pas écraser un état réel par des défauts si la source est simplement
    # illisible (permission transitoire, volume démonté, etc.).
    if status == "unavailable" and STATE.exists():
        try:
            prev = json.loads(STATE.read_text(encoding="utf-8"))
        except Exception:
            prev = None
        if isinstance(prev, dict) and prev.get("source") not in (None, "default") \
           and prev.get("revert"):
            log("  conservation de l'état précédent (source indisponible)")
            hours = dict(prev)

    write_state(hours)
    print_final_summary(hours)
    print(json.dumps(hours))
    return 0


if __name__ == "__main__":
    sys.exit(main())
PYEOF
chmod +x "$BASE/fetch_hours.py"

# ────────────────────────────────────────────────────────────────
# 2) revert_trigger.sh — déclenché à revert - 1 min, sleep 30, restart
# ────────────────────────────────────────────────────────────────
log "Écriture de revert_trigger.sh"
cat > "$BASE/revert_trigger.sh" <<'SHEOF'
#!/bin/bash
# revert_trigger.sh — déclenché à revert - 1 min : sleep 30 puis restart.
set -u

STATE="$HOME/Library/Application Support/MSDHours/state.json"
LOG="$HOME/Library/Application Support/MSDHours/revert.log"

mkdir -p "$(dirname "$LOG")"
{
  echo "[$(date '+%Y-%m-%dT%H:%M:%S%z')] revert_trigger start"

  if [ ! -f "$STATE" ]; then
    echo "state.json absent — skip"
    exit 0
  fi

  INFO=$(/usr/bin/python3 -c '
import json,sys
try:
    d = json.load(open(sys.argv[1]))
    print("%s %s" % (d.get("revert", "08:00"), d.get("source", "?")))
except Exception:
    print("08:00 ?")
' "$STATE")
  REVERT_HHMM=${INFO%% *}
  SOURCE=${INFO##* }

  if [ -z "$REVERT_HHMM" ] || [ "$REVERT_HHMM" = "None" ]; then
    echo "revert non planifié — skip"
    exit 0
  fi

  echo "revert attendu à $REVERT_HHMM (source=$SOURCE), attente 30s"
  sleep 30

  echo "envoi AppleEvent restart à $(date '+%Y-%m-%dT%H:%M:%S%z')"
  /usr/bin/osascript -e 'tell application "System Events" to restart'
  RC=$?
  echo "osascript rc=$RC"
  echo "[$(date '+%Y-%m-%dT%H:%M:%S%z')] revert_trigger done"
} >> "$LOG" 2>&1
SHEOF
chmod +x "$BASE/revert_trigger.sh"

# ────────────────────────────────────────────────────────────────
# 3) update_agents.sh — fetch + recale le plist revert si l'heure change
# ────────────────────────────────────────────────────────────────
log "Écriture de update_agents.sh"
cat > "$BASE/update_agents.sh" <<'SHEOF'
#!/bin/bash
# update_agents.sh — fetch puis recale le plist revert-trigger.
# Usage: update_agents.sh [--no-reload]
set -u

BASE="$HOME/Library/Application Support/MSDHours"
STATE="$BASE/state.json"
PLIST="$HOME/Library/LaunchAgents/com.msd.revert-trigger.plist"
LABEL="com.msd.revert-trigger"
UID_NUM="$(id -u)"
LOG="$BASE/updater.log"
NO_RELOAD=0
[ "${1:-}" = "--no-reload" ] && NO_RELOAD=1

# write_plist [HH MM] — sans arguments : agent chargé mais sans trigger.
write_plist() {
  local th="${1:-}" tm="${2:-}"
  local tmp="$PLIST.tmp"
  cat > "$tmp" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>$BASE/revert_trigger.sh</string></array>
PLISTEOF
  if [ -n "$th" ]; then
    cat >> "$tmp" <<PLISTEOF
  <key>StartCalendarInterval</key>
  <dict>
    <key>Hour</key><integer>$((10#$th))</integer>
    <key>Minute</key><integer>$((10#$tm))</integer>
  </dict>
PLISTEOF
  fi
  cat >> "$tmp" <<PLISTEOF
  <key>RunAtLoad</key><false/>
  <key>StandardOutPath</key><string>$BASE/revert.log</string>
  <key>StandardErrorPath</key><string>$BASE/revert.log</string>
</dict>
</plist>
PLISTEOF
  mv "$tmp" "$PLIST"
}

mkdir -p "$(dirname "$LOG")"
{
  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] update_agents (no_reload=$NO_RELOAD)"

  /usr/bin/python3 "$BASE/fetch_hours.py" || {
    echo "fetch_hours.py failed — garde l'état précédent"
    exit 0
  }

  [ -f "$STATE" ] || { echo "state.json absent"; exit 0; }

  REVERT_HHMM=$(/usr/bin/python3 -c '
import json,sys
try:
    v = json.load(open(sys.argv[1])).get("revert")
    print("" if v is None else v)
except Exception:
    print("08:00")
' "$STATE")

  if [ -z "$REVERT_HHMM" ]; then
    OLD_H=$(/usr/libexec/PlistBuddy -c "Print :StartCalendarInterval:Hour" "$PLIST" 2>/dev/null || echo "")
    if [ -z "$OLD_H" ] && /usr/bin/plutil -lint "$PLIST" >/dev/null 2>&1; then
      echo "déjà sans trigger"
      exit 0
    fi
    echo "aucun revert planifié — plist sans StartCalendarInterval"
    if [ "$NO_RELOAD" -eq 0 ]; then
      launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null || \
        launchctl unload "$PLIST" 2>/dev/null || true
    fi
    write_plist
    if /usr/bin/plutil -lint "$PLIST" >/dev/null 2>&1; then
      echo "plist valide (sans trigger)"
    else
      echo "ERREUR: plist invalide"
    fi
    if [ "$NO_RELOAD" -eq 0 ]; then
      launchctl bootstrap "gui/$UID_NUM" "$PLIST" 2>/dev/null || \
        launchctl load -w "$PLIST" 2>/dev/null || true
      echo "plist rechargé (sans trigger)"
    else
      echo "plist écrit (sans trigger, non rechargé)"
    fi
    exit 0
  fi

  case "$REVERT_HHMM" in
    [0-9][0-9]:[0-9][0-9]) ;;
    *) echo "heure invalide ($REVERT_HHMM) — repli 08:00"; REVERT_HHMM=08:00 ;;
  esac
  H=$((10#${REVERT_HHMM%%:*}))
  M=$((10#${REVERT_HHMM##*:}))
  if [ "$H" -gt 23 ] || [ "$M" -gt 59 ]; then
    echo "heure hors bornes ($REVERT_HHMM) — repli 08:00"
    H=8; M=0
  fi

  # Trigger à revert - 1 minute (granularité launchd = minute)
  if [ "$M" -eq 0 ]; then
    T_H=$((H - 1)); T_M=59
    [ "$T_H" -lt 0 ] && T_H=23
  else
    T_H=$H; T_M=$((M - 1))
  fi
  T_H=$(printf "%02d" "$T_H")
  T_M=$(printf "%02d" "$T_M")

  OLD_H=$(/usr/libexec/PlistBuddy -c "Print :StartCalendarInterval:Hour" "$PLIST" 2>/dev/null || echo "")
  OLD_M=$(/usr/libexec/PlistBuddy -c "Print :StartCalendarInterval:Minute" "$PLIST" 2>/dev/null || echo "")

  if [ "$OLD_H" = "$((10#$T_H))" ] && [ "$OLD_M" = "$((10#$T_M))" ]; then
    echo "plist déjà à jour ($T_H:$T_M)"
    exit 0
  fi

  echo "mise à jour plist: ${OLD_H:-?}:${OLD_M:-?} -> $T_H:$T_M"

  if [ "$NO_RELOAD" -eq 0 ]; then
    launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null || \
      launchctl unload "$PLIST" 2>/dev/null || true
  fi

  write_plist "$T_H" "$T_M"

  if /usr/bin/plutil -lint "$PLIST" >/dev/null 2>&1; then
    echo "plist valide"
  else
    echo "ERREUR: plist invalide"
  fi

  if [ "$NO_RELOAD" -eq 0 ]; then
    launchctl bootstrap "gui/$UID_NUM" "$PLIST" 2>/dev/null || \
      launchctl load -w "$PLIST" 2>/dev/null || true
    echo "plist rechargé"
  else
    echo "plist écrit (non rechargé)"
  fi
} >> "$LOG" 2>&1
SHEOF
chmod +x "$BASE/update_agents.sh"

# ────────────────────────────────────────────────────────────────
# 3bis) Helper XPC GetAdminCredentials (lecture root du plist demod)
# ────────────────────────────────────────────────────────────────
log "Écriture de msd_admin_creds.m"
cat > "$BASE/msd_admin_creds.m" <<'MEOF'
#import <Foundation/Foundation.h>
#import <xpc/xpc.h>
#import <dispatch/dispatch.h>
#import <stdio.h>

int main(void) {
    @autoreleasepool {
        xpc_connection_t conn = xpc_connection_create_mach_service(
            "com.apple.mobilestoredemod", NULL, 0);
        if (!conn) {
            fprintf(stderr, "xpc_connection_create_mach_service failed\n");
            return 2;
        }
        xpc_connection_set_event_handler(conn, ^(xpc_object_t event) {
            (void)event;
        });
        xpc_connection_resume(conn);

        xpc_object_t msg = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_string(msg, "RequestOperation", "GetAdminCredentials");

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        // Toute lecture de la reply se fait dans le bloc : après le signal,
        // XPC peut libérer l'objet et le thread principal ne doit plus y
        // toucher. Le sémaphore fournit la barrière de synchronisation pour rc.
        __block int rc = 1;
        xpc_connection_send_message_with_reply(
            conn, msg, dispatch_get_global_queue(0, 0), ^(xpc_object_t reply) {
                if (xpc_get_type(reply) == XPC_TYPE_ERROR) {
                    const char *desc = xpc_dictionary_get_string(
                        reply, XPC_ERROR_KEY_DESCRIPTION);
                    fprintf(stderr, "demod XPC error: %s\n", desc ? desc : "?");
                    rc = 4;
                } else if (xpc_get_type(reply) == XPC_TYPE_DICTIONARY) {
                    const char *xerr = xpc_dictionary_get_string(
                        reply, XPC_ERROR_KEY_DESCRIPTION);
                    if (xerr) {
                        fprintf(stderr, "demod error: %s\n", xerr);
                    } else {
                        size_t len = 0;
                        const void *bytes = xpc_dictionary_get_data(
                            reply, "AdminCredentials", &len);
                        if (bytes && len > 0) {
                            NSData *data = [NSData dataWithBytes:bytes
                                                          length:len];
                            NSError *err = nil;
                            id plist = [NSPropertyListSerialization
                                propertyListWithData:data
                                             options:0
                                              format:NULL
                                               error:&err];
                            if ([plist isKindOfClass:[NSDictionary class]]) {
                                NSDictionary *d = (NSDictionary *)plist;
                                id user = d[@"UserName"];
                                id pass = d[@"Password"];
                                if ([user isKindOfClass:[NSString class]] &&
                                    [pass isKindOfClass:[NSString class]]) {
                                    NSMutableDictionary *out =
                                        [NSMutableDictionary dictionary];
                                    out[@"UserName"] = user;
                                    out[@"Password"] = pass;
                                    if (d[@"UserUID"])
                                        out[@"UserUID"] = d[@"UserUID"];
                                    if (d[@"IsAdminUser"])
                                        out[@"IsAdminUser"] = d[@"IsAdminUser"];
                                    NSError *jerr = nil;
                                    NSData *json = [NSJSONSerialization
                                        dataWithJSONObject:out
                                                   options:0
                                                     error:&jerr];
                                    if (json) {
                                        fwrite(json.bytes, 1, json.length,
                                               stdout);
                                        fputc('\n', stdout);
                                        rc = 0;
                                    } else {
                                        fprintf(stderr,
                                            "json serialization failed\n");
                                    }
                                } else {
                                    fprintf(stderr,
                                        "AdminCredentials missing "
                                        "UserName/Password\n");
                                }
                            } else {
                                fprintf(stderr,
                                    "AdminCredentials is not a plist "
                                    "dictionary\n");
                            }
                        } else {
                            fprintf(stderr,
                                "no AdminCredentials data in reply\n");
                        }
                    }
                } else {
                    fprintf(stderr, "unexpected reply\n");
                }
                dispatch_semaphore_signal(sem);
            });

        long wr = dispatch_semaphore_wait(
            sem, dispatch_time(DISPATCH_TIME_NOW, 8LL * NSEC_PER_SEC));
        if (wr != 0) {
            fprintf(stderr, "timeout waiting for demod reply\n");
            rc = 3;
        }

        xpc_connection_cancel(conn);
        return rc;
    }
}
MEOF

if [ "$NO_ESCALATION" = 1 ]; then
  log "Escalade désactivée : helper non compilé."
  : > "$BASE/no_escalation"
  rm -f "$BASE/msd_admin_creds"
else
  rm -f "$BASE/no_escalation"
  # /usr/bin/clang est un shim qui déclenche l'installation des Command Line
  # Tools s'ils sont absents ; on vérifie donc le developer dir d'abord.
  if ! /usr/bin/xcode-select -p >/dev/null 2>&1; then
    log "Command Line Tools absents : helper non compilé (repli sans escalade)."
  else
    CLANG="$(/usr/bin/xcrun --find clang 2>/dev/null || true)"
    SDK="$(/usr/bin/xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
    if [ -z "$CLANG" ]; then
      CLANG="$(command -v clang 2>/dev/null || true)"
    fi
    if [ -n "$CLANG" ]; then
      COMPILE_ARGS=(-fobjc-arc -framework Foundation
                    -o "$BASE/msd_admin_creds" "$BASE/msd_admin_creds.m")
      if [ -n "$SDK" ]; then
        COMPILE_ARGS=(-isysroot "$SDK" "${COMPILE_ARGS[@]}")
      fi
      if "$CLANG" "${COMPILE_ARGS[@]}" 2>"$BASE/compile.log"; then
        if /usr/bin/codesign --force --sign - \
             --identifier com.apple.SecurityAgent \
             "$BASE/msd_admin_creds" 2>>"$BASE/compile.log"; then
          log "Helper compilé et signé (com.apple.SecurityAgent)."
        else
          log "Helper compilé mais signature échouée (voir $BASE/compile.log)."
        fi
      else
        log "Compilation du helper échouée (voir $BASE/compile.log) ; repli sans escalade."
      fi
    else
      log "clang introuvable : helper non compilé (repli sans escalade)."
    fi
  fi
fi

# ────────────────────────────────────────────────────────────────
# 4) state.json initial
# ────────────────────────────────────────────────────────────────
if [ ! -f "$BASE/state.json" ]; then
  log "Écriture de state.json initial (défauts)"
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
# 5) Plist revert-trigger (initial 07:59 = 08:00 - 1 min)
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
  <array><string>$BASE/revert_trigger.sh</string></array>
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
  <array><string>$BASE/update_agents.sh</string></array>
  <key>StartInterval</key><integer>300</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$BASE/updater.log</string>
  <key>StandardErrorPath</key><string>$BASE/updater.log</string>
</dict>
</plist>
PLISTEOF

# ────────────────────────────────────────────────────────────────
# 6bis) Récupération initiale des horaires (plist demod / Hub / défauts)
# ────────────────────────────────────────────────────────────────
log "Récupération initiale des horaires…"
"$BASE/update_agents.sh" --no-reload || true
if [ -f "$BASE/state.json" ]; then
  /usr/bin/python3 - "$BASE/state.json" <<'PYEOF'
import json
import sys

try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        d = json.load(f)
except Exception as exc:
    print("  state.json illisible : %s" % exc)
    raise SystemExit(0)
print("  source : %s" % d.get("source", "?"))
print("  revert : %s" % (d.get("revert") or "aucun"))
print("  open   : %s" % (d.get("open") or "aucun"))
print("  close  : %s" % (d.get("close") or "aucun"))
PYEOF
fi

# ────────────────────────────────────────────────────────────────
# 7) Chargement
# ────────────────────────────────────────────────────────────────
if [ "$NO_LOAD" = 1 ]; then
  log "--no-load : agents non chargés."
  exit 0
fi

log "Chargement des agents…"
launchctl bootout "gui/$UID_NUM/$LABEL_REVERT"  2>/dev/null || true
launchctl bootout "gui/$UID_NUM/$LABEL_UPDATER" 2>/dev/null || true

# Charger le trigger AVANT l'updater : l'updater a RunAtLoad=true et peut
# recharger le trigger immédiatement ; l'inverse créait une course où le
# bootstrap du trigger échouait car déjà chargé par l'updater.
launchctl bootstrap "gui/$UID_NUM" "$PLIST_REVERT"  2>/dev/null || \
  launchctl load -w "$PLIST_REVERT"
launchctl bootstrap "gui/$UID_NUM" "$PLIST_UPDATER" 2>/dev/null || \
  launchctl load -w "$PLIST_UPDATER"

log "État des agents :"
launchctl list | grep -E "com\.msd\.(hours-updater|revert-trigger)" || true

log "Installation terminée."
log "  Base : $BASE"
log "  Logs : $BASE/updater.log, $BASE/revert.log, $BASE/fetch.log"
log ""
log "ATTENTION : l'agent revert-trigger redémarre la machine chaque jour à"
log "revert - 1 min (puis 30 s d'attente). Désinstaller après le test :"
log "  $0 --uninstall"
log ""
log "Le redémarrage passe par osascript/System Events : autoriser"
log "l'automatisation (Réglages Système > Confidentialité et sécurité >"
log "Automatisation) si macOS la demande."
log ""
log "Pour fournir une URL de Hub (optionnel) :"
log "  echo 'https://ton-hub/storeHours.json' > \"$BASE/hub_url.txt\""
