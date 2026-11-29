import SwiftUI

extension Store {
    // MARK: Apps

    func loadApps() {
        guard !isLoadingApps else { return }
        refreshExclusions()
        isLoadingApps = true
        Task {
            let list = await Task.detached(priority: .userInitiated) { Scanner().scanApps() }.value
            withAnimation(.snappy(duration: 0.5)) {
                // An app excluded while the list was loading stays out.
                apps = list.filter { !IgnoreList.protects($0.item.url) }
                isLoadingApps = false
            }
        }
    }

    func uninstall(_ app: AppInfo) {
        requestClean([app.item] + app.leftovers)
    }

}
