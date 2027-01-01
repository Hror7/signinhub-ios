import SwiftUI
import UserNotifications
import WebKit

// MARK: - App/SigninHubApp.swift

@main
struct SigninHubApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            WebShell()
                .preferredColorScheme(nil) // 配色完全由 html[data-theme] 自己管
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // 通知权限(签到结果通知依赖)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        UNUserNotificationCenter.current().delegate = NotifyDelegate.shared

        // 后台任务注册(BGAppRefreshTask,best effort;iOS 不允许 AlarmManager 式准点)
        BGAutoCheckin.register()

        // 启动时按配置重排(对齐 Android BootReceiver)
        AutoCheckinScheduler.rescheduleFromConfig()
        return true
    }

    /// 前台收到通知也弹横幅(签到完成通知)
    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let cfg = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        cfg.delegateClass = SceneDelegate.self
        return cfg
    }
}

final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    /// 前台进入:补排前台定时器(到点前台自动签)
    func sceneDidBecomeActive(_ scene: UIScene) {
        AutoCheckinScheduler.rescheduleFromConfig()
    }
    /// 退后台:提交 BGAppRefreshTask 请求 + 发出到点本地提醒
    func sceneDidEnterBackground(_ scene: UIScene) {
        BGAutoCheckin.submit()
    }
}

final class NotifyDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotifyDelegate()

    /// App 在前台时也展示通知(对齐 Android 前台服务的常驻通知语义)
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}

// MARK: - App/WebShell.swift

// MARK: - Web 壳(对齐 WebUiActivity.kt)
//
// 结构与 Android 完全一致:
//   1. WKWebView 加载 bundle 里的 PWA(Resources/Web,目录引用);
//   2. 文档开始前注入 fetch shim:拦截所有 /api/* 请求 → window.SignHubApi.requestAsync
//      → 桥(messageHandlers.signhub) → LocalApi.handle(后台 Task)→ __signhubResolve 回灌;
//   3. 页面加载完注入 uiPatch:隐藏本地模式用不上的区块、注入登录/多账号按钮、
//      绑定点击到 SignHubApi( façade 由 shim 提供,与 Android 桥同名)。
//
// 差异:
//   - Android 用 addJavascriptInterface;iOS 用 WKScriptMessageHandler,
//     shim 里做了同名 façade,前端 JS(app.js / uiPatch)零改动;
//   - 同步桥 request() 在 iOS 上不可行(消息是异步的),shim 里返回错误 ——
//     前端新页面只走 requestAsync,只有旧缓存页面才会碰到,行为受控;
//   - 资源域:Android 用 appassets.androidplatform.net 假域;iOS 用 file://,
//     桥的 trusted() 校验改为「WKWebView 只加载过本 bundle 页面 + 导航拦截」。

// MARK: 串行执行队列(对齐 Android 的 apiExecutor 单线程)

actor BridgeExecutor {
    func run(_ block: @escaping () async -> String) async -> String {
        await block()
    }
}

// MARK: 桥

final class SignHubBridge: NSObject, WKScriptMessageHandler {
    weak var shell: WebShellModel?
    private let exec = BridgeExecutor()

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let op = body["op"] as? String else { return }
        switch op {
        case "req":
            let id = JSONKit.str(body["id"])
            let method = JSONKit.str(body["method"], "GET")
            let path = JSONKit.str(body["path"])
            let reqBody = JSONKit.str(body["body"])
            guard let shell = shell else { return }
            Task { @MainActor in
                let text = await self.exec.run {
                    await shell.api.handle(method, path, reqBody)
                }
                shell.resolve(id, text)
            }
        case "login":
            Task { @MainActor in shell?.openLogin(JSONKit.str(body["provider"])) }
        case "accounts":
            Task { @MainActor in shell?.openAccounts() }
        case "multi":
            Task { @MainActor in shell?.openMultiAccounts(JSONKit.str(body["provider"], "traesolo")) }
        case "runAutoNow":
            Task { @MainActor in shell?.runAutoNow() }
        case "battery":
            Task { @MainActor in shell?.batteryHint() }
        case "toast":
            Task { @MainActor in shell?.toast(JSONKit.str(body["msg"])) }
        case "bars":
            // 主题切换的深浅图标;iOS 上状态栏跟随系统,无需处理
            break
        default:
            break
        }
    }
}

// MARK: SwiftUI 壳

struct WebShell: View {
    @StateObject private var model = WebShellModel()

