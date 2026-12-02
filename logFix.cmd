@python -x "%~f0" %* & exit /b
import argparse
import hashlib
import json
import re
import subprocess
import sys
import tempfile
import time
from datetime import datetime
from pathlib import Path


CONTAINER = "whatsapptranscription_container"
WSL = ["wsl.exe", "-d", "docker-desktop", "-u", "root", "--exec", "/bin/sh"]
SELF = Path(__file__).resolve()

LIST = r"""
set -eu
pid=$(pidof dockerd)
case "$pid" in ''|*[!0-9]*) exit 2;; esac
path="/proc/$pid/root$1"
[ -f "$path" ] && [ ! -L "$path" ]
for file in "$path" "$path".[0-9]*; do
    [ -f "$file" ] || continue
    [ ! -L "$file" ]
    basename "$file"
done
"""

READ = r"""
set -eu
pid=$(pidof dockerd)
case "$pid" in ''|*[!0-9]*) exit 2;; esac
path="/proc/$pid/root$1"
[ -f "$path" ] && [ ! -L "$path" ]
cat -- "$path"
"""

REPLACE = r"""
set -eu
pid=$(pidof dockerd)
case "$pid" in ''|*[!0-9]*) exit 2;; esac
log_directory="$1"
directory="/proc/$pid/root$1"
prepared="$2"
shift 2
[ -d "$directory" ] && [ -d "$prepared" ]
stage=$(mktemp -d "$directory/.repair-log.XXXXXX")
mkdir "$stage/new" "$stage/original"
committed=no
finish() {
    result=$?
    if [ "$committed" = no ]; then
        for file in "$stage/original/"*; do
            [ -f "$file" ] || continue
            target="$directory/$(basename "$file")"
            [ "$file" -ef "$target" ] && continue
            if ! mv -f -- "$file" "$target"; then
                echo "Ripristino automatico incompleto. Copie di lavoro: $stage" >&2
                exit 6
            fi
        done
    fi
    for subdir in "$stage/new" "$stage/original"; do
        for file in "$subdir/"*; do
            [ -f "$file" ] && rm -f -- "$file"
        done
        rmdir -- "$subdir"
    done
    rmdir -- "$stage"
    exit "$result"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
hash_is() {
    result=$(sha256sum "$1")
    [ "$2" = "$(echo "$result" | cut -d ' ' -f 1)" ]
}
while [ "$#" -gt 0 ]; do
    file="$1"
    old="$2"
    new="$3"
    shift 3
    path="$directory/$file"
    [ -f "$path" ] && [ ! -L "$path" ]
    hash_is "$path" "$old"
    cp -- "$prepared/$file" "$stage/new/$file"
    chown "$(stat -c '%u:%g' "$path")" "$stage/new/$file"
    chmod "$(stat -c '%a' "$path")" "$stage/new/$file"
    hash_is "$stage/new/$file" "$new"
done
for fd in "/proc/$pid/fd/"*; do
    target=$(readlink "$fd") || continue
    case "$target" in
        "$log_directory/"*-json.log*)
            flags=$(awk '$1 == "flags:" { print $2 }' "/proc/$pid/fdinfo/$(basename "$fd")") || continue
            case "$flags" in
                *1|*2|*3|*5|*6|*7) echo "Log ancora aperto in scrittura" >&2; exit 4;;
            esac ;;
    esac
done
for file in "$stage/new/"*; do
    name=$(basename "$file")
    ln -- "$directory/$name" "$stage/original/$name"
    mv -f -- "$file" "$directory/$name"
done
committed=yes
"""


def docker(*args, capture=True):
    return subprocess.run(
        ["docker", *args], check=True, stdout=subprocess.PIPE if capture else None
    ).stdout


def wsl(script, *args, output=subprocess.PIPE):
    return subprocess.run(
        [*WSL, "-s", "--", *args],
        input=script.encode("ascii"),
        stdout=output,
        check=True,
    ).stdout


def container_state():
    template = "{{.Id}}|{{.LogPath}}|{{.HostConfig.LogConfig.Type}}|{{.State.Status}}"
    container_id, path, driver, state = docker(
        "inspect", "--format", template, CONTAINER
    ).decode("utf-8").strip().split("|")
    if driver != "json-file" or not re.fullmatch(r"[a-f0-9]{64}", container_id):
        raise RuntimeError("Il container deve usare il driver json-file.")
    expected = f"/var/lib/docker/containers/{container_id}/{container_id}-json.log"
    if path != expected:
        raise RuntimeError("Percorso del registro Docker inatteso.")
    if state not in {"running", "exited", "created"}:
        raise RuntimeError(f"Stato del container non gestito: {state}.")
    return container_id, path, state


def snapshot(path, directory):
    basename = path.rsplit("/", 1)[-1]
    names = wsl(LIST, path).decode("ascii").splitlines()
    if not names or names[0] != basename or len(names) != len(set(names)):
        raise RuntimeError("Elenco dei file di log inatteso.")
    for name in names:
        if not re.fullmatch(re.escape(basename) + r"(?:\.[0-9]+)?", name):
            raise RuntimeError(f"Formato di rotazione non gestito: {name}.")
        filename = directory / name
        with filename.open("xb") as output:
            remote_file = path.rsplit("/", 1)[0] + "/" + name
            wsl(READ, remote_file, output=output)
    return [directory / name for name in names]


