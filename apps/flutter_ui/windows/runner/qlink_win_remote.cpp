#include "qlink_win_remote.h"

#include <flutter/event_channel.h>
#include <flutter/event_stream_handler_functions.h>
#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>

#include <atomic>
#include <cstdint>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

namespace {

constexpr UINT kWmQlinkRemoteEvent = WM_APP + 177;

using CStrCb = void (*)(void*, const char*);
using RgbaCb = void (*)(void*, uint32_t, uint32_t, const char*, const uint8_t*, size_t);
using StartRgbaFn = uint64_t (*)(const char*, void*, CStrCb, RgbaCb, CStrCb, CStrCb, CStrCb);
using StopFn = void (*)(uint64_t);
using MouseMoveFn = void (*)(uint64_t, int32_t, int32_t, bool);
using StrHandleFn = void (*)(uint64_t, const char*);
using KeyframeFn = void (*)(uint64_t);

struct QlinkWinFfiApi {
  bool loaded = false;
  HMODULE dll = nullptr;
  StartRgbaFn start_rgba = nullptr;
  StopFn stop_session = nullptr;
  MouseMoveFn send_mouse_move = nullptr;
  StrHandleFn send_input_json = nullptr;
  StrHandleFn send_policy_json = nullptr;
  KeyframeFn request_keyframe = nullptr;
  std::string last_error;
};

static std::wstring DirNameW(const std::wstring& p) {
  auto pos = p.find_last_of(L"\\/");
  if (pos == std::wstring::npos) return L"";
  return p.substr(0, pos);
}

static void AppendAncestorDllCandidates(std::vector<std::wstring>& out,
                                        const std::wstring& start_dir) {
  std::wstring cur = start_dir;
  for (int i = 0; i < 12 && !cur.empty(); ++i) {
    out.push_back(cur + L"\\target\\release\\qlink_ffi.dll");
    out.push_back(cur + L"\\target\\debug\\qlink_ffi.dll");
    std::wstring parent = DirNameW(cur);
    if (parent == cur) break;
    cur = parent;
  }
}

static QlinkWinFfiApi GetWinFfiApi() {
  static std::mutex api_mu;
  static QlinkWinFfiApi api;
  std::lock_guard<std::mutex> lock(api_mu);
  if (api.loaded) {
    return api;
  }

  api.last_error.clear();
  std::vector<std::wstring> candidates;
  wchar_t env_buf[MAX_PATH] = {0};
  DWORD env_len = ::GetEnvironmentVariableW(L"QLINK_BIN_DIR", env_buf, MAX_PATH);
  if (env_len > 0 && env_len < MAX_PATH) {
    candidates.push_back(std::wstring(env_buf) + L"\\qlink_ffi.dll");
  }
  wchar_t exe_buf[MAX_PATH] = {0};
  DWORD exe_len = ::GetModuleFileNameW(nullptr, exe_buf, MAX_PATH);
  std::wstring exe_dir;
  if (exe_len > 0 && exe_len < MAX_PATH) {
    exe_dir = DirNameW(std::wstring(exe_buf, exe_len));
    if (!exe_dir.empty()) {
      candidates.push_back(exe_dir + L"\\qlink_ffi.dll");
    }
  }
  wchar_t cwd_buf[MAX_PATH] = {0};
  DWORD cwd_len = ::GetCurrentDirectoryW(MAX_PATH, cwd_buf);
  if (cwd_len > 0 && cwd_len < MAX_PATH) {
    AppendAncestorDllCandidates(candidates, std::wstring(cwd_buf, cwd_len));
  }
  if (!exe_dir.empty()) {
    AppendAncestorDllCandidates(candidates, exe_dir);
  }

  DWORD last_win_err = ERROR_MOD_NOT_FOUND;
  for (const auto& path : candidates) {
    DWORD attrs = ::GetFileAttributesW(path.c_str());
    if (attrs != INVALID_FILE_ATTRIBUTES) {
      api.dll = ::LoadLibraryExW(path.c_str(), nullptr,
                                 LOAD_WITH_ALTERED_SEARCH_PATH);
      if (api.dll != nullptr) break;
      last_win_err = ::GetLastError();
    }
  }
  if (api.dll == nullptr) {
    api.dll = ::LoadLibraryW(L"qlink_ffi.dll");
    if (api.dll == nullptr) {
      DWORD fallback_err = ::GetLastError();
      if (last_win_err == ERROR_MOD_NOT_FOUND || fallback_err != 0) {
        last_win_err = fallback_err;
      }
      api.last_error = "LoadLibrary failed (Win32 error " +
                       std::to_string(last_win_err) + ")";
      return api;
    }
  }

  api.start_rgba = reinterpret_cast<StartRgbaFn>(
      ::GetProcAddress(api.dll, "qlink_ffi_start_session_rgba"));
  api.stop_session = reinterpret_cast<StopFn>(
      ::GetProcAddress(api.dll, "qlink_ffi_stop_session"));
  api.send_mouse_move = reinterpret_cast<MouseMoveFn>(
      ::GetProcAddress(api.dll, "qlink_ffi_send_mouse_move"));
  api.send_input_json = reinterpret_cast<StrHandleFn>(
      ::GetProcAddress(api.dll, "qlink_ffi_send_input_json"));
  api.send_policy_json = reinterpret_cast<StrHandleFn>(
      ::GetProcAddress(api.dll, "qlink_ffi_send_policy_json"));
  api.request_keyframe = reinterpret_cast<KeyframeFn>(
      ::GetProcAddress(api.dll, "qlink_ffi_request_keyframe"));

  api.loaded = api.start_rgba && api.stop_session && api.send_mouse_move &&
               api.send_input_json && api.send_policy_json && api.request_keyframe;
  if (!api.loaded) {
    DWORD sym_err = ::GetLastError();
    api.last_error = "GetProcAddress failed (Win32 error " +
                     std::to_string(sym_err) + ")";
    ::FreeLibrary(api.dll);
    api.dll = nullptr;
    api.start_rgba = nullptr;
    api.stop_session = nullptr;
    api.send_mouse_move = nullptr;
    api.send_input_json = nullptr;
    api.send_policy_json = nullptr;
    api.request_keyframe = nullptr;
  }
  return api;
}

struct QueuedWinEvent {
  std::string type;
  uint64_t handle = 0;
  std::string payload;
  uint32_t width = 0;
  uint32_t height = 0;
  std::string codec_label;
  bool cleanup = false;
};

struct WinPixelBufferState {
  std::mutex mu;
  std::vector<uint8_t> pending_buf;
  std::vector<uint8_t> front_buf;
  uint32_t pending_w = 0;
  uint32_t pending_h = 0;
  uint32_t front_w = 0;
  uint32_t front_h = 0;
  bool dirty = false;
  FlutterDesktopPixelBuffer desktop_buf{};
};

class QlinkWinRemotePlugin;

struct WinRemoteSession {
  std::weak_ptr<QlinkWinRemotePlugin> plugin;
  std::shared_ptr<WinPixelBufferState> px = std::make_shared<WinPixelBufferState>();
  std::unique_ptr<flutter::TextureVariant> texture_variant;
  int64_t texture_id = -1;
  uint64_t handle = 0;
  std::atomic<uint32_t> last_w{0};
  std::atomic<uint32_t> last_h{0};
  std::string last_codec;
};

class QlinkWinRemotePlugin
    : public flutter::Plugin,
      public std::enable_shared_from_this<QlinkWinRemotePlugin> {
 public:
  QlinkWinRemotePlugin(flutter::PluginRegistrarWindows* registrar, HWND hwnd)
      : registrar_(registrar),
        tex_registrar_(registrar->texture_registrar()),
        hwnd_(hwnd) {
    method_ch_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
        registrar->messenger(), "qlink/desktop_remote",
        &flutter::StandardMethodCodec::GetInstance());
    event_ch_ = std::make_unique<flutter::EventChannel<flutter::EncodableValue>>(
        registrar->messenger(), "qlink/desktop_remote_events",
        &flutter::StandardMethodCodec::GetInstance());

    win_proc_id_ = registrar->RegisterTopLevelWindowProcDelegate(
        [this](HWND h, UINT msg, WPARAM wp, LPARAM lp) -> std::optional<LRESULT> {
          (void)h;
          (void)wp;
          (void)lp;
          if (msg == kWmQlinkRemoteEvent) {
            DrainQueuedEvents();
            return 0;
          }
          return std::nullopt;
        });
  }

