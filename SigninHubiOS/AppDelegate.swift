import UIKit
import BackgroundTasks
import UserNotifications

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    static let bgTaskId = "com.kai.signinhub.ios.refresh"

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.bgTaskId, using: nil) { task in
            self.handleRefresh(task as! BGAppRefreshTask)
        }
        Notify.scheduleDailyReminder()
        Notify.scheduleBackgroundRefresh()

        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UINavigationController(rootViewController: MainViewController())
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        Notify.scheduleBackgroundRefresh()
    }

    private func handleRefresh(_ task: BGAppRefreshTask) {
        Notify.scheduleBackgroundRefresh()
        let work = Task {
            let results = await CheckinEngine.runAll(trigger: "background")
            let ok = results.filter { $0.status == "success" || $0.status == "already" }.count
            if !results.isEmpty {
                Notify.post(title: "签到中心", body: "后台签到完成：\(ok)/\(results.count) 成功")
            }
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = { work.cancel() }
    }
}

enum Notify {
    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    static func scheduleDailyReminder() {
        let s = Store.settings()
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ["daily-reminder"])
        guard (s["reminder_enabled"] as? Bool) ?? true else { return }
        let time = (s["reminder_time"] as? String) ?? "09:00"
        let parts = time.split(separator: ":").compactMap { Int($0) }
        var dc = DateComponents()
        dc.hour = parts.first ?? 9
        dc.minute = parts.count > 1 ? parts[1] : 0
        let content = UNMutableNotificationContent()
        content.title = "签到中心"
        content.body = "点开一键签到，别让今天的积分过期"
        content.sound = .default
        let trigger = UNCalendarNotificationTrigger(dateMatching: dc, repeats: true)
        center.add(UNNotificationRequest(identifier: "daily-reminder", content: content, trigger: trigger))
    }

    static func scheduleBackgroundRefresh() {
        let req = BGAppRefreshTaskRequest(identifier: AppDelegate.bgTaskId)
        req.earliestBeginDate = Date(timeIntervalSinceNow: 6 * 3600)
        try? BGTaskScheduler.shared.submit(req)
    }

    static func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }
}