def prepare(sources, destination=None):
    changes = []
    for source in sources:
        original = source.read_bytes()
        removed = original.count(b"\x00")
        if not removed:
            continue
        cleaned = original.replace(b"\x00", b"")
        records = 0
        for records, line in enumerate(cleaned.splitlines(), start=1):
            try:
                entry = json.loads(line)
                if not isinstance(entry, dict) or not all(
                    isinstance(entry.get(key), str) for key in ("log", "stream", "time")
                ):
                    raise ValueError
            except (ValueError, UnicodeError):
                raise RuntimeError(f"{source.name}, riga {records}: JSON non recuperabile rimuovendo solo i NUL.") from None
        if not records or not cleaned.endswith(b"\n"):
            raise RuntimeError(f"{source.name}: ultima riga incompleta o log vuoto.")
        print(f"{source.name}: {removed} byte NUL, {records} righe valide dopo la rimozione.")
        if destination is not None:
            (destination / source.name).write_bytes(cleaned)
            changes.extend((source.name, hashlib.sha256(original).hexdigest(),
                            hashlib.sha256(cleaned).hexdigest()))
        else:
            changes.append(source.name)
    return changes


def linux_path(path):
    drive = path.drive
    if not re.fullmatch(r"[A-Za-z]:", drive):
        raise RuntimeError("Eseguire lo script da una cartella su un disco locale Windows.")
    return f"/mnt/host/{drive[0].lower()}/" + path.as_posix()[3:]


def verify_logs(minimum_records, expect_ready):
    process = subprocess.Popen(
        ["docker", "logs", "--timestamps", CONTAINER],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    )
    count = 0
    ready = False
    started = docker("inspect", "--format", "{{.State.StartedAt}}", CONTAINER).strip()
    with process.stdout:
        for line in process.stdout:
            timestamp, _, message = line.partition(b" ")
            if re.match(rb"^\d{4}-\d{2}-\d{2}T", timestamp):
                count += 1
                ready |= timestamp[:19] >= started[:19] and message.strip() == b"WhatsApp client is ready!"
    if process.wait() or count < minimum_records:
        raise RuntimeError("Verifica della lettura Docker fallita. La copia originale e' nel backup.")
    print(f"Docker ha letto {count} righe; accesso allo storico ripristinato.")
    if expect_ready and not ready:
        for _ in range(15):
            recent = docker("logs", "--tail", "50", "--since", started.decode(), CONTAINER)
            if b"WhatsApp client is ready!" in recent.splitlines():
                ready = True
                break
            time.sleep(1)
    if expect_ready and not ready:
        print("WhatsApp non ha ancora scritto il messaggio di connessione. Controllare i log recenti.")
    elif expect_ready:
        print("WhatsApp client is ready!")


def main():
    parser = argparse.ArgumentParser(description="Controlla e ripara i byte NUL nei log Docker di WhatsAppTranscription.")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="Controlla Docker senza arrestare il container.")
    mode.add_argument("--check-file", type=Path, help="Analizza una copia locale, senza accedere a Docker.")
    args = parser.parse_args()
    if args.check_file:
        if not prepare([args.check_file]):
            print("Nessun byte NUL nella copia.")
        return

    container_id, path, state = container_state()
    backup_root = SELF.parent / "backup-log"
    if not args.check:
        linux_path(backup_root)
    with tempfile.TemporaryDirectory(prefix="whatsapp-log-check-") as directory:
        snapshot_files = snapshot(path, Path(directory))
        changes = prepare(snapshot_files)
    if not changes:
        print("Nessun byte NUL nei log. Nessun intervento necessario.")
        return
    if args.check:
        print("La riparazione e' applicabile. Diagnosi completata senza modifiche.")
        return

    backup_root.mkdir(exist_ok=True)
    lock = backup_root / ".riparazione-in-corso"
    lock.mkdir()
    try:
        if container_state() != (container_id, path, state):
            raise RuntimeError("Il container e' cambiato durante il controllo. Rilanciare lo script.")
        backup = backup_root / datetime.now().strftime("%Y%m%d-%H%M%S-%f")
        originals = backup / "originali"
        cleaned = backup / "riparati"
        originals.mkdir(parents=True)
        cleaned.mkdir()
        needs_restart = state == "running"
        try:
            if needs_restart:
                docker("stop", container_id, capture=False)
            if container_state() not in {(container_id, path, "exited"), (container_id, path, "created")}:
                raise RuntimeError("Il container risulta ancora attivo.")
            original_files = snapshot(path, originals)
            changes = prepare(original_files, cleaned)
            minimum_records = sum(item.read_bytes().count(b"\n") for item in original_files)
            print(f"Backup: {originals}")
            if changes:
                if container_state()[2] not in {"exited", "created"}:
                    raise RuntimeError("Il container e' stato avviato durante la preparazione.")
                wsl(REPLACE, path.rsplit("/", 1)[0], linux_path(cleaned), *changes, output=None)
                print("File di log riparati.")
        finally:
            if needs_restart and container_state() == (container_id, path, "exited"):
                docker("start", container_id, capture=False)
        current_id, _, current_state = container_state()
        if current_id != container_id or (needs_restart and current_state != "running"):
            raise RuntimeError("Stato finale del container inatteso.")
        verify_logs(minimum_records, needs_restart)
    finally:
        lock.rmdir()


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"Errore: {error}", file=sys.stderr)
        sys.exit(1)