  void BindChannels() {
    auto weak = weak_from_this();
    method_ch_->SetMethodCallHandler(
        [weak](const flutter::MethodCall<flutter::EncodableValue>& call,
               std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                   result) {
          if (auto self = weak.lock()) {
            self->HandleMethod(call, std::move(result));
          } else {
            result->Error("DISPOSED", "Plugin disposed");
          }
        });

    auto stream_handler =
        std::make_unique<flutter::StreamHandlerFunctions<flutter::EncodableValue>>(
            [weak](const flutter::EncodableValue*,
                   std::unique_ptr<flutter::EventSink<flutter::EncodableValue>>&& sink)
                -> std::unique_ptr<flutter::StreamHandlerError<flutter::EncodableValue>> {
              if (auto self = weak.lock()) {
                self->event_sink_ = std::move(sink);
              }
              return nullptr;
            },
            [weak](const flutter::EncodableValue*)
                -> std::unique_ptr<flutter::StreamHandlerError<flutter::EncodableValue>> {
              if (auto self = weak.lock()) {
                self->event_sink_.reset();
              }
              return nullptr;
            });
    event_ch_->SetStreamHandler(std::move(stream_handler));
  }

  ~QlinkWinRemotePlugin() override {
    if (method_ch_) {
      method_ch_->SetMethodCallHandler(nullptr);
    }
    if (event_ch_) {
      event_ch_->SetStreamHandler(nullptr);
    }
    event_sink_.reset();
    if (registrar_ != nullptr && win_proc_id_ >= 0) {
      registrar_->UnregisterTopLevelWindowProcDelegate(win_proc_id_);
      win_proc_id_ = -1;
    }
    const auto api = GetWinFfiApi();
    std::unordered_map<uint64_t, std::shared_ptr<WinRemoteSession>> copy;
    {
      std::lock_guard<std::mutex> lock(sess_mu_);
      copy.swap(sessions_);
    }
    for (auto& kv : copy) {
      if (api.loaded && kv.first != 0) api.stop_session(kv.first);
      if (kv.second && kv.second->texture_id >= 0 && tex_registrar_ != nullptr) {
        tex_registrar_->UnregisterTexture(kv.second->texture_id);
      }
    }
  }

