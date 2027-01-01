#!/usr/bin/env python3
"""Generate a complete Sileo / APT repository static site for GitHub Pages."""

from __future__ import annotations

import argparse
import bz2
from datetime import datetime, timezone
from email.utils import format_datetime
import gzip
import hashlib
import html
import io
import json
import lzma
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile


def parse_deb822(text: str) -> dict[str, str]:
    fields: dict[str, str] = {}
    last_key: str | None = None
    for raw_line in text.splitlines():
        if not raw_line.strip():
            continue
        if raw_line[0] in (" ", "\t") and last_key is not None:
            fields[last_key] += "\n" + raw_line
        elif ":" in raw_line:
            key, val = raw_line.split(":", 1)
            key = key.strip()
            fields[key] = val.strip()
            last_key = key
    return fields


def extract_control_from_deb(deb_path: Path) -> str:
    """Fallback pure-Python .deb control extractor (ar -> control.tar.*)."""
    data = deb_path.read_bytes()
    if not data.startswith(b"!<arch>\n"):
        raise ValueError(f"{deb_path.name} is not a valid ar/.deb archive")

    pos = 8
    while pos + 60 <= len(data):
        header = data[pos : pos + 60]
        pos += 60
        name = header[:16].decode("ascii", errors="replace").strip()
        if name.endswith("/"):
            name = name[:-1]
        size_str = header[48:58].decode("ascii", errors="replace").strip()
        size = int(size_str)
        member = data[pos : pos + size]
        pos += size
        if pos % 2 == 1:
            pos += 1

        if name.startswith("control.tar"):
            if name.endswith(".zst"):
                zstd_bin = shutil.which("zstd")
                if not zstd_bin:
                    raise RuntimeError(
                        f"{deb_path.name} uses {name} and neither dpkg-scanpackages nor zstd is installed"
                    )
                res = subprocess.run(
                    [zstd_bin, "-d", "-c"],
                    input=member,
                    capture_output=True,
                    check=True,
                )
                tar_bytes = res.stdout
                mode = "r:"
            else:
                tar_bytes = member
                mode = "r:*"

            with tarfile.open(fileobj=io.BytesIO(tar_bytes), mode=mode) as tf:
                for info in tf.getmembers():
                    clean = info.name.lstrip("./")
                    if clean == "control":
                        f = tf.extractfile(info)
                        if f is not None:
                            return f.read().decode("utf-8", errors="replace").strip()

    raise ValueError(f"Could not find control file inside {deb_path.name}")


def file_hashes(path: Path) -> tuple[int, str, str, str]:
    raw = path.read_bytes()
    return (
        len(raw),
        hashlib.md5(raw).hexdigest(),
        hashlib.sha1(raw).hexdigest(),
        hashlib.sha256(raw).hexdigest(),
    )


def format_size(num_bytes: int) -> str:
    if num_bytes >= 1024 * 1024:
        return f"{num_bytes / (1024 * 1024):.2f} MB"
    return f"{num_bytes / 1024:.1f} KB"


def arch_label(arch: str) -> str:
    mapping = {
        "iphoneos-arm64e": "RootHide (arm64e)",
        "iphoneos-arm64": "Rootless (arm64)",
        "iphoneos-arm": "Rootful (arm)",
    }
    return mapping.get(arch, arch)


def generate_packages_index(out_dir: Path, deb_files: list[Path]) -> str:
    scan_bin = shutil.which("dpkg-scanpackages")
    if scan_bin:
        print(f"Using dpkg-scanpackages: {scan_bin}")
        res = subprocess.run(
            [scan_bin, "-m", "debs"],
            cwd=out_dir,
            capture_output=True,
            text=True,
            check=True,
        )
        content = res.stdout.strip()
        if not content:
            raise RuntimeError("dpkg-scanpackages produced empty output")
        return content + "\n\n"

    print("dpkg-scanpackages not found; using built-in Python .deb scanner")
    stanzas: list[str] = []
    for deb in deb_files:
        control_text = extract_control_from_deb(deb)
        size, md5, sha1, sha256 = file_hashes(deb)
        rel_path = f"debs/{deb.name}"
        stanza = (
            f"{control_text}\n"
            f"Filename: {rel_path}\n"
            f"Size: {size}\n"
            f"MD5sum: {md5}\n"
            f"SHA1: {sha1}\n"
            f"SHA256: {sha256}"
        )
        stanzas.append(stanza)
    return "\n\n".join(stanzas) + "\n\n"


