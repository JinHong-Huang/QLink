#include "qlink_linux_remote.h"

#include <dlfcn.h>
#include <glib.h>
#include <limits.h>
#include <unistd.h>

#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

namespace {

using CStrCb = void (*)(void*, const char*);
using RgbaCb = void (*)(void*, uint32_t, uint32_t, const char*, const uint8_t*, size_t);
using StartRgbaFn = uint64_t (*)(const char*, void*, CStrCb, RgbaCb, CStrCb, CStrCb, CStrCb);
using StopFn = void (*)(uint64_t);
using MouseMoveFn = void (*)(uint64_t, int32_t, int32_t, bool);
using StrHandleFn = void (*)(uint64_t, const char*);
using KeyframeFn = void (*)(uint64_t);

struct QlinkFfiApi {
  bool loaded = false;
  void* lib = nullptr;
  std::string last_error;
  StartRgbaFn start_rgba = nullptr;
  StopFn stop_session = nullptr;
  MouseMoveFn send_mouse_move = nullptr;
  StrHandleFn send_input_json = nullptr;
  StrHandleFn send_policy_json = nullptr;
  KeyframeFn request_keyframe = nullptr;
};

static std::string DirNameOf(const std::string& p) {
  auto pos = p.find_last_of('/');
  if (pos == std::string::npos) return "";
  if (pos == 0) return "/";
  return p.substr(0, pos);
}

static void AppendAncestorLibCandidates(std::vector<std::string>& out,
                                        const std::string& start_dir) {
  std::string cur = start_dir;
  for (int i = 0; i < 12 && !cur.empty(); ++i) {
    out.push_back(cur + "/target/release/libqlink_ffi.so");
    out.push_back(cur + "/target/debug/libqlink_ffi.so");
    std::string parent = DirNameOf(cur);
    if (parent == cur) break;
    cur = parent;
  }
}

static const QlinkFfiApi& GetFfiApi() {
  static QlinkFfiApi api;
  static std::once_flag once;
  std::call_once(once, []() {
    std::vector<std::string> candidates;
    if (const char* env_dir = std::getenv("QLINK_BIN_DIR")) {
      if (*env_dir != '\0') {
        candidates.push_back(std::string(env_dir) + "/libqlink_ffi.so");
      }
    }
    char exe_buf[PATH_MAX] = {0};
    ssize_t exe_len = readlink("/proc/self/exe", exe_buf, sizeof(exe_buf) - 1);
    std::string exe_dir;
    if (exe_len > 0) {
      exe_buf[exe_len] = '\0';
      exe_dir = DirNameOf(std::string(exe_buf));
      if (!exe_dir.empty()) {
        candidates.push_back(exe_dir + "/libqlink_ffi.so");
        candidates.push_back(exe_dir + "/lib/libqlink_ffi.so");
      }
    }
    char cwd_buf[PATH_MAX] = {0};
    if (getcwd(cwd_buf, sizeof(cwd_buf)) != nullptr) {
      AppendAncestorLibCandidates(candidates, std::string(cwd_buf));
    }
    if (!exe_dir.empty()) {
      AppendAncestorLibCandidates(candidates, exe_dir);
    }

    std::string dl_errs;
    for (const auto& p : candidates) {
      if (access(p.c_str(), R_OK) == 0) {
        (void)dlerror();
        api.lib = dlopen(p.c_str(), RTLD_NOW | RTLD_LOCAL);
        if (api.lib != nullptr) break;
        const char* err = dlerror();
        if (err != nullptr) {
          dl_errs = err;
        }
      }
    }
    if (api.lib == nullptr) {
      (void)dlerror();
      api.lib = dlopen("libqlink_ffi.so", RTLD_NOW | RTLD_LOCAL);
      if (api.lib == nullptr) {
        const char* err = dlerror();
        if (err != nullptr && dl_errs.empty()) {
          dl_errs = err;
        }
        api.last_error = dl_errs.empty()
                             ? "dlopen(libqlink_ffi.so) returned null"
                             : dl_errs;
        return;
      }
    }

    api.start_rgba = reinterpret_cast<StartRgbaFn>(
        dlsym(api.lib, "qlink_ffi_start_session_rgba"));
    api.stop_session = reinterpret_cast<StopFn>(
        dlsym(api.lib, "qlink_ffi_stop_session"));
    api.send_mouse_move = reinterpret_cast<MouseMoveFn>(
        dlsym(api.lib, "qlink_ffi_send_mouse_move"));
    api.send_input_json = reinterpret_cast<StrHandleFn>(
        dlsym(api.lib, "qlink_ffi_send_input_json"));
    api.send_policy_json = reinterpret_cast<StrHandleFn>(
        dlsym(api.lib, "qlink_ffi_send_policy_json"));
    api.request_keyframe = reinterpret_cast<KeyframeFn>(
        dlsym(api.lib, "qlink_ffi_request_keyframe"));

    api.loaded = api.start_rgba && api.stop_session && api.send_mouse_move &&
                 api.send_input_json && api.send_policy_json && api.request_keyframe;
    if (!api.loaded) {
      api.last_error = "Missing required qlink_ffi_* symbols in libqlink_ffi.so";
    }
  });
  return api;
}

struct LinuxPixelBufferState {
  std::mutex mu;
  std::vector<uint8_t> staging_buf;
  std::vector<uint8_t> pending_buf;
  std::vector<uint8_t> front_buf;
  uint32_t pending_w = 0;
  uint32_t pending_h = 0;
  uint32_t front_w = 2;
  uint32_t front_h = 2;
  bool dirty = false;

