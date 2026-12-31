import pathlib
import re
import shutil
import subprocess
import sys

root = pathlib.Path(__file__).resolve().parent.parent
flutter = shutil.which("flutter") or shutil.which("flutter.bat")
if flutter is None:
    raise RuntimeError("Flutter is not on PATH")
subprocess.run([flutter, "create", "--platforms=android,windows,linux", "--org=dev.resassance", "--project-name=linkindrop", "."], cwd=root, check=True, shell=sys.platform == "win32")
assets = root / "platform_assets" / "android"
target = root / "android" / "app" / "src" / "main"
shutil.copyfile(assets / "AndroidManifest.xml", target / "AndroidManifest.xml")
kotlin = target / "kotlin" / "dev" / "resassance" / "linkindrop"
kotlin.mkdir(parents=True, exist_ok=True)
for name in ["MainActivity.kt", "MediaLibrary.kt", "ConnectionService.kt", "ClipboardTile.kt", "FolderAccess.kt", "BridgeApplication.kt", "PlatformBridge.kt", "BootReceiver.kt", "ReceiveFiles.kt", "LocalNetwork.kt", "ReceivedDocumentsProvider.kt", "NativeStrings.kt", "AndroidUpdate.kt"]:
    shutil.copyfile(assets / name, kotlin / name)
java = target / "java" / "dev" / "resassance" / "linkindrop"
java.mkdir(parents=True, exist_ok=True)
shutil.copyfile(assets / "MediaOrder.java", java / "MediaOrder.java")
drawable = target / "res" / "drawable"
drawable.mkdir(parents=True, exist_ok=True)
shutil.copytree(assets / "res", target / "res", dirs_exist_ok=True)
old_tile = drawable / "tile_icon.xml"
if old_tile.exists():
    old_tile.unlink()
shutil.copyfile(root / "assets/icons/tray.ico", root / "windows/runner/resources/app_icon.ico")
for file in [root / "windows/runner/Runner.rc", root / "windows/runner/main.cpp", root / "linux/runner/my_application.cc"]:
    if file.exists():
        value = file.read_text(encoding="utf-8").replace('"linkindrop"', '"LinkInDrop"')
        value = value.replace('L"linkindrop"', 'L"LinkInDrop"')
        file.write_text(value, encoding="utf-8")
for platform in ["windows", "linux"]:
    cmake = root / platform / "CMakeLists.txt"
    if cmake.exists():
        value = cmake.read_text(encoding="utf-8").replace('set(BINARY_NAME "linkindrop")', 'set(BINARY_NAME "LinkInDrop")')
        cmake.write_text(value, encoding="utf-8")
windows_runner = root / "windows/runner/flutter_window.cpp"
if windows_runner.exists():
    value = windows_runner.read_text(encoding="utf-8")
    if '"--autostart"' not in value:
        if 'this->Show();' not in value:
            raise RuntimeError("Windows runner startup callback was not found")
        value = value.replace('#include "flutter_window.h"', '#include "flutter_window.h"\n#include "utils.h"\n#include <algorithm>')
        value = value.replace('this->Show();', '\n'.join([
            'const auto arguments = GetCommandLineArguments();',
            'if (std::find(arguments.begin(), arguments.end(), "--autostart") == arguments.end()) {',
            '  this->Show();',
            '}',
        ]))
    if 'AddClipboardFormatListener(' not in value:
        registration = 'RegisterPlugins(flutter_controller_->engine());'
        handler = 'std::optional<LRESULT> result ='
        if registration not in value or handler not in value:
            raise RuntimeError("Windows runner message handler was not found")
        value = value.replace('#include "flutter_window.h"', '#include "flutter_window.h"\n#include <flutter/method_channel.h>\n#include <flutter/standard_method_codec.h>')
        value = value.replace(registration, registration + '\n  AddClipboardFormatListener(GetHandle());')
        value = value.replace(handler, '''if (message == WM_DESTROY) RemoveClipboardFormatListener(hwnd);
    if (message == WM_CLIPBOARDUPDATE) {
      flutter::MethodChannel<flutter::EncodableValue> channel(
          flutter_controller_->engine()->messenger(), "linkindrop/desktop",
          &flutter::StandardMethodCodec::GetInstance());
      channel.InvokeMethod("clipboardChanged", nullptr);
      return 0;
    }
    ''' + handler, 1)
    windows_runner.write_text(value, encoding="utf-8")
