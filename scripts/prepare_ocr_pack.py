#!/usr/bin/env python3
"""Downloads pinned RapidOCR PP-OCRv5 mobile ONNX + ONNX Runtime and builds the optional ocr-ppocr capability pack."""
from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import shutil
import subprocess
import sys
import tarfile
import urllib.request
import zipfile

ORT_VERSION = "1.23.0"
RAPIDOCR_TAG = "v3.10.0"
PACK_ID = "ocr-ppocr"
PACK_VERSION = "5.0.0"
PACK_ABI = 1

PPOCR_ASSETS = [
    {
        "dest": "model/det.onnx",
        "cache_name": "ch_PP-OCRv5_det_mobile.onnx",
        "sha256": "4d97c44a20d30a81aad087d6a396b08f786c4635742afc391f6621f5c6ae78ae",
        "urls": [
            f"https://www.modelscope.cn/models/RapidAI/RapidOCR/resolve/{RAPIDOCR_TAG}/onnx/PP-OCRv5/det/ch_PP-OCRv5_det_mobile.onnx",
            "https://www.modelscope.cn/models/RapidAI/RapidOCR/resolve/master/onnx/PP-OCRv5/det/ch_PP-OCRv5_det_mobile.onnx",
        ],
    },
    {
        "dest": "model/rec.onnx",
        "cache_name": "ch_PP-OCRv5_rec_mobile.onnx",
        "sha256": "5825fc7ebf84ae7a412be049820b4d86d77620f204a041697b0494669b1742c5",
        "urls": [
            f"https://www.modelscope.cn/models/RapidAI/RapidOCR/resolve/{RAPIDOCR_TAG}/onnx/PP-OCRv5/rec/ch_PP-OCRv5_rec_mobile.onnx",
            "https://www.modelscope.cn/models/RapidAI/RapidOCR/resolve/master/onnx/PP-OCRv5/rec/ch_PP-OCRv5_rec_mobile.onnx",
        ],
    },
    {
        "dest": "model/dict.txt",
        "cache_name": "ppocrv5_dict.txt",
        "sha256": None,
        "urls": [
            f"https://www.modelscope.cn/models/RapidAI/RapidOCR/resolve/{RAPIDOCR_TAG}/paddle/PP-OCRv5/rec/ch_PP-OCRv5_rec_mobile/ppocrv5_dict.txt",
            "https://www.modelscope.cn/models/RapidAI/RapidOCR/resolve/master/paddle/PP-OCRv5/rec/ch_PP-OCRv5_rec_mobile/ppocrv5_dict.txt",
        ],
    },
]

LICENSE_URLS = [
    "https://raw.githubusercontent.com/RapidAI/RapidOCR/main/LICENSE",
    "https://raw.githubusercontent.com/PaddlePaddle/PaddleOCR/main/LICENSE",
]

ORT_NUGET_URL = (
    f"https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/{ORT_VERSION}/"
    f"microsoft.ml.onnxruntime.{ORT_VERSION}.nupkg"
)
ORT_ASSETS = {
    "windows-x64": {
        "lib_name": "onnxruntime.dll",
        "dest": "lib/onnxruntime.dll",
        "github": (
            f"https://github.com/microsoft/onnxruntime/releases/download/v{ORT_VERSION}/"
            f"onnxruntime-win-x64-{ORT_VERSION}.zip"
        ),
    },
    "macos-universal": {
        "lib_name": "libonnxruntime.dylib",
        "dest": "lib/libonnxruntime.dylib",
        "github": (
            f"https://github.com/microsoft/onnxruntime/releases/download/v{ORT_VERSION}/"
            f"onnxruntime-osx-universal2-{ORT_VERSION}.tgz"
        ),
    },
}


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def download(url: str, dest: pathlib.Path) -> pathlib.Path:
    if dest.is_file() and dest.stat().st_size > 0:
        return dest
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + ".tmp")
    print(f"[ocr-pack] downloading {url}")
    curl = shutil.which("curl")
    if curl:
        proc = subprocess.run(
            [curl, "-fL", "--retry", "2", "--connect-timeout", "20", "--max-time", "600", "-A", "PinClip-Pack-Builder/1.0", "-o", str(tmp), url]
        )
        if proc.returncode != 0 or not tmp.is_file() or tmp.stat().st_size == 0:
            tmp.unlink(missing_ok=True)
            raise RuntimeError(f"download failed: {url}")
    else:
        req = urllib.request.Request(url, headers={"User-Agent": "PinClip-Pack-Builder/1.0"})
        with urllib.request.urlopen(req, timeout=120) as resp, open(tmp, "wb") as out:
            shutil.copyfileobj(resp, out, length=1024 * 1024)
    tmp.replace(dest)
    return dest