  LinuxPixelBufferState() {
    // Seed a valid 2x2 #0F172A RGBA texture buffer so Flutter Linux
    // FlPixelBufferTexture::copy_pixels never returns FALSE with null GError
    // before the first remote frame is decoded.
    front_buf.resize(16);
    for (size_t i = 0; i < 4; ++i) {
      front_buf[i * 4 + 0] = 0x0F;
      front_buf[i * 4 + 1] = 0x17;
      front_buf[i * 4 + 2] = 0x2A;
      front_buf[i * 4 + 3] = 0xFF;
    }
  }
};

}  // namespace

struct _QlinkPixelBufferTexture {
  FlPixelBufferTexture parent_instance;
  std::shared_ptr<LinuxPixelBufferState>* state;
};

G_DECLARE_FINAL_TYPE(QlinkPixelBufferTexture,
                     qlink_pixel_buffer_texture,
                     QLINK,
                     PIXEL_BUFFER_TEXTURE,
                     FlPixelBufferTexture)

G_DEFINE_TYPE(QlinkPixelBufferTexture,
              qlink_pixel_buffer_texture,
              fl_pixel_buffer_texture_get_type())

static gboolean qlink_pixel_buffer_texture_copy_pixels(
    FlPixelBufferTexture* texture,
    const uint8_t** out_buffer,
    uint32_t* width,
    uint32_t* height,
    GError** error) {
  auto* self = QLINK_PIXEL_BUFFER_TEXTURE(texture);
  if (self == nullptr || self->state == nullptr || !(*self->state)) {
    if (error != nullptr) {
      g_set_error_literal(error, g_quark_from_static_string("qlink"), 1,
                          "Uninitialized pixel buffer state");
    }
    return FALSE;
  }
  auto& ps = *(*self->state);
  std::lock_guard<std::mutex> lock(ps.mu);
  if (ps.dirty && !ps.pending_buf.empty() && ps.pending_w > 0 &&
      ps.pending_h > 0) {
    size_t required =
        static_cast<size_t>(ps.pending_w) * static_cast<size_t>(ps.pending_h) * 4;
    if (ps.pending_buf.size() >= required) {
      ps.front_buf.swap(ps.pending_buf);
      ps.front_w = ps.pending_w;
      ps.front_h = ps.pending_h;
      ps.dirty = false;
    }
  }
  if (ps.front_buf.empty() || ps.front_w == 0 || ps.front_h == 0) {
    if (error != nullptr) {
      g_set_error_literal(error, g_quark_from_static_string("qlink"), 1,
                          "Empty pixel buffer");
    }
    return FALSE;
  }
  *out_buffer = ps.front_buf.data();
  *width = ps.front_w;
  *height = ps.front_h;
  return TRUE;
}

static void qlink_pixel_buffer_texture_finalize(GObject* object) {
  auto* self = QLINK_PIXEL_BUFFER_TEXTURE(object);
  delete self->state;
  self->state = nullptr;
  G_OBJECT_CLASS(qlink_pixel_buffer_texture_parent_class)->finalize(object);
}

