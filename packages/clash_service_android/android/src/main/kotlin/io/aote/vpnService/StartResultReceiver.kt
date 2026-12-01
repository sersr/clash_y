package io.aote.vpnService

import android.os.Bundle
import android.os.ResultReceiver

/**
 * The concrete [ResultReceiver] the Dart side instantiates and hands to
 * [ClashVpnService] through [VpnServiceContract.EXTRA_RESULT_RECEIVER].
 *
 * [ResultReceiver] itself is abstract and `package:jni` can only proxy
 * interfaces, so Dart cannot subclass it. It can create this class instead: the
 * object travels to the `:vpn` process as a `Parcelable`, and
 * [ResultReceiver.send] binds straight back to *this very instance* in the app
 * process. Dart therefore polls [state] after sending the intent, instead of
 * waiting for the socket and guessing.
 *
 * No [android.os.Handler] is passed on purpose: the result then arrives on a
 * binder thread, which is why [state] is `@Volatile`.
 *
 * Keep the field name and shape in sync with `AndroidVpnService._StartWaiter`
 * in `lib/src/android_vpn_service.dart`.
 */
class StartResultReceiver : ResultReceiver(null) {
    /**
     * `null` while the service has not answered yet, `"ok"` once it started,
     * and `"err:<reason>"` when it refused.
     *
     * A single string keeps the Dart side to one field read: `package:jni`
     * does not export the `boolean` primitive accessor it would need otherwise.
     */
    @Volatile
    var state: String? = null
        private set

    override fun onReceiveResult(resultCode: Int, resultData: Bundle?) {
        // ClashVpnService sends 0 for success and 1 for a failure.
        val success = resultData?.getBoolean("success") ?: (resultCode == 0)
        val message = resultData?.getString("error").orEmpty()
        state = if (success) "ok" else "err:$message"
    }
}
