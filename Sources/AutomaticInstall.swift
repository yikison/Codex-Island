import AppKit
import Sparkle

@MainActor final class AutomaticInstall: NSObject, ObservableObject, SPUUpdaterDelegate {
    static let shared = AutomaticInstall()
    private lazy var controller = SPUStandardUpdaterController(startingUpdater:false, updaterDelegate:self, userDriverDelegate:nil)
    @Published var message:String?
    @Published var enabled = UserDefaults.standard.bool(forKey:"SUAutomaticallyUpdate") {
        didSet { configure() }
    }
    func start() {
        if !AppUpdater.shared.automatic { enabled=false }
        configure()
        controller.startUpdater()
    }
    private func configure(){
        let updater=controller.updater
        updater.automaticallyDownloadsUpdates=enabled
        updater.automaticallyChecksForUpdates=enabled
        message=nil
    }
    func updater(_ updater:SPUUpdater, willInstallUpdateOnQuit item:SUAppcastItem, immediateInstallationBlock installHandler:@escaping ()->Void)->Bool {
        message="新版已就绪，正常退出时安装。"
        return false
    }
}
