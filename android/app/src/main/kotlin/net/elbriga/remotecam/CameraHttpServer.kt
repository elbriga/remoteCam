package net.elbriga.remotecam

import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.charset.StandardCharsets
import android.os.SystemClock
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

internal class ApiException(val code: Int, message: String) : Exception(message)
internal data class Photo(val bytes: ByteArray, val timestamp: String)

internal interface CameraApi {
    fun diagnostics(): String
    fun health(): JSONObject
    fun settings(): JSONObject
    fun updateSettings(data: JSONObject): JSONObject
    fun capture(): Photo
}

internal class CameraHttpServer(
    private val api: CameraApi,
    private val port: Int,
    private val diagnostics: Diagnostics
) {
    private var socketServer: ServerSocket? = null
    private val workers = ThreadPoolExecutor(
        2, 4, 30, TimeUnit.SECONDS,
        ArrayBlockingQueue(8)
    )
    @Volatile private var running = false

    private var acceptThread: Thread? = null
    private val accepted = AtomicLong()
    private val completed = AtomicLong()
    private val rejected = AtomicLong()
    @Volatile private var lastAccepted: String? = null

    val isAlive: Boolean get() = running && acceptThread?.isAlive == true && socketServer?.isClosed == false

    fun status(): JSONObject = JSONObject().put("alive", isAlive)
        .put("accepted", accepted.get()).put("completed", completed.get()).put("rejected", rejected.get())
        .put("activeWorkers", workers.activeCount).put("queued", workers.queue.size)
        .put("lastAccepted", lastAccepted ?: JSONObject.NULL)

    fun start() {
        val server = ServerSocket().apply {
            reuseAddress = true
            bind(InetSocketAddress("0.0.0.0", port), 32)
        }
        socketServer = server
        running = true
        acceptThread = Thread({
            while (running) {
                try {
                    val client = server.accept()
                    accepted.incrementAndGet()
                    lastAccepted = java.time.Instant.now().toString()
                    diagnostics.event("http_accept", JSONObject().put("peer", client.remoteSocketAddress.toString()))
                    try {
                        workers.execute { handle(client) }
                    } catch (error: Exception) {
                        rejected.incrementAndGet()
                        diagnostics.event("http_rejected", status(), error)
                        client.close()
                    }
                } catch (error: Exception) {
                    if (running) {
                        diagnostics.event("http_accept_error", status(), error)
                        Thread.sleep(1000)
                    }
                }
            }
        }, "remotecam-http-accept").apply { isDaemon = true; start() }
        diagnostics.event("http_started", JSONObject().put("port", port))
    }

    fun stop() {
        diagnostics.event("http_stopping", status())
        running = false
        try { socketServer?.close() } catch (_: Exception) { }
        workers.shutdownNow()
    }

    private fun handle(client: Socket) {
        client.use { socket ->
            val start = SystemClock.elapsedRealtime()
            var request = "(incomplete)"
            var status = 200
            var responseSent = false
            try {
                socket.soTimeout = 45000
                val input = BufferedInputStream(socket.getInputStream())
                val output = BufferedOutputStream(socket.getOutputStream())
                val requestLine = readLine(input) ?: return
                request = requestLine.take(256)
                diagnostics.event("http_request", JSONObject().put("request", request))
                val firstLine = requestLine.split(' ')
                if (firstLine.size < 3) throw ApiException(400, "invalid HTTP request")
                val method = firstLine[0]
                val path = firstLine[1].substringBefore('?')
                val headers = mutableMapOf<String, String>()
                var headersComplete = false
                for (index in 0 until 40) {
                    val line = readLine(input) ?: throw ApiException(400, "incomplete headers")
                    if (line.isEmpty()) {
                        headersComplete = true
                        break
                    }
                    val colon = line.indexOf(':')
                    if (colon < 1) throw ApiException(400, "invalid header")
                    headers[line.substring(0, colon).trim().lowercase()] = line.substring(colon + 1).trim()
                }
                if (!headersComplete) throw ApiException(431, "too many headers")

                when (method to path) {
                    "GET" to "/diagnostics" -> respond(output, 200, "application/x-ndjson; charset=utf-8",
                        api.diagnostics().toByteArray(StandardCharsets.UTF_8))
                    "GET" to "/health" -> respondJson(output, 200, api.health())
                    "GET" to "/settings" -> respondJson(output, 200, api.settings())
                    "GET" to "/photo.jpg" -> {
                        val photo = api.capture()
                        respond(output, 200, "image/jpeg", photo.bytes,
                            mapOf("X-Capture-Time" to photo.timestamp))
                    }
                    "PUT" to "/settings" -> {
                        val len = headers["content-length"]?.toIntOrNull()
                            ?: throw ApiException(411, "Content-Length required")
                        if (len !in 1..4096) throw ApiException(413, "body too large or empty")
                        val body = ByteArray(len)
                        var read = 0
                        while (read < len) {
                            val count = input.read(body, read, len - read)
                            if (count < 0) throw ApiException(400, "truncated request body")
                            read += count
                        }
                        val json = try { JSONObject(String(body, StandardCharsets.UTF_8)) }
                            catch (_: Exception) { throw ApiException(400, "invalid JSON") }
                        respondJson(output, 200, api.updateSettings(json))
                    }
                    else -> {
                        status = 404
                        respondJson(output, status, JSONObject().put("error", "unknown endpoint"))
                    }
                }
                responseSent = true
            } catch (error: ApiException) {
                status = error.code
                diagnostics.event("http_api_error", JSONObject().put("request", request).put("status", error.code), error)
                responseSent = runCatching { respondJson(BufferedOutputStream(socket.getOutputStream()), error.code,
                    JSONObject().put("error", error.message)) }.isSuccess
            } catch (error: Exception) {
                status = 500
                diagnostics.event("http_io_error", JSONObject().put("request", request), error)
                responseSent = runCatching { respondJson(BufferedOutputStream(socket.getOutputStream()), 500,
                    JSONObject().put("error", error.message ?: error.javaClass.simpleName)) }.isSuccess
            } finally {
                completed.incrementAndGet()
                diagnostics.event("http_finished", JSONObject().put("request", request)
                    .put("status", status).put("responseSent", responseSent)
                    .put("durationMs", SystemClock.elapsedRealtime() - start))
            }
        }
    }

    private fun readLine(input: BufferedInputStream): String? {
        val output = ByteArrayOutputStream()
        while (output.size() <= 8192) {
            val byte = input.read()
            if (byte < 0) return if (output.size() == 0) null else throw ApiException(400, "invalid line")
            if (byte == 10) return output.toString("UTF-8").trimEnd('\r')
            output.write(byte)
        }
        throw ApiException(431, "header too long")
    }

    private fun respondJson(out: BufferedOutputStream, status: Int, data: JSONObject) =
        respond(out, status, "application/json; charset=utf-8", data.toString().toByteArray(StandardCharsets.UTF_8))

    private fun respond(
        out: BufferedOutputStream,
        status: Int,
        contentType: String,
        body: ByteArray,
        extra: Map<String, String> = emptyMap()
    ) {
        val reason = when (status) {
            200 -> "OK"; 400 -> "Bad Request"; 404 -> "Not Found"
            409 -> "Conflict"; 411 -> "Length Required"; 413 -> "Payload Too Large"
            422 -> "Unprocessable Entity"; 431 -> "Request Header Fields Too Large"
            503 -> "Service Unavailable"; 504 -> "Gateway Timeout"; else -> "Internal Server Error"
        }
        val header = buildString {
            append("HTTP/1.1 $status $reason\r\n")
            append("Content-Type: $contentType\r\n")
            append("Content-Length: ${body.size}\r\n")
            append("Cache-Control: no-store\r\n")
            append("Connection: close\r\n")
            extra.forEach { (key, value) -> append("$key: $value\r\n") }
            append("\r\n")
        }
        out.write(header.toByteArray(StandardCharsets.UTF_8))
        out.write(body)
        out.flush()
    }
}