def download_with_fallback(urls: list[str], dest: pathlib.Path, expected_sha256: str | None) -> pathlib.Path:
    if dest.is_file() and dest.stat().st_size > 0:
        if expected_sha256 is None or sha256_bytes(dest.read_bytes()).lower() == expected_sha256.lower():
            return dest
        dest.unlink(missing_ok=True)
    errors = []
    for url in urls:
        try:
            path = download(url, dest)
            if expected_sha256 is not None:
                actual = sha256_bytes(path.read_bytes())
                if actual.lower() != expected_sha256.lower():
                    path.unlink(missing_ok=True)
                    raise RuntimeError(f"sha256 mismatch for {dest.name}: got {actual}")
            return path
        except Exception as err:
            errors.append(f"{url}: {err}")
    raise RuntimeError("; ".join(errors))


def fetch_ppocr(cache: pathlib.Path) -> pathlib.Path:
    root = cache / f"ppocrv5-{RAPIDOCR_TAG}"
    for item in PPOCR_ASSETS:
        download_with_fallback(item["urls"], root / item["cache_name"], item["sha256"])
    try:
        download_with_fallback(LICENSE_URLS, root / "LICENSE", None)
    except RuntimeError:
        (root / "LICENSE").write_text("Apache-2.0 (PaddleOCR / RapidOCR)\n", encoding="utf-8")
    return root


def extract_ort_dll_from_github_zip(archive: pathlib.Path) -> bytes:
    with zipfile.ZipFile(archive) as zf:
        candidates = [
            n for n in zf.namelist()
            if n.replace("\\", "/").endswith("/lib/onnxruntime.dll")
        ]
        if not candidates:
            raise RuntimeError("onnxruntime.dll not found in ORT archive")
        return zf.read(sorted(candidates, key=len)[0])


def extract_ort_dylib_from_github_tgz(archive: pathlib.Path) -> bytes:
    with tarfile.open(archive, "r:gz") as tf:
        members = [
            m for m in tf.getmembers()
            if m.isfile() and "/lib/" in m.name and "libonnxruntime" in pathlib.PurePosixPath(m.name).name
        ]
        if not members:
            raise RuntimeError("libonnxruntime dylib not found in ORT archive")
        member = sorted(members, key=lambda m: len(m.name))[0]
        f = tf.extractfile(member)
        if f is None:
            raise RuntimeError("failed to extract libonnxruntime dylib")
        return f.read()


def fetch_ort(cache: pathlib.Path, platform: str) -> pathlib.Path:
    asset = ORT_ASSETS[platform]
    root = cache / f"ort-{ORT_VERSION}-{platform}"
    extracted = root / asset["lib_name"]
    if extracted.is_file() and extracted.stat().st_size > 1024 * 1024:
        return extracted
    root.mkdir(parents=True, exist_ok=True)
    errors = []
    try:
        url = asset["github"]
        archive = download(url, cache / pathlib.PurePosixPath(url).name)
        data = (
            extract_ort_dll_from_github_zip(archive)
            if platform == "windows-x64"
            else extract_ort_dylib_from_github_tgz(archive)
        )
        extracted.write_bytes(data)
        return extracted
    except Exception as err:
        errors.append(f"github: {err}")
    try:
        nupkg = download(ORT_NUGET_URL, cache / f"ort-{ORT_VERSION}.nupkg")
        with zipfile.ZipFile(nupkg) as zf:
            if platform == "windows-x64":
                extracted.write_bytes(zf.read("runtimes/win-x64/native/onnxruntime.dll"))
            else:
                x64 = root / "libonnxruntime-x64.dylib"
                arm64 = root / "libonnxruntime-arm64.dylib"
                x64.write_bytes(zf.read("runtimes/osx-x64/native/libonnxruntime.dylib"))
                arm64.write_bytes(zf.read("runtimes/osx-arm64/native/libonnxruntime.dylib"))
                lipo = shutil.which("lipo")
                if not lipo:
                    raise RuntimeError("creating a universal macOS dylib requires lipo (build on macOS)")
                subprocess.run([lipo, "-create", str(x64), str(arm64), "-output", str(extracted)], check=True)
                x64.unlink(missing_ok=True)
                arm64.unlink(missing_ok=True)
        return extracted
    except Exception as err:
        errors.append(f"nuget: {err}")
    raise RuntimeError("; ".join(errors))


def collect_manifest_files(pack_dir: pathlib.Path) -> list[dict[str, object]]:
    files = []
    for path in sorted(p for p in pack_dir.rglob("*") if p.is_file() and p.name != "manifest.json"):
        rel = path.relative_to(pack_dir).as_posix()
        data = path.read_bytes()
        files.append({"path": rel, "size": len(data), "sha256": sha256_bytes(data)})
    return files


