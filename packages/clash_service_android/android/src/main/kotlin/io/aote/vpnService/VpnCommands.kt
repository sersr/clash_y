package io.aote.vpnService

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.ResultReceiver
import android.util.Log
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * The Android side of every command Dart sends to [ClashVpnService].
 *
 * Dart holds no state machine: one command from Dart is one call here, and the
 * whole flow — intent assembly, handing the intent to the service and, for the
 * two commands that answer, waiting for the verdict — happens on this side,
 * synchronously, on the caller's thread.
 *
 * Those calls are made from `package:jni` on a background isolate that never
 * touches Flutter widgets, which keeps the frame pipeline free while a cold TUN
 * start takes its time.
 */
internal object VpnCommands {

    private const val TAG = "ClashVpnCommands"

    /**
     * How long to wait for the service to answer a start request.
     *
     * The service builds the TUN and loads `config.yaml` inside the `:vpn`
     * process, so this has to cover a cold start. Reaching it means the service
     * never answered at all, not that the start was slow.
     */
    private const val SERVICE_TIMEOUT_MS = 20_000L

    private const val RESULT_SUCCESS = "success"
    private const val RESULT_ERROR = "error"

    /** Starts mihomo behind an Android VPN interface. */
    fun start(
        context: Context,
        configDir: String,
        profileName: String,
        controllerSocket: String,
        allowList: Boolean,
        allowedApplications: List<String>,
        disallowedApplications: List<String>,
    ) {
        val intent = serviceIntent(context, VpnServiceContract.ACTION_START).apply {
            putExtra(VpnServiceContract.EXTRA_CONFIG_DIR, requireConfigDir(configDir))
            putProfile(this, profileName, controllerSocket)
            putExtra(VpnServiceContract.EXTRA_ALLOW_LIST, allowList)
            putStringArrayListExtra(
                VpnServiceContract.EXTRA_ALLOWED_APPLICATIONS,
                ArrayList(allowedApplications),
            )
            putStringArrayListExtra(
                VpnServiceContract.EXTRA_DISALLOWED_APPLICATIONS,
                ArrayList(disallowedApplications),
            )
        }
        sendAndWait(context, intent, "start")
    }

    /** Starts mihomo without establishing an Android VPN interface. */
    fun startCore(
        context: Context,
        configDir: String,
        profileName: String,
        controllerSocket: String,
    ) {
        val intent = serviceIntent(context, VpnServiceContract.ACTION_START_CORE).apply {
            putExtra(VpnServiceContract.EXTRA_CONFIG_DIR, requireConfigDir(configDir))
            putProfile(this, profileName, controllerSocket)
        }
        sendAndWait(context, intent, "start the core")
    }

    /**
     * Proxy only: opens inbound ports from config.yaml without establishing a VpnService TUN.
     *
     * Requires no VPN consent or Activity; with ports open, clients point their proxy here themselves.
     */
    fun startProxy(
        context: Context,
        configDir: String,
        profileName: String,
        controllerSocket: String,
    ) {
        val intent = serviceIntent(context, VpnServiceContract.ACTION_START_PROXY).apply {
            putExtra(VpnServiceContract.EXTRA_CONFIG_DIR, requireConfigDir(configDir))
            putProfile(this, profileName, controllerSocket)
        }
        sendAndWait(context, intent, "start the proxy")
    }

    /**
     * Restarts mihomo with the current configuration while preserving whether
     * the VPN interface is active.
     *
     * The service reports its verdict, but callers of this command never waited
     * for it (the reload is followed by a status read anyway), so it is not
     * waited for here either.
     */
    fun reloadConfig(
        context: Context,
        configDir: String,
        profileName: String,
        controllerSocket: String,
    ) {
        val intent = serviceIntent(context, VpnServiceContract.ACTION_RELOAD_CONFIG).apply {
            putExtra(VpnServiceContract.EXTRA_CONFIG_DIR, requireConfigDir(configDir))
            putProfile(this, profileName, controllerSocket)
        }
        send(context, intent)
    }

    /**
     * Updates the notification title and traffic socket of the running service.
     *
     * A no-op when the service is not running; the next start carries the
     * profile instead.
     */
    fun updateProfile(
        context: Context,
        profileName: String,
        controllerSocket: String,
    ) {
        val intent = serviceIntent(context, VpnServiceContract.ACTION_UPDATE_PROFILE).apply {
            putProfile(this, profileName, controllerSocket)
        }
        send(context, intent)
    }

    /** Asks the VPN service to stop and release the TUN device it owns. */
    fun stop(context: Context) {
        send(context, serviceIntent(context, VpnServiceContract.ACTION_STOP))
    }

