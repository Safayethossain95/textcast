package com.textcast.mobile_app

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.OpenableColumns
import android.provider.MediaStore
import android.provider.Settings
import android.util.Log
import android.webkit.MimeTypeMap
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

class MainActivity : FlutterActivity() {

    private val settingsChannelName = "com.textcast.mobile_app/settings"
    private val storageShareChannelName = "com.textcast.mobile_app/storage_share"

    private var storageShareChannel: MethodChannel? = null
    private var pendingSharedFiles: List<Map<String, Any>>? = null

    // Concurrent maps to manage zero-RAM streaming without OOM
    private val activeInputStreams = ConcurrentHashMap<Int, InputStream>()
    private val activeOutputStreams = ConcurrentHashMap<Int, StreamSinkHolder>()
    private val streamIdGenerator = AtomicInteger(100)

    // Native raw TCP streaming engine state (Blip-style fast path)
    private val activeTcpCancelled = AtomicBoolean(false)
    @Volatile
    private var activeTcpSocket: Socket? = null

    data class StreamSinkHolder(
        val outputStream: OutputStream,
        val uri: Uri?,
        val legacyFile: File?
    )

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1001)
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // 1. Accessibility channel
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, settingsChannelName).setMethodCallHandler { call, result ->
            when (call.method) {
                "isAccessibilityEnabled" -> {
                    result.success(isAccessibilityServiceEnabled())
                }
                "openAccessibilitySettings" -> {
                    try {
                        val intent = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
                            flags = Intent.FLAG_ACTIVITY_NEW_TASK
                        }
                        startActivity(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("ERROR", e.message, null)
                    }
                }
                "startKeepAliveService" -> {
                    val label = call.argument<String>("label") ?: "PC"
                    try {
                        val intent = Intent(this, TextCastKeepAliveService::class.java).apply {
                            putExtra(TextCastKeepAliveService.EXTRA_SERVER_LABEL, label)
                        }
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            startForegroundService(intent)
                        } else {
                            startService(intent)
                        }
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("SERVICE_ERROR", e.message, null)
                    }
                }
                "stopKeepAliveService" -> {
                    try {
                        stopService(Intent(this, TextCastKeepAliveService::class.java))
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("SERVICE_ERROR", e.message, null)
                    }
                }
                "showTransferNotification" -> {
                    val title = call.argument<String>("title") ?: "TextCast Transfer"
                    val body = call.argument<String>("body") ?: ""
                    val progress = call.argument<Int>("progress") ?: 0
                    val max = call.argument<Int>("max") ?: 100
                    val indeterminate = call.argument<Boolean>("indeterminate") ?: false
                    val ongoing = call.argument<Boolean>("ongoing") ?: false
                    showTransferNotification(title, body, progress, max, indeterminate, ongoing)
                    result.success(true)
                }
                "cancelTransferNotification" -> {
                    val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                    nm?.cancel(4103)
                    result.success(true)
                }
                else -> {
                    result.notImplemented()
                }
            }
        }

        // 2. Storage & Share Sheet channel
        storageShareChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, storageShareChannelName).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "getInitialSharedFiles" -> {
                        val items = pendingSharedFiles ?: extractSharedItems(intent)
                        pendingSharedFiles = null
                        result.success(items)
                    }
                    "openUriReadStream" -> {
                        val uriStr = call.argument<String>("uri")
                        if (uriStr.isNullOrEmpty()) {
                            result.error("INVALID_URI", "URI cannot be empty", null)
                            return@setMethodCallHandler
                        }
                        try {
                            val uri = Uri.parse(uriStr)
                            val stream = contentResolver.openInputStream(uri)
                            if (stream != null) {
                                val id = streamIdGenerator.incrementAndGet()
                                activeInputStreams[id] = stream
                                result.success(id)
                            } else {
                                result.error("OPEN_FAILED", "Failed to open input stream for $uriStr", null)
                            }
                        } catch (e: Exception) {
                            result.error("STREAM_ERROR", e.message, null)
                        }
                    }
                    "readUriChunk" -> {
                        val streamId = call.argument<Int>("streamId") ?: -1
                        val chunkSize = call.argument<Int>("chunkSize") ?: 131072
                        val stream = activeInputStreams[streamId]
                        if (stream == null) {
                            result.error("INVALID_STREAM", "Stream $streamId not found", null)
                            return@setMethodCallHandler
                        }
                        try {
                            val buffer = ByteArray(chunkSize)
                            val bytesRead = stream.read(buffer)
                            if (bytesRead > 0) {
                                val chunk = if (bytesRead == chunkSize) buffer else buffer.copyOf(bytesRead)
                                result.success(chunk)
                            } else {
                                // EOF
                                result.success(null)
                            }
                        } catch (e: Exception) {
                            result.error("READ_ERROR", e.message, null)
                        }
                    }
                    "closeUriReadStream" -> {
                        val streamId = call.argument<Int>("streamId") ?: -1
                        val stream = activeInputStreams.remove(streamId)
                        try {
                            stream?.close()
                        } catch (_: Exception) {}
                        result.success(true)
                    }
                    "createDownloadFile" -> {
                        val relativePath = call.argument<String>("relativePath") ?: "download_${System.currentTimeMillis()}"
                        val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
                        try {
                            val holder = createMediaStoreFile(relativePath, mimeType)
                            val id = streamIdGenerator.incrementAndGet()
                            activeOutputStreams[id] = holder
                            Log.i("TextCastStorage", "Created sink $id for '$relativePath' (uri=${holder.uri}, file=${holder.legacyFile?.absolutePath})")
                            result.success(id)
                        } catch (e: Exception) {
                            Log.e("TextCastStorage", "createDownloadFile failed for '$relativePath'", e)
                            result.error("CREATE_FAILED", "${e.javaClass.simpleName}: ${e.message}", null)
                        }
                    }
                    "writeDownloadChunk" -> {
                        val sinkId = call.argument<Int>("sinkId") ?: -1
                        val bytes = call.argument<ByteArray>("bytes")
                        val holder = activeOutputStreams[sinkId]
                        if (holder == null || bytes == null) {
                            result.error("INVALID_SINK", "Sink $sinkId not found or bytes null", null)
                            return@setMethodCallHandler
                        }
                        try {
                            holder.outputStream.write(bytes)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("WRITE_ERROR", e.message, null)
                        }
                    }
                    "finishDownloadFile" -> {
                        val sinkId = call.argument<Int>("sinkId") ?: -1
                        val holder = activeOutputStreams.remove(sinkId)
                        if (holder != null) {
                            try {
                                holder.outputStream.flush()
                                holder.outputStream.close()
                                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && holder.uri != null) {
                                    val values = ContentValues().apply {
                                        put(MediaStore.MediaColumns.IS_PENDING, 0)
                                    }
                                    val updated = contentResolver.update(holder.uri, values, null, null)
                                    Log.i("TextCastStorage", "Finalized MediaStore sink $sinkId (updated=$updated, uri=${holder.uri})")
                                } else if (holder.legacyFile != null) {
                                    MediaScannerConnection.scanFile(
                                        this@MainActivity,
                                        arrayOf(holder.legacyFile.absolutePath),
                                        null,
                                        null
                                    )
                                    Log.i("TextCastStorage", "Finalized legacy file sink $sinkId (${holder.legacyFile.absolutePath})")
                                }
                                result.success(true)
                            } catch (e: Exception) {
                                Log.e("TextCastStorage", "finishDownloadFile failed for sink $sinkId", e)
                                result.error("FINISH_FAILED", "${e.javaClass.simpleName}: ${e.message}", null)
                            }
                        } else {
                            Log.w("TextCastStorage", "finishDownloadFile called for unknown sink $sinkId")
                            result.success(false)
                        }
                    }
                    "cancelDownloadFile" -> {
                        val sinkId = call.argument<Int>("sinkId") ?: -1
                        val holder = activeOutputStreams.remove(sinkId)
                        if (holder != null) {
                            try {
                                holder.outputStream.close()
                                if (holder.uri != null) {
                                    contentResolver.delete(holder.uri, null, null)
                                } else if (holder.legacyFile != null && holder.legacyFile.exists()) {
                                    holder.legacyFile.delete()
                                }
                            } catch (_: Exception) {}
                        }
                        result.success(true)
                    }
                    "startTcpReceive" -> {
                        val host = call.argument<String>("host") ?: ""
                        val port = call.argument<Int>("port") ?: 8768
                        val transferId = call.argument<String>("transferId") ?: ""
                        val totalBytes = (call.argument<Number>("totalBytes") ?: 0L).toLong()
                        @Suppress("UNCHECKED_CAST")
                        val items = call.argument<List<Map<String, Any?>>>("items") ?: emptyList()
                        if (host.isBlank() || transferId.isBlank()) {
                            result.error("INVALID_ARGS", "host and transferId are required", null)
                            return@setMethodCallHandler
                        }
                        startTcpReceiveThread(host, port, transferId, items, totalBytes)
                        result.success(true)
                    }
                    "startTcpSend" -> {
                        val host = call.argument<String>("host") ?: ""
                        val port = call.argument<Int>("port") ?: 8768
                        val transferId = call.argument<String>("transferId") ?: ""
                        val totalBytes = (call.argument<Number>("totalBytes") ?: 0L).toLong()
                        @Suppress("UNCHECKED_CAST")
                        val items = call.argument<List<Map<String, Any?>>>("items") ?: emptyList()
                        if (host.isBlank() || transferId.isBlank()) {
                            result.error("INVALID_ARGS", "host and transferId are required", null)
                            return@setMethodCallHandler
                        }
                        startTcpSendThread(host, port, transferId, items, totalBytes)
                        result.success(true)
                    }
                    "cancelTcpTransfer" -> {
                        activeTcpCancelled.set(true)
                        try {
                            activeTcpSocket?.close()
                        } catch (_: Exception) {}
                        activeTcpSocket = null
                        result.success(true)
                    }
                    else -> {
                        result.notImplemented()
                    }
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val items = extractSharedItems(intent)
        if (items.isNotEmpty()) {
            if (storageShareChannel != null) {
                storageShareChannel?.invokeMethod("onShareReceived", items)
            } else {
                pendingSharedFiles = items
            }
        }
    }

    private fun extractSharedItems(intent: Intent?): List<Map<String, Any>> {
        if (intent == null) return emptyList()
        val action = intent.action
        val items = mutableListOf<Map<String, Any>>()

        if (Intent.ACTION_SEND == action) {
            val uri = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableExtra(Intent.EXTRA_STREAM) as? Uri
            }

            if (uri != null) {
                items.add(resolveUriMetadata(uri))
            } else {
                val text = intent.getStringExtra(Intent.EXTRA_TEXT)
                if (!text.isNullOrEmpty()) {
                    items.add(mapOf(
                        "type" to "text",
                        "text" to text
                    ))
                }
            }
        } else if (Intent.ACTION_SEND_MULTIPLE == action) {
            val uris = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
            }

            uris?.forEach { uri ->
                if (uri != null) {
                    items.add(resolveUriMetadata(uri))
                }
            }
        }
        return items
    }

    private fun resolveUriMetadata(uri: Uri): Map<String, Any> {
        var name = uri.lastPathSegment ?: "shared_file_${System.currentTimeMillis()}"
        var size: Long = 0
        val mime = contentResolver.getType(uri) ?: "*/*"

        try {
            contentResolver.query(uri, null, null, null, null)?.use { cursor ->
                val nameIndex = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                val sizeIndex = cursor.getColumnIndex(OpenableColumns.SIZE)
                if (cursor.moveToFirst()) {
                    if (nameIndex != -1) {
                        val queryName = cursor.getString(nameIndex)
                        if (!queryName.isNullOrEmpty()) {
                            name = queryName
                        }
                    }
                    if (sizeIndex != -1) {
                        size = cursor.getLong(sizeIndex)
                    }
                }
            }
        } catch (_: Exception) {}

        return mapOf(
            "type" to "file",
            "uri" to uri.toString(),
            "name" to name,
            "size" to size,
            "mime" to mime
        )
    }

    private fun resolveMimeType(fileName: String, requestedMime: String): String {
        if (requestedMime.isNotBlank() && requestedMime != "*/*") {
            return requestedMime
        }
        val ext = fileName.substringAfterLast('.', "").lowercase()
        if (ext.isNotEmpty()) {
            val guessed = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
            if (!guessed.isNullOrBlank()) {
                return guessed
            }
        }
        return "application/octet-stream"
    }

    private fun createMediaStoreFile(relativePath: String, mimeType: String): StreamSinkHolder {
        val normalized = relativePath.replace('\\', '/').trimStart('/')
        val fileObj = File(normalized)
        val fileName = fileObj.name.ifBlank { "download_${System.currentTimeMillis()}" }
        val parentDir = (fileObj.parent ?: "").replace('\\', '/').trim('/')
        val targetRelativePath = if (parentDir.isNotEmpty() && parentDir != ".") {
            "${Environment.DIRECTORY_DOWNLOADS}/TextCast/$parentDir/"
        } else {
            "${Environment.DIRECTORY_DOWNLOADS}/TextCast/"
        }
        val safeMimeType = resolveMimeType(fileName, mimeType)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
                put(MediaStore.MediaColumns.MIME_TYPE, safeMimeType)
                put(MediaStore.MediaColumns.RELATIVE_PATH, targetRelativePath)
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }

            val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("Failed to create MediaStore entry for $fileName")

            val stream = contentResolver.openOutputStream(uri)
                ?: throw IllegalStateException("Failed to open output stream for MediaStore URI $uri")

            return StreamSinkHolder(stream, uri, null)
        } else {
            // Android 9 and lower: Direct file write to Downloads
            val downloadDir = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
            val fullDir = if (parentDir.isNotEmpty()) File(downloadDir, "TextCast/$parentDir") else File(downloadDir, "TextCast")
            if (!fullDir.exists()) {
                fullDir.mkdirs()
            }
            val targetFile = File(fullDir, fileName)
            val stream = FileOutputStream(targetFile)
            return StreamSinkHolder(stream, null, targetFile)
        }
    }

    private fun showTransferNotification(
        title: String,
        body: String,
        progress: Int,
        max: Int,
        indeterminate: Boolean,
        ongoing: Boolean
    ) {
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
            val channelId = "textcast_transfer_alerts_v2"
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val ch = NotificationChannel(
                    channelId,
                    "TextCast File Transfers",
                    NotificationManager.IMPORTANCE_HIGH
                ).apply {
                    description = "Shows live heads-up progress for sending and receiving files"
                    setShowBadge(true)
                }
                nm.createNotificationChannel(ch)
            }

            val openIntent = Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or
                (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
            val pendingIntent = PendingIntent.getActivity(this, 1, openIntent, pendingFlags)

            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(this, channelId)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(this)
            }

            builder
                .setContentTitle(title)
                .setContentText(body)
                .setSmallIcon(R.mipmap.ic_launcher)
                .setContentIntent(pendingIntent)
                .setOnlyAlertOnce(true)
                .setOngoing(ongoing)
                .setAutoCancel(!ongoing)

            if (ongoing && max > 0) {
                builder.setProgress(max, progress.coerceIn(0, max), indeterminate)
            } else {
                builder.setProgress(0, 0, false)
            }

            nm.notify(4103, builder.build())
        } catch (_: Exception) {}
    }

    private fun emitTcpProgress(
        direction: String,
        state: String,
        currentFileIndex: Int,
        totalFiles: Int,
        currentFileName: String,
        bytesTransferred: Long,
        totalBytes: Long,
        speedMBs: Double,
        errorMessage: String? = null
    ) {
        val payload = hashMapOf<String, Any?>(
            "direction" to direction,
            "state" to state,
            "currentFileIndex" to currentFileIndex,
            "totalFiles" to totalFiles,
            "currentFileName" to currentFileName,
            "bytesTransferred" to bytesTransferred,
            "totalBytes" to totalBytes,
            "speedMBs" to speedMBs,
            "errorMessage" to errorMessage
        )
        runOnUiThread {
            try {
                storageShareChannel?.invokeMethod("onTcpTransferProgress", payload)
            } catch (_: Exception) {}
        }
    }

    private fun startTcpReceiveThread(
        host: String,
        port: Int,
        transferId: String,
        items: List<Map<String, Any?>>,
        totalBytes: Long
    ) {
        activeTcpCancelled.set(false)
        Thread {
            val bufSize = 2 * 1024 * 1024
            val buffer = ByteArray(bufSize)
            var socket: Socket? = null
            var bytesTotal = 0L
            var filesSaved = 0
            val totalFiles = items.size
            val startNs = System.nanoTime()
            var lastUiNs = startNs
            var currentHolder: StreamSinkHolder? = null

            try {
                emitTcpProgress("receive", "transferring", 0, totalFiles, "Connecting fast channel...", 0L, totalBytes, 0.0)
                socket = Socket()
                socket.tcpNoDelay = true
                socket.receiveBufferSize = 4 * 1024 * 1024
                socket.connect(InetSocketAddress(host, port), 5000)
                socket.soTimeout = 60000
                activeTcpSocket = socket

                val out = socket.getOutputStream()
                out.write("RECV $transferId\n".toByteArray(Charsets.UTF_8))
                out.flush()

                val din = DataInputStream(BufferedInputStream(socket.getInputStream(), bufSize))

                while (!activeTcpCancelled.get()) {
                    val fileIdx = din.readInt()
                    if (fileIdx == -1) { // 0xFFFFFFFF end marker
                        break
                    }
                    val fileSize = din.readLong()
                    if (fileIdx < 0 || fileIdx >= totalFiles) {
                        throw IllegalStateException("Invalid file index $fileIdx")
                    }
                    val relPath = (items[fileIdx]["relativePath"] as? String) ?: "download_${System.currentTimeMillis()}"
                    val holder = createMediaStoreFile(relPath, "application/octet-stream")
                    currentHolder = holder
                    val sinkOut = BufferedOutputStream(holder.outputStream, bufSize)

                    var remaining = fileSize
                    while (remaining > 0 && !activeTcpCancelled.get()) {
                        val toRead = if (remaining > bufSize) bufSize else remaining.toInt()
                        val n = din.read(buffer, 0, toRead)
                        if (n <= 0) {
                            throw IllegalStateException("Socket closed with $remaining bytes left in $relPath")
                        }
                        sinkOut.write(buffer, 0, n)
                        remaining -= n
                        bytesTotal += n

                        val nowNs = System.nanoTime()
                        if (nowNs - lastUiNs >= 250_000_000L) {
                            val elapsedSec = (nowNs - startNs) / 1_000_000_000.0
                            val speed = if (elapsedSec > 0) (bytesTotal / (1024.0 * 1024.0)) / elapsedSec else 0.0
                            emitTcpProgress("receive", "transferring", fileIdx + 1, totalFiles, relPath, bytesTotal, totalBytes, speed)
                            lastUiNs = nowNs
                        }
                    }

                    if (activeTcpCancelled.get()) {
                        try {
                            sinkOut.close()
                            if (holder.uri != null) contentResolver.delete(holder.uri, null, null)
                            else if (holder.legacyFile != null && holder.legacyFile.exists()) holder.legacyFile.delete()
                        } catch (_: Exception) {}
                        currentHolder = null
                        break
                    }

                    sinkOut.flush()
                    sinkOut.close()
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && holder.uri != null) {
                        val values = ContentValues().apply {
                            put(MediaStore.MediaColumns.IS_PENDING, 0)
                        }
                        contentResolver.update(holder.uri, values, null, null)
                    } else if (holder.legacyFile != null) {
                        MediaScannerConnection.scanFile(this@MainActivity, arrayOf(holder.legacyFile.absolutePath), null, null)
                    }
                    currentHolder = null
                    filesSaved++
                }

                if (activeTcpCancelled.get()) {
                    emitTcpProgress("receive", "cancelled", filesSaved, totalFiles, "", bytesTotal, totalBytes, 0.0, "Transfer cancelled")
                    return@Thread
                }

                try {
                    out.write("OK\n".toByteArray(Charsets.UTF_8))
                    out.flush()
                } catch (_: Exception) {}

                val elapsedSec = (System.nanoTime() - startNs) / 1_000_000_000.0
                val avgSpeed = if (elapsedSec > 0) (bytesTotal / (1024.0 * 1024.0)) / elapsedSec else 0.0
                emitTcpProgress(
                    "receive",
                    "completed",
                    filesSaved,
                    totalFiles,
                    "Saved $filesSaved file(s) to Downloads/TextCast (${String.format("%.1f", avgSpeed)} MB/s)",
                    bytesTotal,
                    totalBytes,
                    avgSpeed
                )
            } catch (e: Exception) {
                try {
                    currentHolder?.let { h ->
                        h.outputStream.close()
                        if (h.uri != null) contentResolver.delete(h.uri, null, null)
                        else if (h.legacyFile != null && h.legacyFile.exists()) h.legacyFile.delete()
                    }
                } catch (_: Exception) {}
                if (activeTcpCancelled.get()) {
                    emitTcpProgress("receive", "cancelled", filesSaved, totalFiles, "", bytesTotal, totalBytes, 0.0, "Transfer cancelled")
                } else {
                    Log.e("TextCastTCP", "TCP receive failed", e)
                    emitTcpProgress("receive", "failed", filesSaved, totalFiles, "", bytesTotal, totalBytes, 0.0, "Receive failed: ${e.message}")
                }
            } finally {
                activeTcpSocket = null
                try {
                    socket?.close()
                } catch (_: Exception) {}
            }
        }.start()
    }

    private fun startTcpSendThread(
        host: String,
        port: Int,
        transferId: String,
        items: List<Map<String, Any?>>,
        totalBytes: Long
    ) {
        activeTcpCancelled.set(false)
        Thread {
            val bufSize = 2 * 1024 * 1024
            val buffer = ByteArray(bufSize)
            var socket: Socket? = null
            var bytesTotal = 0L
            val totalFiles = items.size
            val startNs = System.nanoTime()
            var lastUiNs = startNs

            try {
                emitTcpProgress("send", "transferring", 0, totalFiles, "Connecting fast channel...", 0L, totalBytes, 0.0)
                socket = Socket()
                socket.tcpNoDelay = true
                socket.sendBufferSize = 4 * 1024 * 1024
                socket.connect(InetSocketAddress(host, port), 5000)
                socket.soTimeout = 60000
                activeTcpSocket = socket

                val rawOut = socket.getOutputStream()
                rawOut.write("SEND $transferId\n".toByteArray(Charsets.UTF_8))
                rawOut.flush()

                val dout = DataOutputStream(BufferedOutputStream(rawOut, bufSize))

                for (i in items.indices) {
                    if (activeTcpCancelled.get()) break
                    val item = items[i]
                    val fileIdx = (item["index"] as? Number)?.toInt() ?: i
                    val relPath = (item["relativePath"] as? String) ?: "file_$i"
                    val declaredSize = (item["size"] as? Number)?.toLong() ?: 0L
                    val sourceUri = item["uri"] as? String
                    val sourcePath = item["path"] as? String

                    var actualSize = declaredSize
                    val inputStream: InputStream = when {
                        !sourcePath.isNullOrEmpty() -> {
                            val f = File(sourcePath)
                            if (f.exists()) actualSize = f.length()
                            FileInputStream(f)
                        }
                        !sourceUri.isNullOrEmpty() -> {
                            val uri = Uri.parse(sourceUri)
                            contentResolver.openInputStream(uri)
                                ?: throw IllegalStateException("Cannot open URI: $sourceUri")
                        }
                        else -> throw IllegalStateException("No source path or URI for $relPath")
                    }

                    inputStream.use { ins ->
                        dout.writeInt(fileIdx)
                        dout.writeLong(actualSize)
                        var remaining = actualSize
                        while (remaining > 0 && !activeTcpCancelled.get()) {
                            val toRead = if (remaining > bufSize) bufSize else remaining.toInt()
                            val n = ins.read(buffer, 0, toRead)
                            if (n <= 0) break
                            dout.write(buffer, 0, n)
                            remaining -= n
                            bytesTotal += n

                            val nowNs = System.nanoTime()
                            if (nowNs - lastUiNs >= 250_000_000L) {
                                val elapsedSec = (nowNs - startNs) / 1_000_000_000.0
                                val speed = if (elapsedSec > 0) (bytesTotal / (1024.0 * 1024.0)) / elapsedSec else 0.0
                                emitTcpProgress("send", "transferring", i + 1, totalFiles, relPath, bytesTotal, totalBytes, speed)
                                lastUiNs = nowNs
                            }
                        }
                    }
                }

                if (activeTcpCancelled.get()) {
                    emitTcpProgress("send", "cancelled", 0, totalFiles, "", bytesTotal, totalBytes, 0.0, "Transfer cancelled")
                    return@Thread
                }

                dout.writeInt(-1) // 0xFFFFFFFF end marker
                dout.flush()

                // Wait briefly for server ACK ("OK\n")
                try {
                    socket.soTimeout = 10000
                    socket.getInputStream().read()
                } catch (_: Exception) {}

                val elapsedSec = (System.nanoTime() - startNs) / 1_000_000_000.0
                val avgSpeed = if (elapsedSec > 0) (bytesTotal / (1024.0 * 1024.0)) / elapsedSec else 0.0
                emitTcpProgress(
                    "send",
                    "completed",
                    totalFiles,
                    totalFiles,
                    "Sent $totalFiles file(s) at ${String.format("%.1f", avgSpeed)} MB/s",
                    bytesTotal,
                    totalBytes,
                    avgSpeed
                )
            } catch (e: Exception) {
                if (activeTcpCancelled.get()) {
                    emitTcpProgress("send", "cancelled", 0, totalFiles, "", bytesTotal, totalBytes, 0.0, "Transfer cancelled")
                } else {
                    Log.e("TextCastTCP", "TCP send failed", e)
                    emitTcpProgress("send", "failed", 0, totalFiles, "", bytesTotal, totalBytes, 0.0, "Send failed: ${e.message}")
                }
            } finally {
                activeTcpSocket = null
                try {
                    socket?.close()
                } catch (_: Exception) {}
            }
        }.start()
    }

    private fun isAccessibilityServiceEnabled(): Boolean {
        val expectedServiceName = "${packageName}/${TextCastAccessibilityService::class.java.canonicalName}"
        val enabledServices = Settings.Secure.getString(
            contentResolver,
            Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
        ) ?: return false

        return enabledServices.contains(expectedServiceName) || enabledServices.contains(TextCastAccessibilityService::class.java.simpleName)
    }
}
