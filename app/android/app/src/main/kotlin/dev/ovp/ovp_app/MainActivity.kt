package dev.ovp.ovp_app

import android.annotation.SuppressLint
import android.app.AlertDialog
import android.app.UiModeManager
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.net.Uri
import android.webkit.CookieManager
import android.webkit.WebView
import android.webkit.WebViewClient
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val PLATFORM_CHANNEL = "dev.ovp/platform_adapter"
        private val ALLOWED_SCHEMES = setOf("http", "https", "magnet", "ed2k", "rtsp", "rtmp")
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PLATFORM_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isTvDevice" -> {
                        val uiModeManager = getSystemService(Context.UI_MODE_SERVICE) as? UiModeManager
                        val isTvMode = uiModeManager?.currentModeType == Configuration.UI_MODE_TYPE_TELEVISION
                        val hasLeanback = packageManager.hasSystemFeature(PackageManager.FEATURE_LEANBACK)
                        result.success(isTvMode || hasLeanback)
                    }
                    "openExternalUrl" -> handleOpenExternalUrl(call.argument<String>("url"), result)
                    "openIsolatedWebLogin" -> handleIsolatedWebLogin(
                        url = call.argument<String>("url"),
                        title = call.argument<String>("title"),
                        urlPrefix = call.argument<String>("urlPrefix"),
                        cookieNames = call.argument<List<String>>("cookieNames") ?: emptyList(),
                        result = result,
                    )
                    else -> result.notImplemented()
                }
            }
    }

    private fun handleOpenExternalUrl(rawUrlArg: String?, result: MethodChannel.Result) {
        val rawUrl = rawUrlArg?.trim().orEmpty()
        val uri = try {
            Uri.parse(rawUrl)
        } catch (_: Exception) {
            null
        }
        val scheme = uri?.scheme?.lowercase().orEmpty()
        if (uri == null || scheme !in ALLOWED_SCHEMES) {
            result.error("INVALID_SCHEME", "Disallowed URL scheme: $scheme", null)
            return
        }
        try {
            val intent = Intent(Intent.ACTION_VIEW, uri).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            result.success(true)
        } catch (_: ActivityNotFoundException) {
            result.success(false)
        } catch (_: Exception) {
            result.success(false)
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun handleIsolatedWebLogin(
        url: String?,
        title: String?,
        urlPrefix: String?,
        cookieNames: List<String>,
        result: MethodChannel.Result,
    ) {
        val target = url?.trim().orEmpty()
        if (!target.startsWith("https://", ignoreCase = true)) {
            result.error("INVALID_URL", "Web login requires an HTTPS URL", null)
            return
        }

        runOnUiThread {
            var replied = false
            val cookieManager = CookieManager.getInstance()
            cookieManager.removeSessionCookies(null)
            cookieManager.setAcceptCookie(true)

            val webView = WebView(this)
            webView.settings.javaScriptEnabled = true
            webView.settings.domStorageEnabled = true
            cookieManager.setAcceptThirdPartyCookies(webView, false)

            var dialog: AlertDialog? = null

            fun finishOnce(payload: Map<String, Any>?) {
                if (replied) return
                replied = true
                dialog?.dismiss()
                webView.stopLoading()
                webView.destroy()
                result.success(payload)
            }

            fun collectCookiesFor(currentUrl: String): List<Map<String, Any>> {
                val host = Uri.parse(currentUrl).host?.lowercase().orEmpty()
                val raw = cookieManager.getCookie(currentUrl).orEmpty()
                if (raw.isBlank() || host.isBlank()) return emptyList()
                val out = mutableListOf<Map<String, Any>>()
                for (pair in raw.split(';')) {
                    val idx = pair.indexOf('=')
                    if (idx <= 0) continue
                    val name = pair.substring(0, idx).trim()
                    val value = pair.substring(idx + 1).trim()
                    if (name.isEmpty()) continue
                    out.add(
                        mapOf(
                            "name" to name,
                            "value" to value,
                            "domain" to host,
                            "path" to "/",
                            "hostOnly" to true,
                            "secure" to true,
                            "httpOnly" to false,
                        ),
                    )
                }
                return out
            }

            webView.webViewClient = object : WebViewClient() {
                override fun onPageFinished(view: WebView?, finishedUrl: String?) {
                    val cur = finishedUrl ?: return
                    if (!cur.startsWith("https://", ignoreCase = true)) return
                    val prefixOk = urlPrefix.isNullOrBlank() || cur.startsWith(urlPrefix)
                    if (!prefixOk || cookieNames.isEmpty()) return
                    val cookies = collectCookiesFor(cur)
                    val presentNames = cookies.map { it["name"].toString() }.toSet()
                    if (cookieNames.all { it in presentNames }) {
                        finishOnce(mapOf("finalUrl" to cur, "cookies" to cookies))
                    }
                }
            }

            dialog = AlertDialog.Builder(this)
                .setTitle(title?.takeIf { it.isNotBlank() } ?: "网页登录")
                .setView(webView)
                .setPositiveButton("完成登录") { _, _ ->
                    val finalUrl = webView.url?.takeIf { it.startsWith("https://", true) } ?: target
                    val cookies = collectCookiesFor(finalUrl)
                    finishOnce(mapOf("finalUrl" to finalUrl, "cookies" to cookies))
                }
                .setNegativeButton("取消") { _, _ -> finishOnce(null) }
                .setOnCancelListener { finishOnce(null) }
                .create()

            dialog.show()
            webView.loadUrl(target)
        }
    }
}