    var body: some View {
        ZStack {
            WebViewRepresentable(model: model)
                .ignoresSafeArea()
            if let toast = model.toastText {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.footnote)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 10))
                        .foregroundColor(.white)
                        .padding(.bottom, 60)
                }
                .transition(.opacity)
            }
        }
        .sheet(isPresented: $model.showLogin) { model.loginSheet }
        .sheet(isPresented: $model.showMulti) { model.multiSheet }
    }
}

@MainActor
final class WebShellModel: ObservableObject {
    let store = HistoryStore()
    lazy var api = LocalApi(store: store)
    let bridge = SignHubBridge()
    weak var webView: WKWebView?

    @Published var toastText: String?
    @Published var showLogin = false
    @Published var showMulti = false
    var loginProvider: String = "workbuddy"
    var multiProvider: String = "traesolo"

    var loginSheet: some View {
        LoginWebView(provider: loginProvider, onDone: { [weak self] in
            self?.showLogin = false
            self?.reloadPage()
        })
        .ignoresSafeArea()
    }

    var multiSheet: some View {
        MultiAccountsView(provider: multiProvider, onDone: { [weak self] in
            self?.showMulti = false
            self?.reloadPage()
        })
    }

    func install(_ web: WKWebView) {
        webView = web
        bridge.shell = self
        let ucc = web.configuration.userContentController
        ucc.removeScriptMessageHandler(forName: "signhub")
        ucc.add(bridge, name: "signhub")
        // shim 必须在文档开始前注入(早于 app.js 首次 fetch)
        ucc.addUserScript(WKUserScript(source: Self.coreShimJs,
                                       injectionTime: .atDocumentStart,
                                       forMainFrameOnly: true))
    }

    func onFinished() {
        webView?.evaluateJavaScript(Self.uiPatchJs, completionHandler: nil)
    }

    /// 桥回灌:__signhubResolve(id, text)
    func resolve(_ id: String, _ text: String) {
        let js = "window.__signhubResolve && window.__signhubResolve(\(JSONKit.quote(id)), \(JSONKit.quote(text)))"
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func reloadPage() {
        webView?.reload()
    }

    func toast(_ msg: String) {
        toastText = msg
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            toastText = nil
        }
    }

    func openLogin(_ provider: String) {
        loginProvider = provider
        showLogin = true
    }

    func openAccounts() {
        multiProvider = "workbuddy"
        showMulti = true
    }

    func openMultiAccounts(_ provider: String) {
        multiProvider = provider
        showMulti = true
    }

    func runAutoNow() {
        Task {
            _ = await AutoCheckinScheduler.runNow()
            toast("已提交后台签到，完成后会有通知")
        }
    }

    func batteryHint() {
        // iOS 没有电池优化白名单;后台限制通过设置里的引导说明
        toast("iOS 后台策略：保持通知开启，到点通知会提醒打开 App 完成签到")
    }

    // MARK: - 注入脚本