  void EnqueueEvent(QueuedWinEvent ev) {
    {
      std::lock_guard<std::mutex> lock(event_mu_);
      event_queue_.push_back(std::move(ev));
    }
    if (::IsWindow(hwnd_)) {
      ::PostMessageW(hwnd_, kWmQlinkRemoteEvent, 0, 0);
    }
  }

  void MarkTextureReady(int64_t tid) {
    if (tex_registrar_ != nullptr && tid >= 0) {
      tex_registrar_->MarkTextureFrameAvailable(tid);
    }
  }

 private:
  void DrainQueuedEvents() {
    std::deque<QueuedWinEvent> pending;
    {
      std::lock_guard<std::mutex> lock(event_mu_);
      pending.swap(event_queue_);
    }
    for (const auto& ev : pending) {
      if (event_sink_) {
        flutter::EncodableMap m;
        m[flutter::EncodableValue("type")] = flutter::EncodableValue(ev.type);
        m[flutter::EncodableValue("handle")] =
            flutter::EncodableValue(static_cast<int64_t>(ev.handle));
        if (ev.type == "connected" || ev.type == "telemetry") {
          m[flutter::EncodableValue("payload")] =
              flutter::EncodableValue(ev.payload);
        } else if (ev.type == "error") {
          m[flutter::EncodableValue("message")] =
              flutter::EncodableValue(ev.payload);
        } else if (ev.type == "closed") {
          m[flutter::EncodableValue("reason")] =
              flutter::EncodableValue(ev.payload);
        } else if (ev.type == "video_size") {
          m[flutter::EncodableValue("width")] =
              flutter::EncodableValue(static_cast<int64_t>(ev.width));
          m[flutter::EncodableValue("height")] =
              flutter::EncodableValue(static_cast<int64_t>(ev.height));
          m[flutter::EncodableValue("codecLabel")] =
              flutter::EncodableValue(ev.codec_label);
        }
        event_sink_->Success(flutter::EncodableValue(m));
      }
      if (ev.cleanup) {
        std::shared_ptr<WinRemoteSession> removed;
        {
          std::lock_guard<std::mutex> lock(sess_mu_);
          auto it = sessions_.find(ev.handle);
          if (it != sessions_.end()) {
            removed = std::move(it->second);
            sessions_.erase(it);
          }
        }
        if (removed && removed->texture_id >= 0 && tex_registrar_ != nullptr) {
          tex_registrar_->UnregisterTexture(removed->texture_id);
        }
      }
    }
  }

