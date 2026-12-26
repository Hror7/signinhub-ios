import UIKit
import WebKit

@MainActor
final class MainViewController: UIViewController, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    private var webView: WKWebView!

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "签到中心"
        navigationController?.setNavigationBarHidden(true, animated: false)
        Notify.requestPermission()

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        // Bridge compatible with the original web UI expectations:
        // window.SignHubApi.requestAsync(id, method, path, body) and .request(...)
        let shim = """
        window.SignHubApi = {
          request: function(method, path, body) {
            return window.webkit.messageHandlers.api.postMessage({method: method, path: path, body: body || ""});
          },
          requestAsync: function(id, method, path, body) {
            window.webkit.messageHandlers.api.postMessage({method: method, path: path, body: body || ""})
              .then(function(r){ if (window.__signhubReply) window.__signhubReply(id, r); })
              .catch(function(e){ if (window.__signhubReply) window.__signhubReply(id, JSON.stringify({ok:false,error:String(e)})); });
          },
          openLogin: function(p){ window.webkit.messageHandlers.action.postMessage({action:"openLogin", provider:p}); },
          openAccounts: function(){ window.webkit.messageHandlers.action.postMessage({action:"openAccounts"}); },
          openMultiAccounts: function(p){ window.webkit.messageHandlers.action.postMessage({action:"openMultiAccounts", provider:p}); },
          openAccessibility: function(){ window.webkit.messageHandlers.action.postMessage({action:"noop", msg:"iOS 不需要无障碍权限"}); },
          openBatterySettings: function(){ window.webkit.messageHandlers.action.postMessage({action:"noop", msg:"iOS 无电池优化设置；请用快捷指令自动化定时打开本 App"}); },
          openExactAlarmSettings: function(){ window.webkit.messageHandlers.action.postMessage({action:"noop", msg:"iOS 无精确闹钟权限；已用每日提醒通知 + 后台刷新替代"}); },
          openAutoStartSettings: function(){ window.webkit.messageHandlers.action.postMessage({action:"noop", msg:"iOS 无开机自启；请用快捷指令自动化定时打开本 App"}); },
          runAutoNow: function(){ window.webkit.messageHandlers.action.postMessage({action:"runAutoNow"}); },
          toast: function(m){ window.webkit.messageHandlers.action.postMessage({action:"toast", msg:m}); },
          setSystemBars: function(light){},
          insets: function(){ return JSON.stringify({top: 47, bottom: 34, cutout: 0, sdk: 16}); },
          sysDark: function(){ return "1"; },
          bgStatus: function(){ return JSON.stringify({sdk: 16, exact_ok: false, battery_ok: true, next_pick: 0}); },
          resetCreds: function(p){ window.webkit.messageHandlers.action.postMessage({action:"noop", msg:"凭据在配置页删除账号即可清除"}); }
        };
        window.__signhubPending = {};
        window.__signhubReply = function(id, payload) {
          var cb = window.__signhubPending[id];
          if (cb) { delete window.__signhubPending[id]; cb(payload); }
        };
        """
        config.userContentController.addUserScript(
            WKUserScript(source: shim, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "api")
        config.userContentController.addScriptMessageHandler(ActionHandler(owner: self), contentWorld: .page, name: "action")

        webView = WKWebView(frame: view.bounds, configuration: config)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(webView)

        if let index = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Web") {
            webView.loadFileURL(index, allowingReadAccessTo: index.deletingLastPathComponent())
        }
    }

    // WKScriptMessageHandlerWithReply
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any],
              let method = body["method"] as? String,
              let path = body["path"] as? String else {
            replyHandler(nil, "bad bridge message")
            return
        }
        let payload = (body["body"] as? String) ?? ""
        Task {
            let json = await Router.handle(method: method, path: path, body: payload)
            await MainActor.run { replyHandler(json, nil) }
        }
    }

    func openLogin(provider: String) {
        guard let def = Providers.def(provider), let url = def.loginURL, let u = URL(string: url) else {
            toast("该平台不支持网页登录，请在配置里粘贴 token/Cookie")
            return
        }
        let vc = LoginViewController(provider: def, url: u)
        vc.onCaptured = { [weak self] fields in
            self?.applyCaptured(provider: provider, fields: fields)
        }
        navigationController?.pushViewController(vc, animated: true)
    }

    private func applyCaptured(provider: String, fields: [String: String]) {
        var accounts = Store.accounts()
        if let i = accounts.firstIndex(where: { $0.provider == provider }) {
            for (k, v) in fields { accounts[i].fields[k] = v }
        } else {
            accounts.append(Account(id: UUID().uuidString, provider: provider,
                                    label: "主账号", enabled: true, fields: fields))
        }
        Store.saveAccounts(accounts)
        toast("已保存 \(Providers.def(provider)?.name ?? provider) 登录凭据")
        webView.evaluateJavaScript("window.__signhubReload && window.__signhubReload()", completionHandler: nil)
    }

    func toast(_ msg: String) {
        let alert = UIAlertController(title: nil, message: msg, preferredStyle: .alert)
        present(alert, animated: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { alert.dismiss(animated: true) }
    }
}

final class ActionHandler: NSObject, WKScriptMessageHandler {
    weak var owner: MainViewController?
    init(owner: MainViewController) { self.owner = owner }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
        DispatchQueue.main.async {
            switch action {
            case "openLogin":
                self.owner?.openLogin(provider: (body["provider"] as? String) ?? "")
            case "openAccounts", "openMultiAccounts":
                self.owner?.toast("账号在配置页管理")
            case "runAutoNow":
                Task { _ = await CheckinEngine.runAll(trigger: "manual") }
            case "toast", "noop":
                self.owner?.toast((body["msg"] as? String) ?? "")
            default:
                break
            }
        }
    }
}
