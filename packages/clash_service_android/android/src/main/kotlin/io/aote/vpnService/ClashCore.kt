package io.aote.vpnService

class ClashCore {
    fun interface Protector {
        fun protect(fd: Int): Boolean
    }

    // onTraffic is called once per second from the core with the byte counts of
    // the previous second, the same numbers mihomo's /traffic endpoint streams.
    // The callback runs on a core goroutine, not on the main thread.
    fun interface TrafficListener {
        fun onTraffic(up: Long, down: Long)
    }

    // start brings the core up with the controller API only: no TUN and no
    // inbound listener. startProxy is the "proxy on, VPN off" entry: it applies
    // config.yaml so mixed-port listens, still without a TUN.
    external fun start(configDir: String): String?

    external fun startProxy(configDir: String): String?

    // prepare fetches the GeoIP/GeoSite databases the config references. Call it
    // before establishTun(): once the VpnService interface owns the default
    // route, every socket of this process lands in a tunnel the core has not
    // started reading yet.
    external fun prepare(configDir: String): String?

    external fun startTun(configDir: String, tunFd: Int, protector: Protector): String?

    external fun stop(): String?

    // stopTun disables the proxy only: TUN and every inbound listener are closed
    // while the core and its controller API keep running, so /proxies still
    // answers after the user turns the proxy off.
    external fun stopTun(): String?

    // setTrafficListener replaces the current receiver, clearTrafficListener
    // removes it. Samples are dropped while no listener is installed.
    external fun setTrafficListener(listener: TrafficListener)

    external fun clearTrafficListener()

    // setCoreLogEnabled mirrors the core's log stream into logcat. Only debug
    // builds need it: the writes are synchronous IPC and cost real time.
    external fun setCoreLogEnabled(enabled: Boolean)

    companion object {
        init {
            System.loadLibrary("clash")
        }
    }
}
