import hashlib
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tarfile
import zipfile

from package_appimage import package_appimage

root = pathlib.Path(__file__).resolve().parent.parent
output = root / "dist"
output.mkdir(exist_ok=True)
platform = sys.argv[1]
version_match = re.search(r"^version:\s*([^\s+]+)", (root / "pubspec.yaml").read_text(), re.MULTILINE)
if version_match is None:
    raise RuntimeError("pubspec.yaml has no version")
version = version_match.group(1)
private_key = os.environ.pop("LINKINDROP_UPDATE_PRIVATE_KEY_PATH", None)
packages = []
update_package = None
if platform == "android":
    package = output / f"linkindrop-{version}-android.apk"
    shutil.copyfile(root / "build/app/outputs/flutter-apk/app-release.apk", package)
    packages.append(package)
elif platform == "linux":
    bundle = root / "build/linux/x64/release/bundle"
    if not (bundle / "LinkInDrop").is_file():
        raise RuntimeError("Build the Linux release before packaging")
    package = output / f"linkindrop-{version}-linux-x64.tar.gz"
    update_package = output / f"linkindrop-{version}-linux-x64.AppImage"
    with tarfile.open(package, "w:gz") as archive:
        archive.add(bundle, arcname="LinkInDrop")
    package_appimage(root, bundle, update_package)
    packages.extend([package, update_package])
elif platform == "windows":
    bundle = root / "build/windows/x64/runner/Release"
    if not (bundle / "LinkInDrop.exe").is_file():
        raise RuntimeError("Build the Windows release before packaging")
    package = output / f"linkindrop-{version}-windows-x64.zip"
    installer = output / f"linkindrop-{version}-windows-x64-setup.exe"
    with zipfile.ZipFile(package, "w", zipfile.ZIP_DEFLATED) as archive:
        for file in bundle.rglob("*"):
            if file.is_file():
                archive.write(file, file.relative_to(bundle))
    makensis = shutil.which("makensis")
    if makensis is None and "ProgramFiles(x86)" in os.environ:
        candidate = pathlib.Path(os.environ["ProgramFiles(x86)"]) / "NSIS/makensis.exe"
        if candidate.is_file():
            makensis = str(candidate)
    if makensis is None:
        raise RuntimeError("Install NSIS before packaging Windows")
    flag = "/D" if os.name == "nt" else "-D"
    subprocess.run([makensis, f"{flag}VERSION={version}", f"{flag}OUTPUT_FILE={installer}",
                    f"{flag}BUNDLE_DIR={bundle}", str(root / "tool/linkindrop.nsi")], check=True)
    packages.extend([package, installer])
    update_package = installer
else:
    raise ValueError(f"Unknown package platform: {platform}")

for file in packages:
    checksum = hashlib.sha256(file.read_bytes()).hexdigest()
    file.with_name(file.name + ".sha256").write_bytes(f"{checksum}  {file.name}\n".encode("ascii"))

if update_package is not None:
    checksum = update_package.with_name(update_package.name + ".sha256")
    signature = checksum.with_name(checksum.name + ".sig")
    signature.unlink(missing_ok=True)
    if private_key:
        subprocess.run(["openssl", "dgst", "-sha256", "-sign", private_key, "-passin", "pass:",
                        "-out", str(signature), str(checksum)], check=True)

