#!/usr/bin/env bash
set -Eeuo pipefail
[[ $EUID -eq 0 ]] || { echo "Run as root."; exit 1; }
. /etc/os-release
[[ ${VERSION_CODENAME:-} == trixie ]] && command -v pveversion >/dev/null || { echo "Requires Proxmox VE 9 on Debian Trixie."; exit 1; }
[[ $(pveversion) == pve-manager/9.* ]] || { echo "Unsupported Proxmox version."; exit 1; }
umask 077
backup=$(mktemp -d /root/proxmox-quicksetup.XXXXXXXX)
echo "Backup: $backup"
cp -a /etc/apt "$backup/"
python3 - "$backup" <<'PY'
import pathlib, re, shutil, sys, os, tempfile
backup = pathlib.Path(sys.argv[1])
base = pathlib.Path('/usr/share/javascript/proxmox-widget-toolkit')
rules = {
    'proxmoxlib.js': (
        'checked_command: function (orig_cmd) {',
        'checked_command: function (orig_cmd) {\n            orig_cmd(); return; // PortableDevelopment-no-nag',
    ),
    'proxmoxlib.min.js': (
        'checked_command:function(a){Proxmox.Utils.API2Request',
        'checked_command:function(a){a();return;/*PortableDevelopment-no-nag*/Proxmox.Utils.API2Request',
    ),
}
changes = {}
for name, (old, new) in rules.items():
    p = base / name
    if not p.is_file():
        sys.exit(f"Unsupported toolkit: {name} missing. No changes made.")
    s = p.read_text()
    if new in s or (name == 'proxmoxlib.js' and 'orig_cmd(); return; // PortableDevelopment-no-nag' in s):
        continue
    if s.count(old) != 1 or 'No valid subscription' not in s:
        sys.exit(f"Unsupported toolkit: {name}. No changes made.")
    changes[p] = s.replace(old, new, 1)
    shutil.copy2(p, backup / name)
apt = pathlib.Path('/etc/apt')
target = apt / 'sources.list.d/proxmox.sources'
key = pathlib.Path('/usr/share/keyrings/proxmox-archive-keyring.gpg')
if not key.is_file():
    sys.exit("Missing Proxmox repository signing key. No changes made.")
# Disable only Enterprise stanzas; refuse ambiguous mixed-URI stanzas.
for p in sorted((apt / 'sources.list.d').glob('*.sources')):
    s = p.read_text()
    parts = re.split(r'(\n[ \t]*\n)', s)
    for i in range(0, len(parts), 2):
        stanza = parts[i]
        uris = re.search(r'(?im)^URIs:[ \t]*([^\n]*(?:\n[ \t]+[^\n]*)*)', stanza)
        if uris and 'enterprise.proxmox.com' in uris.group(1).lower():
            if any('enterprise.proxmox.com' not in u.lower() for u in uris.group(1).split()):
                sys.exit(f"Mixed Enterprise URI stanza in {p}; no changes made.")
            if re.search(r'(?im)^Enabled:', stanza):
                stanza = re.sub(r'(?im)^Enabled:[^\n]*', 'Enabled: false', stanza)
            else:
                stanza = stanza.rstrip('\n') + '\nEnabled: false' + ('\n' if stanza.endswith('\n') else '')
            parts[i] = stanza
    updated = ''.join(parts)
    if updated != s:
        changes[p] = updated
for p in [apt / 'sources.list', *sorted((apt / 'sources.list.d').glob('*.list'))]:
    if not p.exists():
        continue
    s = p.read_text()
    updated = re.sub(r'(?im)^([ \t]*deb(?:-src)?[ \t]+[^\n]*https?://enterprise\.proxmox\.com/[^\n]*)$', r'# \1', s)
    if updated != s:
        changes[p] = updated
# Preserve existing custom sources; refuse duplicate or ambiguous definitions.
desired = """Types: deb
URIs: http://download.proxmox.com/debian/pve
Suites: trixie
Components: pve-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
"""
for p in [apt / 'sources.list', *sorted((apt / 'sources.list.d').glob('*.list')), *sorted((apt / 'sources.list.d').glob('*.sources'))]:
    if not p.exists() or p == target:
        continue
    s = changes.get(p, p.read_text())
    if p.suffix == '.sources':
        for stanza in re.split(r'\n[ \t]*\n', s):
            if re.search(r'(?im)^Components:[^\n]*\bpve-no-subscription\b', stanza) and not re.search(r'(?im)^Enabled:[ \t]*false[ \t]*$', stanza):
                sys.exit(f"Existing no-subscription source in {p}; review manually. No changes made.")
    elif re.search(r'(?im)^[ \t]*deb(?:-src)?[ \t]+[^\n]*\bpve-no-subscription\b', s):
        sys.exit(f"Existing no-subscription source in {p}; review manually. No changes made.")
if target.exists():
    s = changes.get(target, target.read_text())
    if s.strip() != desired.strip():
        sys.exit(f"Custom source at {target}; review manually. No changes made.")
else:
    changes[target] = desired
for p, s in changes.items():
    # Write alongside original and preserve existing metadata.
    fd, temp = tempfile.mkstemp(prefix='.quicksetup-', dir=p.parent)
    try:
        with os.fdopen(fd, 'w') as f:
            f.write(s)
        if p.exists():
            shutil.copystat(p, temp)
            st = p.stat()
            os.chown(temp, st.st_uid, st.st_gid)
        else:
            os.chmod(temp, 0o644)
        os.replace(temp, p)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)
    print(f"Updated: {p}")
print("Configuration complete." if changes else "Already configured.")
PY
apt-get update -o APT::Update::Error-Mode=any
echo "Restarting pveproxy (web sessions may briefly disconnect)..."
systemctl restart pveproxy
systemctl is-active --quiet pveproxy
echo "Complete. pveproxy is active. Hard-refresh your browser."
echo "Backup: $backup"
