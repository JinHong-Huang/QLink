import ApplicationServices
import Cocoa
import CoreGraphics
import FlutterMacOS
import desktop_multi_window

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    registerQlinkWindowChannel(controller: flutterViewController)

    FlutterMultiWindowPlugin.setOnWindowCreatedCallback { controller in
      RegisterGeneratedPlugins(registry: controller)
      registerQlinkWindowChannel(controller: controller)
    }

    super.awakeFromNib()
  }
}

private func registerQlinkWindowChannel(controller: FlutterViewController) {
  let channel = FlutterMethodChannel(
    name: "qlink/window",
    binaryMessenger: controller.engine.binaryMessenger
  )
  channel.setMethodCallHandler { [weak controller] call, result in
    DispatchQueue.main.async {
      let args = call.arguments as? [String: Any]
      switch call.method {
      case "checkMacPermissions":
        result([
          "screenRecording": CGPreflightScreenCaptureAccess(),
          "accessibility": AXIsProcessTrusted(),
        ])
        return
      case "requestScreenRecording":
        result(CGRequestScreenCaptureAccess())
        return
      case "openPrivacySettings":
        let pane = (args?["pane"] as? String) ?? "screen"
        let anchor = pane == "accessibility"
          ? "Privacy_Accessibility"
          : "Privacy_ScreenCapture"
        if let url = URL(
          string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)"
        ) {
          result(NSWorkspace.shared.open(url))
        } else {
          result(false)
        }
        return
      default:
        break
      }
      guard let window = controller?.view.window else {
        result(nil)
        return
      }
      switch call.method {
      case "setTitle":
        if let title = args?["title"] as? String {
          window.title = title
        }
        result(nil)
      case "setSize":
        let w = (args?["width"] as? NSNumber)?.doubleValue ?? 800
        let h = (args?["height"] as? NSNumber)?.doubleValue ?? 600
        let center = (args?["center"] as? NSNumber)?.boolValue ?? false
        window.setContentSize(NSSize(width: w, height: h))
        if center {
          window.center()
        }
        result(nil)
      case "focus":
        window.makeKeyAndOrderFront(nil)
        window.setIsVisible(true)
        NSApp.activate(ignoringOtherApps: true)
        result(nil)
      case "close":
        window.close()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