def parse_packages_stanzas(packages_text: str) -> list[dict[str, str]]:
    entries: list[dict[str, str]] = []
    for block in packages_text.strip().split("\n\n"):
        if block.strip():
            entries.append(parse_deb822(block))
    return entries


def build_release_file(
    out_dir: Path,
    repo_name: str,
    description: str,
    index_files: list[str],
) -> str:
    now_rfc2822 = format_datetime(datetime.now(timezone.utc), usegmt=True)
    md5_lines: list[str] = []
    sha1_lines: list[str] = []
    sha256_lines: list[str] = []

    for fname in index_files:
        fpath = out_dir / fname
        size, md5, sha1, sha256 = file_hashes(fpath)
        md5_lines.append(f" {md5} {size:16d} {fname}")
        sha1_lines.append(f" {sha1} {size:16d} {fname}")
        sha256_lines.append(f" {sha256} {size:16d} {fname}")

    lines = [
        f"Origin: {repo_name}",
        f"Label: {repo_name}",
        "Suite: stable",
        "Version: 1.0",
        "Codename: ios",
        f"Date: {now_rfc2822}",
        "Architectures: iphoneos-arm iphoneos-arm64 iphoneos-arm64e",
        "Components: main",
        f"Description: {description}",
        "MD5Sum:",
        *md5_lines,
        "SHA1:",
        *sha1_lines,
        "SHA256:",
        *sha256_lines,
        "",
    ]
    return "\n".join(lines)


