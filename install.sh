#!/usr/bin/env bash
set -Eeuo pipefail
[[ $EUID -eq 0 ]] || { echo 'Run as root.'; exit 1; }
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
for cmd in python3 pveversion apt-get systemctl curl flock dpkg gpg; do
 command -v "$cmd" >/dev/null || { echo "Missing dependency: $cmd"; exit 1; }
done
. /etc/os-release
[[ ${VERSION_CODENAME:-} == trixie && $(pveversion) == pve-manager/9.* ]] || { echo 'Requires Proxmox VE 9 on Debian Trixie.'; exit 1; }
umask 077
exec 9>/run/proxmox-quicksetup.lock
flock -n 9 || { echo 'Another QuickSetup is running.'; exit 1; }
python3 -I - "$@" <<'PY'
import argparse, hashlib, json, os, pathlib, re, shutil, signal, subprocess, tempfile, time
from urllib.parse import urlsplit

P = pathlib.Path
APT = P("/etc/apt")
BASE = P("/usr/share/javascript/proxmox-widget-toolkit")
KEY = P("/usr/share/keyrings/proxmox-archive-keyring.gpg")
STATE = P("/root/proxmox-quicksetup-backups")
MARK = "/*QuickSetup-no-nag-v1*/"
DESIRED = f"Types: deb\nURIs: http://download.proxmox.com/debian/pve\nSuites: trixie\nComponents: pve-no-subscription\nSigned-By: {KEY}\n"


def run(*args):
    subprocess.run(args, check=True)


def fields(stanza):
    result = {}
    current = None
    for line in stanza.splitlines():
        if line.startswith("#"):
            continue
        if line.startswith((" ", "\t")) and current:
            result[current] += " " + line.strip()
            continue
        if not line.strip():
            continue
        m = re.fullmatch(r"([\w-]+):\s*(.*)", line)
        if not m:
            raise ValueError("Malformed Deb822 stanza")
        current = m[1].lower()
        if current in result:
            raise ValueError("Duplicate Deb822 field: " + current)
        result[current] = m[2].strip()
    return result


def enterprise(uri):
    return urlsplit(uri).hostname == "enterprise.proxmox.com"


def compatible(uri, suite, signed):
    u = urlsplit(uri)
    return (
        u.scheme in ("http", "https")
        and u.hostname == "download.proxmox.com"
        and not u.username
        and not u.password
        and u.port is None
        and not u.query
        and not u.fragment
        and u.path.rstrip("/") == "/debian/pve"
        and suite == "trixie"
        and signed == str(KEY)
    )


def plan_sources(apt, originals=None):
    changes = {}
    found = 0
    ceph = False
    target = apt / "sources.list.d/proxmox.sources"
    for p in [
        apt / "sources.list",
        *sorted((apt / "sources.list.d").glob("*.list")),
        *sorted((apt / "sources.list.d").glob("*.sources")),
    ]:
        if p.is_symlink() or (p.exists() and not p.is_file()):
            raise ValueError(f"Unsafe source: {p}")
        if not p.exists():
            continue
        raw = p.read_bytes()
        if originals is not None:
            originals[p] = raw
        s = raw.decode().replace("\r\n", "\n")
        updated = s
        if p.suffix == ".sources":
            parts = re.split(r"(\n[ \t]*\n)", s)
            for i in range(0, len(parts), 2):
                f = fields(parts[i])
                uris = f.get("uris", "").split()
                comps = f.get("components", "").split()
                if f.get("enabled", "yes").lower() in ("no", "false", "0"):
                    continue
                if any(map(enterprise, uris)):
                    if not all(map(enterprise, uris)):
                        raise ValueError(f"Mixed Enterprise URIs: {p}")
                    ceph |= any("/ceph" in u for u in uris)
                    if "enabled" in f:
                        parts[i] = re.sub(
                            r"(?im)^Enabled:[^\n]*(?:\n[ \t]+[^\n]*)*",
                            "Enabled: no",
                            parts[i],
                        )
                    else:
                        parts[i] = (
                            parts[i].rstrip("\n")
                            + "\nEnabled: no"
                            + ("\n" if parts[i].endswith("\n") else "")
                        )
                elif (
                    "pve-no-subscription" in comps
                    and "deb" in f.get("types", "").split()
                ):
                    if (
                        set(f)
                        - {
                            "types",
                            "uris",
                            "suites",
                            "components",
                            "signed-by",
                            "enabled",
                        }
                        or comps != ["pve-no-subscription"]
                        or len(uris) != 1
                        or not compatible(uris[0], f.get("suites"), f.get("signed-by"))
                    ):
                        raise ValueError(f"Conflicting PVE source: {p}")
                    found += 1
            updated = "".join(parts)
        else:
            lines = s.splitlines(keepends=True)
            for i, line in enumerate(lines):
                m = re.match(
                    r"^\s*(deb(?:-src)?)\s+(?:\[([^\]]*)\]\s+)?(\S+)\s+(\S+)\s+([^#\n]+)",
                    line,
                )
                if not m:
                    continue
                kind, opts, uri, suite, comps = m.groups()
                if enterprise(uri):
                    ceph |= "/ceph" in uri
                    lines[i] = "# " + line
                elif kind == "deb" and "pve-no-subscription" in comps.split():
                    signed = re.search(r"(?:^|\s)signed-by=(\S+)", opts or "")
                    if (
                        len((opts or "").split()) != 1
                        or comps.split() != ["pve-no-subscription"]
                        or not compatible(uri, suite, signed[1] if signed else None)
                    ):
                        raise ValueError(f"Conflicting PVE source: {p}")
                    found += 1
            updated = "".join(lines)
        if updated != s:
            changes[p] = updated
    if found > 1:
        raise ValueError("Duplicate active PVE sources")
    if not found:
        old = changes.get(target, target.read_text() if target.exists() else "")
        changes[target] = old.rstrip() + "\n\n" + DESIRED if old.strip() else DESIRED
    return changes, ceph


