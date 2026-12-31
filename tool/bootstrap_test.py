import pathlib
import runpy
import shutil
import tempfile
import unittest
import xml.etree.ElementTree as ET
from unittest.mock import patch


class BootstrapTest(unittest.TestCase):
    def test_platform_assets_and_identity_survive_bootstrap(self):
        project = pathlib.Path(__file__).resolve().parent.parent
        with tempfile.TemporaryDirectory(prefix='linkindrop-bootstrap-') as folder:
            root = pathlib.Path(folder)
            shutil.copytree(project / 'platform_assets', root / 'platform_assets')
            shutil.copytree(project / 'assets/icons', root / 'assets/icons')
            (root / 'tool').mkdir()
            shutil.copyfile(project / 'tool/bootstrap.py', root / 'tool/bootstrap.py')

            def create_platforms(command, **kwargs):
                self.assertIn('--project-name=linkindrop', command)
                self.assertIn('--org=dev.resassance', command)
                main = root / 'android/app/src/main'
                main.mkdir(parents=True)
                gradle = root / 'android/app/build.gradle.kts'
                gradle.write_text('minSdk = flutter.minSdkVersion\nndkVersion = flutter.ndkVersion\nsigningConfig = signingConfigs.getByName("debug")\n')
                for platform in ['windows', 'linux']:
                    cmake = root / platform / 'CMakeLists.txt'
                    cmake.parent.mkdir(exist_ok=True)
                    cmake.write_text('set(BINARY_NAME "linkindrop")\n')
                for name in ['windows/runner/resources/app_icon.ico', 'windows/runner/Runner.rc', 'windows/runner/main.cpp', 'linux/runner/my_application.cc']:
                    target = root / name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_text('"linkindrop"\n')
                (root / 'windows/runner/flutter_window.cpp').write_text(
                    '#include "flutter_window.h"\nRegisterPlugins(flutter_controller_->engine());\n'
                    'flutter_controller_->engine()->SetNextFrameCallback([&]() {\n    this->Show();\n  });\n'
                    'std::optional<LRESULT> result = flutter_controller_->HandleTopLevelWindowProc();\n')
                (root / 'linux/runner/my_application.cc').write_text('"linkindrop"\n  gtk_widget_show(GTK_WIDGET(window));\n  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));\n  fl_register_plugins(FL_PLUGIN_REGISTRY(view));\n')

            with patch('shutil.which', return_value='/fake/flutter'), patch('subprocess.run', side_effect=create_platforms):
                runpy.run_path(str(root / 'tool/bootstrap.py'), run_name='__main__')
            with patch('shutil.which', return_value='/fake/flutter'), patch('subprocess.run'):
                runpy.run_path(str(root / 'tool/bootstrap.py'), run_name='__main__')
            gradle = (root / 'android/app/build.gradle.kts').read_text()
            self.assertEqual(gradle.count('signingConfigs.create("linkindropRelease")'), 1)
            self.assertEqual((root / 'windows/runner/resources/app_icon.ico').read_bytes(), (root / 'assets/icons/tray.ico').read_bytes())
            self.assertIn('LinkInDrop', (root / 'windows/runner/main.cpp').read_text())
            self.assertIn('set(BINARY_NAME "LinkInDrop")', (root / 'windows/CMakeLists.txt').read_text())
            self.assertIn('LinkInDrop', (root / 'linux/runner/my_application.cc').read_text())
            windows_runner = (root / 'windows/runner/flutter_window.cpp').read_text()
            self.assertIn('GetCommandLineArguments()', windows_runner)
            self.assertIn('"--autostart"', windows_runner)
            self.assertEqual(windows_runner.count('AddClipboardFormatListener(GetHandle())'), 1)
            self.assertIn('RemoveClipboardFormatListener(hwnd)', windows_runner)
            self.assertIn('message == WM_CLIPBOARDUPDATE', windows_runner)
            self.assertIn('InvokeMethod("clipboardChanged", nullptr)', windows_runner)
            linux_runner = (root / 'linux/runner/my_application.cc').read_text()
            self.assertIn('gtk_widget_realize(GTK_WIDGET(window))', linux_runner)
            self.assertIn('"--autostart"', linux_runner)
            self.assertEqual(linux_runner.count('"owner-change"'), 1)
            self.assertIn('fl_method_channel_invoke_method(channel, "clipboardChanged"', linux_runner)
            self.assertIn('if (start_hidden) gtk_widget_realize(GTK_WIDGET(view));', linux_runner)
            self.assertLess(linux_runner.index('fl_register_plugins('), linux_runner.index('gtk_widget_realize(GTK_WIDGET(view))'))
            self.assertFalse((root / 'android/app/src/main/res/drawable/tile_icon.xml').exists())
            self.assertTrue((root / 'android/app/src/main/res/drawable/tile_icon.png').exists())
            self.assertTrue((root / 'android/app/src/main/res/mipmap-anydpi-v33/ic_launcher.xml').exists())
            self.assertTrue((root / 'android/app/src/main/kotlin/dev/resassance/linkindrop/NativeStrings.kt').exists())
            self.assertTrue((root / 'android/app/src/main/kotlin/dev/resassance/linkindrop/AndroidUpdate.kt').exists())
            manifest = (root / 'android/app/src/main/AndroidManifest.xml').read_text()
            self.assertIn('android:label="LinkInDrop"', manifest)
            self.assertIn('dev.resassance.linkindrop.received', manifest)
            self.assertIn('linkindropRelease', (root / 'android/app/build.gradle.kts').read_text())

    def test_update_apks_use_a_private_provider_with_temporary_grants(self):
        project = pathlib.Path(__file__).resolve().parent.parent
        manifest = ET.parse(project / 'platform_assets/android/AndroidManifest.xml').getroot()
        android = '{http://schemas.android.com/apk/res/android}'
        providers = [provider for provider in manifest.findall('application/provider')
                     if provider.get(f'{android}name') == '.UpdatePackageProvider']
        self.assertEqual(len(providers), 1)
        self.assertEqual(providers[0].get(f'{android}authorities'), '${applicationId}.updates')
        self.assertEqual(providers[0].get(f'{android}exported'), 'false')
        self.assertEqual(providers[0].get(f'{android}grantUriPermissions'), 'true')
        permissions = {node.get(f'{android}name') for node in manifest.findall('uses-permission')}
        self.assertIn('android.permission.REQUEST_INSTALL_PACKAGES', permissions)


if __name__ == '__main__':
    unittest.main()
