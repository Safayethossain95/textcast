package com.textcast.mobile_app

import android.accessibilityservice.AccessibilityService
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.PixelFormat
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.widget.Toast
import org.json.JSONObject
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import kotlin.concurrent.thread

class TextCastAccessibilityService : AccessibilityService(), ClipboardManager.OnPrimaryClipChangedListener {

    private val tag = "TextCastService"
    private var clipboardManager: ClipboardManager? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private var lastTriggerTimeMs: Long = 0L
    private var lastSelectionToolbarMs: Long = 0L
    private var overlayInFlight = false
    private var activeOverlayView: View? = null
    private var pendingRetryRunnable: Runnable? = null

    private fun isFacebookPackage(pkg: String): Boolean {
        return pkg == "com.facebook.katana" ||
            pkg == "com.facebook.lite" ||
            pkg == "com.facebook.orca"
    }

    private fun isCopiedSignal(text: String): Boolean {
        if (text.contains("pasted from your clipboard") || text.contains("textcast pasted")) {
            return false
        }
        return text.contains("copied") ||
            text.contains("clipboard") ||
            text.contains("link copied") ||
            text.contains("text copied") ||
            text.contains("কপি")
    }

    private fun scheduleFacebookRetry(delayMs: Long = 750L) {
        pendingRetryRunnable?.let { mainHandler.removeCallbacks(it) }
        val r = Runnable {
            pendingRetryRunnable = null
            triggerClipboardRead(isRetry = true)
        }
        pendingRetryRunnable = r
        mainHandler.postDelayed(r, delayMs)
    }