def build_sileo_depiction(
    pkg_meta: dict[str, str],
    arches: list[str],
    github_url: str,
    repo_url: str,
) -> dict:
    name = pkg_meta.get("Name", "VCAM")
    version = pkg_meta.get("Version", "1.0.0")
    author = pkg_meta.get("Author", "VCAM Dev")
    section = pkg_meta.get("Section", "Tweaks")
    arch_text = ", ".join(arch_label(a) for a in arches)

    details_md = (
        f"### {name} — Virtual Camera Tweak\n\n"
        "Tweak camera ảo hiện đại dành cho **iOS 15 – 26** (hỗ trợ **Dopamine RootHide** và **Dopamine Rootless**).\n\n"
        "#### Tính năng nổi bật\n"
        "- **3 nguồn phát linh hoạt**: Video cục bộ, Ảnh tĩnh, và URL Stream (HLS `.m3u8` / `.mp4`).\n"
        "- **3 chế độ điều khiển**: Trực tiếp trên iPhone, Wi-Fi LAN / Cáp USB từ PC, và chế độ Online qua Cloudflare Relay.\n"
        "- **Tự động xử lý khung hình bằng GPU Metal**: Khớp độ phân giải, tự xoay hướng cảm biến, cắt/vừa khung/kéo giãn, lật ngang/dọc theo thời gian thực.\n"
        "- **Nút nổi kính mờ gọn nhẹ**: Kéo thả tự do, nhấn giữ để bật/tắt nhanh, giao diện song ngữ Việt / Anh.\n"
    )

    changelog_views = [
        {
            "class": "DepictionSubheaderView",
            "title": "v2.2.0",
            "useBoldText": True,
            "useBottomMargin": False,
        },
        {
            "class": "DepictionMarkdownView",
            "markdown": (
                "- Sửa lỗi hiển thị trùng nút nổi bằng cách chặn tiến trình `/System/Library/` (`InputUI.app`).\n"
                "- Thêm bộ chọn 3 chế độ nguồn (iPhone / Wi-Fi / Online mặc định) tích hợp Cloudflare Workers & R2 Relay.\n"
                "- Phát hành trực tiếp qua nguồn Sileo chính thức (**VCAM Repo**)."
            ),
            "useSpacing": True,
        },
        {"class": "DepictionSeparatorView"},
        {
            "class": "DepictionSubheaderView",
            "title": "v2.1.1",
            "useBoldText": True,
            "useBottomMargin": False,
        },
        {
            "class": "DepictionMarkdownView",
            "markdown": (
                "- Sửa lỗi đơ hoặc mất nút nổi (preview bất đồng bộ, nút cảm ứng trực tiếp, watchdog tự phục hồi).\n"
                "- Thêm biểu tượng Bát Quái cho gói cài đặt RootHide & Rootless."
            ),
            "useSpacing": True,
        },
        {"class": "DepictionSeparatorView"},
        {
            "class": "DepictionSubheaderView",
            "title": "v2.1.0",
            "useBoldText": True,
            "useBottomMargin": False,
        },
        {
            "class": "DepictionMarkdownView",
            "markdown": (
                "- Cải tiến nút nổi VCAM kéo thả tự do.\n"
                "- Biên dịch bằng Apple Xcode chính thức hỗ trợ native `arm64` / `arm64e` PAC."
            ),
            "useSpacing": True,
        },
    ]

    return {
        "minVersion": "0.1",
        "tintColor": "#0EA5E9",
        "class": "DepictionTabView",
        "tabs": [
            {
                "tabname": "Details",
                "class": "DepictionStackView",
                "views": [
                    {
                        "class": "DepictionMarkdownView",
                        "markdown": details_md,
                        "useSpacing": True,
                    },
                    {"class": "DepictionSeparatorView"},
                    {
                        "class": "DepictionHeaderView",
                        "title": "Information",
                    },
                    {
                        "class": "DepictionTableTextView",
                        "title": "Version",
                        "text": version,
                    },
                    {
                        "class": "DepictionTableTextView",
                        "title": "Compatibility",
                        "text": "iOS 15.0 – 26.x",
                    },
                    {
                        "class": "DepictionTableTextView",
                        "title": "Architectures",
                        "text": arch_text,
                    },
                    {
                        "class": "DepictionTableTextView",
                        "title": "Section",
                        "text": section,
                    },
                    {
                        "class": "DepictionTableTextView",
                        "title": "Developer",
                        "text": author,
                    },
                    {
                        "class": "DepictionTableTextView",
                        "title": "Price",
                        "text": "Free",
                    },
                    {"class": "DepictionSeparatorView"},
                    {
                        "class": "DepictionTableButtonView",
                        "title": "Source Code on GitHub",
                        "action": github_url,
                    },
                    {
                        "class": "DepictionTableButtonView",
                        "title": "Open Repo Website",
                        "action": f"{repo_url}/",
                    },
                ],
            },
            {
                "tabname": "Changelog",
                "class": "DepictionStackView",
                "views": changelog_views,
            },
        ],
    }


def build_web_depiction_html(
    pkg_meta: dict[str, str],
    arches: list[str],
    repo_url: str,
    github_url: str,
) -> str:
    name = html.escape(pkg_meta.get("Name", "VCAM"))
    version = html.escape(pkg_meta.get("Version", "1.0.0"))
    desc = html.escape(pkg_meta.get("Description", ""))
    author = html.escape(pkg_meta.get("Author", "VCAM Dev"))
    arch_text = html.escape(", ".join(arch_label(a) for a in arches))

    return f"""<!DOCTYPE html>
<html lang="vi">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>{name} {version}</title>
  <style>
    :root {{ color-scheme: light dark; --accent: #0ea5e9; }}
    body {{
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", sans-serif;
      margin: 0; padding: 20px; line-height: 1.55;
      background: #0b1120; color: #e2e8f0;
    }}
    .card {{
      max-width: 640px; margin: 0 auto 16px; padding: 20px;
      background: #111827; border: 1px solid #1f2937; border-radius: 16px;
    }}
    .head {{ display: flex; align-items: center; gap: 14px; }}
    .head img {{ width: 56px; height: 56px; border-radius: 14px; }}
    h1 {{ margin: 0; font-size: 1.35rem; }}
    .muted {{ color: #94a3b8; font-size: 0.92rem; }}
    ul {{ padding-left: 20px; margin: 10px 0 0; }}
    table {{ width: 100%; border-collapse: collapse; margin-top: 8px; }}
    td {{ padding: 8px 0; border-bottom: 1px solid #1f2937; font-size: 0.94rem; }}
    td:last-child {{ text-align: right; color: #94a3b8; }}
    a {{ color: var(--accent); text-decoration: none; }}
  </style>
</head>
<body>
  <div class="card">
    <div class="head">
      <img src="{repo_url}/CydiaIcon.png" alt="{name}" />
      <div>
        <h1>{name}</h1>
        <div class="muted">v{version} · {author}</div>
      </div>
    </div>
    <p>{desc}</p>
  </div>
  <div class="card">
    <strong>Thông tin gói</strong>
    <table>
      <tr><td>Phiên bản</td><td>{version}</td></tr>
      <tr><td>Tương thích</td><td>iOS 15.0 – 26.x</td></tr>
      <tr><td>Kiến trúc</td><td>{arch_text}</td></tr>
      <tr><td>Mã nguồn</td><td><a href="{github_url}">GitHub</a></td></tr>
    </table>
  </div>
</body>
</html>
"""


