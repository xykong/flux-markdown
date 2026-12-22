#!/usr/bin/env python3
"""Verify Sparkle Ed25519 signatures using a preflighted OpenSSL 3 or macOS CryptoKit backend.

Exit codes:
  0  Signature cryptographically verified.
  1  Signature or key is invalid / does not match payload (emits VERIFICATION_RESULT=INVALID on stderr).
  2  No supported Ed25519 verifier backend available or I/O / usage error.
"""
from __future__ import annotations

import argparse
import base64
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

# RFC 8032 §7.1 Test Vector 2 (1-byte message 0x72) for backend preflight validation.
# Uses a nonempty payload because OpenSSL 3.6+ rejects 0-byte -in files in oneshot pkeyutl -verify -rawin.
RFC8032_MSG = bytes.fromhex("72")
RFC8032_PUB = bytes.fromhex("3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c")
RFC8032_SIG = bytes.fromhex(
    "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da"
    "085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00"
)
ED25519_SPKI_PREFIX = bytes.fromhex("302a300506032b6570032100")

CRYPTOKIT_SWIFT = r"""
import CryptoKit
import Foundation

let args = CommandLine.arguments
guard args.count == 4 else {
    fputs("Usage: swift verify <payload-path> <sig-b64> <pub-b64>\n", stderr)
    exit(2)
}
let payloadURL = URL(fileURLWithPath: args[1])
guard let sigData = Data(base64Encoded: args[2]), sigData.count == 64,
      let pubData = Data(base64Encoded: args[3]), pubData.count == 32 else {
    fputs("CRYPTOKIT_RESULT=INVALID\nInvalid base64 signature or public key\n", stderr)
    exit(1)
}
let payloadData: Data
do {
    payloadData = try Data(contentsOf: payloadURL, options: .mappedIfSafe)
} catch {
    fputs("Failed to read payload: \(error)\n", stderr)
    exit(2)
}
do {
    let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: pubData)
    if publicKey.isValidSignature(sigData, for: payloadData) {
        print("CRYPTOKIT_RESULT=VALID")
        exit(0)
    } else {
        fputs("CRYPTOKIT_RESULT=INVALID\n", stderr)
        exit(1)
    }
} catch {
    fputs("CRYPTOKIT_RESULT=INVALID\nInvalid Ed25519 public key: \(error)\n", stderr)
    exit(1)
}
"""


def _ed25519_pem(pub: bytes) -> str:
    spki = ED25519_SPKI_PREFIX + pub
    return (
        "-----BEGIN PUBLIC KEY-----\n"
        + base64.b64encode(spki).decode("ascii")
        + "\n-----END PUBLIC KEY-----\n"
    )


SUBPROCESS_TIMEOUT_SECONDS = 60


def _run_openssl_verify(openssl_bin: str, payload_path: Path, sig: bytes, pub: bytes) -> tuple[int, str]:
    with tempfile.TemporaryDirectory(prefix="flux-ed25519-") as tmp:
        pub_file = Path(tmp) / "pub.pem"
        sig_file = Path(tmp) / "sig.bin"
        pub_file.write_text(_ed25519_pem(pub), encoding="ascii")
        sig_file.write_bytes(sig)
        res = subprocess.run(
            [
                openssl_bin,
                "pkeyutl",
                "-verify",
                "-pubin",
                "-inkey",
                str(pub_file),
                "-rawin",
                "-in",
                str(payload_path),
                "-sigfile",
                str(sig_file),
            ],
            capture_output=True,
            text=True,
            timeout=SUBPROCESS_TIMEOUT_SECONDS,
        )
        return res.returncode, (res.stdout + "\n" + res.stderr).strip()


def _classify_openssl_failure(rc: int, detail: str) -> str:
    """Distinguish confirmed Ed25519 signature mismatch ('invalid') from backend/I/O/tool errors ('error') (B12-48)."""
    detail_lower = detail.lower()
    io_or_tool_error = (
        rc != 1
        or any(
            tok in detail_lower
            for tok in (
                "unknown option",
                "unsupported",
                "could not allocate",
                "no such file",
                "permission denied",
                "error reading",
                "cannot open",
                "unable to load",
                "i/o error",
                "input/output error",
                "is a directory",
                "usage:",
            )
        )
    )
    confirmed_mismatch = (
        rc == 1
        and not io_or_tool_error
        and (
            "signature verification failure" in detail_lower
            or "verification failure" in detail_lower
        )
    )
    return "invalid" if confirmed_mismatch else "error"


