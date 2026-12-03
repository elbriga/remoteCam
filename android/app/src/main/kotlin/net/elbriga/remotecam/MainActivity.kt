package net.elbriga.remotecam

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val channelName = "net.elbriga.remotecam/control"
    private val permissionsRequestCode = 7312
    private var pendingStart: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "info" -> result.success(info())
                    "start" -> startRequested(result)
                    "stop" -> {
                        stopService(Intent(this, CameraForegroundService::class.java))
                        result.success(true)
                    }
                    "batteryOptimization" -> result.success(isIgnoringBatteryOptimizations())
                    "requestIgnoreBatteryOptimizations" -> requestIgnoreBatteryOptimizations(result)
                    else -> result.notImplemented()
                }
            }
    }

    private fun info(): Map<String, Any?> {
        val data = CameraForegroundService.status().toMutableMap()
        data["port"] = CameraForegroundService.PORT
        data["androidVersion"] = Build.VERSION.SDK_INT
        data["batteryOptimizationIgnored"] = isIgnoringBatteryOptimizations()
        return data
    }

    private fun isIgnoringBatteryOptimizations(): Boolean {
        val powerManager = getSystemService(POWER_SERVICE) as PowerManager
        return powerManager.isIgnoringBatteryOptimizations(packageName)
    }

    private fun requestIgnoreBatteryOptimizations(result: MethodChannel.Result) {
        try {
            val intent = Intent(
                Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                Uri.parse("package:$packageName")
            )
            startActivity(intent)
            result.success(true)
        } catch (error: Exception) {
            result.error("BATTERY_ERROR", error.message ?: error.javaClass.simpleName, null)
        }
    }

    private fun startRequested(result: MethodChannel.Result) {
        if (pendingStart != null) {
            result.error("BUSY", "Solicitacao de permissao pendente", null)
            return
        }
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            pendingStart = result
            val permissions = mutableListOf(Manifest.permission.CAMERA)
            if (Build.VERSION.SDK_INT >= 33 &&
                ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
            ) {
                permissions.add(Manifest.permission.POST_NOTIFICATIONS)
            }
            requestPermissions(permissions.toTypedArray(), permissionsRequestCode)
            return
        }
        startCameraService(result)
    }

    private fun startCameraService(result: MethodChannel.Result) {
        try {
            // O servico precisa ser iniciado com a Activity visivel no Android 14+.
            ContextCompat.startForegroundService(this, Intent(this, CameraForegroundService::class.java))
            result.success(true)
        } catch (e: Exception) {
            result.error("START_ERROR", e.message ?: e.javaClass.simpleName, null)
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != permissionsRequestCode) return
        val pending = pendingStart ?: return
        pendingStart = null
        // Negar notificacoes nao impede o FGS; a permissao da camera e obrigatoria.
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            startCameraService(pending)
        } else {
            pending.error("CAMERA_DENIED", "Autorize o uso da camera nas configuracoes do Android", null)
        }
    }
}