POPUPS = (
    (
        "108366cbd62dd814b1d80786b863c8751fd6e0b68f16736966b2c15ccdbc6449",
        "299ee6bc1ac92560be27a4867cd2e8d3c31bfb130e4d61ab347068c44ca1fc0c",
        "orig_cmd()", "})",
    ),
    (
        "1c2df6ba0db86198fba4512af3c02c8b932d87767f336984781b73fc7f741330",
        "934e2c56db73f6f63283b9e4f1ce7f8c8f40115d8c295cdbfec6adcc155629f3",
        "a()", "}})",
    ),
)


# Only patch the specific popup branch, preserving the request and other callbacks.
def patch(s):
    # Refuse old broad bypass: require reinstall of matching toolkit first.
    if "PortableDevelopment-no-nag" in s:
        raise ValueError(
            "Legacy broad patch detected; reinstall matching toolkit package first"
        )
    # Match the complete vendor method, independent of changes elsewhere
    # in the bundle. Accept only its original or exact patched form.
    if len(re.findall(r"\bchecked_command\s*:", s)) != 1:
        raise ValueError("Missing or ambiguous checked_command")
    start = s.find("checked_command:")
    end = s.find("assemble_field_data:", start)
    if start < 0 or end < 0:
        raise ValueError("Unknown toolkit layout. Use --keep-popup for repository setup.")
    method = s[start:end].rstrip()
    # proxmox-widget-toolkit 5.2.24, readable and minified respectively.
    for original, patched, callback, terminator in POPUPS:
        digest = hashlib.sha256(method.encode()).hexdigest()
        if digest == patched and s.count(MARK) == 1:
            return s
        if digest == original and MARK not in s:
            a = method.index("Ext.Msg.show(")
            b = method.index(terminator, a) + len(terminator)
            updated = method[:a] + MARK + callback + method[b:]
            if hashlib.sha256(updated.encode()).hexdigest() != patched:
                raise ValueError("Unexpected popup replacement")
            return s[:start] + updated + s[start + len(method):]
    raise ValueError("Unknown popup signature. Use --keep-popup for repository setup.")


def atomic(p, data, meta=None):
    fd, tmp = tempfile.mkstemp(prefix=".quicksetup-", dir=p.parent)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        if meta:
            st = meta.stat()
            os.chown(tmp, st.st_uid, st.st_gid)
            shutil.copystat(meta, tmp)
        else:
            os.chmod(tmp, 0o644)
        os.replace(tmp, p)
        fd = os.open(p.parent, os.O_DIRECTORY)
        os.fsync(fd)
        os.close(fd)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def save_manifest(b, m):
    atomic(b / "manifest.json", json.dumps(m).encode())
    os.chmod(b / "manifest.json", 0o600)


def health():
    for _ in range(15):
        if (
            subprocess.run(["systemctl", "is-active", "--quiet", "pveproxy"]).returncode
            == 0
            and subprocess.run(
                [
                    "curl",
                    "-q",
                    "--noproxy",
                    "*",
                    "-kfsS",
                    "--max-time",
                    "3",
                    "-o",
                    "/dev/null",
                    "https://127.0.0.1:8006/",
                ]
            ).returncode
            == 0
        ):
            return
        time.sleep(1)
    raise RuntimeError("pveproxy HTTPS health check failed")


def refresh():
    run("apt-get", "update", "-o", "APT::Update::Error-Mode=any")


def toolkit_version():
    return subprocess.check_output(
        ["dpkg-query", "-W", "-f=${Version}", "proxmox-widget-toolkit"], text=True
    ).strip()


