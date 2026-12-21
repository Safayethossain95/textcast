package com.textcast.mobile_app

import android.app.Activity
import android.content.ClipboardManager
import android.content.Context
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Gravity
import android.view.WindowManager
import android.widget.Toast
import org.json.JSONObject
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import kotlin.concurrent.thread

class TransparentSyncActivity : Activity() {

    private val tag = "TransparentSync"
    private val handler = Handler(Looper.getMainLooper())
    private var hasHandled = false

    private val safetyFinishRunnable = Runnable {
        if (!hasHandled) {
            hasHandled = true
            readClipboardAndFinish()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        overridePendingTransition(0, 0)
        super.onCreate(savedInstanceState)

        // Shrink window to a 1x1 pixel at top-left so it never blocks touches
        // across the screen while still being able to receive brief window focus
        // (required by Android 10+ to read ClipboardManager.primaryClip).
        window?.let { w ->
            val lp = w.attributes
            lp.width = 1
            lp.height = 1
            lp.gravity = Gravity.TOP or Gravity.START
            lp.flags = (lp.flags or WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL) and
                WindowManager.LayoutParams.FLAG_DIM_BEHIND.inv()
            w.attributes = lp
        }

        // Guarantee this activity can never linger on screen
        handler.postDelayed(safetyFinishRunnable, 500L)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus && !hasHandled) {
            hasHandled = true
            handler.removeCallbacks(safetyFinishRunnable)
            // Small delay on main thread ensures ClipboardManager sees focus granted
            handler.post { readClipboardAndFinish() }
        }
    }

    private fun readClipboardAndFinish() {
        try {
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            val clip = cm?.primaryClip
            if (clip != null && clip.itemCount > 0) {
                val item = clip.getItemAt(0)
                val text = (item?.coerceToText(this)?.toString() ?: "").trim()
                if (text.isNotEmpty() && text != TextCastAccessibilityService.lastSyncedText) {
                    TextCastAccessibilityService.lastSyncedText = text
                    sendTextToPc(text)
                }
            }
        } catch (e: Exception) {
            Log.e(tag, "Error reading clip in transparent activity: ${e.message}")
        } finally {
            finish()
            overridePendingTransition(0, 0)
        }
    }

    private fun sendTextToPc(text: String) {
        val prefs = getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        val pcIp = prefs.getString("flutter.pc_server_ip", null)?.trim()
        if (pcIp.isNullOrEmpty()) {
            Log.w(tag, "PC IP not found in SharedPreferences")
            return
        }

        thread {
            try {
                val payload = JSONObject().apply {
                    put("cmd", "CLIPBOARD")
                    put("text", text)
                }.toString()

                val bytes = payload.toByteArray(Charsets.UTF_8)
                val address = InetAddress.getByName(pcIp)
                DatagramSocket().use { socket ->
                    val packet = DatagramPacket(bytes, bytes.size, address, 8766)
                    socket.send(packet)
                }
                Log.i(tag, "Synced clipboard via trampoline to $pcIp:8766")
            } catch (e: Exception) {
                Log.e(tag, "UDP send error: ${e.message}")
            }
        }

        val preview = if (text.length > 30) text.substring(0, 27) + "..." else text
        Toast.makeText(applicationContext, "Synced to PC: \"$preview\"", Toast.LENGTH_SHORT).show()
    }

    override fun onDestroy() {
        handler.removeCallbacks(safetyFinishRunnable)
        super.onDestroy()
    }
}