linux_runner = root / "linux/runner/my_application.cc"
if linux_runner.exists():
    value = linux_runner.read_text(encoding="utf-8")
    if '"--autostart"' not in value:
        statement = 'gtk_widget_show(GTK_WIDGET(window));'
        if statement not in value:
            raise RuntimeError("Linux runner startup window was not found")
        registration = 'fl_register_plugins(FL_PLUGIN_REGISTRY(view));'
        if registration not in value:
            raise RuntimeError("Linux runner plugin registration was not found")
        value = value.replace(statement, '\n'.join([
            'bool start_hidden = false;',
            'for (gchar** argument = self->dart_entrypoint_arguments; argument != nullptr && *argument != nullptr; ++argument) {',
            '  if (g_strcmp0(*argument, "--autostart") == 0) start_hidden = true;',
            '}',
            'if (start_hidden) {',
            '  gtk_widget_realize(GTK_WIDGET(window));',
            '} else {',
            '  gtk_widget_show(GTK_WIDGET(window));',
            '}',
        ]))
        value = value.replace(registration, registration + '\n  if (start_hidden) gtk_widget_realize(GTK_WIDGET(view));')
    if '"clipboardChanged"' not in value:
        registration = 'fl_register_plugins(FL_PLUGIN_REGISTRY(view));'
        if registration not in value:
            raise RuntimeError("Linux runner plugin registration was not found")
        value = value.replace(registration, registration + '''
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  FlMethodChannel* events = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "linkindrop/desktop", FL_METHOD_CODEC(codec));
  g_object_set_data_full(G_OBJECT(view), "clipboard-events", events, g_object_unref);
  g_signal_connect_object(gtk_clipboard_get(GDK_SELECTION_CLIPBOARD), "owner-change",
      G_CALLBACK(+[](GtkClipboard*, GdkEventOwnerChange*, FlMethodChannel* channel) {
        fl_method_channel_invoke_method(channel, "clipboardChanged", nullptr, nullptr, nullptr, nullptr);
      }), events, G_CONNECT_DEFAULT);''')
    linux_runner.write_text(value, encoding="utf-8")
gradle = root / "android" / "app" / "build.gradle.kts"
if gradle.exists():
    value = gradle.read_text(encoding="utf-8")
    if "import java.util.Properties" not in value:
        value = "import java.util.Properties\n\n" + value
    value = value.replace("minSdk = flutter.minSdkVersion", "minSdk = 23")
    value = value.replace("ndkVersion = flutter.ndkVersion", 'ndkVersion = "27.0.12077973"')
    if 'signingConfigs.create("linkindropRelease")' not in value:
        value = value.replace('signingConfig = signingConfigs.getByName("debug")', '\n'.join([
            'if (file("linkindrop-signing.properties").exists()) {',
            'signingConfig = signingConfigs.create("linkindropRelease") {',
            'val credentials = Properties().apply {',
            'file("linkindrop-signing.properties").inputStream().use { load(it) }',
            '}',
            'storeFile = file("linkindrop-release.p12")',
            'storePassword = credentials.getProperty("storePassword")',
            'keyAlias = "linkindrop"',
            'keyPassword = credentials.getProperty("storePassword")',
            '}',
            '} else { signingConfig = signingConfigs.getByName("debug") }',
        ]))
    gradle.write_text(value, encoding="utf-8")
for folder in ["android", "windows", "linux"]:
    for file in (root / folder).rglob("*"):
        if file.suffix in {".cpp", ".h", ".kt", ".kts"} and file.is_file():
            value = file.read_text(encoding="utf-8")
            value = re.sub(r"/\*.*?\*/", "", value, flags=re.S)
            value = "\n".join(line for line in value.splitlines() if not line.lstrip().startswith("//")) + "\n"
            file.write_text(value, encoding="utf-8")
generated_test = root / "test" / "widget_test.dart"
if generated_test.exists() and "MyApp" in generated_test.read_text(encoding="utf-8"):
    generated_test.unlink()