def rollback(b, m):
    if m["web"] and m.get("toolkit") != toolkit_version():
        raise RuntimeError("Toolkit version changed. Manual recovery required.")
    # Check all files before restoring any of them.
    for entry in m["files"]:
        p = P(entry["path"])
        if p.is_symlink() or (p.exists() and not p.is_file()):
            raise RuntimeError(f"Unsafe target: {p}")
        current = hashlib.sha256(p.read_bytes()).hexdigest() if p.exists() else None
        if current not in (entry["before"], entry["after"]):
            raise RuntimeError(f"External modification: {p}")
        if (
            entry["backup"]
            and hashlib.sha256((b / entry["backup"]).read_bytes()).hexdigest()
            != entry["before"]
        ):
            raise RuntimeError("Backup integrity failure")
    for entry in reversed(m["files"]):
        p = P(entry["path"])
        original = b / entry["backup"] if entry["backup"] else None
        current = hashlib.sha256(p.read_bytes()).hexdigest() if p.exists() else None
        if current == entry["before"]:
            continue
        if current != entry["after"]:
            raise RuntimeError(f"External modification; manual recovery required: {p}")
        if original:
            atomic(p, original.read_bytes(), original)
        else:
            p.unlink()
    if m["web"]:
        run("systemctl", "restart", "pveproxy")
        health()
    m["state"] = "rolled-back"
    save_manifest(b, m)
    try:
        refresh()
    except subprocess.CalledProcessError:
        print("Files restored. APT refresh failed; check original sources.")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--keep-popup", action="store_true")
    parser.add_argument("--allow-ceph-disable", action="store_true")
    parser.add_argument("--recover", action="store_true")
    args = parser.parse_args()
    STATE.mkdir(mode=0o700, exist_ok=True)
    if (
        STATE.is_symlink()
        or STATE.stat().st_uid != os.geteuid()
        or STATE.stat().st_mode & 0o077
    ):
        raise RuntimeError("Unsafe backup directory")
    pending = []
    for b in STATE.glob("transaction-*"):
        if b.is_symlink():
            raise RuntimeError("Unsafe backup path")
        if (b / "manifest.json").exists():
            m = json.loads((b / "manifest.json").read_text())
            if m["state"] == "pending":
                pending.append((b, m))
    if pending:
        if not args.recover:
            raise RuntimeError("Interrupted transaction; run with --recover")
        for b, m in pending:
            rollback(b, m)
        return
    if args.recover:
        print("No pending transaction")
        return
    if not KEY.is_file():
        raise RuntimeError("Missing signing key")
    run("gpg", "--batch", "--show-keys", str(KEY))
    # dpkg -V may return success with mismatches; explicitly check its output.
    if subprocess.check_output(["dpkg", "-V", "proxmox-archive-keyring"]).strip():
        raise RuntimeError("Keyring package verification failed")
    originals = {}
    changes, ceph = plan_sources(APT, originals)
    if ceph and not args.allow_ceph_disable:
        raise RuntimeError(
            "Ceph Enterprise source detected. Configure replacement first or explicitly use --allow-ceph-disable."
        )
    if not args.keep_popup:
        for name in ("proxmoxlib.js", "proxmoxlib.min.js"):
            p = BASE / name
            if p.is_symlink() or not p.is_file():
                raise RuntimeError(f"Missing or unsafe toolkit file: {p}")
            originals[p] = p.read_bytes()
            old = originals[p].decode()
            new = patch(old)
            if new != old:
                changes[p] = new
    if not changes:
        refresh()
        print("Already configured")
        return
    for p in changes:
        if p.is_symlink() or (p.exists() and not p.is_file()):
            raise RuntimeError(f"Unsafe target: {p}")
    b = P(tempfile.mkdtemp(prefix="transaction-", dir=STATE))
    m = {"state": "pending", "files": [], "web": any(p.parent == BASE for p in changes)}
    if m["web"]:
        m["toolkit"] = toolkit_version()
    for i, (p, s) in enumerate(changes.items()):
        name = str(i) if p in originals else None
        if name is not None:
            atomic(b / name, originals[p], p)
        m["files"].append(
            {
                "path": str(p),
                "backup": name,
                "before": (
                    hashlib.sha256((b / name).read_bytes()).hexdigest()
                    if name
                    else None
                ),
                "after": hashlib.sha256(s.encode()).hexdigest(),
            }
        )
    save_manifest(b, m)
    print("Backup:", b, flush=True)
    try:
        for (p, s), entry in zip(changes.items(), m["files"]):
            if (
                p.is_symlink()
                or (hashlib.sha256(p.read_bytes()).hexdigest() if p.exists() else None)
                != entry["before"]
            ):
                raise RuntimeError(f"External modification: {p}")
            atomic(p, s.encode(), p if p.exists() else None)
        refresh()
        if m["web"]:
            run("systemctl", "restart", "pveproxy")
            health()
        m["state"] = "complete"
        save_manifest(b, m)
    except BaseException:
        print("Installation failed; rolling back", flush=True)
        rollback(b, m)
        raise
    # Keep five completed/rolled-back backups; never prune pending transactions.
    finished = sorted(
        (
            x
            for x in STATE.glob("transaction-*")
            if (x / "manifest.json").exists()
            and json.loads((x / "manifest.json").read_text())["state"]
            in ("complete", "rolled-back")
        ),
        key=lambda x: x.stat().st_mtime,
        reverse=True,
    )
    for x in finished[5:]:
        shutil.rmtree(x)
    print("Complete.")


def interrupted(*_):
    raise KeyboardInterrupt("Interrupted")


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupted)
    main()
PY