  static int64_t ReadInt(const flutter::EncodableMap* m, const char* k, int64_t def = 0) {
    if (!m) return def;
    auto it = m->find(flutter::EncodableValue(k));
    if (it == m->end()) return def;
    if (const auto* i = std::get_if<int32_t>(&it->second)) return *i;
    if (const auto* l = std::get_if<int64_t>(&it->second)) return *l;
    if (const auto* d = std::get_if<double>(&it->second)) return static_cast<int64_t>(*d);
    return def;
  }

  static bool ReadBool(const flutter::EncodableMap* m, const char* k, bool def = true) {
    if (!m) return def;
    auto it = m->find(flutter::EncodableValue(k));
    if (it == m->end()) return def;
    if (const auto* b = std::get_if<bool>(&it->second)) return *b;
    return def;
  }

  static std::string ReadStr(const flutter::EncodableMap* m, const char* k) {
    if (!m) return "";
    auto it = m->find(flutter::EncodableValue(k));
    if (it == m->end()) return "";
    if (const auto* s = std::get_if<std::string>(&it->second)) return *s;
    return "";
  }

  void HandleMethod(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  flutter::PluginRegistrarWindows* registrar_;
  flutter::TextureRegistrar* tex_registrar_;
  HWND hwnd_;
  int win_proc_id_ = -1;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> method_ch_;
  std::unique_ptr<flutter::EventChannel<flutter::EncodableValue>> event_ch_;
  std::mutex event_mu_;
  std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> event_sink_;
  std::deque<QueuedWinEvent> event_queue_;
  std::mutex sess_mu_;
  std::unordered_map<uint64_t, std::shared_ptr<WinRemoteSession>> sessions_;
};

class OwningPluginWrapper : public flutter::Plugin {
 public:
  explicit OwningPluginWrapper(std::shared_ptr<QlinkWinRemotePlugin> inner)
      : inner_(std::move(inner)) {}
  std::shared_ptr<QlinkWinRemotePlugin> inner_;
};

static void OnWinConnected(void* ud, const char* json) {
  auto* sp = static_cast<std::shared_ptr<WinRemoteSession>*>(ud);
  if (auto p = (*sp)->plugin.lock()) {
    p->EnqueueEvent({"connected", (*sp)->handle, json ? json : ""});
  }
}

static void OnWinTelemetry(void* ud, const char* json) {
  auto* sp = static_cast<std::shared_ptr<WinRemoteSession>*>(ud);
  if (auto p = (*sp)->plugin.lock()) {
    p->EnqueueEvent({"telemetry", (*sp)->handle, json ? json : ""});
  }
}

static void OnWinError(void* ud, const char* msg) {
  auto* sp = static_cast<std::shared_ptr<WinRemoteSession>*>(ud);
  if (auto p = (*sp)->plugin.lock()) {
    p->EnqueueEvent({"error", (*sp)->handle, msg ? msg : ""});
  }
}

static void OnWinClosed(void* ud, const char* reason) {
  auto* sp = static_cast<std::shared_ptr<WinRemoteSession>*>(ud);
  if (auto p = (*sp)->plugin.lock()) {
    p->EnqueueEvent({"closed", (*sp)->handle, reason ? reason : "", 0, 0, "", true});
  }
  delete sp;
}

static void OnWinRgbaFrame(void* ud,
                           uint32_t w,
                           uint32_t h,
                           const char* codec_label,
                           const uint8_t* ptr,
                           size_t len) {
  auto* sp = static_cast<std::shared_ptr<WinRemoteSession>*>(ud);
  const auto& sess = *sp;
  if (ptr == nullptr || len == 0) return;

  {
    std::lock_guard<std::mutex> lock(sess->px->mu);
    sess->px->pending_buf.assign(ptr, ptr + len);
    sess->px->pending_w = w;
    sess->px->pending_h = h;
    sess->px->dirty = true;
  }
  if (auto p = sess->plugin.lock()) {
    p->MarkTextureReady(sess->texture_id);
    std::string lbl = codec_label ? codec_label : "H.264 SIMD";
    uint32_t pw = sess->last_w.exchange(w);
    uint32_t ph = sess->last_h.exchange(h);
    if (pw != w || ph != h || sess->last_codec != lbl) {
      sess->last_codec = lbl;
      p->EnqueueEvent({"video_size", sess->handle, "", w, h, lbl, false});
    }
  }
}

void QlinkWinRemotePlugin::HandleMethod(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
  const auto& method = call.method_name();
  const auto api = GetWinFfiApi();

  if (method == "startRemoteControl") {
    std::string cfg = ReadStr(args, "configJson");
    if (cfg.empty()) {
      result->Error("INVALID_ARGS", "missing configJson");
      return;
    }
    if (!api.loaded) {
      std::string err = "Unable to load qlink_ffi.dll";
      if (!api.last_error.empty()) {
        err += ": " + api.last_error;
      }
      result->Error("FFI_MISSING", err);
      return;
    }
    if (tex_registrar_ == nullptr) {
      result->Error("TEXTURE_UNAVAILABLE", "Flutter TextureRegistrar is null");
      return;
    }
    auto sess = std::make_shared<WinRemoteSession>();
    sess->plugin = weak_from_this();
    auto px = sess->px;
    sess->texture_variant = std::make_unique<flutter::TextureVariant>(
        flutter::PixelBufferTexture(
            [px](size_t, size_t) -> const FlutterDesktopPixelBuffer* {
              std::lock_guard<std::mutex> lock(px->mu);
              if (px->dirty && !px->pending_buf.empty() && px->pending_w > 0 &&
                  px->pending_h > 0) {
                px->front_buf.swap(px->pending_buf);
                px->front_w = px->pending_w;
                px->front_h = px->pending_h;
                px->dirty = false;
              }
              if (px->front_buf.empty() || px->front_w == 0 || px->front_h == 0) {
                return nullptr;
              }
              px->desktop_buf.buffer = px->front_buf.data();
              px->desktop_buf.width = px->front_w;
              px->desktop_buf.height = px->front_h;
              px->desktop_buf.release_callback = nullptr;
              px->desktop_buf.release_context = nullptr;
              return &px->desktop_buf;
            }));
    sess->texture_id =
        tex_registrar_->RegisterTexture(sess->texture_variant.get());
    if (sess->texture_id < 0) {
      result->Error("TEXTURE_FAILED", "Failed to register PixelBufferTexture");
      return;
    }

    auto* ud = new std::shared_ptr<WinRemoteSession>(sess);
    uint64_t handle = api.start_rgba(
        cfg.c_str(), ud, OnWinConnected, OnWinRgbaFrame, OnWinTelemetry,
        OnWinError, OnWinClosed);
    if (handle == 0) {
      delete ud;
      tex_registrar_->UnregisterTexture(sess->texture_id);
      result->Error("START_FAILED", "Invalid session configuration");
      return;
    }
    sess->handle = handle;
    {
      std::lock_guard<std::mutex> lock(sess_mu_);
      sessions_[handle] = sess;
    }
    flutter::EncodableMap res;
    res[flutter::EncodableValue("handle")] =
        flutter::EncodableValue(static_cast<int64_t>(handle));
    res[flutter::EncodableValue("textureId")] =
        flutter::EncodableValue(sess->texture_id);
    result->Success(flutter::EncodableValue(res));
  } else if (method == "stopRemoteControl") {
    uint64_t handle = static_cast<uint64_t>(ReadInt(args, "handle", 0));
    if (handle != 0 && api.loaded) api.stop_session(handle);
    std::shared_ptr<WinRemoteSession> removed;
    {
      std::lock_guard<std::mutex> lock(sess_mu_);
      auto it = sessions_.find(handle);
      if (it != sessions_.end()) {
        removed = std::move(it->second);
        sessions_.erase(it);
      }
    }
    if (removed && removed->texture_id >= 0 && tex_registrar_ != nullptr) {
      tex_registrar_->UnregisterTexture(removed->texture_id);
    }
    result->Success();
  } else if (method == "sendMouseMove") {
    uint64_t handle = static_cast<uint64_t>(ReadInt(args, "handle", 0));
    int32_t x = static_cast<int32_t>(ReadInt(args, "x", 0));
    int32_t y = static_cast<int32_t>(ReadInt(args, "y", 0));
    bool rel = ReadBool(args, "relative", true);
    if (handle != 0 && api.loaded) api.send_mouse_move(handle, x, y, rel);
    result->Success();
  } else if (method == "sendInput") {
    uint64_t handle = static_cast<uint64_t>(ReadInt(args, "handle", 0));
    std::string j = ReadStr(args, "json");
    if (handle != 0 && api.loaded && !j.empty()) {
      api.send_input_json(handle, j.c_str());
    }
    result->Success();
  } else if (method == "sendPolicy") {
    uint64_t handle = static_cast<uint64_t>(ReadInt(args, "handle", 0));
    std::string j = ReadStr(args, "json");
    if (handle != 0 && api.loaded && !j.empty()) {
      api.send_policy_json(handle, j.c_str());
    }
    result->Success();
  } else if (method == "requestKeyframe") {
    uint64_t handle = static_cast<uint64_t>(ReadInt(args, "handle", 0));
    if (handle != 0 && api.loaded) api.request_keyframe(handle);
    result->Success();
  } else {
    result->NotImplemented();
  }
}

}  // namespace

void RegisterQlinkDesktopRemote(flutter::FlutterViewController* controller) {
  if (controller == nullptr || controller->engine() == nullptr ||
      controller->view() == nullptr) {
    return;
  }
  auto reg_ref = controller->engine()->GetRegistrarForPlugin("QlinkWinRemote");
  if (reg_ref == nullptr) return;
  auto* registrar =
      flutter::PluginRegistrarManager::GetInstance()
          ->GetRegistrar<flutter::PluginRegistrarWindows>(reg_ref);
  if (registrar == nullptr) return;
  HWND hwnd = ::GetAncestor(controller->view()->GetNativeWindow(), GA_ROOT);
  auto plugin = std::make_shared<QlinkWinRemotePlugin>(registrar, hwnd);
  plugin->BindChannels();
  registrar->AddPlugin(std::make_unique<OwningPluginWrapper>(std::move(plugin)));
}