def build_index_html(
    repo_name: str,
    repo_url: str,
    github_url: str,
    pkg_meta: dict[str, str],
    entries: list[dict[str, str]],
) -> str:
    clean_url = repo_url.rstrip("/")
    repo_url_slash = f"{clean_url}/"
    name = html.escape(pkg_meta.get("Name", "VCAM"))
    version = html.escape(pkg_meta.get("Version", "1.0.0"))
    desc = html.escape(pkg_meta.get("Description", ""))
    updated_utc = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M UTC")

    deb_rows: list[str] = []
    for entry in entries:
        fname = entry.get("Filename", "")
        arch = entry.get("Architecture", "")
        entry_name = html.escape(entry.get("Name") or entry.get("Package") or name)
        ver = entry.get("Version", version)
        size_val = int(entry.get("Size", "0") or 0)
        label = html.escape(arch_label(arch))
        deb_name = html.escape(Path(fname).name)
        deb_rows.append(
            f"""
            <div class="deb-item">
              <div>
                <div class="deb-title">{entry_name} <span class="badge">{label}</span></div>
                <div class="deb-meta">{deb_name} · v{html.escape(ver)} · {format_size(size_val)}</div>
              </div>
              <a class="btn-small" href="{html.escape(fname)}">Tải .deb</a>
            </div>"""
        )

    debs_html = "\n".join(deb_rows)

    return f"""<!DOCTYPE html>
<html lang="vi">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>{html.escape(repo_name)} — Sileo Source</title>
  <link rel="icon" type="image/png" href="CydiaIcon.png" />
  <style>
    * {{ box-sizing: border-box; }}
    body {{
      margin: 0;
      min-height: 100vh;
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", "Segoe UI", Roboto, sans-serif;
      background: radial-gradient(circle at top, #172554 0%, #090d16 58%);
      color: #f8fafc;
      padding: 28px 16px 48px;
    }}
    .wrap {{ max-width: 680px; margin: 0 auto; }}
    .hero {{
      background: rgba(15, 23, 42, 0.85);
      border: 1px solid rgba(148, 163, 184, 0.18);
      border-radius: 22px;
      padding: 26px;
      backdrop-filter: blur(16px);
      box-shadow: 0 20px 50px rgba(0, 0, 0, 0.35);
    }}
    .header {{ display: flex; align-items: center; gap: 16px; }}
    .icon {{
      width: 68px; height: 68px; border-radius: 18px;
      border: 1px solid rgba(255, 255, 255, 0.12);
      object-fit: cover;
      background: #0f172a;
    }}
    h1 {{ margin: 0; font-size: 1.65rem; letter-spacing: -0.02em; }}
    .sub {{ color: #94a3b8; margin-top: 4px; font-size: 0.95rem; }}
    .desc {{ color: #cbd5e1; margin: 18px 0 20px; line-height: 1.6; font-size: 0.96rem; }}
    .actions {{ display: grid; grid-template-columns: repeat(auto-fit, minmax(175px, 1fr)); gap: 10px; }}
    .btn {{
      display: inline-flex; align-items: center; justify-content: center; gap: 8px;
      padding: 13px 16px; border-radius: 14px; font-weight: 600; font-size: 0.95rem;
      text-decoration: none; border: 1px solid transparent; cursor: pointer;
      transition: transform 0.12s ease, opacity 0.15s ease;
    }}
    .btn:active {{ transform: scale(0.98); }}
    .btn-sileo {{ background: linear-gradient(135deg, #06b6d4, #0284c7); color: #fff; }}
    .btn-zebra {{ background: #1e293b; color: #f8fafc; border-color: rgba(148, 163, 184, 0.25); }}
    .btn-copy {{ background: rgba(14, 165, 233, 0.12); color: #38bdf8; border-color: rgba(56, 189, 248, 0.3); }}
    .url-box {{
      margin-top: 14px; padding: 11px 14px; border-radius: 12px;
      background: rgba(2, 6, 23, 0.65); border: 1px solid rgba(148, 163, 184, 0.18);
      font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
      font-size: 0.85rem; color: #7dd3fc; word-break: break-all;
    }}
    .card {{
      margin-top: 18px;
      background: rgba(15, 23, 42, 0.78);
      border: 1px solid rgba(148, 163, 184, 0.16);
      border-radius: 20px;
      padding: 20px 22px;
    }}
    .card h2 {{ margin: 0 0 14px; font-size: 1.05rem; color: #e2e8f0; }}
    .deb-item {{
      display: flex; align-items: center; justify-content: space-between; gap: 12px;
      padding: 12px 0; border-top: 1px solid rgba(148, 163, 184, 0.14);
    }}
    .deb-item:first-of-type {{ border-top: 0; padding-top: 2px; }}
    .deb-title {{ font-weight: 600; font-size: 0.96rem; display: flex; flex-wrap: wrap; align-items: center; gap: 8px; }}
    .badge {{
      display: inline-block; padding: 2px 9px; border-radius: 999px;
      font-size: 0.75rem; font-weight: 600;
      background: rgba(14, 165, 233, 0.16); color: #38bdf8;
    }}
    .deb-meta {{ color: #94a3b8; font-size: 0.82rem; margin-top: 4px; word-break: break-all; }}
    .btn-small {{
      flex-shrink: 0; padding: 8px 13px; border-radius: 10px;
      background: #1e293b; color: #e2e8f0; text-decoration: none;
      font-size: 0.84rem; font-weight: 600; border: 1px solid rgba(148, 163, 184, 0.22);
    }}
    .footer {{
      margin-top: 20px; text-align: center; color: #64748b; font-size: 0.83rem;
    }}
    .footer a {{ color: #94a3b8; text-decoration: none; }}
  </style>
</head>
<body>
  <div class="wrap">
    <section class="hero">
      <div class="header">
        <img class="icon" src="CydiaIcon.png" alt="{html.escape(repo_name)}" />
        <div>
          <h1>{html.escape(repo_name)}</h1>
          <div class="sub">{name} v{version} · RootHide &amp; Rootless (iOS 15–26)</div>
        </div>
      </div>

      <p class="desc">{desc}</p>

      <div class="actions">
        <a class="btn btn-sileo" href="sileo://source/{repo_url_slash}">+ Add to Sileo</a>
        <a class="btn btn-zebra" href="zbra://sources/add/{repo_url_slash}">+ Add to Zebra</a>
        <button class="btn btn-copy" type="button" id="copyBtn">Copy Repo URL</button>
      </div>

      <div class="url-box" id="repoUrl">{repo_url_slash}</div>
    </section>

    <section class="card">
      <h2>Gói hiện có trong nguồn</h2>
      {debs_html}
    </section>

    <footer class="footer">
      Cập nhật: {updated_utc} · <a href="{html.escape(github_url)}">GitHub Repository</a>
    </footer>
  </div>

  <script>
    const btn = document.getElementById("copyBtn");
    const url = document.getElementById("repoUrl").textContent.trim();
    btn.addEventListener("click", async () => {{
      try {{
        await navigator.clipboard.writeText(url);
        btn.textContent = "Đã sao chép!";
        setTimeout(() => (btn.textContent = "Copy Repo URL"), 1800);
      }} catch {{
        prompt("Copy Repo URL:", url);
      }}
    }});
  </script>
</body>
</html>
"""