    companion object {
        @Volatile
        var lastSyncedText: String = ""
        private const val MIN_SYNC_INTERVAL_MS = 700L
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        clipboardManager = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        clipboardManager?.addPrimaryClipChangedListener(this)
        Log.i(tag, "TextCast Accessibility Service connected")
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return

        val pkg = event.packageName?.toString() ?: ""
        // Ignore events from our own app to prevent feedback loops
        if (pkg == packageName) return

        val cls = event.className?.toString()?.lowercase() ?: ""
        val eventText = buildString {
            event.text?.forEach { append(it).append(' ') }
            event.contentDescription?.let { append(it) }
        }.lowercase()

        when (event.eventType) {
            AccessibilityEvent.TYPE_WINDOWS_CHANGED -> {
                val wc = event.windowChanges
                val isRelevantChange = (wc and AccessibilityEvent.WINDOWS_CHANGE_ADDED) != 0 ||
                    (wc and AccessibilityEvent.WINDOWS_CHANGE_TITLE) != 0
                if (isRelevantChange && hasClipboardOverlayWindow()) {
                    Log.i(tag, "SystemUI ClipboardOverlay window detected")
                    mainHandler.postDelayed({ triggerClipboardRead() }, 120L)
                }
            }
            AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED -> {
                // Track when a text-selection toolbar (Copy / Select all) opens (e.g. Chrome/WebView)
                if (eventText.contains("copy") && eventText.contains("select all")) {
                    lastSelectionToolbarMs = System.currentTimeMillis()
                    Log.i(tag, "Selection toolbar opened in $pkg")
                }

                // Android 13-15 shows SystemUI's ClipboardOverlay (FrameLayout) whenever
                // ANY app copies text — even apps like Google Messages or Chrome that show
                // no toast and emit no "copy" button click event.
                val isSysUiOverlay = pkg == "com.android.systemui" && cls == "android.widget.framelayout"
                val recentlyOpenedSelection = (System.currentTimeMillis() - lastSelectionToolbarMs) in 0..10_000L
                val isNonClipboardSysUi = eventText.contains("lock screen") ||
                    eventText.contains("notification") ||
                    eventText.contains("quick settings") ||
                    eventText.contains("volume") ||
                    eventText.contains("navigation") ||
                    eventText.contains("status bar") ||
                    eventText.contains("keyguard") ||
                    eventText.contains("power") ||
                    eventText.contains("screenshot") ||
                    eventText.contains("bouncer") ||
                    eventText.contains("app list") ||
                    eventText.contains("recent")
                val looksLikeUrlPreview = eventText.contains("http://") ||
                    eventText.contains("https://") ||
                    eventText.contains("www.") ||
                    eventText.contains(".com/") ||
                    eventText.contains("fb.watch")
                val isClipboardOverlayEvent = pkg == "com.android.systemui" && (
                    cls.contains("clipboard") ||
                        eventText.contains("copied") ||
                        eventText.contains("clipboard") ||
                        eventText.contains("কপি") ||
                        eventText.contains("ticking") ||
                        (isSysUiOverlay && recentlyOpenedSelection) ||
                        (isSysUiOverlay && !isNonClipboardSysUi && eventText.isBlank()) ||
                        (isSysUiOverlay && !isNonClipboardSysUi && looksLikeUrlPreview) ||
                        (isSysUiOverlay && !isNonClipboardSysUi && hasClipboardOverlayWindow())
                    )
                if (pkg == "com.android.systemui" && isSysUiOverlay && !isNonClipboardSysUi) {
                    Log.i(tag, "SysUI FrameLayout: matched=$isClipboardOverlayEvent text='$eventText'")
                }
                if (isClipboardOverlayEvent) {
                    lastSelectionToolbarMs = 0L
                    Log.i(tag, "SystemUI clipboard overlay detected: cls=$cls text=$eventText")
                    mainHandler.postDelayed({ triggerClipboardRead() }, 120L)
                } else if (isCopiedSignal(eventText)) {
                    // Additive: catch in-app copy snackbars/banners (e.g. Facebook "Link copied" / "Copied to clipboard")
                    Log.i(tag, "In-app copy state detected: pkg=$pkg cls=$cls text=$eventText")
                    mainHandler.postDelayed({ triggerClipboardRead() }, 200L)
                    if (isFacebookPackage(pkg)) {
                        scheduleFacebookRetry(800L)
                    }
                }
            }
            AccessibilityEvent.TYPE_VIEW_CLICKED -> {
                if (isFacebookPackage(pkg)) {
                    Log.i(tag, "FB click: cls=$cls text='$eventText'")
                }
                if (eventText.contains("copy") ||
                    eventText.contains("copied") ||
                    eventText.contains("clipboard") ||
                    eventText.contains("cut") ||
                    eventText.contains("কপি") ||
                    eventText.contains("কাট")
                ) {
                    Log.i(tag, "Copy click detected: pkg=$pkg text=$eventText")
                    mainHandler.postDelayed({ triggerClipboardRead() }, 200L)
                    // Facebook (Litho/React Native) often writes to clipboard asynchronously after click
                    if (isFacebookPackage(pkg)) {
                        scheduleFacebookRetry(850L)
                    }
                }
            }
            AccessibilityEvent.TYPE_ANNOUNCEMENT -> {
                // Facebook and other custom-UI apps announce "Copied to clipboard" / "Link copied"
                // via announceForAccessibility(), which fires TYPE_ANNOUNCEMENT instead of a toast.
                if (isCopiedSignal(eventText) || eventText.contains("copy")) {
                    Log.i(tag, "Copy announcement detected: pkg=$pkg text=$eventText")
                    mainHandler.postDelayed({ triggerClipboardRead() }, 180L)
                    if (isFacebookPackage(pkg)) {
                        scheduleFacebookRetry(850L)
                    }
                }
            }
            AccessibilityEvent.TYPE_NOTIFICATION_STATE_CHANGED -> {
                // Ignore Android's own "TextCast pasted from your clipboard" notice
                if (eventText.contains("pasted from your clipboard") || eventText.contains("textcast pasted")) {
                    return
                }
                if (eventText.contains("copied") ||
                    eventText.contains("clipboard") ||
                    eventText.contains("কপি")
                ) {
                    Log.i(tag, "Copy notification detected: pkg=$pkg text=$eventText")
                    mainHandler.postDelayed({ triggerClipboardRead() }, 150L)
                    if (isFacebookPackage(pkg)) {
                        scheduleFacebookRetry(850L)
                    }
                }
            }
        }
    }

    private fun hasClipboardOverlayWindow(): Boolean {
        return try {
            windows?.any { win ->
                val title = win.title?.toString()?.lowercase() ?: ""
                title.contains("clipboard")
            } ?: false
        } catch (_: Exception) {
            false
        }
    }

    override fun onInterrupt() {
        Log.w(tag, "TextCast Accessibility Service interrupted")
        removeActiveOverlay()
    }

    override fun onPrimaryClipChanged() {
        mainHandler.post { triggerClipboardRead() }
    }

