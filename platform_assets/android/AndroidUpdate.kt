package dev.resassance.linkindrop

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ComponentName
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import android.provider.Settings
import java.io.File
import java.io.FileNotFoundException

private const val apkMime = "application/vnd.android.package-archive"
private val updateFolder = Regex("LinkInDrop-update-[A-Za-z0-9_-]{1,64}")
private val updateApk = Regex("linkindrop-[0-9]+\\.[0-9]+\\.[0-9]+-android\\.apk")

private fun stagedApk(cache: File, folder: String, name: String): File {
    if (!updateFolder.matches(folder) || !updateApk.matches(name)) throw FileNotFoundException("Invalid update file")
    val file = File(File(cache.canonicalFile, folder), name)
    if (file.canonicalFile != file || !file.isFile) throw FileNotFoundException("Update file is unavailable")
    return file
}

internal fun stagedApk(cache: File, path: String): File {
    val supplied = File(path)
    val folder = supplied.parentFile ?: throw FileNotFoundException("Invalid update file")
    val file = stagedApk(cache, folder.name, supplied.name)
    if (supplied != file && supplied != File(File(cache.absoluteFile, folder.name), supplied.name)) {
        throw FileNotFoundException("Invalid update path")
    }
    return file
}

private fun updateUri(context: Context, file: File): Uri = Uri.Builder()
    .scheme("content")
    .authority("${context.packageName}.updates")
    .appendPath(file.parentFile!!.name)
    .appendPath(file.name)
    .build()

internal class AndroidUpdate(private val context: Context) {
    private var installerOpen = false

    fun canInstall(): Boolean = Build.VERSION.SDK_INT < 26 || context.packageManager.canRequestPackageInstalls()

    @Suppress("DEPRECATION")
    fun verify(path: String): File {
        val file = stagedApk(context.cacheDir, path)
        val packages = context.packageManager
        val flags = if (Build.VERSION.SDK_INT >= 28) PackageManager.GET_SIGNING_CERTIFICATES else PackageManager.GET_SIGNATURES
        val installed = packages.getPackageInfo(context.packageName, flags)
        val update = packages.getPackageArchiveInfo(file.path, flags) ?: throw IllegalArgumentException("Invalid APK")
        require(update.packageName == context.packageName) { "APK belongs to a different app" }
        require(update.updateVersionCode() > installed.updateVersionCode()) { "APK version is not newer" }
        val expected = installed.updateSigners()
        require(expected.isNotEmpty() && update.updateSigners() == expected) { "APK signing certificate does not match" }
        return file
    }

    @Suppress("DEPRECATION")
    fun open(activity: Activity, file: File): String {
        check(!installerOpen) { "Package installer is already open" }
        if (!canInstall()) {
            val intent = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.fromParts("package", context.packageName, null))
            activity.startActivity(systemIntent(intent))
            return "permissionRequired"
        }

        val uri = updateUri(context, file)
        val intent = systemIntent(Intent(Intent.ACTION_INSTALL_PACKAGE).apply {
            setDataAndType(uri, apkMime)
            clipData = ClipData.newRawUri(file.name, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            putExtra(Intent.EXTRA_RETURN_RESULT, true)
        })
        val preferences = context.getSharedPreferences(preferencesName, Context.MODE_PRIVATE)
        check(preferences.edit().putString(pendingFile, file.path).commit()) { "Could not keep the staged update" }
        installerOpen = true
        try {
            activity.startActivityForResult(intent, installRequestCode)
        } catch (error: Exception) {
            installerOpen = false
            preferences.edit().remove(pendingFile).apply()
            throw error
        }
        return "confirmation"
    }

    fun onActivityResult(requestCode: Int): Boolean {
        if (requestCode != installRequestCode) return false
        installerOpen = false
        cleanPending(context)
        return true
    }

    @Suppress("DEPRECATION")
    private fun systemIntent(intent: Intent): Intent {
        val systemFlags = ApplicationInfo.FLAG_SYSTEM or ApplicationInfo.FLAG_UPDATED_SYSTEM_APP
        val target = context.packageManager.queryIntentActivities(intent, PackageManager.MATCH_DEFAULT_ONLY)
            .map { it.activityInfo }
            .firstOrNull { it.exported && (it.applicationInfo.flags and systemFlags) != 0 }
            ?: throw ActivityNotFoundException(intent.action)
        return intent.setComponent(ComponentName(target.packageName, target.name))
    }

    @Suppress("DEPRECATION")
    private fun PackageInfo.updateVersionCode(): Long = if (Build.VERSION.SDK_INT >= 28) longVersionCode else versionCode.toLong()

    @Suppress("DEPRECATION")
    private fun PackageInfo.updateSigners(): Set<Signature> =
        (if (Build.VERSION.SDK_INT >= 28) signingInfo?.apkContentsSigners else signatures)?.toSet().orEmpty()

    companion object {
        private const val preferencesName = "android-update"
        private const val pendingFile = "pending-apk"
        private const val installRequestCode = 7516

        fun cleanPending(context: Context) {
            val preferences = context.getSharedPreferences(preferencesName, Context.MODE_PRIVATE)
            val path = preferences.getString(pendingFile, null) ?: return
            preferences.edit().remove(pendingFile).apply()
            val file = try { stagedApk(context.cacheDir, path) } catch (_: java.io.IOException) { return }
            context.revokeUriPermission(updateUri(context, file), Intent.FLAG_GRANT_READ_URI_PERMISSION)
            file.delete()
            file.parentFile?.delete()
        }
    }
}

class UpdatePackageProvider : ContentProvider() {
    override fun onCreate(): Boolean = true

    private fun resolve(uri: Uri): File {
        val app = requireNotNull(context)
        if (uri.authority != "${app.packageName}.updates" || uri.pathSegments.size != 2 || uri.query != null || uri.fragment != null) {
            throw FileNotFoundException("Invalid update URI")
        }
        val (folder, name) = uri.pathSegments
        return stagedApk(app.cacheDir, folder, name)
    }

    override fun getType(uri: Uri): String {
        resolve(uri)
        return apkMime
    }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (mode != "r") throw FileNotFoundException("Read only")
        return ParcelFileDescriptor.open(resolve(uri), ParcelFileDescriptor.MODE_READ_ONLY)
    }

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?, selectionArgs: Array<out String>?, sortOrder: String?): Cursor {
        val file = resolve(uri)
        val columns = projection ?: arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        return MatrixCursor(columns).apply {
            addRow(columns.map { column ->
                when (column) {
                    OpenableColumns.DISPLAY_NAME -> file.name
                    OpenableColumns.SIZE -> file.length()
                    else -> null
                }
            })
        }
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri = throw UnsupportedOperationException()
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = throw UnsupportedOperationException()
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = throw UnsupportedOperationException()
}
