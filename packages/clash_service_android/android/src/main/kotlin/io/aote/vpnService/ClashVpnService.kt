package io.aote.vpnService

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.net.VpnService
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.ResultReceiver
import android.util.Log
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * Android-only VpnService.
 *
 * Runs in its own `:vpn` process (see the plugin manifest): the TUN, mihomo
 * and this service survive the Flutter main process being killed when the
 * user swipes the app away.
 *
 * Runtime state is only the live TUN descriptors owned by this service
 * instance. The last requested on/off switch and the configDir are
 * persisted in SharedPreferences so a sticky restart (intent == null, e.g.
 * after the process is killed) can restore the configuration — and refuse
 * to come back up when the user left the VPN off. The prefs file is touched
 * only from this process, so no multi-process modes are needed.
 *
 * Automatic restarts (sticky restart after a kill, onTaskRemoved
 * self-restart) also go through a restart-storm guard: if they arrive
 * within [STORM_WINDOW_MS] of the previous actual core start, the full
 * start is delayed with an exponential backoff so a kill loop cannot pin
 * the CPU with back-to-back config loads.
 */
class ClashVpnService : VpnService() {

    companion object {
        private const val TAG = "ClashVpnService"
        private const val CHANNEL_ID = "clash_vpn_service"
        private const val NOTIFICATION_ID = 0x434C4153 // "CLAS"

        private const val DEFAULT_CONFIG_DIR = "clashy/clash_config"

        private const val PREFS_NAME = "clash_vpn_state"
        private const val KEY_ENABLED = "enabled"
        // 'Proxy running' is independent of the VPN toggle: in proxy-only mode enabled=false, but as long as the proxy is on
        // it must be able to come back after being killed by the system, so it is recorded separately.
        private const val KEY_PROXY_ENABLED = "proxyEnabled"
        private const val KEY_CONFIG_DIR = "configDir"
        private const val KEY_ALLOW_LIST = "allowList"
        private const val KEY_ALLOWED_APPS = "allowedApplications"
        private const val KEY_DISALLOWED_APPS = "disallowedApplications"

        private const val KEY_PROFILE_NAME = "profileName"
        private const val KEY_CONTROLLER_SOCKET = "controllerSocket"
        private const val KEY_UPDATE_TIME = "updateTime"

        /** Time of the last real `startCore` call (`System.currentTimeMillis()`). */
        private const val KEY_LAST_START_AT = "lastStartAt"

        /** Count of rapid consecutive automatic restarts (storm level). */
        private const val KEY_STORM_LEVEL = "stormLevel"

        /**
         * Restart storm detection window and backoff parameters.
         *
         * An automatic restart less than [STORM_WINDOW_MS] after the last real start counts as a storm:
         * the 1st is still immediate, later ones delay the full start by `BACKOFF_BASE_MS * 2^(level-2)`,
         * capped at [BACKOFF_MAX_MS]. Once the start interval exceeds the window the storm has ended
         * and the counter resets to zero.
         */
        private const val STORM_WINDOW_MS = 30_000L
        private const val BACKOFF_BASE_MS = 5_000L
        private const val BACKOFF_MAX_MS = 60_000L
        private const val MAX_STORM_LEVEL = 16

        private const val TUN_ADDRESS = "172.19.0.1"
        private const val TUN_ADDRESS_PREFIX = 30
        private const val TUN_DNS = "172.19.0.2"
        private const val TUN_IPV6_ADDRESS = "fdfe:dcba:9876::1"
        private const val TUN_IPV6_ADDRESS_PREFIX = 126
        private const val TUN_IPV6_DNS = "fdfe:dcba:9876::2"
        private const val TUN_MTU = 9000

        /**
         * Self-recovery entry point after boot / app update.
         *
         * A system reboot clears both the process and the sticky flag; only a broadcast can bring the service back.
         * Criteria match sticky restart: restore if the proxy was on (TUN or proxy-only).
         * Non-directBootAware apps only receive BOOT_COMPLETED after the user unlocks,
         * so reading prefs from encrypted storage here is safe.
         */
        fun resumeAfterBoot(context: Context) {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val vpnEnabled = prefs.getBoolean(KEY_ENABLED, false)
            val proxyEnabled = prefs.getBoolean(KEY_PROXY_ENABLED, false)
            if (!vpnEnabled && !proxyEnabled) {
                Log.i(TAG, "boot resume skipped: the proxy was off")
                return
            }

            // The boot broadcast often arrives before the network is ready: starting the core now makes
            // DNS/subscription/geo network requests hang while connecting (Go side has no default timeout), wedging startup.
            // So wait until the system reports a validated network before starting the service.
            val launched = AtomicBoolean(false)
            val launch = Runnable {
                if (launched.compareAndSet(false, true)) {
                    startServiceFromBoot(context, vpnEnabled)
                }
            }
            val manager = context.getSystemService(ConnectivityManager::class.java)
            if (manager == null) {
                launch.run()
                return
            }
            val capabilities = try {
                manager.getNetworkCapabilities(manager.activeNetwork)
            } catch (t: Throwable) {
                null
            }
            // Note: wait even when network is null: early at boot activeNetwork is still null, and starting immediately
            // means no wait at all, so the core still hangs on the first network request.
            if (capabilities != null &&
                capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            ) {
                launch.run()
                return
            }

            val handler = Handler(Looper.getMainLooper())
            val timeout = Runnable { launch.run() }
            val callback = object : ConnectivityManager.NetworkCallback() {
                override fun onCapabilitiesChanged(
                    network: Network,
                    networkCapabilities: NetworkCapabilities,
                ) {
                    if (networkCapabilities.hasCapability(
                            NetworkCapabilities.NET_CAPABILITY_VALIDATED,
                        )
                    ) {
                        done()
                    }
                }

                override fun onAvailable(network: Network) {
                    // Some ROMs only report capabilities here; check once more
                    val caps = manager.getNetworkCapabilities(network) ?: return
                    if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) {
                        done()
                    }
                }

                private fun done() {
                    handler.removeCallbacks(timeout)
                    try {
                        manager.unregisterNetworkCallback(this)
                    } catch (t: Throwable) {
                        // Already unregistered; ignore
                    }
                    handler.post(launch)
                }
            }
            try {
                manager.registerDefaultNetworkCallback(callback)
                // Fallback: start anyway after 90 seconds; better than never starting after boot
                handler.postDelayed(timeout, 90_000L)
                Log.i(TAG, "boot resume waiting for a validated network (hasCapabilities=" +
                    (capabilities != null) + ")")
            } catch (t: Throwable) {
                Log.w(TAG, "failed to observe the network after boot", t)
                launch.run()
            }
        }

