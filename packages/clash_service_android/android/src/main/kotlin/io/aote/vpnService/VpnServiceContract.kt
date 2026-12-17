package io.aote.vpnService

/**
 * The actions/extras shared between [VpnCommands] and [ClashVpnService].
 *
 * Keep it the only place these strings are defined.
 */
object VpnServiceContract {
    const val ACTION_START = "io.aote.vpnService.action.START"
    const val ACTION_START_CORE = "io.aote.vpnService.action.START_CORE"

    /** Proxy only: opens inbound ports without establishing a VpnService TUN. */
    const val ACTION_START_PROXY = "io.aote.vpnService.action.START_PROXY"
    const val ACTION_RELOAD_CONFIG = "io.aote.vpnService.action.RELOAD_CONFIG"
    const val ACTION_STOP = "io.aote.vpnService.action.STOP"
    const val ACTION_STOP_VPN = "io.aote.vpnService.action.STOP_VPN"

    /** Only updates the Profile used for auto-refresh; does not restart the core. */
    const val ACTION_UPDATE_PROFILE = "io.aote.vpnService.action.UPDATE_PROFILE"

    const val EXTRA_CONFIG_DIR = "configDir"
    const val EXTRA_PROFILE_NAME = "profileName"
    const val EXTRA_CONTROLLER_SOCKET = "controllerSocket"
    const val EXTRA_RESULT_RECEIVER = "resultReceiver"
    const val EXTRA_ALLOW_LIST = "allowList"
    const val EXTRA_ALLOWED_APPLICATIONS = "allowedApplications"
    const val EXTRA_DISALLOWED_APPLICATIONS = "disallowedApplications"

    /** onTaskRemoved self-recovery restart: skip rebuilding TUN if the core is already running. */
    const val EXTRA_RESUME_ONLY = "resumeOnly"
}
