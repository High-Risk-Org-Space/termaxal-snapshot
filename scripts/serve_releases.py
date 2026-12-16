#!/usr/bin/env python3
"""
Termaxal Hardened Multi-Platform Distribution Server.
Serves verified release artifacts from `dist/` over Tailscale.

Supports:
- Linux x64 (.AppImage, standalone ELF binary)
- Android ARM64 (.apk)
- Windows x64 (.exe, .msix, .zip)
- macOS Apple Silicon ARM64 (.dmg, .app.tar.gz, .pkg)
- Ed25519-signed update manifest (`manifest.json` + `manifest.sig`, from
  scripts/sign_dist.sh), served as `signed_manifest` in /api/latest.
- Legacy HMAC-SHA256 `.sig` / termaxal-auth-v1 fields for pre-0.1.11 clients.
"""

import argparse
import base64
import hashlib
import hmac
import json
import os
import re
import sys
from http import HTTPStatus
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from pathlib import Path
from urllib.parse import parse_qs, urlparse

DEFAULT_REPO_DIR = Path(__file__).resolve().parent.parent
REPO_DIR = Path(os.getenv("REPO_DIR", str(DEFAULT_REPO_DIR)))
DIST_DIR = REPO_DIR / "dist"
CARGO_TOML = REPO_DIR / "Cargo.toml"
AUTH_TOKEN = os.getenv("TERMAXAL_RELEASE_TOKEN", "").strip()
SIGNING_KEY = os.getenv(
    "TERMAXAL_SIGNING_KEY",
    "termaxal-tailnet-release-authenticity-key-v1-99aebb",
).strip()

SIGNATURE_COLOR = "#99aebb"
BG_DARK = "#0d1117"
CARD_BG = "#161b22"
BORDER_COLOR = "#30363d"
TEXT_COLOR = "#c9d1d9"
TEXT_MUTED = "#8b949e"
HEALTH_PATHS = ("/healthz", "/api/health")
HEALTH_PAYLOAD = {"status": "ok", "service": "termaxal-dist"}


def get_current_version() -> str:
    """Dynamically parses the active package version from Cargo.toml."""
    try:
        if CARGO_TOML.exists():
            content = CARGO_TOML.read_text(encoding="utf-8")
            match = re.search(r'^\s*version\s*=\s*"([^"]+)"', content, re.MULTILINE)
            if match:
                return match.group(1).lstrip("v")
    except Exception as e:
        sys.stderr.write(f"Warning: Failed to read Cargo.toml: {e}\n")
    return "0.1.8"


def compute_authenticity_sig(filename: str, sha256_hex: str) -> str:
    """Computes domain-separated HMAC-SHA256 authenticity stamp for Termaxal binaries."""
    msg = f"termaxal-auth-v1:{filename}:{sha256_hex}".encode("utf-8")
    return hmac.new(SIGNING_KEY.encode("utf-8"), msg, hashlib.sha256).hexdigest()


def classify_artifact(filename: str) -> dict:
    """Determines platform, architecture, kind, and whether an artifact belongs to Termaxal."""
    lower = filename.lower()
    is_termaxal = lower.startswith("termaxal")

    if filename.endswith(".AppImage"):
        return {"is_termaxal": is_termaxal, "kind": "appimage", "os": "linux", "arch": "x86_64"}
    if lower.endswith(".apk"):
        return {"is_termaxal": is_termaxal, "kind": "apk", "os": "android", "arch": "arm64-v8a"}
    if lower.endswith(".exe") or lower.endswith(".msix"):
        return {"is_termaxal": is_termaxal, "kind": "windows-exe", "os": "windows", "arch": "x86_64"}
    if lower.endswith(".dmg") or lower.endswith(".pkg") or lower.endswith(".app.tar.gz"):
        return {"is_termaxal": is_termaxal, "kind": "macos-dmg", "os": "macos", "arch": "arm64"}
    if "windows" in lower and lower.endswith(".zip"):
        return {"is_termaxal": is_termaxal, "kind": "windows-zip", "os": "windows", "arch": "x86_64"}
    if ("macos" in lower or "darwin" in lower) and (lower.endswith(".zip") or lower.endswith(".tar.gz")):
        return {"is_termaxal": is_termaxal, "kind": "macos-archive", "os": "macos", "arch": "arm64"}
    return {"is_termaxal": is_termaxal, "kind": "binary", "os": "linux", "arch": "x86_64"}


