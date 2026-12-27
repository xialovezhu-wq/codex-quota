#!/usr/bin/env python3
"""Create a private, app-specific local signing identity, without changing trust settings.

This is for a build on this Mac, not Developer ID distribution or notarization.
The keychain is kept out of the global search list. No CA is added to system trust.
"""
import hashlib
import json
import os
from pathlib import Path
import secrets
import subprocess

os.umask(0o077)
directory = Path.home() / "Library/Application Support/CodexQuota/Signing"
directory.mkdir(parents=True, exist_ok=True)
configuration = directory / "identity.json"
if configuration.exists():
    value = json.loads(configuration.read_text())
    password = (directory / "keychain-password").read_text()
    result = subprocess.run(["/usr/bin/security", "unlock-keychain", "-p", password, value["keychain"]],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        raise RuntimeError(result.stderr.decode(errors="replace").replace(password, "[redacted]"))
    print(configuration.read_text())
    raise SystemExit(0)


def run(arguments):
    result = subprocess.run(arguments, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        # OpenSSL/security errors contain no generated passwords; still redact defensively.
        error = result.stderr.decode(errors="replace")
        raise RuntimeError(error.replace(password, "[redacted]"))
    return result.stdout


password = secrets.token_urlsafe(36)
(directory / "keychain-password").write_text(password)
keychain = directory / "codex-quota-signing.keychain-db"
config = directory / "openssl.cnf"
config.write_text(
    "[req]\ndistinguished_name=dn\nx509_extensions=signing\nprompt=no\n"
    "[dn]\nCN=Codex Quota Local Fan Control\nO=Local Development\n"
    "[signing]\nbasicConstraints=critical,CA:FALSE\n"
    "keyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n"
)
run(["/usr/bin/openssl", "req", "-new", "-newkey", "rsa:3072", "-nodes", "-x509",
     "-sha256", "-days", "3650", "-config", str(config),
     "-keyout", str(directory / "signing.key"), "-out", str(directory / "signing.crt")])
run(["/usr/bin/openssl", "pkcs12", "-export", "-inkey", str(directory / "signing.key"),
     "-in", str(directory / "signing.crt"), "-out", str(directory / "signing.p12"),
     "-passout", "pass:" + password])
run(["/usr/bin/security", "create-keychain", "-p", password, str(keychain)])
run(["/usr/bin/security", "unlock-keychain", "-p", password, str(keychain)])
run(["/usr/bin/security", "import", str(directory / "signing.p12"), "-k", str(keychain),
     "-P", password, "-T", "/usr/bin/codesign"])
run(["/usr/bin/security", "set-key-partition-list", "-S", "apple-tool:,apple:",
     "-s", "-k", password, str(keychain)])
der = run(["/usr/bin/openssl", "x509", "-in", str(directory / "signing.crt"), "-outform", "DER"])
value = {"identity": hashlib.sha1(der).hexdigest().upper(), "keychain": str(keychain),
         "kind": "local self-signed; no trust settings changed"}
configuration.write_text(json.dumps(value, indent=2) + "\n")
print(json.dumps(value, indent=2))