    /// fetch shim:与 Android coreShimJs() 语义一致(状态还原、75 秒兜底、
    /// body 只认字符串),桥调用经 window.SignHubApi façade 转发到 webkit messageHandlers。
    static let coreShimJs: String = """
    (function(){
      if (window.__signhubShim) { return; }
      window.__signhubShim = true;
      // file:// 下 localStorage/sessionStorage 可能抛 SecurityError(不透明源),
      // 给一个内存兜底,避免 app.js 初始化中断。
      ['localStorage','sessionStorage'].forEach(function(k){
        try { window[k].getItem('__t'); } catch(e) {
          var m = {};
          var shim = {
            getItem: function(key){ return Object.prototype.hasOwnProperty.call(m,key) ? m[key] : null; },
            setItem: function(key,val){ m[key] = String(val); },
            removeItem: function(key){ delete m[key]; },
            clear: function(){ m = {}; },
            key: function(i){ return Object.keys(m)[i] || null; }
          };
          Object.defineProperty(shim, 'length', { get: function(){ return Object.keys(m).length; } });
          try { Object.defineProperty(window, k, { value: shim, configurable: true }); } catch(e2) {}
        }
      });
      window.__signhubPending = {};
      window.__signhubSeq = 0;
      window.__signhubResolve = function(id, text){
        var f = window.__signhubPending && window.__signhubPending[id];
        if (!f) { return; }
        delete window.__signhubPending[id];
        try { f(text); } catch(e) {}
      };
      // 从 body 里还原 HTTP 状态:优先显式 __http_status,其次按 error 字段推断。
      window.__signhubResp = function(text){
        var st = 200;
        try {
          var o = JSON.parse(text);
          if (o && typeof o === 'object') {
            if (typeof o.__http_status === 'number') { st = o.__http_status; }
            else if (o.error) { st = (o.error === 'not found') ? 404 : 400; }
          }
        } catch(e) {}
        return new Response(text, {
          status: st,
          headers: {'Content-Type': 'application/json'}
        });
      };
      var post = function(o){
        try { window.webkit.messageHandlers.signhub.postMessage(o); } catch(e) {}
      };
      // 与 Android addJavascriptInterface 同名的 façade:app.js / uiPatch 零改动。
      window.SignHubApi = {
        request: function(m, p, b){
          return JSON.stringify({error: 'iOS 桥只支持异步调用，请下拉刷新页面'});
        },
        requestAsync: function(id, m, p, b){
          post({op: 'req', id: id, method: m, path: p, body: b || ''});
        },
        openLogin: function(p){ post({op: 'login', provider: p}); },
        openAccounts: function(){ post({op: 'accounts'}); },
        openMultiAccounts: function(p){ post({op: 'multi', provider: p || 'traesolo'}); },
        runAutoNow: function(){ post({op: 'runAutoNow'}); },
        openBatterySettings: function(){ post({op: 'battery'}); },
        openAccessibility: function(){},
        toast: function(m){ post({op: 'toast', msg: String(m)}); },
        setSystemBars: function(l){ post({op: 'bars', light: !!l}); }
      };
      var origFetch = window.fetch ? window.fetch.bind(window) : null;
      window.fetch = function(input, init){
        var url = (typeof input === 'string') ? input : ((input && input.url) || '');
        var abs = null;
        try { abs = new URL(url, location.href); } catch(e) { abs = null; }
        if (abs && abs.pathname.indexOf('/api/') === 0) {
          var method = (init && init.method) || 'GET';
          var body = '';
          if (init && init.body) {
            if (typeof init.body === 'string') { body = init.body; }
            else {
              var kind = (init.body && init.body.constructor && init.body.constructor.name) || typeof init.body;
              return Promise.resolve(window.__signhubResp(JSON.stringify({
                error: 'body 只支持字符串（收到 ' + kind + '）；请用 JSON.stringify(...) 传，或改走 SignHubApi.requestAsync',
                __http_status: 400
              })));
            }
          }
          var path = abs.pathname + (abs.search || '');
          return new Promise(function(resolve){
            var id = 'r' + (++window.__signhubSeq);
            var settled = false;
            function done(text){
              if (settled) { return; }
              settled = true;
              resolve(window.__signhubResp(text));
            }
            window.__signhubPending[id] = done;
            setTimeout(function(){
              if (settled) { return; }
              delete window.__signhubPending[id];
              done(JSON.stringify({error: 'timeout: 本地接口 75 秒未返回'}));
            }, 75000);
            try {
              window.SignHubApi.requestAsync(id, method, path, body);
            } catch (e) {
              delete window.__signhubPending[id];
              done(JSON.stringify({error: String(e)}));
            }
          });
        }
        if (origFetch) { return origFetch(input, init); }
        return Promise.reject(new Error('no native fetch'));
      };
    })();
    """