def main() -> int:
    parser = argparse.ArgumentParser(description="Build Sileo/APT repository site")
    parser.add_argument("--debs-dir", default="dist_debs", help="Directory containing built .deb files")
    parser.add_argument("--out-dir", default="repo_site", help="Output directory for GitHub Pages")
    parser.add_argument("--control", default="control", help="Path to source control file")
    parser.add_argument("--icon", default="assets/bagua_icon.png", help="Path to repo icon PNG")
    parser.add_argument("--repo-url", default="https://thangvo0901.github.io/Vcam", help="Public base URL")
    parser.add_argument("--github-url", default="https://github.com/thangvo0901/Vcam", help="GitHub repo URL")
    parser.add_argument("--repo-name", default="VCAM Repo", help="Display name in Sileo")
    args = parser.parse_args()

    debs_dir = Path(args.debs_dir)
    out_dir = Path(args.out_dir)
    control_path = Path(args.control)
    icon_path = Path(args.icon)
    repo_url = args.repo_url.rstrip("/")

    deb_sources = sorted(debs_dir.glob("*.deb"))
    if not deb_sources:
        print(f"ERROR: No .deb files found in {debs_dir}", file=sys.stderr)
        return 1

    if out_dir.exists():
        shutil.rmtree(out_dir)
    (out_dir / "debs").mkdir(parents=True, exist_ok=True)

    copied_debs: list[Path] = []
    for src in deb_sources:
        dst = out_dir / "debs" / src.name
        shutil.copy2(src, dst)
        copied_debs.append(dst)

    if icon_path.exists():
        shutil.copy2(icon_path, out_dir / "CydiaIcon.png")
    else:
        print(f"WARNING: Icon not found at {icon_path}", file=sys.stderr)

    (out_dir / ".nojekyll").write_text("", encoding="utf-8")

    packages_text = generate_packages_index(out_dir, copied_debs)
    packages_text = packages_text.replace("\r\n", "\n").replace("\r", "\n")
    packages_bytes = packages_text.encode("utf-8")
    (out_dir / "Packages").write_bytes(packages_bytes)
    (out_dir / "Packages.gz").write_bytes(gzip.compress(packages_bytes, compresslevel=9))
    (out_dir / "Packages.bz2").write_bytes(bz2.compress(packages_bytes, compresslevel=9))
    (out_dir / "Packages.xz").write_bytes(lzma.compress(packages_bytes, preset=9))

    index_files = ["Packages", "Packages.gz", "Packages.bz2", "Packages.xz"]
    zstd_bin = shutil.which("zstd")
    if zstd_bin:
        subprocess.run(
            [zstd_bin, "-19", "-f", "-q", str(out_dir / "Packages"), "-o", str(out_dir / "Packages.zst")],
            check=True,
        )
        index_files.append("Packages.zst")

    release_desc = "Official Sileo repository for VCAM (RootHide & Rootless, iOS 15-26)"
    release_text = build_release_file(out_dir, args.repo_name, release_desc, index_files)
    (out_dir / "Release").write_text(release_text, encoding="utf-8", newline="\n")

    entries = parse_packages_stanzas(packages_text)
    if control_path.exists():
        pkg_meta = parse_deb822(control_path.read_text(encoding="utf-8"))
    else:
        pkg_meta = entries[0]

    pkg_id = pkg_meta.get("Package", "com.vcam.virtualcamera")
    arches = sorted({e.get("Architecture", "") for e in entries if e.get("Architecture")})

    dep_dir = out_dir / "depictions" / pkg_id
    dep_dir.mkdir(parents=True, exist_ok=True)

    sileo_json = build_sileo_depiction(pkg_meta, arches, args.github_url, repo_url)
    (dep_dir / "sileo.json").write_text(
        json.dumps(sileo_json, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
        newline="\n",
    )
    (dep_dir / "index.html").write_text(
        build_web_depiction_html(pkg_meta, arches, repo_url, args.github_url),
        encoding="utf-8",
        newline="\n",
    )

    (out_dir / "index.html").write_text(
        build_index_html(args.repo_name, repo_url, args.github_url, pkg_meta, entries),
        encoding="utf-8",
        newline="\n",
    )

    print(f"Built Sileo repo at {out_dir} with {len(entries)} package(s): {', '.join(arches)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