    /** Disables the VPN interface but leaves the mihomo core and its API running. */
    fun stopVpn(context: Context) {
        send(context, serviceIntent(context, VpnServiceContract.ACTION_STOP_VPN))
    }

    // ---------------------------------------------------------------------
    // Intents and results
    // ---------------------------------------------------------------------

    /** `Intent(context, ClashVpnService::class.java).setAction(action)`. */
    private fun serviceIntent(context: Context, action: String): Intent =
        Intent(context, ClashVpnService::class.java).setAction(action)

    /**
     * Attaches the profile name and controller socket the service needs for its
     * foreground notification.
     *
     * The config and the subscription schedule are owned by the Go core and
     * reach it through the control socket, so nothing else travels in the
     * intent.
     */
    private fun putProfile(intent: Intent, profileName: String, controllerSocket: String) {
        intent.putExtra(VpnServiceContract.EXTRA_PROFILE_NAME, profileName)
        intent.putExtra(VpnServiceContract.EXTRA_CONTROLLER_SOCKET, controllerSocket)
    }

    /** Hands [intent] to the service without waiting for a verdict. */
    private fun send(context: Context, intent: Intent) {
        try {
            context.startService(intent)
        } catch (t: Throwable) {
            Log.e(TAG, "failed to hand an intent to ClashVpnService", t)
            throw FlutterError(
                "startServiceFailed",
                "failed to start ClashVpnService: " + describe(t),
            )
        }
    }

    /**
     * Hands [intent] to the service and waits for the answer it sends back
     * through [VpnServiceContract.EXTRA_RESULT_RECEIVER].
     *
     * `ResultReceiver` is a `Parcelable`: the object is parcelled into the `:vpn`
     * process, and its `send()` binds back to this very instance in the app
     * process, which is what lets one command be a single blocking call instead
     * of a poll loop.
     */
    private fun sendAndWait(context: Context, intent: Intent, command: String) {
        val answered = CountDownLatch(1)
        var verdict: String? = null

        // A `null` handler means `onReceiveResult` runs on the binder thread that
        // delivers the answer, which is all this needs: it fills the verdict and
        // releases the latch, nothing touches the UI.
        val receiver = object : ResultReceiver(null) {
            override fun onReceiveResult(resultCode: Int, resultData: Bundle?) {
                val success = resultData?.getBoolean(RESULT_SUCCESS, resultCode == 0)
                    ?: (resultCode == 0)
                val error = resultData?.getString(RESULT_ERROR)
                verdict = if (success) {
                    null
                } else {
                    error?.takeIf { it.isNotEmpty() }
                        ?: "the service refused without giving a reason"
                }
                answered.countDown()
            }
        }
        intent.putExtra(VpnServiceContract.EXTRA_RESULT_RECEIVER, receiver)

        try {
            context.startService(intent)
        } catch (t: Throwable) {
            Log.e(TAG, "failed to hand an intent to ClashVpnService", t)
            throw FlutterError(
                "startServiceFailed",
                "failed to start ClashVpnService: " + describe(t),
            )
        }

        Log.i(TAG, "asked ClashVpnService to $command, waiting for its verdict")
        val finished = try {
            answered.await(SERVICE_TIMEOUT_MS, TimeUnit.MILLISECONDS)
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
            throw FlutterError(
                "resultInterrupted",
                "interrupted while waiting for ClashVpnService to $command",
            )
        }

        if (!finished) {
            Log.w(
                TAG,
                "ClashVpnService did not answer the \"$command\" request in " +
                    "${SERVICE_TIMEOUT_MS / 1000}s",
            )
            throw FlutterError(
                "resultTimeout",
                "ClashVpnService did not answer the \"$command\" request within " +
                    "${SERVICE_TIMEOUT_MS / 1000}s",
            )
        }

        val reason = verdict
        if (reason != null) {
            Log.w(TAG, "ClashVpnService refused the \"$command\" request: $reason")
            throw FlutterError("refused", reason)
        }
        Log.i(TAG, "ClashVpnService finished the \"$command\" request")
    }

    // ---------------------------------------------------------------------
    // Small helpers
    // ---------------------------------------------------------------------

    private fun requireConfigDir(configDir: String): String {
        val directory = configDir.trim()
        if (directory.isEmpty()) {
            throw FlutterError("configDirEmpty", "the configuration directory is empty")
        }
        return directory
    }

    private fun describe(t: Throwable): String =
        t.message?.takeIf { it.isNotEmpty() } ?: t.javaClass.simpleName
}
