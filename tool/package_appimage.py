import hashlib
import os
import pathlib
import shutil
import subprocess
import tempfile
import urllib.request


def pinned_download(directory, url, checksum, *, executable=False):
    target = directory / url.rsplit("/", 1)[1]
    if target.exists() and hashlib.sha256(target.read_bytes()).hexdigest() == checksum:
        if executable:
            target.chmod(0o755)
        return target
    with tempfile.TemporaryDirectory(dir=directory) as temporary:
        download = pathlib.Path(temporary) / target.name
        with urllib.request.urlopen(url, timeout=60) as response, download.open("wb") as output:
            shutil.copyfileobj(response, output)
        if hashlib.sha256(download.read_bytes()).hexdigest() != checksum:
            raise RuntimeError(f"Unexpected SHA-256 for {target.name}")
        if executable:
            download.chmod(0o755)
        download.replace(target)
    return target


def package_appimage(root, bundle, target):
    tools = root / "build/appimage-tools"
    tools.mkdir(parents=True, exist_ok=True)
    tool = pinned_download(tools,
        "https://github.com/AppImage/appimagetool/releases/download/1.9.1/appimagetool-x86_64.AppImage",
        "ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0", executable=True)
    runtime = pinned_download(tools,
        "https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-x86_64",
        "2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d")
    license_notice = pinned_download(tools,
        "https://raw.githubusercontent.com/AppImage/type2-runtime/20251108/LICENSE",
        "aa154fc9070614bbe7921f89db11efd1dba7a1f3a41685958110e2230f9c0ca1")
    with tempfile.TemporaryDirectory(dir=root / "build") as temporary:
        appdir = pathlib.Path(temporary) / "LinkInDrop.AppDir"
        shutil.copytree(bundle, appdir, symlinks=True)
        (appdir / "AppRun").symlink_to("LinkInDrop")
        shutil.copyfile(license_notice, appdir / "APPIMAGE-RUNTIME-LICENSE.txt")
        shutil.copyfile(root / "assets/icons/tray.png", appdir / "dev.resassance.linkindrop.png")
        (appdir / "dev.resassance.linkindrop.desktop").write_text(
            "[Desktop Entry]\n"
            "Type=Application\n"
            "Name=LinkInDrop\n"
            "Exec=LinkInDrop\n"
            "Icon=dev.resassance.linkindrop\n"
            "Categories=Network;\n"
            "Terminal=false\n",
            encoding="utf-8",
        )
        image = pathlib.Path(temporary) / target.name
        subprocess.run([str(tool), "--no-appstream", "--runtime-file", str(runtime),
                        str(appdir), str(image)], check=True,
                       env={**os.environ, "ARCH": "x86_64", "APPIMAGE_EXTRACT_AND_RUN": "1"})
        image.replace(target)
