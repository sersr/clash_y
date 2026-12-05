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
        // 「代理在跑」独立于 VPN 开关：只开代理时 enabled=false，但只要代理是开
        // 着的，被系统杀掉后就要能自己回来，所以单独记一份。
        private const val KEY_PROXY_ENABLED = "proxyEnabled"
        private const val KEY_CONFIG_DIR = "configDir"
        private const val KEY_ALLOW_LIST = "allowList"
        private const val KEY_ALLOWED_APPS = "allowedApplications"
        private const val KEY_DISALLOWED_APPS = "disallowedApplications"

        private const val KEY_PROFILE_NAME = "profileName"
        private const val KEY_CONTROLLER_SOCKET = "controllerSocket"
        private const val KEY_UPDATE_TIME = "updateTime"

        /** 上一次真正执行 `startCore` 的时刻（`System.currentTimeMillis()`）。 */
        private const val KEY_LAST_START_AT = "lastStartAt"

        /** 连续快速自动重启的计数（风暴等级）。 */
        private const val KEY_STORM_LEVEL = "stormLevel"

        /**
         * 重启风暴判定窗口与退避参数。
         *
         * 自动重启距上次真正启动不足 [STORM_WINDOW_MS] 即认定为风暴：
         * 第 1 次仍立即执行，之后按 `BACKOFF_BASE_MS * 2^(level-2)`
         * 推迟全量启动，上限 [BACKOFF_MAX_MS]。启动间隔恢复到窗口之上
         * 说明风暴结束，计数清零。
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
         * 开机 / 覆盖安装后的自恢复入口。
         *
         * 系统重启会连进程带 sticky 标记一起清掉，只有广播能把服务重新拉起来。
         * 判据与 sticky 重启一致：上次代理开着（TUN 或只开代理）就恢复。
         * 非 directBootAware 的应用只在用户解锁后才收到 BOOT_COMPLETED，
         * 所以这里读加密存储里的 prefs 是安全的。
         */
        fun resumeAfterBoot(context: Context) {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val vpnEnabled = prefs.getBoolean(KEY_ENABLED, false)
            val proxyEnabled = prefs.getBoolean(KEY_PROXY_ENABLED, false)
            if (!vpnEnabled && !proxyEnabled) {
                Log.i(TAG, "boot resume skipped: the proxy was off")
                return
            }

            // 开机广播经常比网络就绪更早：这时候拉起内核，DNS/订阅/geo 的
            // 网络请求会卡在建立连接上（Go 侧默认无超时），整次启动挂死。
            // 所以先等系统报「这张网已连通（VALIDATED）」再拉服务。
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
            // 注意 null 也要等：开机早期 activeNetwork 还是空的，这时立即启动
            // 等于没等，内核照样卡在第一个网络请求上。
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
                    // 有的 ROM 只在这里给能力集，补查一次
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
                        // 已经注销过，忽略
                    }
                    handler.post(launch)
                }
            }
            try {
                manager.registerDefaultNetworkCallback(callback)
                // 兜底：90 秒还没等到就硬着头皮启动，总比开机后一直不开好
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

    /** 退避用的主线程调度器（`onStartCommand`/`onDestroy` 都在主线程）。 */
    private val mainHandler = Handler(Looper.getMainLooper())

    /** 排队等待退避到期的自动恢复任务，同一时刻至多一个。 */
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
     * 入站端口是否在监听。TUN 在跑时同样为 true；只开代理时 TUN 为 null/关，
     * 端口开着，用来在 reloadConfig 时选对重建路径。
     */
    @Volatile
    private var proxyStarted = false

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
        // release 不需要把内核日志镜像到 logcat：那是同步 IPC，量大时拖慢启动。
        val debuggable =
            (applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
        ClashCore().setCoreLogEnabled(debuggable)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val receiver = intent?.getResultReceiver()
        // startForegroundService 之后必须 5 秒内 startForeground，否则系统直接以
        // ForegroundServiceDidNotStartInTimeException 杀掉进程（开机自恢复时踩过）。
        // 真正的启动是异步的，所以先在这里同步把前台通知挂上，后面重复调用无副作用。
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
                // intent == null：系统 sticky 重启（进程被杀后自启）。
                // 只要代理是开着的就恢复：TUN 开着重建 VPN，只开代理就重建端口。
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
        // 授权被撤销：持久化开关同步关闭，避免 sticky 重启再拉起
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
        // OEM ROM（MIUI/EMUI/ColorOS 等）在用户划掉 App 时会连前台服务和
        // 进程一起杀掉，并取消 START_STICKY 的系统重启。这里显式重新拉起
        // 自己（依赖用户授予的自启动权限），让服务在划掉后继续存活：
        // - 进程实际被杀：重启请求由系统投递到新实例，按持久化状态恢复；
        // - 进程未死（原生 ROM）：resumeOnly 标记让新指令跳过重建 TUN。
        // 持久化开关为关时不复活，划掉即彻底退出。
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
        // 先撤掉退避任务：executor 随后 shutdownNow，迟到的任务会抛
        // RejectedExecutionException 并在主线程崩溃
        cancelPendingWork()
        cleanup()
        executor.shutdownNow()
        super.onDestroy()
    }

    /**
     * App 切到别的 Profile 时只更新调度信息，不打断正在运行的 VPN。
     * 服务没在运行时直接退出：下一次显式启动会带上新的 Profile。
     */
    /**
     * 切换 Profile 时只更新通知里的名字：订阅的下载、调度和应用都在 Go 核心
     * 里（App 通过控制 socket 调 `/clash/profile`），服务不再保存调度状态。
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

        // onTaskRemoved 自恢复：进程未被杀、TUN 还在时无需重建
        if (intent?.getBooleanExtra(VpnServiceContract.EXTRA_RESUME_ONLY, false) == true &&
            nativeTunFd > 0
        ) {
            Log.i(TAG, "resume-only restart, TUN still up (nativeFd=$nativeTunFd)")
            return
        }

        // 显式传入优先；sticky 重启（intent == null）时从持久化恢复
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
            // 手动启动（Dart 侧显式指令）：风暴状态归零，立即执行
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

        // 已有排队中的自动恢复：不重复计数，也不重排计时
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
                    // 等待期间用户把开关关掉了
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
     * 只开代理：按 config.yaml 拉起 mixed-port 等入站端口，不建立 TUN。
     *
     * 没有 TUN 就没有 VpnService 的前台服务，`:vpn` 进程在后台会被系统回收，
     * 所以这条路只适合「App 在前台、把代理指到这个端口」的用法。
     */
    private fun handleStartProxy(intent: Intent?) {
        val receiver = intent?.getResultReceiver()
        applyNotificationProfile(intent)

        // 只在「本来就没有 TUN」时才算重复请求：TUN 模式下 proxyStarted 也是
        // true，照这个条件提前返回会让「关掉 TUN 换成只开代理」什么也不做。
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
        // 用户把 TUN 开关关掉时也要走到这里：先撤掉系统 VPN 接口，再重建只
        // 监听端口的 runtime，否则 TUN 还在，代理与 VPN 的组合就不是他要的。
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
                // 只开代理时重建也必须保留入站端口，退回 startCoreOnly 会把
                // 正在用的代理端口关掉。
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
     * 是否为系统/自恢复触发的自动重启：sticky 重启（intent == null）或
     * `onTaskRemoved` 自拉起（EXTRA_RESUME_ONLY）。手动启动永远不带该标记。
     */
    private fun isAutoRestart(intent: Intent?): Boolean =
        intent == null ||
                intent.getBooleanExtra(VpnServiceContract.EXTRA_RESUME_ONLY, false)

    /**
     * 重启风暴退避：返回本次自动重启应推迟全量启动的毫秒数（0 = 立即）。
     *
     * 以上一次真正执行 `startCore` 的时间（由 [startCore] 落盘）为基准，
     * 落在 [STORM_WINDOW_MS] 之内的自动重启计为风暴并升一级；首次快速
     * 重启（level 1）不推迟，之后按 `5s * 2^(level-2)` 指数增长、封顶
     * [BACKOFF_MAX_MS]。超过窗口说明进程活过了风暴期，计数清零。
     *
     * 这里不写 lastStartAt——时间戳只由真正的启动写入，否则退避本身
     * 拉开的间隔会被误判成"活了很久"，反而让风暴检测失效。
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
        // 真正的启动时刻是风暴检测的基准，必须在这里落盘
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
            // 建 TUN 失败（手机重启/覆盖安装后 establish() 会返回 null）时不能
            // 留着「开关仍为开」：否则每次冷启动都重复同一条必然失败的路径。
            setEnabled(false)
            Log.e(TAG, "Failed to start VpnService", t)
            t.message ?: t.javaClass.simpleName
        }
    }

    private fun handleStop(intent: Intent?) {
        val receiver = intent?.getResultReceiver()
        // 手动停止是一次干净的收场：撤掉排队中的退避启动并清风暴计数
        cancelPendingWork()
        prefs.edit().putInt(KEY_STORM_LEVEL, 0).apply()
        executor.execute {
            // 先关持久化开关：即使随后进程被杀，sticky 重启也不会再拉起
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
     * 关闭代理：撤掉 TUN 和所有入站监听（mixed 等端口不再对外监听），但内核与
     * 控制器继续存活，VPN 开关为关时 /proxies 等 API 仍可用。三个桌面端由
     * clashService.disableProxy() 做同一件事，Android 通过 stopTun() 走同一份
     * Go 侧实现。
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
     * 起内核（对应 startCore）：内核与控制器可用，不装 TUN，也不监听入站端口。
     * 原生 start() 应用配置后会显式 CloseInboundListeners，所以端口不会留着。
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
            // 只起内核不算「代理开着」：端口没有监听，重启后不需要恢复。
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
     * 只开代理（对应 startProxy）：按 config.yaml 拉起入站端口，不建 TUN。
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
            // 只开代理也要前台服务：否则 :vpn 进程一切到后台就会被回收，
            // 「代理开着」就变成「App 一关代理就没了」。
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

/// 把内核上报的每秒字节数格式化成通知里的读数。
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