    private fun triggerClipboardRead(isRetry: Boolean = false) {
        val now = System.currentTimeMillis()
        if ((!isRetry && now - lastTriggerTimeMs < MIN_SYNC_INTERVAL_MS) || overlayInFlight) {
            return
        }
        lastTriggerTimeMs = now

        // 1. Try direct clipboard read first (works on Android 9 and below or when focused)
        val direct = tryReadDirectClipboard()
        if (direct.isNotEmpty()) {
            handleReadText(direct)
            return
        }

        // 2. Android 10+: use a 1x1 invisible, NOT_TOUCHABLE accessibility overlay
        //    and wait briefly for WindowManager to grant focus before reading primaryClip.
        readClipboardViaInvisibleOverlay()
    }

    private fun tryReadDirectClipboard(): String {
        return try {
            val clip = clipboardManager?.primaryClip
            if (clip != null && clip.itemCount > 0) {
                (clip.getItemAt(0)?.coerceToText(this)?.toString() ?: "").trim()
            } else ""
        } catch (_: Exception) {
            ""
        }
    }

    private fun readClipboardViaInvisibleOverlay() {
        val wm = getSystemService(Context.WINDOW_SERVICE) as? WindowManager
        if (wm == null) {
            launchTrampolineFallback()
            return
        }

        overlayInFlight = true
        val view = View(this)
        val params = WindowManager.LayoutParams(
            1, 1,
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            // FLAG_NOT_TOUCHABLE ensures this 1x1 window NEVER intercepts or blocks touch input.
            // Intentionally omitting FLAG_NOT_FOCUSABLE allows Android 10+ to grant clipboard read access.
            WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSPARENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = 0
            y = 0
        }

        try {
            wm.addView(view, params)
            activeOverlayView = view
        } catch (e: Exception) {
            Log.e(tag, "Failed to add accessibility overlay: ${e.message}")
            overlayInFlight = false
            activeOverlayView = null
            launchTrampolineFallback()
            return
        }

        // Wait 90ms for WindowManager to grant focus, then read clipboard.
        mainHandler.postDelayed({
            val firstTry = tryReadDirectClipboard()
            if (firstTry.isNotEmpty()) {
                Log.i(tag, "Overlay read succeeded (first try)")
                removeActiveOverlay()
                handleReadText(firstTry)
                return@postDelayed
            }

            // Retry once more after another 120ms for slower OEM ROMs
            mainHandler.postDelayed({
                val secondTry = tryReadDirectClipboard()
                removeActiveOverlay()
                if (secondTry.isNotEmpty()) {
                    Log.i(tag, "Overlay read succeeded (retry)")
                    handleReadText(secondTry)
                } else {
                    Log.w(tag, "Overlay read returned empty; launching trampoline fallback")
                    launchTrampolineFallback()
                }
            }, 120L)
        }, 90L)
    }

    private fun removeActiveOverlay() {
        val view = activeOverlayView
        activeOverlayView = null
        overlayInFlight = false
        if (view != null) {
            try {
                val wm = getSystemService(Context.WINDOW_SERVICE) as? WindowManager
                wm?.removeView(view)
            } catch (_: Exception) {}
        }
    }

    private fun launchTrampolineFallback() {
        try {
            val intent = Intent(this, TransparentSyncActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                addFlags(Intent.FLAG_ACTIVITY_NO_ANIMATION)
                addFlags(Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS)
                addFlags(Intent.FLAG_ACTIVITY_NO_HISTORY)
            }
            startActivity(intent)
        } catch (e: Exception) {
            Log.e(tag, "Failed to start TransparentSyncActivity: ${e.message}")
        }
    }

    private fun handleReadText(text: String) {
        if (text.isNotEmpty() && text != lastSyncedText) {
            lastSyncedText = text
            sendTextToPc(text)
        }
    }

    private fun sendTextToPc(text: String) {
        val prefs = getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        val pcIp = prefs.getString("flutter.pc_server_ip", null)?.trim()

        if (pcIp.isNullOrEmpty()) {
            Log.w(tag, "PC IP address not found in preferences")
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

                mainHandler.post {
                    val preview = if (text.length > 30) text.substring(0, 27) + "..." else text
                    Toast.makeText(applicationContext, "Synced to PC: \"$preview\"", Toast.LENGTH_SHORT).show()
                }
                Log.i(tag, "Successfully sent clipboard to PC ($pcIp:8766)")
            } catch (e: Exception) {
                Log.e(tag, "Error sending UDP packet to PC: ${e.message}")
            }
        }
    }

    override fun onDestroy() {
        pendingRetryRunnable = null
        mainHandler.removeCallbacksAndMessages(null)
        removeActiveOverlay()
        clipboardManager?.removePrimaryClipChangedListener(this)
        super.onDestroy()
    }
}