def _preflight_openssl(openssl_bin: str) -> bool:
    if not openssl_bin or not Path(openssl_bin).is_file() or not os.access(openssl_bin, os.X_OK):
        return False
    try:
        ver = subprocess.run([openssl_bin, "version"], capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return False
    # LibreSSL does not support pkeyutl -rawin for Ed25519; confirm OpenSSL + real vector check.
    if "LibreSSL" in ver.stdout or ver.returncode != 0:
        return False
    try:
        with tempfile.TemporaryDirectory(prefix="flux-ed25519-preflight-") as tmp:
            probe_payload = Path(tmp) / "rfc8032-v2.bin"
            probe_payload.write_bytes(RFC8032_MSG)
            rc, _ = _run_openssl_verify(openssl_bin, probe_payload, RFC8032_SIG, RFC8032_PUB)
            if rc != 0:
                return False
            # B12-48: Require an explicit signature verification failure (NOT a generic tool/I/O error)
            # on the mutated RFC 8032 negative-control vector!
            bad_sig = bytes([RFC8032_SIG[0] ^ 0xFF]) + RFC8032_SIG[1:]
            bad_rc, bad_detail = _run_openssl_verify(openssl_bin, probe_payload, bad_sig, RFC8032_PUB)
            return bad_rc != 0 and _classify_openssl_failure(bad_rc, bad_detail) == "invalid"
    except (OSError, subprocess.SubprocessError):
        return False


def _find_openssl_candidates(explicit: str | None) -> list[str]:
    if explicit:
        return [explicit]
    candidates = []
    for path in (
        os.environ.get("FLUX_OPENSSL_BIN"),
        "/opt/homebrew/opt/openssl@3/bin/openssl",
        "/usr/local/opt/openssl@3/bin/openssl",
        shutil.which("openssl"),
        "/usr/bin/openssl",
    ):
        if path and path not in candidates:
            candidates.append(path)
    return candidates


def _verify_with_cryptokit(payload_path: Path, sig_b64: str, pub_b64: str) -> int:
    swift_bin = shutil.which("swift") or "/usr/bin/swift"
    if not Path(swift_bin).is_file() or not os.access(swift_bin, os.X_OK):
        return 2
    try:
        with tempfile.TemporaryDirectory(prefix="flux-cryptokit-") as tmp:
            script_file = Path(tmp) / "verify.swift"
            script_file.write_text(CRYPTOKIT_SWIFT, encoding="utf-8")
            res = subprocess.run(
                [swift_bin, str(script_file), str(payload_path), sig_b64, pub_b64],
                capture_output=True,
                text=True,
                timeout=SUBPROCESS_TIMEOUT_SECONDS,
            )
            if res.returncode == 0 and "CRYPTOKIT_RESULT=VALID" in res.stdout:
                return 0
            if res.returncode == 1 and "CRYPTOKIT_RESULT=INVALID" in res.stderr:
                sys.stderr.write("VERIFICATION_RESULT=INVALID\n")
                return 1
            sys.stderr.write(f"CryptoKit verifier tool error (rc={res.returncode}): {res.stderr.strip()}\n")
            return 2
    except (OSError, subprocess.SubprocessError) as exc:
        sys.stderr.write(f"CryptoKit verifier I/O or subprocess error: {exc}\n")
        return 2


def verify(payload_path: Path, sig_b64: str, pub_b64: str, backend: str = "auto", openssl_bin: str | None = None) -> int:
    try:
        if not payload_path.is_file():
            sys.stderr.write(f"Payload file not found: {payload_path}\n")
            return 2
    except OSError as exc:
        sys.stderr.write(f"Cannot inspect payload file {payload_path}: {exc}\n")
        return 2
    try:
        sig = base64.b64decode(sig_b64, validate=True)
        pub = base64.b64decode(pub_b64, validate=True)
    except Exception as exc:
        sys.stderr.write(f"VERIFICATION_RESULT=INVALID\nInvalid base64 in Sparkle signature or SUPublicEDKey: {exc}\n")
        return 1
    if len(pub) != 32 or len(sig) != 64:
        sys.stderr.write(f"VERIFICATION_RESULT=INVALID\nUnexpected Ed25519 key/signature length (pub={len(pub)}, sig={len(sig)})\n")
        return 1

    if backend in ("auto", "openssl"):
        for candidate in _find_openssl_candidates(openssl_bin):
            if _preflight_openssl(candidate):
                try:
                    rc, detail = _run_openssl_verify(candidate, payload_path, sig, pub)
                except (OSError, subprocess.SubprocessError) as exc:
                    sys.stderr.write(f"OpenSSL backend I/O or subprocess error ({candidate}): {exc}\n")
                    return 2
                if rc == 0:
                    return 0
                if _classify_openssl_failure(rc, detail) == "invalid":
                    sys.stderr.write("VERIFICATION_RESULT=INVALID\n")
                    return 1
                sys.stderr.write(f"OpenSSL backend error ({candidate}, rc={rc}): {detail}\n")
                return 2
        if backend == "openssl":
            sys.stderr.write("No OpenSSL binary supporting Ed25519 pkeyutl -rawin was found.\n")
            return 2

    if backend in ("auto", "cryptokit") and sys.platform == "darwin":
        return _verify_with_cryptokit(payload_path, sig_b64, pub_b64)

    sys.stderr.write("No supported Ed25519 verification backend (OpenSSL 3 or macOS CryptoKit) is available.\n")
    return 2


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="Verify an Ed25519 signature over a file.")
    parser.add_argument("payload", type=Path)
    parser.add_argument("signature_b64")
    parser.add_argument("public_key_b64")
    parser.add_argument("--backend", choices=("auto", "openssl", "cryptokit"), default="auto")
    parser.add_argument("--openssl", dest="openssl_bin", default=None)
    args = parser.parse_args(argv)
    try:
        return verify(args.payload, args.signature_b64, args.public_key_b64, backend=args.backend, openssl_bin=args.openssl_bin)
    except (OSError, subprocess.SubprocessError) as exc:
        sys.stderr.write(f"Ed25519 verification tool/I/O error: {exc}\n")
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