        private fun startServiceFromBoot(context: Context, vpnEnabled: Boolean) {
            val intent = Intent(context, ClashVpnService::class.java).apply {
                action = if (vpnEnabled) {
                    VpnServiceContract.ACTION_START
                } else {
                    VpnServiceContract.ACTION_START_PROXY
                }
                putExtra(VpnServiceContract.EXTRA_RESUME_ONLY, true)
            }
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
                Log.i(TAG, "boot resume: vpn=$vpnEnabled")
            } catch (t: Throwable) {
                Log.w(TAG, "failed to resume the proxy after boot", t)
            }
        }
    }

    private val executor = Executors.newSingleThreadExecutor()
    private val protectCallCount = AtomicInteger(0)

    /** Main-thread scheduler used for backoff (`onStartCommand`/`onDestroy` run on the main thread). */
    private val mainHandler = Handler(Looper.getMainLooper())

    /** Queued auto-recovery task waiting for its backoff to expire; at most one at a time. */
    private var pendingAutoStart: Runnable? = null

    @Volatile
    private var profileName = ""

    @Volatile
    private var controllerSocketPath = ""

    @Volatile
    private var uploadRate = 0L

    @Volatile
    private var downloadRate = 0L

    @Volatile
    private var trafficListener: ClashCore.TrafficListener? = null

    private var lastNotificationTitle: String? = null
    private var lastNotificationText: String? = null
    private var notificationTimestamp = 0L
    private var foregroundStarted = false

    private val prefs by lazy { getSharedPreferences(PREFS_NAME, MODE_PRIVATE) }

    private var tunDescriptor: ParcelFileDescriptor? = null

    @Volatile
    private var nativeTunFd = -1

    /** Native mihomo runtime is stopped at most once per successful start. */
    @Volatile
    private var coreStarted = false

    /**
     * Whether inbound ports are listening. Also true while TUN is running; in proxy-only mode TUN is null/off
     * while ports are open, used to choose the right rebuild path in reloadConfig.
     */
    @Volatile
    private var proxyStarted = false

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
        // Release does not need to mirror core logs to logcat: it is synchronous IPC and slows startup when verbose.
        val debuggable =
            (applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
        ClashCore().setCoreLogEnabled(debuggable)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val receiver = intent?.getResultReceiver()
        // After startForegroundService, startForeground must be called within 5 seconds, otherwise the system kills
        // the process with ForegroundServiceDidNotStartInTimeException (hit during boot self-recovery).
        // The real start is async, so attach the foreground notification synchronously here first; repeated calls later are harmless.
        if (intent?.action == VpnServiceContract.ACTION_START ||
            intent?.action == VpnServiceContract.ACTION_START_PROXY
        ) {
            try {
                startForegroundCompat()
            } catch (t: Throwable) {
                Log.w(TAG, "failed to start foreground early", t)
            }
        }
        return when (intent?.action) {
            VpnServiceContract.ACTION_START, null -> {
                // intent == null: system sticky restart (auto-start after the process is killed).
                // Restore whenever the proxy is on: with TUN rebuild the VPN, with proxy-only rebuild the ports.
                if (intent == null) {
                    if (!isVpnEnabled() && !isProxyEnabled()) {
                        Log.i(TAG, "sticky restart with the persisted switch off, not starting")
                        stopForegroundCompat()
                        stopSelf()
                        return START_NOT_STICKY
                    }
                    if (!isVpnEnabled()) {
                        Log.i(TAG, "sticky restart with the proxy on, restoring the proxy only")
                        handleStartProxy(null)
                        return START_STICKY
                    }
                }
                handleStart(intent)
                START_STICKY
            }

            VpnServiceContract.ACTION_START_CORE -> {
                handleStartCore(intent)
                START_STICKY
            }

            VpnServiceContract.ACTION_START_PROXY -> {
                handleStartProxy(intent)
                START_STICKY
            }

            VpnServiceContract.ACTION_RELOAD_CONFIG -> {
                handleReloadConfig(intent)
                START_STICKY
            }

            VpnServiceContract.ACTION_STOP -> {
                handleStop(intent)
                START_NOT_STICKY
            }

            VpnServiceContract.ACTION_STOP_VPN -> {
                handleStopVpn(intent)
                START_STICKY
            }

            VpnServiceContract.ACTION_UPDATE_PROFILE -> {
                handleUpdateProfile(intent)
                START_STICKY
            }

            else -> {
                sendResult(receiver, false, "Unknown VpnService action")
                stopSelf()
                START_NOT_STICKY
            }
        }
    }

    override fun onRevoke() {
        Log.i(TAG, "VPN permission revoked")
        // Authorization revoked: turn off the persisted switch in sync so a sticky restart does not start it again
        cancelPendingWork()
        setEnabled(false)
        setProxyEnabled(false)
        executor.execute {
            cleanup()
            stopForegroundCompat()
            stopSelf()
        }
        super.onRevoke()
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // OEM ROMs (MIUI/EMUI/ColorOS, etc.) kill both the foreground service and the process when the user swipes
        // the app away, and cancel START_STICKY's system restart. Explicitly restart ourselves here
        // (relying on the user-granted autostart permission) so the service survives being swiped away:
        // - Process actually killed: the restart request is delivered by the system to a new instance, which recovers from persisted state;
        // - Process alive (stock ROMs): the resumeOnly flag makes the new command skip rebuilding TUN.
        // Do not resurrect when the persisted switch is off; swiping away means quitting completely.
        if (isVpnEnabled() || isProxyEnabled()) {
            Log.i(TAG, "task removed while the proxy is on, restarting self")
            try {
                val restart = Intent(applicationContext, ClashVpnService::class.java).apply {
                    action = if (isVpnEnabled()) {
                        VpnServiceContract.ACTION_START
                    } else {
                        VpnServiceContract.ACTION_START_PROXY
                    }
                    putExtra(VpnServiceContract.EXTRA_RESUME_ONLY, true)
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    startForegroundService(restart)
                } else {
                    startService(restart)
                }
            } catch (t: Throwable) {
                Log.w(TAG, "failed to restart after task removed", t)
            }
        } else {
            Log.i(TAG, "task removed with the persisted switch off, letting the service die")
        }
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        Log.i(TAG, "onDestroy")
        // Cancel the backoff task first: the executor is shut down with shutdownNow afterwards, and a late task would throw
        // RejectedExecutionException and crash the main thread
        cancelPendingWork()
        cleanup()
        executor.shutdownNow()
        super.onDestroy()
    }

    /**
     * When the app switches to another Profile, only update scheduling info without interrupting the running VPN.
     * Return early if the service is not running: the next explicit start carries the new Profile.
     */
    /**
     * When switching profiles, only update the name in the notification: subscription download, scheduling, and applying all live in the Go core
     * (the app calls `/clash/profile` over the control socket); the service no longer stores scheduling state.
     */
    private fun handleUpdateProfile(intent: Intent?) {
        val receiver = intent?.getResultReceiver()
        if (!coreStarted && !isVpnEnabled()) {
            Log.i(TAG, "profile update ignored: Clash core is not running")
            sendResult(receiver, false, "Clash core is not running")
            return
        }

        applyNotificationProfile(intent)
        sendResult(receiver, true)
        Log.i(TAG, "profile notification updated: $profileName")
    }

    private fun handleStart(intent: Intent?) {
        val receiver = intent?.getResultReceiver()
        applyNotificationProfile(intent)

        // onTaskRemoved self-recovery: if the process was not killed and TUN is still up, no rebuild needed
        if (intent?.getBooleanExtra(VpnServiceContract.EXTRA_RESUME_ONLY, false) == true &&
            nativeTunFd > 0
        ) {
            Log.i(TAG, "resume-only restart, TUN still up (nativeFd=$nativeTunFd)")
            return
        }

        // Explicit argument wins; on sticky restart (intent == null) recover from persisted state
        val configDir = intent
            ?.getStringExtra(VpnServiceContract.EXTRA_CONFIG_DIR)
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?: prefs.getString(KEY_CONFIG_DIR, null)?.trim()
            ?: defaultConfigDir()

        if (configDir.isEmpty()) {
            sendResult(receiver, false, "configDir is empty")
            stopSelf()
            return
        }

        val allowedApplications = intent?.getStringArrayListExtra(
            VpnServiceContract.EXTRA_ALLOWED_APPLICATIONS
        ) ?: prefs.getStringSet(KEY_ALLOWED_APPS, null)?.toList().orEmpty()
        val disallowedApplications = intent?.getStringArrayListExtra(
            VpnServiceContract.EXTRA_DISALLOWED_APPLICATIONS
        ) ?: prefs.getStringSet(KEY_DISALLOWED_APPS, null)?.toList().orEmpty()
        val allowList = if (intent?.hasExtra(VpnServiceContract.EXTRA_ALLOW_LIST) == true) {
            intent.getBooleanExtra(VpnServiceContract.EXTRA_ALLOW_LIST, false)
        } else {
            prefs.getBoolean(KEY_ALLOW_LIST, false)
        }

        if (!isAutoRestart(intent)) {
            // Manual start (explicit command from Dart): reset storm state and run immediately
            cancelPendingAutoStart()
            prefs.edit().putInt(KEY_STORM_LEVEL, 0).apply()
            executor.execute {
                startCore(
                    configDir,
                    receiver,
                    allowList,
                    allowedApplications,
                    disallowedApplications,
                )
            }
            return
        }

        // An auto-recovery is already queued: do not count again or reschedule the timer
        if (pendingAutoStart != null) {
            Log.i(TAG, "auto restart already scheduled, ignoring duplicate")
            return
        }

        val delay = nextBackoffDelayMs()
        if (delay > 0) {
            Log.i(TAG, "restart storm backoff: delaying the full start by ${delay}ms")
            val task = Runnable {
                pendingAutoStart = null
                if (!isVpnEnabled()) {
                    // The user turned the switch off while waiting
                    Log.i(TAG, "VPN switched off while waiting out the backoff")
                    stopForegroundCompat()
                    stopSelf()
                    return@Runnable
                }
                executor.execute {
                    startCore(
                        configDir,
                        receiver,
                        allowList,
                        allowedApplications,
                        disallowedApplications,
                    )
                }
            }

            pendingAutoStart = task
            mainHandler.postDelayed(task, delay)
            return
        }

        executor.execute {
            startCore(
                configDir,
                receiver,
                allowList,
                allowedApplications,
                disallowedApplications,
            )
        }
    }

    private fun handleStartCore(intent: Intent?) {
        val receiver = intent?.getResultReceiver()
        applyNotificationProfile(intent)

        if (coreStarted) {
            sendResult(receiver, true)
            return
        }

        if (isVpnEnabled()) {
            handleStart(intent)
            return
        }

        val configDir = intent
            ?.getStringExtra(VpnServiceContract.EXTRA_CONFIG_DIR)
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?: prefs.getString(KEY_CONFIG_DIR, null)?.trim()
            ?: defaultConfigDir()
        val allowList = prefs.getBoolean(KEY_ALLOW_LIST, false)
        val allowedApplications = prefs.getStringSet(KEY_ALLOWED_APPS, null)?.toList().orEmpty()
        val disallowedApplications = prefs.getStringSet(KEY_DISALLOWED_APPS, null)?.toList().orEmpty()

        executor.execute {
            val error = startCoreOnly(
                configDir,
                allowList,
                allowedApplications,
                disallowedApplications,
            )
            if (error == null) {
                sendResult(receiver, true)
            } else {
                sendResult(receiver, false, error)
                stopForegroundCompat()
                stopSelf()
            }
        }
    }

    /**
     * Proxy only: opens mixed-port and other inbound ports from config.yaml without establishing TUN.
     *
     * Without TUN there is no VpnService foreground service, and the `:vpn` process would be reclaimed in the background,
     * so this path only suits 'app in foreground, pointing the proxy at this port' usage.
     */
    private fun handleStartProxy(intent: Intent?) {
        val receiver = intent?.getResultReceiver()
        applyNotificationProfile(intent)

        // Only treat it as a duplicate request when there was no TUN: in TUN mode proxyStarted is also
        // true, and returning early on that condition would make 'turn off TUN, switch to proxy-only' do nothing.
        if (nativeTunFd <= 0 && coreStarted && proxyStarted) {
            sendResult(receiver, true)
            return
        }
        val configDir = intent
            ?.getStringExtra(VpnServiceContract.EXTRA_CONFIG_DIR)
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?: prefs.getString(KEY_CONFIG_DIR, null)?.trim()
            ?: defaultConfigDir()
        val allowList = prefs.getBoolean(KEY_ALLOW_LIST, false)
        val allowedApplications = prefs.getStringSet(KEY_ALLOWED_APPS, null)?.toList().orEmpty()
        val disallowedApplications = prefs.getStringSet(KEY_DISALLOWED_APPS, null)?.toList().orEmpty()
        // Must also reach here when the user turns the TUN switch off: remove the system VPN interface first, then rebuild the port-only
        // runtime; otherwise TUN remains and the proxy/VPN combination is not what was asked for.
        val leavingTun = nativeTunFd > 0

        executor.execute {
            if (leavingTun) {
                Log.i(TAG, "leaving the TUN behind: closing the VpnService interface")
                closeTunDescriptor()
                setEnabled(false)
                stopForegroundCompat()
            }
            val error = startProxyOnly(
                configDir,
                allowList,
                allowedApplications,
                disallowedApplications,
            )
            if (error == null) {
                sendResult(receiver, true)
            } else {
                sendResult(receiver, false, error)
                stopForegroundCompat()
                stopSelf()
            }
        }
    }

    private fun handleReloadConfig(intent: Intent?) {
        val receiver = intent?.getResultReceiver()
        if (!coreStarted) {
            sendResult(receiver, false, "Clash core is not running")
            return
        }

        applyNotificationProfile(intent)
        val configDir = intent
            ?.getStringExtra(VpnServiceContract.EXTRA_CONFIG_DIR)
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?: prefs.getString(KEY_CONFIG_DIR, null)?.trim()
            ?: defaultConfigDir()
        val allowList = prefs.getBoolean(KEY_ALLOW_LIST, false)
        val allowedApplications =
            prefs.getStringSet(KEY_ALLOWED_APPS, null)?.toList().orEmpty()
        val disallowedApplications =
            prefs.getStringSet(KEY_DISALLOWED_APPS, null)?.toList().orEmpty()
        val vpnActive = nativeTunFd > 0

        executor.execute {
            val error = when {
                vpnActive -> startCoreInternal(
                    configDir,
                    allowList,
                    allowedApplications,
                    disallowedApplications,
                )
                // Rebuilding in proxy-only mode must keep inbound ports; falling back to startCoreOnly would
                // close the proxy port in use.
                proxyStarted -> startProxyOnly(
                    configDir,
                    allowList,
                    allowedApplications,
                    disallowedApplications,
                )
                else -> startCoreOnly(
                    configDir,
                    allowList,
                    allowedApplications,
                    disallowedApplications,
                )
            }
            if (error == null) {
                sendResult(receiver, true)
            } else {
                sendResult(receiver, false, error)
                Log.e(TAG, "Failed to reload the current configuration: $error")
                stopForegroundCompat()
                stopSelf()
            }
        }
    }

    /**
     * Whether this is an automatic restart triggered by the system/self-recovery: sticky restart (intent == null) or
     * `onTaskRemoved` self-start (EXTRA_RESUME_ONLY). Manual starts never carry this flag.
     */
    private fun isAutoRestart(intent: Intent?): Boolean =
        intent == null ||
                intent.getBooleanExtra(VpnServiceContract.EXTRA_RESUME_ONLY, false)

    /**
     * Restart storm backoff: returns milliseconds to delay the full start for this automatic restart (0 = immediate).
     *
     * Based on the last real `startCore` time (persisted by [startCore]), automatic restarts within
     * [STORM_WINDOW_MS] count as a storm and raise the level by one; the first rapid
     * restart (level 1) is not delayed, later ones grow exponentially as `5s * 2^(level-2)`, capped at
     * [BACKOFF_MAX_MS]. Exceeding the window means the process survived the storm, so the count resets.
     *
     * Do not write lastStartAt here — only a real start writes the timestamp, otherwise the interval created by backoff itself
     * would be mistaken for 'alive for a long time', defeating storm detection.
     */
    private fun nextBackoffDelayMs(): Long {
        val now = System.currentTimeMillis()
        val lastStartAt = prefs.getLong(KEY_LAST_START_AT, 0L)
        val level: Int
        if (lastStartAt == 0L || now - lastStartAt >= STORM_WINDOW_MS) {
            level = 0
        } else {
            level = (prefs.getInt(KEY_STORM_LEVEL, 0) + 1).coerceAtMost(MAX_STORM_LEVEL)
        }
        if (level != prefs.getInt(KEY_STORM_LEVEL, 0)) {
            prefs.edit().putInt(KEY_STORM_LEVEL, level).apply()
        }
        if (level <= 1) {
            return 0
        }
        var delay = BACKOFF_BASE_MS
        repeat(level - 2) {
            delay = (delay * 2).coerceAtMost(BACKOFF_MAX_MS)
        }
        return delay.coerceAtMost(BACKOFF_MAX_MS)
    }

    private fun cancelPendingAutoStart() {
        val task = pendingAutoStart ?: return
        pendingAutoStart = null
        mainHandler.removeCallbacks(task)
        Log.i(TAG, "cancelled the pending backoff start")
    }

    private fun cancelPendingWork() {
        cancelPendingAutoStart()
    }

    private fun startCore(
        configDir: String,
        receiver: ResultReceiver?,
        allowList: Boolean,
        allowedApplications: List<String>,
        disallowedApplications: List<String>,
    ) {
        val error = startCoreInternal(
            configDir,
            allowList,
            allowedApplications,
            disallowedApplications,
        )
        if (error == null) {
            try {
                startForegroundCompat()
            } catch (t: Throwable) {
                val message =
                    "Failed to show VPN foreground notification: ${t.message ?: t.javaClass.simpleName}"
                Log.e(TAG, message, t)
                setEnabled(false)
                cleanup()
                stopForegroundCompat()
                sendResult(receiver, false, message)
                stopSelf()
                return
            }
            sendResult(receiver, true)
            return
        }

        sendResult(receiver, false, error)
        stopForegroundCompat()
        stopSelf()
    }

    /** Brings mihomo up and returns the failure message, or `null` on success. */
    private fun startCoreInternal(
        configDir: String,
        allowList: Boolean,
        allowedApplications: List<String>,
        disallowedApplications: List<String>,
    ): String? {
        Log.i(TAG, "startCore configDir=$configDir")
        // The real start time is the storm detection baseline and must be persisted here
        prefs.edit().putLong(KEY_LAST_START_AT, System.currentTimeMillis()).apply()
        var detachedNativeFd = -1
        return try {
            // Replace any previous instance cleanly. This is a no-op on the
            // first start.
            stopCore()
            releaseNativeTunFd()
            closeTunDescriptor()

            // Fetch the GeoIP/GeoSite databases now, while the phone's own
            // network is still reachable: after establish() the interface owns
            // the default route and a download would just hang in the tunnel.
            val prepareError = ClashCore().prepare(configDir)
            if (prepareError != null) {
                Log.w(TAG, "geo data preparation failed: $prepareError")
            }

            val descriptor = establishTun(
                allowList,
                allowedApplications,
                disallowedApplications,
            )
                ?: throw IllegalStateException("VpnService.establish() returned null")
            tunDescriptor = descriptor

            // Keep ownership of the original fd and let mihomo own a duplicate.
            val nativeDescriptor = descriptor.dup()
            detachedNativeFd = nativeDescriptor.detachFd()
            nativeTunFd = detachedNativeFd

            val error = ClashCore().startTun(configDir, detachedNativeFd) { protectFd ->
                val protected = protect(protectFd)
                val call = protectCallCount.incrementAndGet()
                // Log a small sample plus every failure without flooding logcat.
                if (!protected || call <= 5) {
                    Log.i(TAG, "protect(fd=$protectFd)=$protected call=$call")
                }
                protected
            }
            if (error != null) {
                throw IllegalStateException(error)
            }
            coreStarted = true
            proxyStarted = true
            setProxyEnabled(true)

            persistState(
                configDir,
                allowList,
                allowedApplications,
                disallowedApplications,
                enabled = true,
            )
            Log.i(TAG, "mihomo started, configDir=$configDir nativeFd=$detachedNativeFd")
            startTrafficMonitor()
            null
        } catch (t: Throwable) {
            releaseNativeTunFd(detachedNativeFd)
            closeTunDescriptor()
            // If creating TUN fails (establish() returns null after phone reboot / app update), do not
            // leave 'switch still on': otherwise every cold start repeats the same doomed path.
            setEnabled(false)
            Log.e(TAG, "Failed to start VpnService", t)
            t.message ?: t.javaClass.simpleName
        }
    }

    private fun handleStop(intent: Intent?) {
        val receiver = intent?.getResultReceiver()
        // Manual stop is a clean end: cancel queued backoff starts and reset the storm count
        cancelPendingWork()
        prefs.edit().putInt(KEY_STORM_LEVEL, 0).apply()
        executor.execute {
            // Turn off the persisted switch first: even if the process is killed afterwards, a sticky restart will not start it again
            setEnabled(false)
            setProxyEnabled(false)
            val error = cleanup()
            val message = error ?: ""
            sendResult(receiver, message.isEmpty(), message)
            stopForegroundCompat()
            stopSelf()
        }
    }

    private fun handleStopVpn(intent: Intent?) {
        val receiver = intent?.getResultReceiver()
        cancelPendingAutoStart()
        prefs.edit().putInt(KEY_STORM_LEVEL, 0).apply()
        executor.execute {
            setEnabled(false)
            val configDir = prefs.getString(KEY_CONFIG_DIR, null)?.trim()
                ?.takeIf { it.isNotEmpty() }
                ?: defaultConfigDir()
            val error = disableProxyOnly(
                configDir,
                prefs.getBoolean(KEY_ALLOW_LIST, false),
                prefs.getStringSet(KEY_ALLOWED_APPS, null)?.toList().orEmpty(),
                prefs.getStringSet(KEY_DISALLOWED_APPS, null)?.toList().orEmpty(),
            )
            if (error != null) {
                sendResult(receiver, false, error)
                Log.e(TAG, "Failed to disable the proxy while keeping the core running: $error")
                return@execute
            }
            stopForegroundCompat()
            sendResult(receiver, true)
            Log.i(TAG, "Proxy disabled (TUN and inbound listeners closed); mihomo core remains running")
        }
    }

    /**
     * Stops the proxy: removes TUN and all inbound listeners (mixed etc. no longer listen), while the core and
     * controller keep running; APIs such as /proxies still work with the VPN switch off. All three desktops do
     * the same via clashService.disableProxy(); Android goes through stopTun() to the same Go
     * implementation.
     */
    private fun disableProxyOnly(
        configDir: String,
        allowList: Boolean,
        allowedApplications: List<String>,
        disallowedApplications: List<String>,
    ): String? {
        Log.i(TAG, "disableProxyOnly configDir=$configDir")
        return try {
            stopTrafficMonitor()
            val error = ClashCore().stopTun()
            if (error != null) {
                throw IllegalStateException(error)
            }

            coreStarted = true
            proxyStarted = false
            nativeTunFd = -1
            closeTunDescriptor()
            setProxyEnabled(false)
            persistState(
                configDir,
                allowList,
                allowedApplications,
                disallowedApplications,
                enabled = false,
            )
            null
        } catch (t: Throwable) {
            Log.e(TAG, "Failed to disable the proxy", t)
            t.message ?: t.javaClass.simpleName
        }
    }

    /**
     * Starts the core (corresponds to startCore): core and controller usable, no TUN, no inbound ports listening.
     * The native start() explicitly calls CloseInboundListeners after applying config, so ports do not remain open.
     */
    private fun startCoreOnly(
        configDir: String,
        allowList: Boolean,
        allowedApplications: List<String>,
        disallowedApplications: List<String>,
    ): String? {
        Log.i(TAG, "startCoreOnly configDir=$configDir")
        return try {
            stopTrafficMonitor()
            val error = ClashCore().start(configDir)
            if (error != null) {
                throw IllegalStateException(error)
            }

            coreStarted = true
            proxyStarted = false
            nativeTunFd = -1
            closeTunDescriptor()
            // Starting the core alone does not mean 'proxy on': ports are not listening, so no restore after restart.
            setProxyEnabled(false)
            persistState(
                configDir,
                allowList,
                allowedApplications,
                disallowedApplications,
                enabled = false,
            )
            null
        } catch (t: Throwable) {
            Log.e(TAG, "Failed to start mihomo without VPN", t)
            t.message ?: t.javaClass.simpleName
        }
    }

    /**
     * Proxy only (corresponds to startProxy): opens inbound ports from config.yaml, no TUN.
     */
    private fun startProxyOnly(
        configDir: String,
        allowList: Boolean,
        allowedApplications: List<String>,
        disallowedApplications: List<String>,
    ): String? {
        Log.i(TAG, "startProxyOnly configDir=$configDir")
        return try {
            stopTrafficMonitor()
            val error = ClashCore().startProxy(configDir)
            if (error != null) {
                throw IllegalStateException(error)
            }

            coreStarted = true
            proxyStarted = true
            nativeTunFd = -1
            closeTunDescriptor()
            setProxyEnabled(true)
            persistState(
                configDir,
                allowList,
                allowedApplications,
                disallowedApplications,
                enabled = false,
            )
            // Proxy-only also needs the foreground service: otherwise the :vpn process is reclaimed as soon as it goes background,
            // and 'proxy on' becomes 'proxy gone as soon as the app closes'.
            try {
                startForegroundCompat()
            } catch (t: Throwable) {
                Log.w(TAG, "failed to show the proxy notification", t)
            }
            null
        } catch (t: Throwable) {
            Log.e(TAG, "Failed to start mihomo as a proxy only", t)
            t.message ?: t.javaClass.simpleName
        }
    }

    private fun cleanup(): String? {
        val error = stopCore()
        releaseNativeTunFd()
        closeTunDescriptor()
        return error
    }

    @Synchronized
    private fun stopCore(): String? {
        stopTrafficMonitor()
        if (!coreStarted) {
            Log.i(TAG, "stopCore skipped: mihomo is not running")
            return null
        }
        // Clear before calling native code so onDestroy or another teardown
        // path cannot issue a duplicate stop while this call is in progress.
        coreStarted = false
        proxyStarted = false
        setProxyEnabled(false)
        Log.i(TAG, "stopCore")
        return try {
            val error = ClashCore().stop()
            Log.i(TAG, "stopCore result: ${error ?: "ok"}")
            error
        } catch (t: Throwable) {
            Log.e(TAG, "Failed to stop mihomo", t)
            t.message ?: t.javaClass.simpleName
        }
    }

    private fun establishTun(
        allowList: Boolean,
        allowedApplications: List<String>,
        disallowedApplications: List<String>,
    ): ParcelFileDescriptor? {
        val builder = Builder()
            .setSession("clashy")
            .setMtu(TUN_MTU)
            .addAddress(TUN_ADDRESS, TUN_ADDRESS_PREFIX)
            .addAddress(TUN_IPV6_ADDRESS, TUN_IPV6_ADDRESS_PREFIX)
            .addDnsServer(TUN_DNS)
            .addDnsServer(TUN_IPV6_DNS)
            .addRoute("0.0.0.0", 0)
            .addRoute("::", 0)
            .setBlocking(false)

        // selectedApplications() must contain this VPN app in allow-list mode.
        // Outbound core sockets stay outside the TUN through protect(fd).
        val effectiveAllowed = selectedApplications(
            selected = allowedApplications,
            allowList = allowList,
            appPackageName = packageName,
        )
        val effectiveDisallowed = effectiveDisallowedApplications(
            selected = disallowedApplications,
            appPackageName = packageName,
        )
        Log.i(
            TAG,
            "establishTun allowed=${effectiveAllowed.joinToString()} disallowed=${effectiveDisallowed.joinToString()}"
        )
        effectiveAllowed.forEach { packageName ->
            try {
                builder.addAllowedApplication(packageName)
            } catch (t: Throwable) {
                Log.w(TAG, "addAllowedApplication failed: $packageName", t)
            }
        }
        effectiveDisallowed.forEach { packageName ->
            try {
                builder.addDisallowedApplication(packageName)
            } catch (t: Throwable) {
                Log.w(TAG, "addDisallowedApplication failed: $packageName", t)
            }
        }

        return builder.establish()
    }


    private fun releaseNativeTunFd(fd: Int = nativeTunFd) {
        if (fd <= 0) {
            return
        }
        if (fd == nativeTunFd) {
            nativeTunFd = -1
        }
        try {
            val link = android.system.Os.readlink("/proc/self/fd/$fd")
            if (link.contains("tun", ignoreCase = true)) {
                ParcelFileDescriptor.adoptFd(fd).close()
                Log.i(TAG, "closed leaked native TUN fd $fd ($link)")
            } else {
                Log.i(TAG, "native TUN fd $fd already released ($link)")
            }
        } catch (t: Throwable) {
            Log.i(TAG, "native TUN fd $fd already closed")
        }
    }

    private fun closeTunDescriptor() {
        val descriptor = tunDescriptor ?: return
        tunDescriptor = null
        try {
            descriptor.close()
            Log.i(TAG, "closed original VpnService fd")
        } catch (t: Throwable) {
            Log.w(TAG, "Failed to close VpnService fd", t)
        }
    }

    private fun defaultConfigDir(): String {
        return File(filesDir, DEFAULT_CONFIG_DIR).absolutePath
    }

    private fun isVpnEnabled(): Boolean = prefs.getBoolean(KEY_ENABLED, false)

    private fun isProxyEnabled(): Boolean = prefs.getBoolean(KEY_PROXY_ENABLED, false)

    private fun setProxyEnabled(enabled: Boolean) {
        prefs.edit().putBoolean(KEY_PROXY_ENABLED, enabled).apply()
    }

    private fun setEnabled(enabled: Boolean) {
        prefs.edit().putBoolean(KEY_ENABLED, enabled).apply()
    }


    private fun persistState(
        configDir: String,
        allowList: Boolean,
        allowedApplications: List<String>,
        disallowedApplications: List<String>,
        enabled: Boolean,
    ) {
        prefs.edit()
            .putBoolean(KEY_ENABLED, enabled)
            .putString(KEY_CONFIG_DIR, configDir)
            .putBoolean(KEY_ALLOW_LIST, allowList)
            .putStringSet(KEY_ALLOWED_APPS, allowedApplications.toSet())
            .putStringSet(KEY_DISALLOWED_APPS, disallowedApplications.toSet())
            .apply()
    }

    @Synchronized
    private fun startForegroundCompat() {
        startForeground(NOTIFICATION_ID, buildNotification())
        foregroundStarted = true
    }

    @Suppress("DEPRECATION")
    @Synchronized
    private fun stopForegroundCompat() {
        if (!foregroundStarted) return
        notificationTimestamp = 0L
        stopForeground(true)
        foregroundStarted = false
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return
        }
        val manager = getSystemService(NotificationManager::class.java)
        val channel = NotificationChannel(
            CHANNEL_ID,
            "Clash VPN",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "Clash mihomo VpnService"
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }

    @Synchronized
    private fun buildNotification(): Notification {
        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)
        val contentIntent = launchIntent?.let {
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        PendingIntent.FLAG_IMMUTABLE
                    } else {
                        0
                    }
            PendingIntent.getActivity(this, 0, it, flags)
        }

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            Notification.Builder(this)
        }

        val title = profileName.ifBlank { "Clash VPN" }
        val text = "↑ ${formatTrafficRate(uploadRate)}  ↓ ${formatTrafficRate(downloadRate)}"
        lastNotificationTitle = title
        lastNotificationText = text
        if (notificationTimestamp == 0L) {
            notificationTimestamp = System.currentTimeMillis()
        }

        return builder
            .setWhen(notificationTimestamp)
            .setContentTitle(title)
            .setContentText(text)
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setOngoing(true)
            .setContentIntent(contentIntent)
            .build()
    }

    private fun applyNotificationProfile(intent: Intent?) {
        val name = intent?.getStringExtra(VpnServiceContract.EXTRA_PROFILE_NAME)
            ?: prefs.getString(KEY_PROFILE_NAME, null)
            ?: ""
        val socketPath = intent?.getStringExtra(VpnServiceContract.EXTRA_CONTROLLER_SOCKET)
            ?: prefs.getString(KEY_CONTROLLER_SOCKET, null)
            ?: ""
        profileName = name.trim()
        controllerSocketPath = socketPath.trim()
        prefs.edit()
            .putString(KEY_PROFILE_NAME, profileName)
            .putString(KEY_CONTROLLER_SOCKET, controllerSocketPath)
            .apply()
        refreshNotification()
        if (coreStarted && (isVpnEnabled() || isProxyEnabled())) startTrafficMonitor()
    }

    @Synchronized
    private fun startTrafficMonitor() {
        stopTrafficMonitor()
        if (!coreStarted) return
        // The core reports its own rates once per second; no socket, no second
        // thread, and the numbers come from the same counters mihomo's
        // /traffic endpoint streams.
        lateinit var listener: ClashCore.TrafficListener
        listener = ClashCore.TrafficListener { up, down ->
            if (trafficListener === listener) {
                uploadRate = up
                downloadRate = down
                refreshNotification()
            }
        }
        trafficListener = listener
        ClashCore().setTrafficListener(listener)
    }

    @Synchronized
    private fun stopTrafficMonitor() {
        if (trafficListener == null) return
        trafficListener = null
        try {
            ClashCore().clearTrafficListener()
        } catch (t: Throwable) {
            Log.w(TAG, "Failed to clear traffic listener", t)
        }
        uploadRate = 0L
        downloadRate = 0L
        refreshNotification()
    }

    @Synchronized
    private fun refreshNotification() {
        if (!isVpnEnabled() && !isProxyEnabled()) {
            stopForegroundCompat()
            return
        }
        if (!foregroundStarted) return
        val title = profileName.ifBlank { "Clash VPN" }
        val text = "↑ ${formatTrafficRate(uploadRate)}  ↓ ${formatTrafficRate(downloadRate)}"
        if (title == lastNotificationTitle && text == lastNotificationText) {
            return
        }

        lastNotificationTitle = title
        lastNotificationText = text
        val notification = buildNotification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, notification)
        } else {
            @Suppress("DEPRECATION")
            (getSystemService(NOTIFICATION_SERVICE) as NotificationManager)
                .notify(NOTIFICATION_ID, notification)
        }
    }

    @Suppress("DEPRECATION")
    private fun Intent.getResultReceiver(): ResultReceiver? {
        return getParcelableExtra(VpnServiceContract.EXTRA_RESULT_RECEIVER)
    }

    private fun sendResult(receiver: ResultReceiver?, success: Boolean, error: String = "") {
        if (receiver == null) {
            return
        }
        val bundle = Bundle().apply {
            putBoolean("success", success)
            putString("error", error)
        }
        receiver.send(if (success) 0 else 1, bundle)
    }
}

/**
 * Resolves the VpnService allow list.
 *
 * Android cannot combine allow and deny lists, so non-allow-list routing
 * returns an empty list and relies on [Builder.addDisallowedApplication].
 * Allow-list mode always includes the VPN package itself: its core owns the
 * TUN and must remain able to return selected-app traffic.
 */
internal fun selectedApplications(
    selected: List<String>,
    allowList: Boolean,
    appPackageName: String,
): List<String> {
    if (!allowList) {
        return emptyList()
    }
    return (selected + appPackageName).distinct()
}

internal fun effectiveDisallowedApplications(
    selected: List<String>,
    appPackageName: String,
): List<String> = selected.filterNot { it == appPackageName }

/// Formats the per-second byte counts reported by the core into notification readings.
internal fun formatTrafficRate(bytesPerSecond: Long): String {
    val value = bytesPerSecond.coerceAtLeast(0L)
    if (value < 1024) return "$value B/s"
    val units = arrayOf("KB/s", "MB/s", "GB/s", "TB/s")
    var rate = value.toDouble()
    var unit = -1
    while (rate >= 1024 && unit < units.lastIndex) {
        rate /= 1024
        unit++
    }
    return String.format(java.util.Locale.ROOT, "%.1f %s", rate, units[unit])
}
