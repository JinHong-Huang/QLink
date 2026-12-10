use std::sync::Arc;

use jni::JNIEnv;
use jni::JavaVM;
use jni::objects::{GlobalRef, JClass, JObject, JString, JValue};
use jni::sys::{jboolean, jint, jlong, jstring};

use crate::{
    RemoteSessionConfig, SessionCallbacks, discover_lan_json, probe_device_json, session_manager,
};

struct JniCallbacks {
    vm: JavaVM,
    callback: GlobalRef,
}

impl JniCallbacks {
    fn call_str(&self, method: &str, msg: &str) {
        let Ok(mut env) = self.vm.attach_current_thread() else {
            return;
        };
        let Ok(jstr) = env.new_string(msg) else {
            return;
        };
        let obj = JObject::from(jstr);
        let _ = env.call_method(
            self.callback.as_obj(),
            method,
            "(Ljava/lang/String;)V",
            &[JValue::Object(&obj)],
        );
    }
}

impl SessionCallbacks for JniCallbacks {
    fn on_connected(&self, peer_meta_json: &str) {
        self.call_str("onConnected", peer_meta_json);
    }

    fn on_video_frame(&self, kind: u8, width: u32, height: u32, ts_ms: u32, payload: &[u8]) {
        let Ok(mut env) = self.vm.attach_current_thread() else {
            return;
        };
        let Ok(arr) = env.byte_array_from_slice(payload) else {
            return;
        };
        let arr_obj = JObject::from(arr);
        let _ = env.call_method(
            self.callback.as_obj(),
            "onVideoFrame",
            "(IIIJ[B)V",
            &[
                JValue::Int(i32::from(kind)),
                JValue::Int(width as i32),
                JValue::Int(height as i32),
                JValue::Long(i64::from(ts_ms)),
                JValue::Object(&arr_obj),
            ],
        );
    }

    fn on_telemetry(&self, telemetry_json: &str) {
        self.call_str("onTelemetry", telemetry_json);
    }

    fn on_error(&self, message: &str) {
        self.call_str("onError", message);
    }

    fn on_closed(&self, reason: &str) {
        self.call_str("onClosed", reason);
    }
}

fn jstr_to_string(env: &mut JNIEnv, s: JString) -> Option<String> {
    env.get_string(&s).ok().map(Into::into)
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_qlink_qlink_1ui_QlinkNativeBridge_nativeStartRemoteControl(
    mut env: JNIEnv,
    _cls: JClass,
    config_json: JString,
    callback: JObject,
) -> jlong {
    let Some(cfg_str) = jstr_to_string(&mut env, config_json) else {
        return 0;
    };
    let Ok(cfg) = serde_json::from_str::<RemoteSessionConfig>(&cfg_str) else {
        return 0;
    };
    let Ok(vm) = env.get_java_vm() else {
        return 0;
    };
    let Ok(global_cb) = env.new_global_ref(callback) else {
        return 0;
    };
    let cbs = Arc::new(JniCallbacks {
        vm,
        callback: global_cb,
    });
    session_manager().start_remote_control(cfg, cbs) as jlong
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_qlink_qlink_1ui_QlinkNativeBridge_nativeSendMouseMove(
    _env: JNIEnv,
    _cls: JClass,
    handle: jlong,
    x: jint,
    y: jint,
    relative: jboolean,
) -> jboolean {
    let ok = session_manager().send_mouse_move(handle as u64, x, y, relative != 0);
    u8::from(ok)
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_qlink_qlink_1ui_QlinkNativeBridge_nativeSendInputJson(
    mut env: JNIEnv,
    _cls: JClass,
    handle: jlong,
    json: JString,
) -> jboolean {
    let Some(s) = jstr_to_string(&mut env, json) else {
        return 0;
    };
    u8::from(session_manager().send_input_json(handle as u64, &s))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_qlink_qlink_1ui_QlinkNativeBridge_nativeSendPolicyJson(
    mut env: JNIEnv,
    _cls: JClass,
    handle: jlong,
    json: JString,
) -> jboolean {
    let Some(s) = jstr_to_string(&mut env, json) else {
        return 0;
    };
    u8::from(session_manager().send_policy_json(handle as u64, &s))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_qlink_qlink_1ui_QlinkNativeBridge_nativeRequestKeyframe(
    _env: JNIEnv,
    _cls: JClass,
    handle: jlong,
) -> jboolean {
    u8::from(session_manager().request_keyframe(handle as u64))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_qlink_qlink_1ui_QlinkNativeBridge_nativeStopSession(
    _env: JNIEnv,
    _cls: JClass,
    handle: jlong,
) -> jboolean {
    u8::from(session_manager().stop_session(handle as u64))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_qlink_qlink_1ui_QlinkNativeBridge_nativeDiscoverLan(
    env: JNIEnv,
    _cls: JClass,
    timeout_ms: jint,
) -> jstring {
    let json = discover_lan_json(timeout_ms.max(200) as u64);
    env.new_string(json)
        .map(|s| s.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_qlink_qlink_1ui_QlinkNativeBridge_nativeProbeDevice(
    mut env: JNIEnv,
    _cls: JClass,
    config_json: JString,
) -> jstring {
    let Some(cfg) = jstr_to_string(&mut env, config_json) else {
        return std::ptr::null_mut();
    };
    let json = probe_device_json(&cfg);
    env.new_string(json)
        .map(|s| s.into_raw())
        .unwrap_or(std::ptr::null_mut())
}