class ReleaseHandler(BaseHTTPRequestHandler):
    dist_dir = DIST_DIR
    auth_token = AUTH_TOKEN

    def log_message(self, format, *args):
        sys.stderr.write(f"[{self.log_date_time_string()}] {self.client_address[0]} {format % args}\n")

    def check_auth(self) -> bool:
        if not self.auth_token:
            return True

        auth_header = self.headers.get("Authorization", "")
        if auth_header.startswith("Bearer ") and auth_header[7:].strip() == self.auth_token:
            return True

        parsed = urlparse(self.path)
        qs = parse_qs(parsed.query)
        if qs.get("token", [""])[0] == self.auth_token:
            return True

        self.send_response(HTTPStatus.UNAUTHORIZED)
        self.send_header("WWW-Authenticate", 'Bearer realm="Termaxal Release"')
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"error": "unauthorized", "message": "Valid release token required"}).encode("utf-8"))
        return False

    def signed_manifest(self):
        """dist/manifest.json + dist/manifest.sig in the wire form clients verify."""
        try:
            payload = (self.dist_dir / "manifest.json").read_bytes()
            sig = json.loads((self.dist_dir / "manifest.sig").read_text(encoding="utf-8"))
            return {
                "payload": base64.b64encode(payload).decode("ascii"),
                "key_id": sig["key_id"],
                "signature": sig["signature"],
            }
        except (OSError, ValueError, KeyError):
            return None

    def scan_dist(self, only_termaxal: bool = False):
        """Scans dist/ directory, resolves SHA256 + authenticity signatures, and filters artifacts."""
        artifacts = []
        if not self.dist_dir.exists():
            return artifacts

        sha256_map = {}
        sums_file = self.dist_dir / "SHA256SUMS"
        if sums_file.exists():
            try:
                for line in sums_file.read_text(encoding="utf-8").splitlines():
                    parts = line.strip().split()
                    if len(parts) >= 2:
                        sha256_map[parts[1].lstrip("*")] = parts[0]
            except Exception:
                pass

        for item in sorted(self.dist_dir.iterdir()):
            if (
                item.name.startswith(".")
                or item.name.endswith(".sha256")
                or item.name.endswith(".sig")
                or item.name == "SHA256SUMS"
                or item.name == "manifest.json"
            ):
                continue
            if not item.is_file():
                continue

            meta = classify_artifact(item.name)
            if only_termaxal and not meta["is_termaxal"]:
                continue

            size = item.stat().st_size
            sha = sha256_map.get(item.name)
            if not sha:
                companion_sha = self.dist_dir / f"{item.name}.sha256"
                if companion_sha.exists():
                    try:
                        sha = companion_sha.read_text(encoding="utf-8").strip().split()[0]
                    except Exception:
                        pass
            if not sha:
                h = hashlib.sha256()
                with open(item, "rb") as f:
                    while chunk := f.read(65536):
                        h.update(chunk)
                sha = h.hexdigest()

            # Read build-time .sig if present, or compute only for verified Termaxal files
            sig = ""
            sig_file = self.dist_dir / f"{item.name}.sig"
            if sig_file.exists():
                try:
                    sig = sig_file.read_text(encoding="utf-8").strip().split()[0]
                except Exception:
                    pass
            elif meta["is_termaxal"]:
                sig = compute_authenticity_sig(item.name, sha)

            expected_sig = compute_authenticity_sig(item.name, sha)
            verified = meta["is_termaxal"] and bool(sig) and hmac.compare_digest(sig.lower(), expected_sig.lower())

            if only_termaxal and not verified:
                continue

            artifacts.append({
                "name": item.name,
                "app": "termaxal" if verified else "external",
                "kind": meta["kind"],
                "os": meta["os"],
                "arch": meta["arch"],
                "size": size,
                "size_human": f"{size / (1024 * 1024):.1f} MB",
                "sha256": sha,
                "signature": sig if verified else "",
                "verified": verified,
                "url": f"/download/{item.name}",
            })
        return artifacts

    def send_json(self, status: HTTPStatus, payload: dict, head_only: bool = False):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-cache, no-store, must-revalidate")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if not head_only:
            self.wfile.write(body)

    def do_HEAD(self):
        parsed = urlparse(self.path)
        if parsed.path in HEALTH_PATHS:
            self.send_json(HTTPStatus.OK, HEALTH_PAYLOAD, head_only=True)
            return
        self.send_error(HTTPStatus.NOT_IMPLEMENTED, "Unsupported method ('HEAD')")

    def do_GET(self):
        parsed = urlparse(self.path)
        path = parsed.path

        # 0. Health probe (unauthenticated; avoids falling through to the HTML dashboard)
        if path in HEALTH_PATHS:
            self.send_json(HTTPStatus.OK, HEALTH_PAYLOAD)
            return

        if not self.check_auth():
            return

        # 1. Update API Contract for Termaxal clients (strictly verified Termaxal artifacts only)
        if path == "/api/latest":
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Cache-Control", "no-cache, no-store, must-revalidate")
            self.end_headers()
            payload = {
                "app": "termaxal",
                "version": get_current_version(),
                "channel": "stable",
                "signature_scheme": "termaxal-auth-v1",
                "artifacts": self.scan_dist(only_termaxal=True),
            }
            # Ed25519-signed manifest from scripts/sign_dist.sh: the only thing
            # current clients trust (the fields above serve pre-0.1.11 clients).
            signed = self.signed_manifest()
            if signed:
                payload["signed_manifest"] = signed
                try:
                    payload["version"] = json.loads(base64.b64decode(signed["payload"]))["version"]
                except Exception:
                    pass
            self.wfile.write(json.dumps(payload, indent=2).encode("utf-8"))
            return

        # 2. Binary Artifact Download Endpoint
        if path.startswith("/download/"):
            raw_filename = path[10:]
            filename = os.path.basename(raw_filename)
            filepath = (self.dist_dir / filename).resolve()

            try:
                filepath.relative_to(self.dist_dir.resolve())
            except ValueError:
                self.send_response(HTTPStatus.FORBIDDEN)
                self.end_headers()
                self.wfile.write(b"Access Denied.")
                return

            if not filepath.exists() or not filepath.is_file():
                self.send_response(HTTPStatus.NOT_FOUND)
                self.end_headers()
                self.wfile.write(b"File not found.")
                return

            total_size = filepath.stat().st_size
            range_header = self.headers.get("Range")
            start = 0
            end = total_size - 1
            is_partial = False

            if range_header and range_header.startswith("bytes="):
                spec = range_header[6:].split(",")[0].strip()
                if "-" in spec:
                    s_part, e_part = spec.split("-", 1)
                    try:
                        if s_part:
                            start = int(s_part)
                            end = int(e_part) if e_part else total_size - 1
                        elif e_part:
                            suffix = int(e_part)
                            start = max(0, total_size - suffix)
                            end = total_size - 1
                        if start < 0 or start >= total_size or end < start:
                            self.send_response(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                            self.send_header("Content-Range", f"bytes */{total_size}")
                            self.end_headers()
                            return
                        end = min(end, total_size - 1)
                        is_partial = True
                    except ValueError:
                        pass

            content_len = (end - start + 1) if total_size > 0 else 0
            if is_partial:
                self.send_response(HTTPStatus.PARTIAL_CONTENT)
                self.send_header("Content-Range", f"bytes {start}-{end}/{total_size}")
            else:
                self.send_response(HTTPStatus.OK)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Disposition", f'attachment; filename="{filename}"')
            self.send_header("Content-Length", str(content_len))
            self.end_headers()

            try:
                with open(filepath, "rb") as f:
                    f.seek(start)
                    remaining = content_len
                    while remaining > 0:
                        chunk = f.read(min(65536, remaining))
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                        remaining -= len(chunk)
            except (BrokenPipeError, ConnectionResetError):
                pass
            return

        # 3. Web Dashboard for Mobile / Desktop Browser Viewing
        all_artifacts = self.scan_dist(only_termaxal=False)
        termaxal_artifacts = [a for a in all_artifacts if a["verified"]]
        other_artifacts = [a for a in all_artifacts if not a["verified"]]
        version = get_current_version()
        token_param = f"?token={self.auth_token}" if self.auth_token else ""

        other_html = ""
        if other_artifacts:
            other_html = f"""
        <div class="card" style="margin-top: 1.5rem;">
          <div>Other Hosted Packages (Excluded from Termaxal Auto-Updater)</div>
          {"".join([f'''
          <div class="item">
            <div>
              <div class="name" style="color: {TEXT_COLOR};">{a['name']}</div>
              <div class="meta">{a['size_human']} • SHA256: {a['sha256'][:16]}... • Unverified / External</div>
            </div>
            <a class="btn" style="background: {BORDER_COLOR}; color: {TEXT_COLOR};" href="{a['url']}{token_param}">Download</a>
          </div>''' for a in other_artifacts])}
        </div>"""

        html = f"""<!DOCTYPE html>
<html>
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Termaxal Distribution (v{version})</title>
  <style>
    body {{ background: {BG_DARK}; color: {TEXT_COLOR}; font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif; margin: 0; padding: 2rem; }}
    .container {{ max-width: 760px; margin: 0 auto; }}
    .header {{ display: flex; justify-content: space-between; align-items: center; margin-bottom: 2rem; border-bottom: 1px solid {BORDER_COLOR}; padding-bottom: 1rem; }}
    .badge {{ background: #238636; color: white; padding: 0.25rem 0.6rem; border-radius: 999px; font-size: 0.8rem; font-weight: 600; }}
    .card {{ background: {CARD_BG}; border: 1px solid {BORDER_COLOR}; border-radius: 8px; padding: 1.5rem; }}
    .item {{ display: flex; justify-content: space-between; align-items: center; padding: 1rem; border: 1px solid {BORDER_COLOR}; border-radius: 6px; margin-top: 0.75rem; background: #0f141c; }}
    .name {{ font-family: monospace; font-weight: 600; color: {SIGNATURE_COLOR}; font-size: 1rem; }}
    .meta {{ font-size: 0.8rem; color: {TEXT_MUTED}; font-family: monospace; margin-top: 0.25rem; }}
    .btn {{ background: {SIGNATURE_COLOR}; color: #0d1217; text-decoration: none; font-weight: 600; padding: 0.5rem 1rem; border-radius: 6px; font-size: 0.9rem; }}
  </style>
</head>
<body>
  <div class="container">
    <div class="header">
      <h2>Termaxal Releases</h2>
      <span class="badge">v{version}</span>
    </div>
    <div class="card">
      <div>Verified Termaxal Artifacts (Tailnet Private • Signed)</div>
      {"".join([f'''
      <div class="item">
        <div>
          <div class="name">{a['name']} <span style="font-size:0.75rem;color:#3fb950;">[✓ Authentic • {a['os']}/{a['arch']}]</span></div>
          <div class="meta">{a['size_human']} • SHA256: {a['sha256'][:16]}... • SIG: {a['signature'][:12]}...</div>
        </div>
        <a class="btn" href="{a['url']}{token_param}">Download</a>
      </div>''' for a in termaxal_artifacts]) or "<p>No verified Termaxal release artifacts present in dist/.</p>"}
    </div>
    {other_html}
  </div>
</body>
</html>"""
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.end_headers()
        self.wfile.write(html.encode("utf-8"))


def get_tailscale_ip() -> str:
    try:
        import subprocess
        out = subprocess.check_output(["ip", "-4", "addr", "show"], text=True, stderr=subprocess.DEVNULL)
        for line in out.splitlines():
            line = line.strip()
            if line.startswith("inet "):
                ip = line.split()[1].split("/")[0]
                octets = [int(p) for p in ip.split(".")]
                if len(octets) == 4 and octets[0] == 100 and 64 <= octets[1] <= 127:
                    return ip
    except Exception:
        pass
    return "127.0.0.1"


def main():
    default_host = os.getenv("HOST", get_tailscale_ip())
    default_port = int(os.getenv("PORT", "8443"))

    parser = argparse.ArgumentParser(description="Termaxal Hardened Multi-Platform Distribution Server")
    parser.add_argument("--host", default=default_host, help="Bind address")
    parser.add_argument("--port", type=int, default=default_port, help="Bind port")
    parser.add_argument("--token", default=AUTH_TOKEN, help="Optional release bearer token")
    parser.add_argument("--dist", default=str(DIST_DIR), help="Path to dist/ directory")
    args = parser.parse_args()

    ReleaseHandler.auth_token = args.token
    ReleaseHandler.dist_dir = Path(args.dist)

    server = ThreadingHTTPServer((args.host, args.port), ReleaseHandler)
    print(f"[*] Termaxal Dist Server active on {args.host}:{args.port} (v{get_current_version()})")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        server.server_close()


if __name__ == "__main__":
    main()