    /// uiPatch:对齐 Android uiPatchJs()(隐藏无用区块/注入登录与多账号按钮/
    /// MutationObserver 守卫/点击委托)。引用的 window.SignHubApi 已由 shim 提供。
    static let uiPatchJs: String = """
    (function(){
      window.__signhubReload = function(){
        try { if (window.__signhub && window.__signhub.loadAll) window.__signhub.loadAll(); } catch(e) {}
        patch();
      };
      function hidePanels(){
        try {
          Array.prototype.forEach.call(document.querySelectorAll('.panel'), function(p){
            var h = p.querySelector('h2');
            var t = h ? (h.textContent || '').trim() : '';
            if (t === '连接电脑端' || t === '访问口令') { p.style.display = 'none'; }
          });
        } catch(e) {}
      }
      function fixHints(){
        try {
          var map = {
            '.f-wbtoken': '已内置，无需填写；换账号时才粘贴新 accessToken',
            '.f-wbuid': '已内置（账号 uid）',
            '.f-wbdomain': '已内置：www.workbuddy.cn',
            '.f-wbent': '留空即可',
            '.f-traedevice': '留空自动生成 16 位设备号',
            '.f-traetoken': '点上面「登录 Trae 账号」会自动抓取 X-Cloudide-Session（约 14 天，能自动续期）；也可手动粘贴 session 或 Cloud-IDE-Token',
            '.f-qd-token': 'dt- 开头的 accessToken，可留空（30 天过期）',
            '.f-qd-refresh': 'drt- 开头的 refreshToken，推荐只填这个：有效期一年，token 过期自动续',
            '.f-qd-uid': '账号 uid（01a1… 开头），选填',
            '.f-qd-machine': '设备指纹 UUID，选填（签到不校验）',
            '.f-mm-token': 'mmoat_ 开头的 accessToken；点「网页登录 MiniMax」可自动填',
            '.f-mm-uid': 'realUserID（18 位数字，选填）',
            '.f-mm-device': 'deviceID（18 位数字），选填'
          };
          Object.keys(map).forEach(function(sel){
            Array.prototype.forEach.call(document.querySelectorAll(sel), function(el){
              el.setAttribute('placeholder', map[sel]);
            });
          });
        } catch(e) {}
      }
      function fixAutoText(){
        try {
          Array.prototype.forEach.call(document.querySelectorAll('.muted.small'), function(el){
            var t = (el.textContent || '');
            if (t.indexOf('需电脑端常开') >= 0 || t.indexOf('电脑端常开') >= 0) {
              el.textContent = 'iOS 受系统后台策略限制：App 在前台时到点自动签；后台到点会发通知提醒打开 App 完成签到。';
            }
          });
        } catch(e) {}
      }
      // 手机本地引擎只支持直连,隐藏接口/浏览器模式
      function hideUnsupportedModes(){
        try {
          if (document.getElementById('shModeStyle')) return;
          var s = document.createElement('style'); s.id = 'shModeStyle';
          s.textContent = '[data-seg] button[data-mode="http"]{display:none!important}'
            + '[data-seg] button[data-mode="browser"]{display:none!important}'
            + '.pv-http,.pv-browser{display:none!important}'
            + '.f-qd-read,.f-mm-read{display:none!important}';
          (document.head || document.documentElement).appendChild(s);
        } catch(e) {}
      }
      function injectWbLogin(){
        try {
          var card = document.querySelector('.prov-card[data-key="workbuddy"]');
          if (!card) return;
          if (card.querySelector('.lg-block')) return;
          var body = card.querySelector('.pv-body-inner') || card.querySelector('.prov-body') || card;
          if (!card.querySelector('.sh-wb-main')) {
            var m = document.createElement('button');
            m.className = 'sh-wb-main';
            m.textContent = '登录主账号';
            m.style.cssText = 'width:100%;margin:0 0 8px;padding:12px;border-radius:12px;border:1px solid rgba(55,214,122,.55);background:rgba(55,214,122,.18);color:#e6fff2;font-size:13.5px;font-weight:700';
            body.insertBefore(m, body.firstChild);
          }
          if (!card.querySelector('.sh-wb-login')) {
            var b = document.createElement('button');
            b.className = 'sh-wb-login';
            b.textContent = '多账号管理';
            b.style.cssText = 'width:100%;margin:0 0 10px;padding:11px;border-radius:12px;border:1px solid rgba(108,140,255,.62);background:rgba(108,140,255,.22);color:#eef2ff;font-size:13.5px;font-weight:700';
            var mainBtn = card.querySelector('.sh-wb-main');
            if (mainBtn && mainBtn.nextSibling) body.insertBefore(b, mainBtn.nextSibling);
            else body.insertBefore(b, body.firstChild);
          }
        } catch(e) {}
      }
      function injectMultiLogin(){
        try {
          var keys = ['traesolo', 'qoder', 'minimax', 'huawei'];
          keys.forEach(function(key){
            var card = document.querySelector('.prov-card[data-key="'+key+'"]');
            if (!card) return;
            if (card.querySelector('.lg-block')) return;
            if (card.querySelector('.sh-multi-login')) return;
            var body = card.querySelector('.pv-body-inner') || card.querySelector('.prov-body') || card;
            var b = document.createElement('button');
            b.className = 'sh-multi-login';
            b.setAttribute('data-provider', key);
            b.textContent = '多账号管理';
            b.style.cssText = 'width:100%;margin:0 0 10px;padding:11px;border-radius:12px;border:1px solid rgba(108,140,255,.62);background:rgba(108,140,255,.22);color:#eef2ff;font-size:13.5px;font-weight:700';
            body.insertBefore(b, body.firstChild);
          });
        } catch(e) {}
      }
      function injectNativeButtons(){
        try {
          if (document.getElementById('shNativeBox')) return;
          var panels = document.querySelectorAll('.panel');
          var target = null;
          Array.prototype.forEach.call(panels, function(p){
            var h = p.querySelector('h2');
            if (h && (h.textContent || '').trim() === '高级') target = p;
          });
          if (!target) return;
          var box = document.createElement('div');
          box.id = 'shNativeBox';
          box.style.cssText = 'display:flex;flex-direction:column;gap:8px;margin:10px 0 0';
          var mk = function(label, fn){
            var b = document.createElement('button');
            b.textContent = label;
            b.style.cssText = 'width:100%;padding:12px;border-radius:12px;border:1px solid rgba(108,140,255,.35);background:rgba(108,140,255,.12);color:#dfe6ff;font-size:14px;font-weight:600';
            b.addEventListener('click', function(ev){
              ev.preventDefault(); ev.stopPropagation();
              try { fn(); } catch(e) {}
            });
            return b;
          };
          box.appendChild(mk('立即测试后台签到', function(){ window.SignHubApi.runAutoNow(); }));
          box.appendChild(mk('iOS 后台策略说明', function(){ window.SignHubApi.openBatterySettings(); }));
          target.appendChild(box);
        } catch(e) {}
      }
      function patch(){ hidePanels(); fixHints(); fixAutoText(); injectWbLogin(); injectMultiLogin(); hideUnsupportedModes(); injectNativeButtons(); }
      if (!window.__signhubObserver && window.MutationObserver) {
        window.__signhubObserver = new MutationObserver(function(){
          try { injectWbLogin(); injectMultiLogin(); hideUnsupportedModes(); hidePanels(); injectNativeButtons(); fixHints(); fixAutoText(); } catch(e) {}
        });
        try { window.__signhubObserver.observe(document.body, { childList: true, subtree: true }); } catch(e) {}
      }
      if (!window.__signhubClickBound) {
        window.__signhubClickBound = true;
        document.addEventListener('click', function(ev){
          var t = ev.target;
          if (!t || !t.closest) { return; }
          var tl = t.closest('.f-trae-login');
          if (tl) { ev.preventDefault(); ev.stopPropagation(); try { window.SignHubApi.openLogin('trae'); } catch(e) {} return false; }
          var wm = t.closest('.sh-wb-main');
          if (wm) { ev.preventDefault(); ev.stopPropagation(); try { window.SignHubApi.openLogin('workbuddy'); } catch(e) {} return false; }
          var mm = t.closest('.f-mm-login');
          if (mm) { ev.preventDefault(); ev.stopPropagation(); try { window.SignHubApi.openLogin('minimax'); } catch(e) {} return false; }
          var ql = t.closest('.f-qd-login');
          if (ql) { ev.preventDefault(); ev.stopPropagation(); try { window.SignHubApi.openLogin('qoder'); } catch(e) {} return false; }
          var wl = t.closest('.sh-wb-login');
          if (wl) { ev.preventDefault(); ev.stopPropagation(); try { window.SignHubApi.openAccounts(); } catch(e) {} return false; }
          var ml = t.closest('.sh-multi-login');
          if (ml) { ev.preventDefault(); ev.stopPropagation(); try { window.SignHubApi.openMultiAccounts(ml.getAttribute('data-provider') || 'traesolo'); } catch(e) {} return false; }
        }, true);
      }
      patch();
      setTimeout(patch, 800);
      setTimeout(patch, 2000);
    })();
    """
}

