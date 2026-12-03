@file:OptIn(androidx.camera.camera2.interop.ExperimentalCamera2Interop::class)

package net.elbriga.remotecam

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CaptureRequest
import android.net.ConnectivityManager
import android.net.Network
import android.net.LinkProperties
import android.net.wifi.WifiManager
import android.os.SystemClock
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import androidx.camera.camera2.interop.Camera2CameraControl
import androidx.camera.camera2.interop.Camera2CameraInfo
import androidx.camera.camera2.interop.CaptureRequestOptions
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.FocusMeteringAction
import androidx.camera.core.ImageCapture
import androidx.camera.core.ImageCaptureException
import androidx.camera.core.SurfaceOrientedMeteringPointFactory
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.core.content.ContextCompat
import androidx.lifecycle.LifecycleService
import org.json.JSONObject
import java.io.File
import java.time.Instant
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.roundToInt

internal class CameraForegroundService : LifecycleService(), CameraApi {
    companion object {
        const val PORT = 8080
        private const val CHANNEL_ID = "remotecam_camera"
        private const val NOTIFICATION_ID = 422
        private const val WATCHDOG_MS = 10_000L
        @Volatile private var instance: CameraForegroundService? = null

        fun status(): Map<String, Any?> {
            val s = instance ?: return mapOf("running" to false, "status" to "stopped")
            return mapOf(
                "running" to true,
                "status" to s.state,
                "busy" to s.busy.get(),
                "captures" to s.captures.get(),
                "lastCapture" to s.lastCapture,
                "error" to s.lastError
            )
        }
    }