def refresh_manifest(pack_dir: pathlib.Path) -> None:
    manifest_path = pack_dir / "manifest.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    manifest["files"] = collect_manifest_files(pack_dir)
    manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")
    print(f"[ocr-pack] refreshed manifest for {pack_dir} ({len(manifest['files'])} files)")


def verify_manifest(pack_dir: pathlib.Path) -> None:
    manifest_path = pack_dir / "manifest.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    for entry in manifest.get("files", []):
        path = pack_dir / entry["path"]
        if not path.is_file():
            raise RuntimeError(f"missing pack file: {entry['path']}")
        data = path.read_bytes()
        if len(data) != entry["size"]:
            raise RuntimeError(
                f"size mismatch for {entry['path']}: manifest={entry['size']}, actual={len(data)}"
            )
        if sha256_bytes(data).lower() != entry["sha256"].lower():
            raise RuntimeError(f"sha256 mismatch for {entry['path']}")
    print(f"[ocr-pack] verified manifest for {pack_dir} ({len(manifest.get('files', []))} files OK)")


def build_pack(platform: str, out_dir: pathlib.Path, cache: pathlib.Path, zip_path: pathlib.Path | None) -> None:
    if platform not in ORT_ASSETS:
        raise SystemExit(f"[ocr-pack] unsupported platform: {platform}")
    models = fetch_ppocr(cache)
    ort_lib = fetch_ort(cache, platform)
    if out_dir.exists():
        shutil.rmtree(out_dir)
    (out_dir / "model").mkdir(parents=True)
    (out_dir / "lib").mkdir(parents=True)
    for item in PPOCR_ASSETS:
        shutil.copy2(models / item["cache_name"], out_dir / item["dest"])
    shutil.copy2(models / "LICENSE", out_dir / "model" / "LICENSE-RapidOCR-PaddleOCR.txt")
    lib_name = ORT_ASSETS[platform]["lib_name"]
    shutil.copy2(ort_lib, out_dir / "lib" / lib_name)

    files = collect_manifest_files(out_dir)
    manifest = {
        "id": PACK_ID,
        "name": "PP-OCRv5 Mobile",
        "version": PACK_VERSION,
        "abi": PACK_ABI,
        "platform": platform,
        "kind": "inprocess",
        "config": {
            "onnxruntime": ORT_VERSION,
            "model": "PP-OCRv5-mobile",
            "det_thresh": 0.30,
            "box_thresh": 0.55,
            "unclip_ratio": 1.55,
            "rec_score_thresh": 0.50,
        },
        "files": files,
    }
    (out_dir / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")
    total_mb = sum(f["size"] for f in files) / 1048576.0
    print(f"[ocr-pack] built {out_dir} ({total_mb:.1f} MB, {len(files)} files, platform={platform})")

    if zip_path is not None:
        zip_path.parent.mkdir(parents=True, exist_ok=True)
        if zip_path.exists():
            zip_path.unlink()
        with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
            for path in sorted(p for p in out_dir.rglob("*") if p.is_file()):
                zf.write(path, path.relative_to(out_dir).as_posix())
        print(f"[ocr-pack] wrote {zip_path} ({zip_path.stat().st_size / 1048576.0:.1f} MB)")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--platform", choices=["auto"] + sorted(ORT_ASSETS), default="auto")
    parser.add_argument("--out", default="")
    parser.add_argument("--zip", default="")
    parser.add_argument("--cache", default="target/privacy-pack/cache")
    parser.add_argument("--refresh-manifest", default="")
    parser.add_argument("--verify-manifest", default="")
    args = parser.parse_args()
    try:
        if args.refresh_manifest:
            refresh_manifest(pathlib.Path(args.refresh_manifest))
            return 0
        if args.verify_manifest:
            verify_manifest(pathlib.Path(args.verify_manifest))
            return 0
        platform = args.platform
        if platform == "auto":
            if sys.platform == "win32":
                platform = "windows-x64"
            elif sys.platform == "darwin":
                platform = "macos-universal"
            else:
                raise SystemExit("[ocr-pack] unsupported host platform; pass --platform")
        out_dir = pathlib.Path(args.out) if args.out else pathlib.Path("target/privacy-pack") / f"ocr-ppocr-{platform}"
        cache = pathlib.Path(args.cache)
        zip_path = pathlib.Path(args.zip) if args.zip else None
        build_pack(platform, out_dir, cache, zip_path)
    except RuntimeError as err:
        raise SystemExit(f"[ocr-pack] {err}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
