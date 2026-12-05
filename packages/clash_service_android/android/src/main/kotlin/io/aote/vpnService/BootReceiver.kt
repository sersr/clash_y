package io.aote.vpnService

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * 开机与覆盖安装后把「上次开着的代理」恢复回来。
 *
 * 广播本身不做事，全部状态判断都在 [ClashVpnService.resumeAfterBoot] 里，
 * 免得两处各写一份判据。
 */
class BootReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED,
            "android.intent.action.QUICKBOOT_POWERON" -> ClashVpnService.resumeAfterBoot(context)
        }
    }
}