// MARK: WKWebView 包装

struct WebViewRepresentable: UIViewRepresentable {
    @ObservedObject var model: WebShellModel

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.isOpaque = false
        web.backgroundColor = UIColor(red: 0.07, green: 0.09, blue: 0.12, alpha: 1)
        web.scrollView.bounces = true
        web.navigationDelegate = context.coordinator
        model.install(web)
        context.coordinator.model = model

        // 加载 bundle 里的 PWA(Resources/Web 是目录引用)
        if let webDir = Bundle.main.url(forResource: "Web", withExtension: nil) {
            let index = webDir.appendingPathComponent("index.html")
            web.loadFileURL(index, allowingReadAccessTo: webDir)
        }
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    func makeCoordinator() -> NavCoordinator { NavCoordinator() }

    final class NavCoordinator: NSObject, WKNavigationDelegate {
        weak var model: WebShellModel?

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            model?.onFinished()
        }

        /// 导航拦截:本 WebView 只承载 bundle 页面,外链交给系统浏览器
        /// (对齐 Android shouldOverrideUrlLoading —— 桥安全前提)。
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.navigationType == .backForward {
                decisionHandler(.allow); return
            }
            guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
            if url.isFileURL {
                decisionHandler(.allow)
            } else if let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" {
                // 页面里的外链(文档/仓库)交给系统浏览器;登录页由独立 WebView 承载
                decisionHandler(.cancel)
                if navigationAction.navigationType == .linkActivated {
                    UIApplication.shared.open(url)
                }
            } else {
                decisionHandler(.cancel)
            }
        }
    }
}
