package io.aote.vpnService

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Restores the 'previously running proxy' after boot and app updates.
 *
 * The broadcast itself does nothing; all state decisions live in [ClashVpnService.resumeAfterBoot],
 * so the criteria are not duplicated in two places.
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