static void qlink_pixel_buffer_texture_class_init(
    QlinkPixelBufferTextureClass* klass) {
  FL_PIXEL_BUFFER_TEXTURE_CLASS(klass)->copy_pixels =
      qlink_pixel_buffer_texture_copy_pixels;
  G_OBJECT_CLASS(klass)->finalize = qlink_pixel_buffer_texture_finalize;
}

static void qlink_pixel_buffer_texture_init(QlinkPixelBufferTexture* self) {
  self->state = new std::shared_ptr<LinuxPixelBufferState>(
      std::make_shared<LinuxPixelBufferState>());
}

namespace {

struct LinuxRemotePluginState;
struct LinuxRemoteSession;

struct IdleEventDispatch {
  std::weak_ptr<LinuxRemotePluginState> plugin;
  std::string type;
  uint64_t handle = 0;
  std::string payload;
  uint32_t width = 0;
  uint32_t height = 0;
  std::string codec_label;
  std::string level;
  bool cleanup = false;
};

struct LinuxRemotePluginState {
  FlTextureRegistrar* tex_registrar = nullptr;
  FlEventChannel* event_channel = nullptr;
  FlMethodChannel* method_channel = nullptr;
  std::atomic<bool> alive{true};
  std::mutex event_mu;
  bool listening = false;
  std::vector<IdleEventDispatch> pending_events;
  std::mutex sess_mu;
  std::unordered_map<uint64_t, std::shared_ptr<LinuxRemoteSession>> sessions;
};

struct QueuedLinuxEvent {
  std::string type;
  std::string payload;
  uint32_t width = 0;
  uint32_t height = 0;
  std::string codec_label;
  std::string level;
  bool cleanup = false;
};

struct LinuxRemoteSession {
  std::weak_ptr<LinuxRemotePluginState> plugin;
  QlinkPixelBufferTexture* texture = nullptr;
  std::shared_ptr<LinuxPixelBufferState> pixel_state;
  int64_t texture_id = -1;
  uint64_t handle = 0;
  std::mutex ready_mu;
  bool ready = false;
  std::vector<QueuedLinuxEvent> pending_before_ready;
  std::atomic<bool> frame_mark_queued{false};
  std::atomic<uint32_t> last_w{0};
  std::atomic<uint32_t> last_h{0};
  std::mutex codec_mu;
  std::string last_codec;
};

static int64_t GetMapInt(FlValue* args, const char* key, int64_t def = 0) {
  FlValue* v = fl_value_lookup_string(args, key);
  if (v == nullptr) return def;
  if (fl_value_get_type(v) == FL_VALUE_TYPE_INT) return fl_value_get_int(v);
  if (fl_value_get_type(v) == FL_VALUE_TYPE_FLOAT) {
    return static_cast<int64_t>(fl_value_get_float(v));
  }
  return def;
}

static bool GetMapBool(FlValue* args, const char* key, bool def = true) {
  FlValue* v = fl_value_lookup_string(args, key);
  if (v != nullptr && fl_value_get_type(v) == FL_VALUE_TYPE_BOOL) {
    return fl_value_get_bool(v);
  }
  return def;
}

static FlValue* BuildFlEventMap(const IdleEventDispatch& msg) {
  FlValue* map = fl_value_new_map();
  fl_value_set_string_take(map, "type", fl_value_new_string(msg.type.c_str()));
  fl_value_set_string_take(
      map, "handle", fl_value_new_int(static_cast<int64_t>(msg.handle)));
  if (msg.type == "connected" || msg.type == "telemetry") {
    fl_value_set_string_take(
        map, "payload", fl_value_new_string(msg.payload.c_str()));
  } else if (msg.type == "error") {
    fl_value_set_string_take(
        map, "message", fl_value_new_string(msg.payload.c_str()));
  } else if (msg.type == "closed") {
    fl_value_set_string_take(
        map, "reason", fl_value_new_string(msg.payload.c_str()));
  } else if (msg.type == "log") {
    fl_value_set_string_take(
        map, "level",
        fl_value_new_string(msg.level.empty() ? "info" : msg.level.c_str()));
    fl_value_set_string_take(
        map, "message", fl_value_new_string(msg.payload.c_str()));
  } else if (msg.type == "video_size") {
    fl_value_set_string_take(
        map, "width", fl_value_new_int(static_cast<int64_t>(msg.width)));
    fl_value_set_string_take(
        map, "height", fl_value_new_int(static_cast<int64_t>(msg.height)));
    fl_value_set_string_take(
        map, "codecLabel", fl_value_new_string(msg.codec_label.c_str()));
  }
  return map;
}

static gboolean IdleEmitEventCb(gpointer user_data) {
  std::unique_ptr<IdleEventDispatch> msg(
      static_cast<IdleEventDispatch*>(user_data));
  auto st = msg->plugin.lock();
  if (!st || !st->alive.load()) return G_SOURCE_REMOVE;

  {
    std::lock_guard<std::mutex> lock(st->event_mu);
    if (st->listening && st->event_channel != nullptr) {
      g_autoptr(FlValue) map = BuildFlEventMap(*msg);
      fl_event_channel_send(st->event_channel, map, nullptr, nullptr);
    } else if (st->pending_events.size() < 256) {
      st->pending_events.push_back(*msg);
    }
  }

  if (msg->cleanup) {
    std::shared_ptr<LinuxRemoteSession> removed;
    {
      std::lock_guard<std::mutex> lock(st->sess_mu);
      auto it = st->sessions.find(msg->handle);
      if (it != st->sessions.end()) {
        removed = std::move(it->second);
        st->sessions.erase(it);
      }
    }
    if (removed && removed->texture != nullptr) {
      if (st->tex_registrar != nullptr) {
        fl_texture_registrar_unregister_texture(
            st->tex_registrar, FL_TEXTURE(removed->texture));
      }
      g_object_unref(removed->texture);
      removed->texture = nullptr;
    }
  }
  return G_SOURCE_REMOVE;
}

static gboolean IdleMarkFrameCb(gpointer user_data) {
  auto* holder =
      static_cast<std::weak_ptr<LinuxRemoteSession>*>(user_data);
  auto sess = holder->lock();
  delete holder;
  if (!sess) return G_SOURCE_REMOVE;
  sess->frame_mark_queued.store(false);
  auto st = sess->plugin.lock();
  if (!st || !st->alive.load() || sess->texture == nullptr ||
      st->tex_registrar == nullptr) {
    return G_SOURCE_REMOVE;
  }
  fl_texture_registrar_mark_texture_frame_available(
      st->tex_registrar, FL_TEXTURE(sess->texture));
  return G_SOURCE_REMOVE;
}

static IdleEventDispatch MakeIdleDispatch(
    const std::shared_ptr<LinuxRemoteSession>& sess,
    uint64_t handle,
    const QueuedLinuxEvent& ev) {
  IdleEventDispatch d;
  d.plugin = sess->plugin;
  d.type = ev.type;
  d.handle = handle;
  d.payload = ev.payload;
  d.width = ev.width;
  d.height = ev.height;
  d.codec_label = ev.codec_label;
  d.level = ev.level;
  d.cleanup = ev.cleanup;
  return d;
}

static void PostEvent(const std::shared_ptr<LinuxRemoteSession>& sess,
                      const char* type,
                      const char* payload,
                      uint32_t w = 0,
                      uint32_t h = 0,
                      const char* codec_lbl = "",
                      bool cleanup = false,
                      const char* level = "info") {
  QueuedLinuxEvent ev;
  ev.type = type ? type : "";
  ev.payload = payload ? payload : "";
  ev.width = w;
  ev.height = h;
  ev.codec_label = codec_lbl ? codec_lbl : "";
  ev.level = level ? level : "info";
  ev.cleanup = cleanup;

  uint64_t handle = 0;
  {
    std::lock_guard<std::mutex> lock(sess->ready_mu);
    if (!sess->ready) {
      if (sess->pending_before_ready.size() < 256) {
        sess->pending_before_ready.push_back(std::move(ev));
      }
      return;
    }
    handle = sess->handle;
  }
  auto* d = new IdleEventDispatch(MakeIdleDispatch(sess, handle, ev));
  g_idle_add(IdleEmitEventCb, d);
}

static void OnFfiConnected(void* ud, const char* json) {
  auto* sp = static_cast<std::shared_ptr<LinuxRemoteSession>*>(ud);
  PostEvent(*sp, "connected", json);
}

static void OnFfiTelemetry(void* ud, const char* json) {
  auto* sp = static_cast<std::shared_ptr<LinuxRemoteSession>*>(ud);
  PostEvent(*sp, "telemetry", json);
}

static void OnFfiError(void* ud, const char* msg) {
  auto* sp = static_cast<std::shared_ptr<LinuxRemoteSession>*>(ud);
  PostEvent(*sp, "error", msg);
}

static void OnFfiClosed(void* ud, const char* reason) {
  auto* sp = static_cast<std::shared_ptr<LinuxRemoteSession>*>(ud);
  PostEvent(*sp, "closed", reason, 0, 0, "", true);
  delete sp;
}

static void OnFfiRgbaFrame(void* ud,
                           uint32_t w,
                           uint32_t h,
                           const char* codec_label,
                           const uint8_t* ptr,
                           size_t len) {
  auto* sp = static_cast<std::shared_ptr<LinuxRemoteSession>*>(ud);
  const auto& sess = *sp;
  auto ps = sess->pixel_state;
  if (!ps || ptr == nullptr || len == 0 || w == 0 || h == 0) return;

  ps->staging_buf.resize(len);
  std::memcpy(ps->staging_buf.data(), ptr, len);
  {
    std::lock_guard<std::mutex> lock(ps->mu);
    ps->pending_buf.swap(ps->staging_buf);
    ps->pending_w = w;
    ps->pending_h = h;
    ps->dirty = true;
  }
  if (!sess->frame_mark_queued.exchange(true)) {
    auto* weak_copy = new std::weak_ptr<LinuxRemoteSession>(sess);
    g_idle_add(IdleMarkFrameCb, weak_copy);
  }
  std::string lbl = codec_label ? codec_label : "H.264 SIMD";
  uint32_t prev_w = sess->last_w.exchange(w);
  uint32_t prev_h = sess->last_h.exchange(h);
  bool codec_changed = false;
  {
    std::lock_guard<std::mutex> lock(sess->codec_mu);
    if (sess->last_codec != lbl) {
      sess->last_codec = lbl;
      codec_changed = true;
    }
  }
  if (prev_w != w || prev_h != h || codec_changed) {
    PostEvent(sess, "video_size", "", w, h, lbl.c_str(), false);
  }
}

static FlMethodErrorResponse* OnEventsListen(FlEventChannel* channel,
                                             FlValue* args,
                                             gpointer user_data) {
  (void)channel;
  (void)args;
  auto* holder =
      static_cast<std::shared_ptr<LinuxRemotePluginState>*>(user_data);
  auto& st = *holder;
  std::vector<IdleEventDispatch> flushed;
  {
    std::lock_guard<std::mutex> lock(st->event_mu);
    st->listening = true;
    flushed.swap(st->pending_events);
  }
  if (st->event_channel != nullptr) {
    for (const auto& msg : flushed) {
      g_autoptr(FlValue) map = BuildFlEventMap(msg);
      fl_event_channel_send(st->event_channel, map, nullptr, nullptr);
    }
  }
  return nullptr;
}

static FlMethodErrorResponse* OnEventsCancel(FlEventChannel* channel,
                                             FlValue* args,
                                             gpointer user_data) {
  (void)channel;
  (void)args;
  auto* holder =
      static_cast<std::shared_ptr<LinuxRemotePluginState>*>(user_data);
  auto& st = *holder;
  std::lock_guard<std::mutex> lock(st->event_mu);
  st->listening = false;
  return nullptr;
}

static void OnMethodCall(FlMethodChannel* channel,
                         FlMethodCall* call,
                         gpointer user_data) {
  (void)channel;
  auto* holder =
      static_cast<std::shared_ptr<LinuxRemotePluginState>*>(user_data);
  auto& st = *holder;
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  g_autoptr(FlMethodResponse) response = nullptr;

  if (strcmp(method, "startRemoteControl") == 0) {
    const gchar* cfg_json = nullptr;
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* v = fl_value_lookup_string(args, "configJson");
      if (v != nullptr && fl_value_get_type(v) == FL_VALUE_TYPE_STRING) {
        cfg_json = fl_value_get_string(v);
      }
    }
    if (cfg_json == nullptr || *cfg_json == '\0') {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "INVALID_ARGS", "missing configJson", nullptr));
      fl_method_call_respond(call, response, nullptr);
      return;
    }
    const auto& api = GetFfiApi();
    if (!api.loaded) {
      std::string err_msg =
          "Unable to load libqlink_ffi.so (please run cargo build --workspace --release)";
      if (!api.last_error.empty()) {
        err_msg += ": " + api.last_error;
      }
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "FFI_MISSING", err_msg.c_str(), nullptr));
      fl_method_call_respond(call, response, nullptr);
      return;
    }

    auto* tex = QLINK_PIXEL_BUFFER_TEXTURE(
        g_object_new(qlink_pixel_buffer_texture_get_type(), nullptr));
    if (!fl_texture_registrar_register_texture(st->tex_registrar,
                                               FL_TEXTURE(tex))) {
      g_object_unref(tex);
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "TEXTURE_FAILED", "Failed to register Flutter texture", nullptr));
      fl_method_call_respond(call, response, nullptr);
      return;
    }
    int64_t tid = fl_texture_get_id(FL_TEXTURE(tex));

    auto sess = std::make_shared<LinuxRemoteSession>();
    sess->plugin = st;
    sess->texture = tex;
    sess->pixel_state = *tex->state;
    sess->texture_id = tid;

    auto* ud = new std::shared_ptr<LinuxRemoteSession>(sess);
    uint64_t handle = api.start_rgba(
        cfg_json, ud, OnFfiConnected, OnFfiRgbaFrame, OnFfiTelemetry,
        OnFfiError, OnFfiClosed);
    if (handle == 0) {
      delete ud;
      fl_texture_registrar_unregister_texture(st->tex_registrar, FL_TEXTURE(tex));
      g_object_unref(tex);
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "START_FAILED", "Invalid session configuration", nullptr));
      fl_method_call_respond(call, response, nullptr);
      return;
    }

    {
      std::lock_guard<std::mutex> lock(st->sess_mu);
      st->sessions[handle] = sess;
    }
    std::vector<QueuedLinuxEvent> queued;
    {
      std::lock_guard<std::mutex> lock(sess->ready_mu);
      sess->handle = handle;
      sess->ready = true;
      queued.swap(sess->pending_before_ready);
    }
    for (const auto& ev : queued) {
      auto* d = new IdleEventDispatch(MakeIdleDispatch(sess, handle, ev));
      g_idle_add(IdleEmitEventCb, d);
    }

    g_autoptr(FlValue) res = fl_value_new_map();
    fl_value_set_string_take(res, "handle",
                             fl_value_new_int(static_cast<int64_t>(handle)));
    fl_value_set_string_take(res, "textureId", fl_value_new_int(tid));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(res));
  } else if (strcmp(method, "stopRemoteControl") == 0 && args != nullptr) {
    uint64_t handle = static_cast<uint64_t>(GetMapInt(args, "handle", 0));
    const auto& api = GetFfiApi();
    if (handle != 0 && api.loaded) {
      api.stop_session(handle);
    }
    std::shared_ptr<LinuxRemoteSession> removed;
    {
      std::lock_guard<std::mutex> lock(st->sess_mu);
      auto it = st->sessions.find(handle);
      if (it != st->sessions.end()) {
        removed = std::move(it->second);
        st->sessions.erase(it);
      }
    }
    if (removed && removed->texture != nullptr) {
      if (st->tex_registrar != nullptr) {
        fl_texture_registrar_unregister_texture(
            st->tex_registrar, FL_TEXTURE(removed->texture));
      }
      g_object_unref(removed->texture);
      removed->texture = nullptr;
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(method, "sendMouseMove") == 0 && args != nullptr) {
    uint64_t handle = static_cast<uint64_t>(GetMapInt(args, "handle", 0));
    int32_t x = static_cast<int32_t>(GetMapInt(args, "x", 0));
    int32_t y = static_cast<int32_t>(GetMapInt(args, "y", 0));
    bool rel = GetMapBool(args, "relative", true);
    const auto& api = GetFfiApi();
    if (handle != 0 && api.loaded) api.send_mouse_move(handle, x, y, rel);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(method, "sendInput") == 0 && args != nullptr) {
    uint64_t handle = static_cast<uint64_t>(GetMapInt(args, "handle", 0));
    FlValue* jv = fl_value_lookup_string(args, "json");
    const auto& api = GetFfiApi();
    if (handle != 0 && api.loaded && jv != nullptr &&
        fl_value_get_type(jv) == FL_VALUE_TYPE_STRING) {
      api.send_input_json(handle, fl_value_get_string(jv));
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(method, "sendPolicy") == 0 && args != nullptr) {
    uint64_t handle = static_cast<uint64_t>(GetMapInt(args, "handle", 0));
    FlValue* jv = fl_value_lookup_string(args, "json");
    const auto& api = GetFfiApi();
    if (handle != 0 && api.loaded && jv != nullptr &&
        fl_value_get_type(jv) == FL_VALUE_TYPE_STRING) {
      api.send_policy_json(handle, fl_value_get_string(jv));
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(method, "requestKeyframe") == 0 && args != nullptr) {
    uint64_t handle = static_cast<uint64_t>(GetMapInt(args, "handle", 0));
    const auto& api = GetFfiApi();
    if (handle != 0 && api.loaded) api.request_keyframe(handle);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  fl_method_call_respond(call, response, nullptr);
}

static void DestroyPluginHolder(gpointer data) {
  auto* holder = static_cast<std::shared_ptr<LinuxRemotePluginState>*>(data);
  auto& st = *holder;
  st->alive.store(false);
  const auto& api = GetFfiApi();
  std::unordered_map<uint64_t, std::shared_ptr<LinuxRemoteSession>> copy;
  {
    std::lock_guard<std::mutex> lock(st->sess_mu);
    copy.swap(st->sessions);
  }
  for (auto& kv : copy) {
    if (api.loaded && kv.first != 0) api.stop_session(kv.first);
    if (kv.second && kv.second->texture != nullptr) {
      if (st->tex_registrar != nullptr) {
        fl_texture_registrar_unregister_texture(
            st->tex_registrar, FL_TEXTURE(kv.second->texture));
      }
      g_object_unref(kv.second->texture);
      kv.second->texture = nullptr;
    }
  }
  g_clear_object(&st->tex_registrar);
  g_clear_object(&st->method_channel);
  g_clear_object(&st->event_channel);
  delete holder;
}

}  // namespace

void register_qlink_desktop_remote(FlPluginRegistry* registry) {
  g_autoptr(FlPluginRegistrar) registrar =
      fl_plugin_registry_get_registrar_for_plugin(registry, "QlinkDesktopRemote");
  FlView* view = fl_plugin_registrar_get_view(registrar);
  FlBinaryMessenger* messenger = fl_plugin_registrar_get_messenger(registrar);
  FlTextureRegistrar* tex_reg =
      fl_plugin_registrar_get_texture_registrar(registrar);
  if (view == nullptr || messenger == nullptr || tex_reg == nullptr) return;

  auto state = std::make_shared<LinuxRemotePluginState>();
  state->tex_registrar = FL_TEXTURE_REGISTRAR(g_object_ref(tex_reg));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  state->method_channel = fl_method_channel_new(
      messenger, "qlink/desktop_remote", FL_METHOD_CODEC(codec));
  state->event_channel = fl_event_channel_new(
      messenger, "qlink/desktop_remote_events", FL_METHOD_CODEC(codec));

  auto* holder_for_method = new std::shared_ptr<LinuxRemotePluginState>(state);
  auto* holder_for_events = new std::shared_ptr<LinuxRemotePluginState>(state);
  auto* holder_for_view = new std::shared_ptr<LinuxRemotePluginState>(state);

  fl_method_channel_set_method_call_handler(
      state->method_channel, OnMethodCall, holder_for_method,
      [](gpointer p) {
        delete static_cast<std::shared_ptr<LinuxRemotePluginState>*>(p);
      });
  fl_event_channel_set_stream_handlers(
      state->event_channel, OnEventsListen, OnEventsCancel, holder_for_events,
      [](gpointer p) {
        delete static_cast<std::shared_ptr<LinuxRemotePluginState>*>(p);
      });

  g_object_set_data_full(G_OBJECT(view), "qlink_linux_remote_state",
                         holder_for_view, DestroyPluginHolder);
}
