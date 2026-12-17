package net.elbriga.remotecam

import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.os.BatteryManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.PowerManager
import android.os.Process
import android.os.SystemClock
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.time.Instant
import java.util.UUID

/** Bounded JSONL journal, independent of logcat and retained across service/process restarts. */
internal class Diagnostics(context: Context) {
    private val app = context.applicationContext
    private val directory = File(app.filesDir, "diagnostics").apply { mkdirs() }
    val session: String = UUID.randomUUID().toString()
    private val started = SystemClock.elapsedRealtime()

    @Synchronized fun event(name: String, data: JSONObject = JSONObject(), error: Throwable? = null) {
        // Diagnostics must never bring down the camera or HTTP threads.
        runCatching {
            val record = JSONObject().put("time", Instant.now().toString())
                .put("elapsedMs", SystemClock.elapsedRealtime()).put("pid", Process.myPid())
                .put("session", session).put("thread", Thread.currentThread().name)
                .put("event", name).put("data", data)
            if (error != null) record.put("exception", Log.getStackTraceString(error).take(12000))
            val line = record.toString()
            if (error == null) Log.i("RemoteCam", line) else Log.e("RemoteCam", line)
            val current = File(directory, "events.jsonl")
            if (current.length() >= 2 * 1024 * 1024) {
                File(directory, "events.3.jsonl").delete()
                for (i in 2 downTo 1) File(directory, "events.$i.jsonl").renameTo(File(directory, "events.${i + 1}.jsonl"))
                current.renameTo(File(directory, "events.1.jsonl"))
            }
            current.appendText("$line\n")
        }.onFailure { Log.e("RemoteCam", "Failed to persist diagnostic event $name", it) }
    }

    @Synchronized fun journal(): String = (3 downTo 1).map { File(directory, "events.$it.jsonl") }
        .plus(File(directory, "events.jsonl")).filter { it.exists() }.joinToString("") { it.readText() }

    fun snapshot(): JSONObject {
        val power = app.getSystemService(Context.POWER_SERVICE) as PowerManager
        val connectivity = app.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val networks = JSONArray()
        // Include Wi-Fi even when cellular is the default network.
        for (network in connectivity.allNetworks) {
            val caps = connectivity.getNetworkCapabilities(network)
            val links = connectivity.getLinkProperties(network)
            networks.put(JSONObject().put("id", network.toString())
                .put("wifi", caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true)
                .put("interface", links?.interfaceName ?: JSONObject.NULL)
                .put("addresses", JSONArray(links?.linkAddresses?.map { it.toString() } ?: emptyList<String>())))
        }
        val battery = app.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val memory = ActivityManager.MemoryInfo()
        (app.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager).getMemoryInfo(memory)
        return JSONObject().put("session", session).put("pid", Process.myPid())
            .put("uptimeMs", SystemClock.elapsedRealtime() - started)
            .put("processCpuTimeMs", Process.getElapsedCpuTime())
            .put("debuggable", app.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0)
            .put("interactive", power.isInteractive).put("deviceIdle", power.isDeviceIdleMode)
            .put("powerSave", power.isPowerSaveMode).put("networks", networks)
            .put("batteryTemperatureC", battery?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, 0)?.div(10.0)
                ?: JSONObject.NULL)
            .put("plugged", battery?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: JSONObject.NULL)
            .put("availableMemoryBytes", memory.availMem).put("lowMemory", memory.lowMemory)
            .put("heapUsedBytes", Runtime.getRuntime().totalMemory() - Runtime.getRuntime().freeMemory())
            .apply { if (Build.VERSION.SDK_INT >= 29) put("thermalStatus", power.currentThermalStatus) }
    }

    fun previousExits() {
        if (Build.VERSION.SDK_INT < 30) return
        runCatching {
            val manager = app.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
            manager.getHistoricalProcessExitReasons(app.packageName, 0, 5).forEach {
                event("previous_process_exit", JSONObject().put("pid", it.pid).put("timestamp", it.timestamp)
                    .put("reason", it.reason).put("status", it.status).put("description", it.description)
                    .put("pssKb", it.pss).put("rssKb", it.rss))
            }
        }.onFailure { event("exit_history_error", error = it) }
    }
}