    private val cameraExecutor = Executors.newSingleThreadExecutor()
    private val busy = AtomicBoolean(false)
    private val captures = AtomicInteger(0)
    @Volatile private var cameraProvider: ProcessCameraProvider? = null
    @Volatile private var camera: Camera? = null
    @Volatile private var imageCapture: ImageCapture? = null
    @Volatile private var state: String = "starting"
    @Volatile private var lastCapture: String? = null
    @Volatile private var lastError: String? = null
    @Volatile private var focusMode: String = "auto"
    @Volatile private var exposureMode: String = "auto"
    @Volatile private var server: CameraHttpServer? = null
    private lateinit var diagnostics: Diagnostics
    private val diagnosticExecutor = Executors.newSingleThreadScheduledExecutor()
    @Volatile private var lastWatchdogMs = SystemClock.elapsedRealtime()
    @Volatile private var lastHeartbeatMs = SystemClock.elapsedRealtime()
    private var networkCallbackRegistered = false
    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            diagnostics.event("network_available", JSONObject().put("network", network.toString()))
        }
        override fun onLost(network: Network) {
            diagnostics.event("network_lost", JSONObject().put("network", network.toString()))
        }
        override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) {
            diagnostics.event("network_link_changed", JSONObject().put("network", network.toString())
                .put("interface", properties.interfaceName)
                .put("addresses", properties.linkAddresses.toString()))
        }
    }
    private var cpuLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    @Volatile private var cameraInitializing = false
    @Volatile private var serverStartFailed = false
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onCreate() {
        super.onCreate()
        instance = this
        diagnostics = Diagnostics(this)
        try {
            createNotificationChannel()
            // Promove o servico a Foreground antes de abrir a camera.
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(NOTIFICATION_ID, notification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA)
            } else {
                startForeground(NOTIFICATION_ID, notification())
            }
        } catch (error: Exception) {
            state = "error"
            lastError = "Inicializacao: ${error.message}"
            diagnostics.event("foreground_start_error", error = error)
            stopSelf()
            return
        }
        diagnostics.event("service_create", JSONObject().put("androidSdk", Build.VERSION.SDK_INT)
            .put("manufacturer", Build.MANUFACTURER).put("model", Build.MODEL))
        diagnostics.previousExits()
        ensureLocks()
        try {
            server = CameraHttpServer(this, PORT, diagnostics).also { it.start() }
        } catch (error: Exception) {
            serverStartFailed = true
            lastError = "HTTP: ${error.message}"
            diagnostics.event("http_start_error", error = error)
        }
        runCatching {
            (getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager)
                .registerNetworkCallback(android.net.NetworkRequest.Builder()
                    .addTransportType(android.net.NetworkCapabilities.TRANSPORT_WIFI).build(), networkCallback)
            networkCallbackRegistered = true
        }.onFailure { diagnostics.event("network_monitor_error", error = it) }
        // Keep recording even if the main looper (and its recovery watchdog) stalls.
        diagnosticExecutor.scheduleWithFixedDelay({
            runCatching {
                val now = SystemClock.elapsedRealtime()
                diagnostics.event("heartbeat", diagnostics.snapshot().put("health", health())
                    .put("heartbeatGapMs", now - lastHeartbeatMs))
                lastHeartbeatMs = now
            }.onFailure { diagnostics.event("heartbeat_error", error = it) }
        }, 0, 30, TimeUnit.SECONDS)
        mainHandler.postDelayed(watchdog, WATCHDOG_MS)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        super.onStartCommand(intent, flags, startId)
        diagnostics.event("service_start", JSONObject().put("startId", startId)
            .put("flags", flags).put("stickyRestart", intent == null))
        initializeCamera()
        // START_STICKY: se o Android matar o processo por pressao de memoria,
        // o proprio sistema recria o servico (nao e um start em background).
        return Service.START_STICKY
    }

    private fun initializeCamera() {
        if (cameraInitializing || (state == "ready" && camera != null)) return
        diagnostics.event("camera_initializing")
        cameraInitializing = true
        val providerFuture = ProcessCameraProvider.getInstance(this)
        providerFuture.addListener({
            try {
                if (instance !== this) return@addListener
                val provider = providerFuture.get()
                val capture = ImageCapture.Builder()
                    .setCaptureMode(ImageCapture.CAPTURE_MODE_MAXIMIZE_QUALITY)
                    .setFlashMode(ImageCapture.FLASH_MODE_OFF)
                    .build()
                provider.unbindAll()
                val boundCamera = provider.bindToLifecycle(this, CameraSelector.DEFAULT_BACK_CAMERA, capture)
                cameraProvider = provider
                imageCapture = capture
                camera = boundCamera
                boundCamera.cameraInfo.cameraState.observe(this) { cameraState ->
                    diagnostics.event("camera_state", JSONObject().put("type", cameraState.type.toString())
                        .put("errorCode", cameraState.error?.code ?: JSONObject.NULL), cameraState.error?.cause)
                }
                state = "ready"
                lastError = null
                (getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
                    .notify(NOTIFICATION_ID, notification())
            } catch (error: Exception) {
                state = "error"
                lastError = "CameraX: ${error.message}"
                diagnostics.event("camera_initialize_error", error = error)
            } finally {
                cameraInitializing = false
            }
        }, ContextCompat.getMainExecutor(this))
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= 26) {
            val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "Captura de imagens da RemoteCam", NotificationManager.IMPORTANCE_LOW)
            )
        }
    }

    private fun notification(): Notification {
        val intent = Intent(this, MainActivity::class.java)
        val pending = PendingIntent.getActivity(this, 0, intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        return Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_menu_camera)
            .setContentTitle("RemoteCam ativo")
            .setContentText("API HTTP na porta $PORT · câmera ${if (state == "ready") "pronta" else "iniciando"}")
            .setContentIntent(pending)
            .setOngoing(true)
            .build()
    }

    @Suppress("DEPRECATION")
    private fun ensureLocks() {
        // Mantem CPU e Wi-Fi ativos enquanto aguarda as chamadas HTTP.
        try {
            if (cpuLock == null || cpuLock?.isHeld == false) {
                val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
                cpuLock = powerManager.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "RemoteCam:HTTP").apply {
                    setReferenceCounted(false)
                    acquire()
                }
                diagnostics.event("cpu_lock_acquired")
            }
        } catch (error: Exception) { diagnostics.event("cpu_lock_error", error = error) }
        try {
            if (wifiLock == null || wifiLock?.isHeld == false) {
                val wifiManager = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
                wifiLock = wifiManager.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "RemoteCam:WiFi").apply {
                    setReferenceCounted(false)
                    acquire()
                }
                diagnostics.event("wifi_lock_acquired")
            }
        } catch (error: Exception) { diagnostics.event("wifi_lock_error", error = error) }
    }

    private fun restartServer() {
        diagnostics.event("http_restart")
        try {
            server?.stop()
            server = CameraHttpServer(this, PORT, diagnostics).also { it.start() }
            serverStartFailed = false
        } catch (error: Exception) {
            serverStartFailed = true
            lastError = "HTTP: ${error.message}"
            diagnostics.event("http_start_error", error = error)
        }
    }

    private val watchdog = object : Runnable {
        override fun run() {
            val alive = instance === this@CameraForegroundService
            if (alive) {
                lastWatchdogMs = SystemClock.elapsedRealtime()
                ensureLocks()
                if (!cameraInitializing && (state == "error" || camera == null)) {
                    state = "starting"
                    initializeCamera()
                }
                if (server == null || serverStartFailed || server?.isAlive == false) {
                    restartServer()
                }
            }
            if (alive) mainHandler.postDelayed(this, WATCHDOG_MS)
        }
    }

    override fun diagnostics(): String = diagnostics.journal()

    override fun health(): JSONObject = JSONObject()
        .put("session", diagnostics.session)
        .put("pid", android.os.Process.myPid())
        .put("watchdogAgeMs", SystemClock.elapsedRealtime() - lastWatchdogMs)
        .put("http", server?.status() ?: JSONObject.NULL)
        .put("status", state)
        .put("ready", state == "ready")
        .put("busy", busy.get())
        .put("captures", captures.get())
        .put("lastCapture", lastCapture ?: JSONObject.NULL)
        .put("error", lastError ?: JSONObject.NULL)
        .put("cpuWakeLock", cpuLock?.isHeld == true)
        .put("wifiLock", wifiLock?.isHeld == true)
        .put("batteryOptimizationIgnored", isIgnoringBatteryOptimizations())

    override fun settings(): JSONObject {
        val c = camera ?: throw ApiException(503, "camera not ready")
        val zoom = c.cameraInfo.zoomState.value
        val exposure = c.cameraInfo.exposureState
        val evStep = exposure.exposureCompensationStep.toDouble()
        return JSONObject()
            .put("zoom", zoom?.zoomRatio?.toDouble() ?: 1.0)
            .put("zoomMin", zoom?.minZoomRatio?.toDouble() ?: 1.0)
            .put("zoomMax", zoom?.maxZoomRatio?.toDouble() ?: 1.0)
            .put("ev", exposure.exposureCompensationIndex * evStep)
            .put("evMin", exposure.exposureCompensationRange.lower * evStep)
            .put("evMax", exposure.exposureCompensationRange.upper * evStep)
            .put("evStep", evStep)
            .put("focus", focusMode)
            .put("exposure", exposureMode)
            .put("resolution", "CameraX ImageCapture MAXIMIZE_QUALITY")
    }

    override fun capture(): Photo {
        val capture = imageCapture ?: throw ApiException(503, "camera not ready")
        if (state != "ready") throw ApiException(503, "camera not ready: $state")
        if (!busy.compareAndSet(false, true)) throw ApiException(409, "camera busy")

        diagnostics.event("capture_start")
        val target = try {
            File.createTempFile("remotecam-", ".jpg", cacheDir)
        } catch (error: Exception) {
            busy.set(false)
            throw ApiException(500, "could not create temporary JPEG: ${error.message}")
        }
        val latch = CountDownLatch(1)
        var result: ByteArray? = null
        var failure: String? = null
        var timestamp: String? = null
        try {
            capture.takePicture(ImageCapture.OutputFileOptions.Builder(target).build(), cameraExecutor,
                object : ImageCapture.OnImageSavedCallback {
                    override fun onImageSaved(saved: ImageCapture.OutputFileResults) {
                        try {
                            result = target.readBytes()
                            diagnostics.event("capture_saved", JSONObject().put("bytes", result!!.size))
                            timestamp = Instant.now().toString()
                            lastCapture = timestamp
                            captures.incrementAndGet()
                            lastError = null
                        } catch (error: Exception) {
                            diagnostics.event("capture_read_error", error = error)
                            failure = error.message ?: "erro ao ler JPEG"
                            lastError = failure
                        } finally {
                            target.delete()
                            busy.set(false)
                            latch.countDown()
                        }
                    }
                    override fun onError(error: ImageCaptureException) {
                        diagnostics.event("capture_error", JSONObject().put("code", error.imageCaptureError), error)
                        failure = error.message ?: "erro da camera"
                        lastError = failure
                        target.delete()
                        busy.set(false)
                        latch.countDown()
                    }
                })
        } catch (error: Exception) {
            target.delete()
            busy.set(false)
            throw ApiException(500, error.message ?: "erro ao iniciar captura")
        }
        if (!latch.await(35, TimeUnit.SECONDS)) {
            diagnostics.event("capture_timeout")
            // Mantem 'busy' ate o callback liberar a captura pendurada.
            throw ApiException(504, "capture timeout; tente reiniciar o servico")
        }
        if (failure != null) throw ApiException(500, failure!!)
        return Photo(result ?: throw ApiException(500, "empty JPEG"), timestamp ?: Instant.now().toString())
    }

    override fun updateSettings(data: JSONObject): JSONObject {
        val c = camera ?: throw ApiException(503, "camera not ready")
        if (state != "ready") throw ApiException(503, "camera not ready")
        if (!busy.compareAndSet(false, true)) throw ApiException(409, "camera busy")
        try {
            val allowed = setOf("zoom", "ev", "focus", "exposure")
            val keys = data.keys()
            while (keys.hasNext()) {
                val key = keys.next()
                if (key !in allowed) throw ApiException(400, "unknown field: $key")
            }

            val zoom = c.cameraInfo.zoomState.value
            val exposure = c.cameraInfo.exposureState
            val step = exposure.exposureCompensationStep.toDouble()
            var zoomValue: Double? = null
            var evIndex: Int? = null
            var focusValue: String? = null
            var exposureValue: String? = null

            if (data.has("zoom")) {
                val value = data.opt("zoom")
                if (value !is Number) throw ApiException(400, "zoom must be numeric")
                zoomValue = value.toDouble()
                if (!zoomValue.isFinite() || zoomValue < (zoom?.minZoomRatio ?: 1f) ||
                    zoomValue > (zoom?.maxZoomRatio ?: 1f)) {
                    throw ApiException(422, "zoom outside supported range")
                }
            }
            if (data.has("ev")) {
                val value = data.opt("ev")
                if (value !is Number) throw ApiException(400, "ev must be numeric")
                val ev = value.toDouble()
                if (!ev.isFinite() || step <= 0) throw ApiException(422, "EV unavailable")
                val index = (ev / step).roundToInt()
                if (index !in exposure.exposureCompensationRange) throw ApiException(422, "EV outside supported range")
                evIndex = index
            }
            if (data.has("focus")) {
                focusValue = data.optString("focus")
                if (focusValue !in setOf("auto", "locked")) throw ApiException(400, "focus must be auto or locked")
            }
            if (data.has("exposure")) {
                exposureValue = data.optString("exposure")
                if (exposureValue !in setOf("auto", "locked")) throw ApiException(400, "exposure must be auto or locked")
            }

            // A API da CameraX e assincrona; aguardamos as mudancas fora da thread principal.
            zoomValue?.let { c.cameraControl.setZoomRatio(it.toFloat()).get(10, TimeUnit.SECONDS) }
            evIndex?.let { c.cameraControl.setExposureCompensationIndex(it).get(10, TimeUnit.SECONDS) }
            focusValue?.let { newMode ->
                if (newMode == "locked") {
                    val point = SurfaceOrientedMeteringPointFactory(1f, 1f).createPoint(0.5f, 0.5f)
                    val action = FocusMeteringAction.Builder(point, FocusMeteringAction.FLAG_AF)
                        .disableAutoCancel().build()
                    val result = c.cameraControl.startFocusAndMetering(action).get(15, TimeUnit.SECONDS)
                    if (!result.isFocusSuccessful) throw ApiException(422, "autofocus did not lock")
                } else {
                    c.cameraControl.cancelFocusAndMetering().get(10, TimeUnit.SECONDS)
                }
                focusMode = newMode
            }
            exposureValue?.let { newMode ->
                val available = Camera2CameraInfo.from(c.cameraInfo)
                    .getCameraCharacteristic(CameraCharacteristics.CONTROL_AE_LOCK_AVAILABLE)
                if (newMode == "locked" && available != true) throw ApiException(422, "AE lock not supported")
                val options = CaptureRequestOptions.Builder()
                    .setCaptureRequestOption(CaptureRequest.CONTROL_AE_LOCK, newMode == "locked")
                    .build()
                Camera2CameraControl.from(c.cameraControl)
                    .addCaptureRequestOptions(options).get(10, TimeUnit.SECONDS)
                exposureMode = newMode
            }
            lastError = null
            return settings()
        } catch (error: ApiException) {
            throw error
        } catch (error: Exception) {
            lastError = error.message ?: error.javaClass.simpleName
            throw ApiException(500, "camera control failed: $lastError")
        } finally {
            busy.set(false)
        }
    }

    private fun isIgnoringBatteryOptimizations(): Boolean =
        (getSystemService(Context.POWER_SERVICE) as PowerManager)
            .isIgnoringBatteryOptimizations(packageName)

    override fun onTaskRemoved(rootIntent: Intent?) {
        diagnostics.event("task_removed")
        super.onTaskRemoved(rootIntent)
    }

    override fun onTrimMemory(level: Int) {
        diagnostics.event("trim_memory", JSONObject().put("level", level))
        super.onTrimMemory(level)
    }

    override fun onDestroy() {
        diagnostics.event("service_destroy")
        diagnosticExecutor.shutdownNow()
        if (networkCallbackRegistered) runCatching {
            (getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager).unregisterNetworkCallback(networkCallback)
        }
        mainHandler.removeCallbacks(watchdog)
        instance = null
        state = "stopped"
        server?.stop()
        cameraProvider?.unbindAll()
        cameraExecutor.shutdownNow()
        try { if (wifiLock?.isHeld == true) wifiLock?.release() } catch (_: Exception) { }
        try { if (cpuLock?.isHeld == true) cpuLock?.release() } catch (_: Exception) { }
        super.onDestroy()
    }

}
