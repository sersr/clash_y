//go:build android

package main

/*
#cgo android LDFLAGS: -llog
#include <jni.h>
#include <stdlib.h>

const char *clash_jni_get_string(JNIEnv *env, jstring value);
void clash_jni_release_string(JNIEnv *env, jstring value, const char *chars);
jstring clash_jni_new_string(JNIEnv *env, const char *value);
void clash_jni_set_protector(JNIEnv *env, jobject protector);
void clash_jni_clear_protector(JNIEnv *env);
int clash_jni_protect(int fd);
void clash_jni_set_traffic_listener(JNIEnv *env, jobject listener);
void clash_jni_clear_traffic_listener(JNIEnv *env);
void clash_jni_traffic(long long up, long long down);
void clash_jni_log(int priority, const char *message);
*/
import "C"

import (
	"errors"
	"strings"
	"sync"
	"syscall"
	"unsafe"

	"github.com/metacubex/mihomo/component/dialer"
	clashLog "github.com/metacubex/mihomo/log"
)

var (
	androidProtectorEnabled bool
	androidProtectorOnce    sync.Once
	androidCoreLogOnce      sync.Once
)

// enableAndroidCoreLog mirrors mihomo's event stream into Android logcat. The
// core normally writes to stdout, which is not surfaced by every Android app
// process, making VPN connection failures impossible to diagnose on-device.
func enableAndroidCoreLog() {
	androidCoreLogOnce.Do(func() {
		subscription := clashLog.Subscribe()
		go func() {
			for event := range subscription {
				priority := 4 // ANDROID_LOG_INFO
				switch event.LogLevel {
				case clashLog.DEBUG:
					priority = 3 // ANDROID_LOG_DEBUG
				case clashLog.WARNING:
					priority = 5 // ANDROID_LOG_WARN
				case clashLog.ERROR:
					priority = 6 // ANDROID_LOG_ERROR
				}
				message := C.CString(event.Payload)
				C.clash_jni_log(C.int(priority), message)
				C.free(unsafe.Pointer(message))
			}
		}()
	})
}

func enableAndroidSocketProtect() {
	androidProtectorOnce.Do(func() {
		dialer.DefaultSocketHook = func(network, address string, conn syscall.RawConn) error {
			if !androidProtectorEnabled {
				return nil
			}
			if !strings.HasPrefix(network, "tcp") && !strings.HasPrefix(network, "udp") {
				return nil
			}

			var protectErr error
			if err := conn.Control(func(fd uintptr) {
				if C.clash_jni_protect(C.int(fd)) == 0 {
					protectErr = errors.New("VpnService.protect failed")
				}
			}); err != nil {
				return err
			}
			return protectErr
		}
	})
}

// jniStringResult copies a native error string into a Java string and releases
// the C allocation. A nil C string means success and is returned as Java null.
func jniStringResult(env *C.JNIEnv, message *C.char) C.jstring {
	if message == nil {
		return C.jstring(0)
	}
	result := C.clash_jni_new_string(env, message)
	C.free(unsafe.Pointer(message))
	return result
}

func jniError(env *C.JNIEnv, message string) C.jstring {
	return jniStringResult(env, C.CString(message))
}

//export Java_io_aote_vpnService_ClashCore_start
func Java_io_aote_vpnService_ClashCore_start(env *C.JNIEnv, thiz C.jobject, configDir C.jstring) C.jstring {
	if configDir == C.jstring(0) {
		return jniError(env, "configDir is empty")
	}

	cConfigDir := C.clash_jni_get_string(env, configDir)
	if cConfigDir == nil {
		return jniError(env, "configDir is not valid UTF-8")
	}
	defer C.clash_jni_release_string(env, configDir, cConfigDir)

	return jniStringResult(env, startTun(cConfigDir, 0))
}

//export Java_io_aote_vpnService_ClashCore_prepare
func Java_io_aote_vpnService_ClashCore_prepare(env *C.JNIEnv, thiz C.jobject, configDir C.jstring) C.jstring {
	if configDir == C.jstring(0) {
		return jniError(env, "configDir is empty")
	}

	cConfigDir := C.clash_jni_get_string(env, configDir)
	if cConfigDir == nil {
		return jniError(env, "configDir is not valid UTF-8")
	}
	defer C.clash_jni_release_string(env, configDir, cConfigDir)

	return jniStringResult(env, prepare(cConfigDir))
}

//export Java_io_aote_vpnService_ClashCore_startTun
func Java_io_aote_vpnService_ClashCore_startTun(env *C.JNIEnv, thiz C.jobject, configDir C.jstring, tunFd C.jint, protector C.jobject) C.jstring {
	if configDir == C.jstring(0) {
		return jniError(env, "configDir is empty")
	}
	if tunFd <= 0 {
		return jniError(env, "tun fd is invalid")
	}

	cConfigDir := C.clash_jni_get_string(env, configDir)
	if cConfigDir == nil {
		return jniError(env, "configDir is not valid UTF-8")
	}
	defer C.clash_jni_release_string(env, configDir, cConfigDir)

	enableAndroidSocketProtect()
	enableAndroidCoreLog()
	C.clash_jni_set_protector(env, protector)
	androidProtectorEnabled = true

	message := startTun(cConfigDir, tunFd)
	if message != nil {
		androidProtectorEnabled = false
		C.clash_jni_clear_protector(env)
	}
	return jniStringResult(env, message)
}

//export Java_io_aote_vpnService_ClashCore_stop
func Java_io_aote_vpnService_ClashCore_stop(env *C.JNIEnv, thiz C.jobject) C.jstring {
	androidProtectorEnabled = false
	C.clash_jni_clear_protector(env)
	return jniStringResult(env, stop())
}

// stopTun closes the proxy (TUN + 入站监听) but keeps the core and its
// controller API alive, matching the desktop "关闭代理" semantics.
//
//export Java_io_aote_vpnService_ClashCore_stopTun
func Java_io_aote_vpnService_ClashCore_stopTun(env *C.JNIEnv, thiz C.jobject) C.jstring {
	// protector 不清：内核还在跑（关闭代理后仍要能出网拉订阅、健康检查）。
	return jniStringResult(env, stopTun())
}

//export Java_io_aote_vpnService_ClashCore_setTrafficListener
func Java_io_aote_vpnService_ClashCore_setTrafficListener(env *C.JNIEnv, thiz C.jobject, listener C.jobject) {
	C.clash_jni_set_traffic_listener(env, listener)
	setTrafficSink(func(up, down int64) {
		C.clash_jni_traffic(C.longlong(up), C.longlong(down))
	})
}

//export Java_io_aote_vpnService_ClashCore_clearTrafficListener
func Java_io_aote_vpnService_ClashCore_clearTrafficListener(env *C.JNIEnv, thiz C.jobject) {
	setTrafficSink(nil)
	C.clash_jni_clear_traffic_listener(env)
}
